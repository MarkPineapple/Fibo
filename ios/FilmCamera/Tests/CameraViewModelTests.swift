import AVFoundation
import Metal
import SwiftUI
import XCTest
@testable import FilmCamera

private final class PreCancellationGate: @unchecked Sendable {
    let entered: XCTestExpectation
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(label: String) {
        entered = XCTestExpectation(description: "\(label) gate entered")
    }

    func suspend() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            entered.fulfill()
        }
    }

    func release() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
}

private final class AssemblyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiting: CheckedContinuation<Void, Error>?

    func wait() async throws {
        try await withTestTimeout("AssemblyGate.wait") {
            try await self.awaitRelease()
        }
    }

    func awaitRelease() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if released {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiting = continuation
                    lock.unlock()
                }
            }
        }, onCancel: {
            self.cancelWait()
        })
    }

    private func cancelWait() {
        lock.lock()
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func release() {
        lock.lock()
        released = true
        let continuation = waiting
        waiting = nil
        lock.unlock()
        continuation?.resume()
    }

    func hasWaiterForTesting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return waiting != nil
    }
}

private final class CameraDrivingSpy: CameraDriving, @unchecked Sendable {
    private let lock = NSLock()
    private let startError: Error?
    private let holdStart: Bool
    private let holdCapture: Bool
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var settingsSnapshots: [CaptureSettings] = []
    private var recipeSnapshots: [String] = []
    private var seeds: [Int] = []
    private var sourceIDs: [UUID] = []
    private var sourceDimensions: [(width: Int, height: Int)] = []
    private var stopped = false
    private var captures = 0
    private var starts = 0
    private var stops = 0
    private var startReleased = false
    private var startWaiting: CheckedContinuation<Void, Error>?
    private var startObserver: CheckedContinuation<Void, Error>?
    private var captureReleased = false
    private var captureWaiting: CheckedContinuation<Void, Error>?
    private var captureObserver: CheckedContinuation<Void, Error>?

    init(startError: Error? = nil, holdStart: Bool = false, holdCapture: Bool = false) {
        self.startError = startError
        self.holdStart = holdStart
        self.holdCapture = holdCapture
    }

    var capturedSettings: [CaptureSettings] { lock.lock(); defer { lock.unlock() }; return settingsSnapshots }
    var capturedRecipeIDs: [String] { lock.lock(); defer { lock.unlock() }; return recipeSnapshots }
    var capturedSeeds: [Int] { lock.lock(); defer { lock.unlock() }; return seeds }
    var capturedSourceIDs: [UUID] { lock.lock(); defer { lock.unlock() }; return sourceIDs }
    var capturedDimensions: [(width: Int, height: Int)] {
        lock.lock(); defer { lock.unlock() }; return sourceDimensions
    }
    var stopCalled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    var captureCount: Int { lock.lock(); defer { lock.unlock() }; return captures }
    var startCount: Int { lock.lock(); defer { lock.unlock() }; return starts }
    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return stops }

    func waitUntilStartCalled() async throws {
        try await withTestTimeout("CameraDrivingSpy.waitUntilStartCalled") {
            try await self.awaitStartCall()
        }
    }

    func awaitStartCall() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if starts > 0 {
                    lock.unlock()
                    continuation.resume()
                } else {
                    startObserver = continuation
                    lock.unlock()
                }
            }
        }, onCancel: {
            self.cancelStartObserver()
        })
    }

    private func cancelStartObserver() {
        lock.lock()
        let continuation = startObserver
        startObserver = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func releaseStart() {
        lock.lock()
        startReleased = true
        let continuation = startWaiting
        startWaiting = nil
        lock.unlock()
        continuation?.resume()
    }

    func waitUntilCaptureCalled() async throws {
        try await withTestTimeout("CameraDrivingSpy.waitUntilCaptureCalled") {
            try await self.awaitCaptureCall()
        }
    }

    func awaitCaptureCall() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if captures > 0 {
                    lock.unlock()
                    continuation.resume()
                } else {
                    captureObserver = continuation
                    lock.unlock()
                }
            }
        }, onCancel: {
            self.cancelCaptureObserver()
        })
    }

    private func cancelCaptureObserver() {
        lock.lock()
        let continuation = captureObserver
        captureObserver = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func releaseCapture() {
        lock.lock()
        captureReleased = true
        let continuation = captureWaiting
        captureWaiting = nil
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
            try await waitForStartRelease()
        }
        if let startError { throw startError }
    }

    private func waitForStartRelease() async throws {
        try await withTestTimeout("CameraDrivingSpy.start release") {
            try await self.awaitStartRelease()
        }
    }

    func awaitStartRelease() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if startReleased {
                    lock.unlock()
                    continuation.resume()
                } else {
                    startWaiting = continuation
                    lock.unlock()
                }
            }
        }, onCancel: {
            self.cancelStartHold()
        })
    }

    private func cancelStartHold() {
        lock.lock()
        let continuation = startWaiting
        startWaiting = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func stop() async {
        lock.lock()
        stopped = true
        stops += 1
        lock.unlock()
    }

    func capture(settings: CaptureSettings, recipeID: String, grainSeed: Int,
                 orientation: AVCaptureVideoOrientation) async throws -> CapturedSource {
        let id = UUID()
        lock.lock()
        settingsSnapshots.append(settings)
        recipeSnapshots.append(recipeID)
        seeds.append(grainSeed)
        sourceIDs.append(id)
        sourceDimensions.append((width: 4032, height: 3024))
        captures += 1
        let observer = captureObserver
        captureObserver = nil
        lock.unlock()
        observer?.resume()
        if holdCapture {
            try await waitForCaptureRelease()
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("\(id.uuidString).heic")
        try Data([1]).write(to: url, options: .atomic)
        return CapturedSource(id: id, url: url, settings: settings, recipeID: recipeID, grainSeed: grainSeed,
                              codec: "heic", width: 4032, height: 3024, createdAt: Date())
    }

    private func waitForCaptureRelease() async throws {
        try await withTestTimeout("CameraDrivingSpy.capture release") {
            try await self.awaitCaptureRelease()
        }
    }

    func awaitCaptureRelease() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if captureReleased {
                    lock.unlock()
                    continuation.resume()
                } else {
                    captureWaiting = continuation
                    lock.unlock()
                }
            }
        }, onCancel: {
            self.cancelCaptureHold()
        })
    }

    private func cancelCaptureHold() {
        lock.lock()
        let continuation = captureWaiting
        captureWaiting = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func hasWaitersForTesting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return startWaiting != nil || startObserver != nil
            || captureWaiting != nil || captureObserver != nil
    }

    func cancelAllWaitersForPreCancellationTest() {
        lock.lock()
        let continuations = [startWaiting, startObserver, captureWaiting, captureObserver]
        startWaiting = nil
        startObserver = nil
        captureWaiting = nil
        captureObserver = nil
        lock.unlock()
        for continuation in continuations {
            continuation?.resume(throwing: CancellationError())
        }
    }
}

private struct ImmediatePreviewAssetPreparer: PreviewAssetPreparing {
    let asset: PreviewAsset

    func load(recipeID: String) async throws -> PreviewAsset {
        asset
    }
}

private struct SelectionPreviewLoad: Equatable, Sendable {
    let requestedID: String
    let persistedID: String?
}

private actor SelectionPreviewAssetPreparer: PreviewAssetPreparing {
    private let defaults: UserDefaults
    private let selectionKey: String
    private var loads: [SelectionPreviewLoad] = []
    private var waiters: [(id: UUID, target: Int, continuation: CheckedContinuation<Void, Error>)] = []

    init(defaults: UserDefaults, selectionKey: String) {
        self.defaults = defaults
        self.selectionKey = selectionKey
    }

    func load(recipeID: String) async throws -> PreviewAsset {
        let persistedID = defaults.string(forKey: selectionKey)
        loads.append(SelectionPreviewLoad(
            requestedID: recipeID,
            persistedID: persistedID
        ))
        let ready = waiters.filter { $0.target <= loads.count }
        waiters.removeAll { $0.target <= loads.count }
        for waiter in ready { waiter.continuation.resume() }
        throw RecipeError.invalidResource("selection counting test")
    }

    func waitForLoadCount(_ target: Int) async throws {
        try await withTestTimeout("SelectionPreviewAssetPreparer.waitForLoadCount(\(target))") {
            try await self.awaitLoadCount(target)
        }
    }

    func awaitLoadCount(_ target: Int) async throws {
        if loads.count >= target { return }
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if loads.count >= target {
                    continuation.resume()
                } else {
                    waiters.append((id: id, target: target, continuation: continuation))
                }
            }
        }, onCancel: {
            Task { await self.cancelWaiter(id) }
        })
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    func loadCount() -> Int {
        loads.count
    }

    func recordedLoads() -> [SelectionPreviewLoad] {
        loads
    }

    func hasWaitersForTesting() -> Bool {
        !waiters.isEmpty
    }

    func cancelAllWaitersForPreCancellationTest() {
        let continuations = waiters.map(\.continuation)
        waiters.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: CancellationError())
        }
    }
}

@MainActor
private func makeSettingsStore(
    defaults: UserDefaults,
    recipeStore: RecipeStore? = nil
) throws -> SettingsStore {
    let resolvedStore: RecipeStore
    if let recipeStore {
        resolvedStore = recipeStore
    } else {
        resolvedStore = try RecipeStore(bundle: .main)
    }
    return SettingsStore(defaults: defaults, recipeStore: resolvedStore)
}

@MainActor
final class CameraViewModelTests: XCTestCase {
    private func assertPreCancelledWait(
        _ label: String,
        operation: @escaping @Sendable () async throws -> Void,
        pending: @escaping @Sendable () async -> Bool,
        cleanup: @escaping @Sendable () async -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let gate = PreCancellationGate(label: label)
        let finished = XCTestExpectation(description: "\(label) finished")
        let task = Task {
            defer { finished.fulfill() }
            do {
                try await gate.suspend()
            } catch {
                guard error is CancellationError else { throw error }
                try await operation()
            }
        }
        await fulfillment(of: [gate.entered], timeout: 1)
        task.cancel()
        gate.release()
        await fulfillment(of: [finished], timeout: 1)
        let pendingBeforeCleanup = await pending()
        XCTAssertFalse(pendingBeforeCleanup, "\(label) retained a waiter", file: file, line: line)
        await cleanup()
        do {
            try await task.value
            XCTFail("\(label) did not throw CancellationError", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(label) threw \(error)", file: file, line: line)
        }
        let pendingAfterCleanup = await pending()
        XCTAssertFalse(pendingAfterCleanup, "\(label) cleanup retained a waiter", file: file, line: line)
    }

    func testPreCancelledSupportRegistrationsResumeAndClearStorage() async {
        let state = TestTimeoutState<Void>()
        await assertPreCancelledWait(
            "timeout state",
            operation: { try await state.wait() },
            pending: { state.hasWaiterForTesting() },
            cleanup: { state.cancelAllWaitersForPreCancellationTest() }
        )

        let startSpy = ProcessingSpy()
        await assertPreCancelledWait(
            "processing start",
            operation: { try await startSpy.awaitStart() },
            pending: { startSpy.hasWaitersForTesting() },
            cleanup: { startSpy.cancelAllWaitersForPreCancellationTest() }
        )
        let holdObserverSpy = ProcessingSpy()
        await assertPreCancelledWait(
            "processing hold observer",
            operation: { try await holdObserverSpy.awaitHoldObserver() },
            pending: { holdObserverSpy.hasWaitersForTesting() },
            cleanup: { holdObserverSpy.cancelAllWaitersForPreCancellationTest() }
        )
        let photosSpy = ProcessingSpy()
        await assertPreCancelledWait(
            "processing photos",
            operation: { try await photosSpy.awaitPhotosSave() },
            pending: { photosSpy.hasWaitersForTesting() },
            cleanup: { photosSpy.cancelAllWaitersForPreCancellationTest() }
        )
        let cancellationSpy = ProcessingSpy()
        await assertPreCancelledWait(
            "processing cancellation",
            operation: { try await cancellationSpy.awaitCancellation() },
            pending: { cancellationSpy.hasWaitersForTesting() },
            cleanup: { cancellationSpy.cancelAllWaitersForPreCancellationTest() }
        )
        let holdSpy = ProcessingSpy()
        await assertPreCancelledWait(
            "processing hold",
            operation: { try await holdSpy.awaitHold(startObserver: nil) },
            pending: { holdSpy.hasWaitersForTesting() },
            cleanup: { holdSpy.cancelAllWaitersForPreCancellationTest() }
        )
    }

    func testPreCancelledCameraRegistrationsResumeAndClearStorage() async {
        let assemblyGate = AssemblyGate()
        await assertPreCancelledWait(
            "assembly",
            operation: { try await assemblyGate.awaitRelease() },
            pending: { assemblyGate.hasWaiterForTesting() },
            cleanup: { assemblyGate.release() }
        )

        let startCallSpy = CameraDrivingSpy()
        await assertPreCancelledWait(
            "camera start call",
            operation: { try await startCallSpy.awaitStartCall() },
            pending: { startCallSpy.hasWaitersForTesting() },
            cleanup: { startCallSpy.cancelAllWaitersForPreCancellationTest() }
        )
        let captureCallSpy = CameraDrivingSpy()
        await assertPreCancelledWait(
            "camera capture call",
            operation: { try await captureCallSpy.awaitCaptureCall() },
            pending: { captureCallSpy.hasWaitersForTesting() },
            cleanup: { captureCallSpy.cancelAllWaitersForPreCancellationTest() }
        )
        let startReleaseSpy = CameraDrivingSpy()
        await assertPreCancelledWait(
            "camera start release",
            operation: { try await startReleaseSpy.awaitStartRelease() },
            pending: { startReleaseSpy.hasWaitersForTesting() },
            cleanup: { startReleaseSpy.cancelAllWaitersForPreCancellationTest() }
        )
        let captureReleaseSpy = CameraDrivingSpy()
        await assertPreCancelledWait(
            "camera capture release",
            operation: { try await captureReleaseSpy.awaitCaptureRelease() },
            pending: { captureReleaseSpy.hasWaitersForTesting() },
            cleanup: { captureReleaseSpy.cancelAllWaitersForPreCancellationTest() }
        )
    }

    func testPreCancelledActorRegistrationResumesAndClearsStorage() async throws {
        let suite = "FilmCameraTests.PreCancellation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preparer = SelectionPreviewAssetPreparer(defaults: defaults, selectionKey: "selection")
        await assertPreCancelledWait(
            "selection load count",
            operation: { try await preparer.awaitLoadCount(1) },
            pending: { await preparer.hasWaitersForTesting() },
            cleanup: { await preparer.cancelAllWaitersForPreCancellationTest() }
        )
    }

    func testShutterSnapshotsCurrentSettingsAndBackgroundCancels() async throws {
        let suite = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = try makeSettingsStore(defaults: defaults)
        settings.update(exposureCompensationEV: 1.0, grainEnabled: false, halationEnabled: true)
        let camera = CameraDrivingSpy()
        let processor = ProcessingSpy(holdUntilCancel: true)
        defer {
            camera.releaseCapture()
            processor.cancel()
        }
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: settings, camera: camera, coordinator: coordinator)
        await model.start()
        try await model.shutter(orientation: .portrait)
        try await processor.waitUntilStarted()
        try await processor.waitUntilFirstHold()
        XCTAssertEqual(camera.capturedSettings.last?.exposureCompensationEV, 1.0)
        XCTAssertEqual(camera.capturedSettings.last?.grainEnabled, false)
        XCTAssertEqual(camera.capturedSeeds.count, 1)
        XCTAssertGreaterThan(camera.capturedSeeds[0], 0)
        await model.background()
        await coordinator.drainForTesting()
        XCTAssertTrue(camera.stopCalled)
        XCTAssertEqual(coordinator.jobs.first?.state, .needsRetry)
    }

    func testSlowShutterKeepsDaylightSnapshotWhenSelectionChangesToPortrait() async throws {
        let suite = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = try makeSettingsStore(defaults: defaults)
        let settingsSnapshot = CaptureSettings(
            exposureCompensationEV: 0.75,
            grainEnabled: false,
            halationEnabled: true
        )
        settings.update(
            exposureCompensationEV: settingsSnapshot.exposureCompensationEV,
            grainEnabled: settingsSnapshot.grainEnabled,
            halationEnabled: settingsSnapshot.halationEnabled
        )
        let camera = CameraDrivingSpy(holdCapture: true)
        let processor = ProcessingSpy(holdFirstUntilRelease: true)
        defer {
            camera.releaseCapture()
            processor.releaseFirst()
        }
        let coordinator = RenderCoordinator(
            store: JobStore(root: root),
            processor: processor,
            memory: MemoryPolicySpy(allowed: true)
        )
        let previewModel = CameraPreviewModel(
            requestedRecipeID: "original.daylight_250d",
            preparer: FailedPreviewAssetPreparer(reason: "selection-only test")
        )
        let model = CameraViewModel(
            settings: settings,
            camera: camera,
            coordinator: coordinator,
            previewModel: previewModel
        )
        await model.start()

        let shutter = Task { try await model.shutter(orientation: .portrait) }
        try await camera.waitUntilCaptureCalled()
        model.selectRecipe("original.portrait_400")
        settings.update(exposureCompensationEV: -1.25, grainEnabled: true, halationEnabled: false)
        let seedSnapshot = try XCTUnwrap(camera.capturedSeeds.first)
        camera.releaseCapture()
        try await shutter.value
        let job = try XCTUnwrap(coordinator.jobs.first)
        try await processor.waitUntilFirstHold()
        processor.releaseFirst()
        await coordinator.drainForTesting()

        XCTAssertEqual(camera.capturedRecipeIDs, ["original.daylight_250d"])
        XCTAssertEqual(camera.capturedSettings, [settingsSnapshot])
        XCTAssertEqual(job.source.recipeID, "original.daylight_250d")
        XCTAssertEqual(job.source.settings, settingsSnapshot)
        XCTAssertEqual(job.source.grainSeed, seedSnapshot)
        XCTAssertEqual(job.source.schemaVersion, 2)
        XCTAssertEqual(previewModel.requestedRecipeID, "original.portrait_400")
        XCTAssertNotEqual(settings.settings, settingsSnapshot)
    }

    func testRetryPreservesAllThreeRecipesSettingsAndSeeds() async throws {
        let suite = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = try makeSettingsStore(defaults: defaults)
        let camera = CameraDrivingSpy()
        let processor = ProcessingSpy()
        let coordinator = RenderCoordinator(
            store: JobStore(root: root),
            processor: processor,
            memory: MemoryPolicySpy(allowed: true)
        )
        let previewModel = CameraPreviewModel(
            requestedRecipeID: "original.daylight_250d",
            preparer: FailedPreviewAssetPreparer(reason: "selection-only test")
        )
        let model = CameraViewModel(
            settings: settings,
            camera: camera,
            coordinator: coordinator,
            previewModel: previewModel
        )
        await model.start()
        let recipeIDs = [
            "original.daylight_250d",
            "original.portrait_400",
            "original.tungsten_500t",
        ]

        for (index, recipeID) in recipeIDs.enumerated() {
            settings.update(
                exposureCompensationEV: Double(index) - 1,
                grainEnabled: index != 1,
                halationEnabled: index != 2
            )
            model.selectRecipe(recipeID)
            processor.failNext(with: CaptureError.failed("hold for retry \(recipeID)"))
            try await model.shutter(orientation: .portrait)
            await coordinator.drainForTesting()
        }
        let failedJobs = coordinator.jobs
        XCTAssertEqual(failedJobs.count, 3)
        let expectedSettings = failedJobs.map(\.source.settings)
        let expectedSeeds = failedJobs.map(\.source.grainSeed)
        let expectedIDs = failedJobs.map(\.id)

        for job in failedJobs {
            try coordinator.retry(job.id)
            await coordinator.drainForTesting()
        }

        XCTAssertEqual(failedJobs.map(\.source.recipeID), recipeIDs)
        XCTAssertEqual(processor.recipeIDs, recipeIDs + recipeIDs)
        XCTAssertEqual(processor.settingsSnapshots, expectedSettings + expectedSettings)
        XCTAssertEqual(processor.seeds, expectedSeeds + expectedSeeds)
        XCTAssertEqual(processor.sourceIDs, expectedIDs + expectedIDs)
        XCTAssertTrue(coordinator.jobs.isEmpty)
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
        defer { processor.cancel() }
        let coordinator = RenderCoordinator(store: store, processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: try makeSettingsStore(defaults: defaults), camera: camera, coordinator: coordinator)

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
        let model = CameraViewModel(settings: try makeSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                    camera: camera, coordinator: coordinator)
        let phases = CameraPhaseController()
        let gate = AssemblyGate()
        defer { gate.release() }

        phases.update(.background)
        let assembly = Task {
            try await gate.wait()
            await phases.attach(model)
        }
        gate.release()
        try await assembly.value

        XCTAssertEqual(camera.startCount, 0)
        XCTAssertFalse(model.ready)
    }

    func testBackgroundWhilePermissionStartIsWaitingCannotBeOverwritten() async throws {
        let root = temporaryJobRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let camera = CameraDrivingSpy(holdStart: true)
        defer { camera.releaseStart() }
        let processor = ProcessingSpy()
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: try makeSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                    camera: camera, coordinator: coordinator)

        let start = Task { await model.start() }
        try await camera.waitUntilStartCalled()
        let background = Task { await model.background() }
        try await processor.waitUntilCancelled()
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
        defer { camera.releaseStart() }
        let coordinator = RenderCoordinator(
            store: JobStore(root: root),
            processor: ProcessingSpy(),
            memory: MemoryPolicySpy(allowed: true)
        )
        let model = CameraViewModel(
            settings: try makeSettingsStore(defaults: defaults),
            camera: camera,
            coordinator: coordinator
        )
        let phases = CameraPhaseController()
        let attach = Task {
            await phases.attach(model, previewModel: previewModel, renderer: renderer)
        }
        try await camera.waitUntilStartCalled()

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
        defer {
            processor.releaseFirst()
            processor.cancel()
        }
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: processor,
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: try makeSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                    camera: camera, coordinator: coordinator)
        await model.start()
        try await model.shutter(orientation: .portrait)
        let id = try XCTUnwrap(camera.capturedSourceIDs.first)
        try await processor.waitUntilStarted()
        if stage == .photos { try await processor.waitUntilFirstPhotosSave() }
        try await processor.waitUntilFirstHold()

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
        let model = CameraViewModel(settings: try makeSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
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
        let settings = try makeSettingsStore(defaults: defaults)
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
        let recipeStore = try RecipeStore(bundle: .main)
        let settings = try makeSettingsStore(defaults: defaults, recipeStore: recipeStore)
        let preview = assembleCameraPreview(
            device: device,
            recipeStore: recipeStore,
            selectedRecipeID: settings.selectedRecipeID,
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
            settings: settings,
            camera: camera,
            coordinator: coordinator,
            previewModel: preview.model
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

    func testInvalidSelectionKeepsPreviewShutterAndCaptureSettings() async throws {
        let suite = "FilmCameraTests.SelectedRecipe.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let recipeStore = try RecipeStore(bundle: .main)
        let settings = try makeSettingsStore(defaults: defaults, recipeStore: recipeStore)
        settings.update(exposureCompensationEV: 0.75, grainEnabled: false, halationEnabled: true)
        let settingsSnapshot = settings.settings
        let captureData = defaults.data(forKey: "FilmCamera.captureSettings.v1")
        let camera = CameraDrivingSpy()
        let processor = ProcessingSpy()
        processor.failNext(with: CaptureError.failed("keep failed job snapshot"))
        let coordinator = RenderCoordinator(
            store: JobStore(root: root), processor: processor, memory: MemoryPolicySpy(allowed: true)
        )
        let selectionKey = "FilmCamera.selectedRecipe.v1"
        let preparer = SelectionPreviewAssetPreparer(defaults: defaults, selectionKey: selectionKey)
        let previewModel = CameraPreviewModel(
            requestedRecipeID: recipeStore.defaultRecipeID,
            recipeStore: recipeStore,
            preparer: preparer
        )
        let model = CameraViewModel(
            settings: settings, camera: camera, coordinator: coordinator, previewModel: previewModel
        )
        await model.start()
        XCTAssertEqual(
            model.recipeStore.orderedRecipes.map(\.displayName),
            ["日光 250D", "人像 400", "灯光 500T"]
        )

        model.selectRecipe("original.portrait_400")
        try await preparer.waitForLoadCount(1)
        let loadCountBeforeInvalidSelection = await preparer.loadCount()
        XCTAssertEqual(loadCountBeforeInvalidSelection, 1)
        XCTAssertEqual(settings.selectedRecipeID, "original.portrait_400")
        XCTAssertEqual(defaults.string(forKey: "FilmCamera.selectedRecipe.v1"), "original.portrait_400")
        XCTAssertEqual(previewModel.requestedRecipeID, "original.portrait_400")
        XCTAssertEqual(settings.settings, settingsSnapshot)
        XCTAssertEqual(defaults.data(forKey: "FilmCamera.captureSettings.v1"), captureData)

        model.selectRecipe("original.not_in_catalog")

        XCTAssertEqual(settings.selectedRecipeID, "original.portrait_400")
        XCTAssertEqual(defaults.string(forKey: "FilmCamera.selectedRecipe.v1"), "original.portrait_400")
        XCTAssertEqual(previewModel.requestedRecipeID, "original.portrait_400")
        XCTAssertEqual(model.banner, "未知 recipe ID：original.not_in_catalog")
        let invalidLoadCount = await preparer.loadCount()
        XCTAssertEqual(invalidLoadCount, loadCountBeforeInvalidSelection)
        try await model.shutter(orientation: .portrait)
        await coordinator.drainForTesting()
        let finalLoadCount = await preparer.loadCount()
        XCTAssertEqual(finalLoadCount, loadCountBeforeInvalidSelection)
        XCTAssertEqual(settings.selectedRecipeID, "original.portrait_400")
        XCTAssertEqual(defaults.string(forKey: "FilmCamera.selectedRecipe.v1"), "original.portrait_400")
        XCTAssertEqual(previewModel.requestedRecipeID, "original.portrait_400")
        XCTAssertEqual(camera.capturedRecipeIDs, ["original.portrait_400"])
        XCTAssertEqual(camera.capturedSettings, [settingsSnapshot])
        XCTAssertEqual(settings.settings, settingsSnapshot)
        XCTAssertEqual(defaults.data(forKey: "FilmCamera.captureSettings.v1"), captureData)
        let job = try XCTUnwrap(coordinator.jobs.first)
        XCTAssertEqual(job.source.recipeID, "original.portrait_400")
        XCTAssertEqual(job.source.settings, settingsSnapshot)
        XCTAssertEqual(job.state, .failed)
    }

    func testEveryValidSelectionPersistsBeforeOnePreviewLoadWithoutRewritingQueuedJob() async throws {
        let suite = "FilmCameraTests.SelectedRecipe.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let recipeStore = try RecipeStore(bundle: .main)
        let settings = try makeSettingsStore(defaults: defaults, recipeStore: recipeStore)
        settings.update(exposureCompensationEV: -0.75, grainEnabled: true, halationEnabled: false)
        let settingsSnapshot = settings.settings
        let camera = CameraDrivingSpy()
        let processor = ProcessingSpy()
        processor.failNext(with: CaptureError.failed("queued snapshot"))
        let coordinator = RenderCoordinator(
            store: JobStore(root: root), processor: processor, memory: MemoryPolicySpy(allowed: true)
        )
        let selectionKey = "FilmCamera.selectedRecipe.v1"
        let preparer = SelectionPreviewAssetPreparer(defaults: defaults, selectionKey: selectionKey)
        let previewModel = CameraPreviewModel(
            requestedRecipeID: recipeStore.defaultRecipeID,
            recipeStore: recipeStore,
            preparer: preparer
        )
        let model = CameraViewModel(
            settings: settings, camera: camera, coordinator: coordinator, previewModel: previewModel
        )
        await model.start()
        try await model.shutter(orientation: .portrait)
        await coordinator.drainForTesting()
        let queuedSource = try XCTUnwrap(coordinator.jobs.first?.source)
        XCTAssertEqual(queuedSource.recipeID, "original.daylight_250d")

        model.selectRecipe("original.portrait_400")
        XCTAssertEqual(settings.selectedRecipeID, "original.portrait_400")
        XCTAssertEqual(defaults.string(forKey: "FilmCamera.selectedRecipe.v1"), "original.portrait_400")
        XCTAssertEqual(previewModel.requestedRecipeID, "original.portrait_400")
        try await preparer.waitForLoadCount(1)
        XCTAssertEqual(coordinator.jobs.first?.source, queuedSource)
        XCTAssertEqual(settings.settings, settingsSnapshot)

        model.selectRecipe("original.tungsten_500t")
        try await preparer.waitForLoadCount(2)
        model.selectRecipe("original.tungsten_500t")
        try await preparer.waitForLoadCount(3)

        let expectedLoads = [
            SelectionPreviewLoad(requestedID: "original.portrait_400", persistedID: "original.portrait_400"),
            SelectionPreviewLoad(requestedID: "original.tungsten_500t", persistedID: "original.tungsten_500t"),
            SelectionPreviewLoad(requestedID: "original.tungsten_500t", persistedID: "original.tungsten_500t"),
        ]
        let recordedLoads = await preparer.recordedLoads()
        XCTAssertEqual(recordedLoads, expectedLoads)
        for load in recordedLoads {
            XCTAssertEqual(load.persistedID, load.requestedID)
        }
        let finalLoadCount = await preparer.loadCount()
        XCTAssertEqual(finalLoadCount, 3)
        XCTAssertEqual(settings.selectedRecipeID, "original.tungsten_500t")
        XCTAssertEqual(previewModel.requestedRecipeID, "original.tungsten_500t")
        XCTAssertEqual(coordinator.jobs.first?.source, queuedSource)
        XCTAssertEqual(settings.settings, settingsSnapshot)
        let rebuilt = SettingsStore(defaults: defaults, recipeStore: recipeStore)
        XCTAssertEqual(rebuilt.selectedRecipeID, "original.tungsten_500t")
        XCTAssertEqual(rebuilt.settings, settingsSnapshot)
    }
}
