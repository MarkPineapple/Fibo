import AVFoundation
import Metal
import SwiftUI
import XCTest
@testable import FilmCamera

private final class AssemblyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiting: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
            } else {
                waiting = continuation
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume()
    }
}

private final class CameraDrivingSpy: CameraDriving, @unchecked Sendable {
    private let lock = NSLock()
    private let startError: Error?
    private let holdStart: Bool
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var settingsSnapshots: [CaptureSettings] = []
    private var seeds: [Int] = []
    private var sourceIDs: [UUID] = []
    private var sourceDimensions: [(width: Int, height: Int)] = []
    private var stopped = false
    private var captures = 0
    private var starts = 0
    private var stops = 0
    private var startReleased = false
    private var startWaiting: CheckedContinuation<Void, Never>?
    private var startObserver: CheckedContinuation<Void, Never>?

    init(startError: Error? = nil, holdStart: Bool = false) {
        self.startError = startError
        self.holdStart = holdStart
    }

    var capturedSettings: [CaptureSettings] { lock.lock(); defer { lock.unlock() }; return settingsSnapshots }
    var capturedSeeds: [Int] { lock.lock(); defer { lock.unlock() }; return seeds }
    var capturedSourceIDs: [UUID] { lock.lock(); defer { lock.unlock() }; return sourceIDs }
    var capturedDimensions: [(width: Int, height: Int)] {
        lock.lock(); defer { lock.unlock() }; return sourceDimensions
    }
    var stopCalled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    var captureCount: Int { lock.lock(); defer { lock.unlock() }; return captures }
    var startCount: Int { lock.lock(); defer { lock.unlock() }; return starts }
    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return stops }

    func waitUntilStartCalled() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if starts > 0 {
                lock.unlock()
                continuation.resume()
            } else {
                startObserver = continuation
                lock.unlock()
            }
        }
    }

    func releaseStart() {
        lock.lock()
        startReleased = true
        let continuation = startWaiting
        startWaiting = nil
        lock.unlock()
        continuation?.resume()
    }

    func start() async throws {
        lock.lock()
        starts += 1
        let observer = startObserver
        startObserver = nil
        lock.unlock()
        observer?.resume()
        if holdStart {
            await withCheckedContinuation { continuation in
                lock.lock()
                if startReleased {
                    lock.unlock()
                    continuation.resume()
                } else {
                    startWaiting = continuation
                    lock.unlock()
                }
            }
        }
        if let startError { throw startError }
    }

    func stop() async {
        lock.lock()
        stopped = true
        stops += 1
        lock.unlock()
    }

    func capture(settings: CaptureSettings, grainSeed: Int,
                 orientation: AVCaptureVideoOrientation) async throws -> CapturedSource {
        let id = UUID()
        lock.lock()
        settingsSnapshots.append(settings)
        seeds.append(grainSeed)
        sourceIDs.append(id)
        sourceDimensions.append((width: 4032, height: 3024))
        captures += 1
        lock.unlock()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("\(id.uuidString).heic")
        try Data([1]).write(to: url, options: .atomic)
        return CapturedSource(id: id, url: url, settings: settings, grainSeed: grainSeed,
                              codec: "heic", width: 4032, height: 3024, createdAt: Date())
    }
}

private struct ImmediatePreviewAssetPreparer: PreviewAssetPreparing {
    let asset: PreviewAsset

    func load(recipeID: String) async throws -> PreviewAsset {
        asset
    }
}

@MainActor
final class CameraViewModelTests: XCTestCase {
    func testShutterSnapshotsCurrentSettingsAndBackgroundCancels() async throws {
        let suite = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = SettingsStore(defaults: defaults)
        settings.update(exposureCompensationEV: 1.0, grainEnabled: false, halationEnabled: true)
        let camera = CameraDrivingSpy()
        let processor = ProcessingSpy(holdUntilCancel: true)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: settings, camera: camera, coordinator: coordinator)
        await model.start()
        try await model.shutter(orientation: .portrait)
        await processor.waitUntilStarted()
        await processor.waitUntilFirstHold()
        XCTAssertEqual(camera.capturedSettings.last?.exposureCompensationEV, 1.0)
        XCTAssertEqual(camera.capturedSettings.last?.grainEnabled, false)
        XCTAssertEqual(camera.capturedSeeds.count, 1)
        XCTAssertGreaterThan(camera.capturedSeeds[0], 0)
        await model.background()
        await coordinator.drainForTesting()
        XCTAssertTrue(camera.stopCalled)
        XCTAssertEqual(coordinator.jobs.first?.state, .needsRetry)
    }

    func testDeniedCameraRestoresJobsWithoutCapturing() async throws {
        let suite = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot(), inbox = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: inbox)
        }
        let store = JobStore(root: root)
        _ = try makeJob(state: .queued, store: store, inboxRoot: inbox)
        let camera = CameraDrivingSpy(startError: CaptureError.cameraPermissionDenied)
        let processor = ProcessingSpy(holdUntilCancel: true)
        let coordinator = RenderCoordinator(store: store, processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: SettingsStore(defaults: defaults), camera: camera, coordinator: coordinator)

        await model.start()

        XCTAssertEqual(coordinator.jobs.count, 1)
        XCTAssertEqual(model.banner, "需要相机权限才能拍摄")
        XCTAssertTrue(model.showSettings)
        XCTAssertEqual(camera.captureCount, 0)
        await model.background()
        await coordinator.drainForTesting()
    }

    func testAssemblyCompletedInBackgroundNeverStartsCamera() async throws {
        let root = temporaryJobRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let camera = CameraDrivingSpy()
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: ProcessingSpy(),
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: SettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                    camera: camera, coordinator: coordinator)
        let phases = CameraPhaseController()
        let gate = AssemblyGate()

        phases.update(.background)
        let assembly = Task {
            await gate.wait()
            await phases.attach(model)
        }
        gate.release()
        await assembly.value

        XCTAssertEqual(camera.startCount, 0)
        XCTAssertFalse(model.ready)
    }

    func testBackgroundWhilePermissionStartIsWaitingCannotBeOverwritten() async throws {
        let root = temporaryJobRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let camera = CameraDrivingSpy(holdStart: true)
        let processor = ProcessingSpy()
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: SettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                    camera: camera, coordinator: coordinator)

        let start = Task { await model.start() }
        await camera.waitUntilStartCalled()
        let background = Task { await model.background() }
        await processor.waitUntilCancelled()
        camera.releaseStart()
        await start.value
        await background.value

        XCTAssertFalse(model.ready)
        XCTAssertEqual(camera.startCount, 1)
        XCTAssertGreaterThanOrEqual(camera.stopCount, 1)
    }

    func testDelayedStartFinishingInInactiveCannotEnablePreview() async throws {
        let suite = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture3DDescriptor(
            pixelFormat: .rgba32Float,
            width: 1,
            height: 1,
            depth: 1,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let asset = PreviewAsset(
            recipeID: "test.phase",
            previewSeed: 1,
            grainStrength: 0,
            halationStrength: 0,
            halationThreshold: 0,
            halationRadius: 0,
            lutTexture: texture
        )
        let previewModel = CameraPreviewModel(preparer: ImmediatePreviewAssetPreparer(asset: asset))
        await previewModel.select(asset.recipeID).value
        let renderer = try MetalPreviewRenderer(device: device)
        renderer.setRenderingEnabled(false)
        let camera = CameraDrivingSpy(holdStart: true)
        let coordinator = RenderCoordinator(
            store: JobStore(root: root),
            processor: ProcessingSpy(),
            memory: MemoryPolicySpy(allowed: true)
        )
        let model = CameraViewModel(
            settings: SettingsStore(defaults: defaults),
            camera: camera,
            coordinator: coordinator
        )
        let phases = CameraPhaseController()
        let attach = Task {
            await phases.attach(model, previewModel: previewModel, renderer: renderer)
        }
        await camera.waitUntilStartCalled()

        phases.update(.inactive)
        camera.releaseStart()
        await attach.value

        XCTAssertFalse(previewModel.metalRendererEnabled)
        XCTAssertTrue(previewModel.isForeground)
        XCTAssertFalse(renderer.isRenderingEnabledForTesting)
        await model.background()
    }

    func testInactiveActiveDuringRenderKeepsSingleAsset() async throws {
        try await assertInactiveActiveKeepsSingleAsset(at: .render)
    }

    func testInactiveActiveAtPhotosBoundaryKeepsSingleAsset() async throws {
        try await assertInactiveActiveKeepsSingleAsset(at: .photos)
    }

    private func assertInactiveActiveKeepsSingleAsset(at stage: ProcessingHoldStage) async throws {
        let root = temporaryJobRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let camera = CameraDrivingSpy()
        let processor = ProcessingSpy(holdFirstAtStage: stage)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: SettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                    camera: camera, coordinator: coordinator)
        await model.start()
        try await model.shutter(orientation: .portrait)
        let id = try XCTUnwrap(camera.capturedSourceIDs.first)
        await processor.waitUntilStarted()
        if stage == .photos { await processor.waitUntilFirstPhotosSave() }
        await processor.waitUntilFirstHold()

        // An inactive → active transition does not interrupt the in-flight process.
        await model.foreground()
        try coordinator.retry(id)
        processor.releaseFirst()
        await coordinator.drainForTesting()

        XCTAssertEqual(processor.savedAssetIDs.count, 1)
        XCTAssertEqual(processor.seeds.count, 1)
        XCTAssertTrue(coordinator.jobs.isEmpty)
    }

    func testPhotoPermissionFailureIsVisibleAndRetryKeepsSeed() async throws {
        let root = temporaryJobRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let camera = CameraDrivingSpy()
        let processor = ProcessingSpy()
        processor.failNext(with: CaptureError.photoPermissionDenied)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: SettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                    camera: camera, coordinator: coordinator)
        await model.start()
        try await model.shutter(orientation: .portrait)
        await coordinator.drainForTesting()

        let failed = try XCTUnwrap(coordinator.jobs.first)
        let seed = failed.source.grainSeed
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.failureMessage, RenderCoordinator.photoPermissionDeniedMessage)
        XCTAssertFalse(failed.failureMessage?.contains("保存可能已开始") == true)

        try coordinator.retry(failed.id)
        await coordinator.drainForTesting()
        XCTAssertEqual(processor.seeds, [seed, seed])
        XCTAssertEqual(processor.savedAssetIDs.count, 1)
        XCTAssertTrue(coordinator.jobs.isEmpty)
    }

    func testPreviewQualityChangeKeepsShutterSeedsRandomPositiveAndCaptureIsolated() async throws {
        let suite = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = SettingsStore(defaults: defaults)
        settings.update(exposureCompensationEV: 0.75, grainEnabled: true, halationEnabled: false)
        let camera = CameraDrivingSpy()
        let processor = ProcessingSpy()
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: settings, camera: camera, coordinator: coordinator)
        await model.start()
        let settingsBefore = settings.settings

        let nominal = PreviewQualityPolicy.resolve(thermalState: .nominal, memoryWarning: false)
        // This fixed preview seed never supplies or constrains either shutter seed.
        let nominalUniforms = PreviewUniforms.make(settings: settingsBefore, quality: nominal, seed: 250003)
        XCTAssertEqual(nominalUniforms.flags & 0b11, 0b01)
        XCTAssertEqual(nominal.drawableScale, 1)

        try await model.shutter(orientation: .portrait)
        await coordinator.drainForTesting()
        let firstSeed = try XCTUnwrap(camera.capturedSeeds.first)
        let recipeStore = try RecipeStore(bundle: .main)
        let wireBeforeQuality = try recipeStore.wire(
            recipeID: "original.daylight_250d", settings: settingsBefore, grainSeed: firstSeed
        )

        let critical = PreviewQualityPolicy.resolve(thermalState: .critical, memoryWarning: false)
        let criticalUniforms = PreviewUniforms.make(settings: settings.settings, quality: critical, seed: 250003)
        XCTAssertEqual(criticalUniforms.flags & 0b11, 0)
        XCTAssertEqual(critical.drawableScale, 0.60)
        XCTAssertEqual(settings.settings, settingsBefore)
        let wireAfterQuality = try recipeStore.wire(
            recipeID: "original.daylight_250d", settings: settings.settings, grainSeed: firstSeed
        )
        XCTAssertEqual(wireBeforeQuality, wireAfterQuality)

        try await model.shutter(orientation: .portrait)
        await coordinator.drainForTesting()

        let seeds = camera.capturedSeeds
        XCTAssertEqual(seeds.count, 2)
        for seed in seeds {
            XCTAssertGreaterThan(seed, 0)
            XCTAssertLessThanOrEqual(seed, Int(Int32.max))
        }
        // Random collisions are valid; uniqueness is required for source IDs, not seeds.
        let ids = camera.capturedSourceIDs
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertEqual(camera.capturedSettings, [settingsBefore, settingsBefore])
        XCTAssertEqual(settings.settings, settingsBefore)
        XCTAssertEqual(processor.preparedIDs, ids)
        XCTAssertEqual(processor.seeds, seeds)
        XCTAssertTrue(coordinator.jobs.isEmpty)
    }

    func testPreviewRendererInitializationFailureKeepsCaptureAssemblyAndProcessingAvailable() async throws {
        // CameraDrivingSpy proves only coordination: its 4032×3024 Data([1]) input is a stub,
        // not a hardware capability check. Real 12 MP device capture remains a separate acceptance test.
        let suite = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let preview = assembleCameraPreview(
            device: device,
            rendererFactory: { _, _ in throw PreviewRendererError.missingLibrary }
        )
        let camera = CameraDrivingSpy()
        let processor = ProcessingSpy()
        let coordinator = RenderCoordinator(
            store: JobStore(root: root),
            processor: processor,
            memory: MemoryPolicySpy(allowed: true)
        )
        let model = CameraViewModel(
            settings: SettingsStore(defaults: defaults),
            camera: camera,
            coordinator: coordinator
        )

        await model.start()
        XCTAssertTrue(model.ready)
        XCTAssertNil(preview.renderer)
        XCTAssertTrue(preview.model.showsNativePreview)
        XCTAssertEqual(
            preview.model.status,
            .nativeFallback(reason: String(describing: PreviewRendererError.missingLibrary))
        )

        try await model.shutter(orientation: .portrait)
        await coordinator.drainForTesting()

        XCTAssertEqual(camera.captureCount, 1)
        let dimensions = try XCTUnwrap(camera.capturedDimensions.first)
        XCTAssertEqual(dimensions.width, 4032)
        XCTAssertEqual(dimensions.height, 3024)
        XCTAssertEqual(processor.preparedIDs, camera.capturedSourceIDs)
        XCTAssertEqual(processor.savedAssetIDs.count, 1)
        XCTAssertTrue(coordinator.jobs.isEmpty)
    }
}
