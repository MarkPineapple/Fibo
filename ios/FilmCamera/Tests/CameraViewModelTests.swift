import AVFoundation
import XCTest
@testable import FilmCamera

private final class CameraDrivingSpy: CameraDriving, @unchecked Sendable {
    private let lock = NSLock()
    private let startError: Error?
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var settingsSnapshots: [CaptureSettings] = []
    private var seeds: [Int] = []
    private var stopped = false
    private var captures = 0

    init(startError: Error? = nil) { self.startError = startError }

    var capturedSettings: [CaptureSettings] { lock.lock(); defer { lock.unlock() }; return settingsSnapshots }
    var capturedSeeds: [Int] { lock.lock(); defer { lock.unlock() }; return seeds }
    var stopCalled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    var captureCount: Int { lock.lock(); defer { lock.unlock() }; return captures }

    func start() async throws { if let startError { throw startError } }
    func stop() async { lock.lock(); stopped = true; lock.unlock() }

    func capture(settings: CaptureSettings, grainSeed: Int,
                 orientation: AVCaptureVideoOrientation) async throws -> CapturedSource {
        lock.lock()
        settingsSnapshots.append(settings)
        seeds.append(grainSeed)
        captures += 1
        lock.unlock()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID()
        let url = root.appendingPathComponent("\(id.uuidString).heic")
        try Data([1]).write(to: url, options: .atomic)
        return CapturedSource(id: id, url: url, settings: settings, grainSeed: grainSeed,
                              codec: "heic", width: 4032, height: 3024, createdAt: Date())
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
        XCTAssertEqual(camera.capturedSettings.last?.exposureCompensationEV, 1.0)
        XCTAssertEqual(camera.capturedSettings.last?.grainEnabled, false)
        XCTAssertEqual(camera.capturedSeeds.count, 1)
        XCTAssertGreaterThan(camera.capturedSeeds[0], 0)
        await model.background()
        await coordinator.drainForTesting()
        XCTAssertTrue(camera.stopCalled)
        XCTAssertEqual(coordinator.jobs.first?.state, .needsRetry)
    }

    func testDeniedCameraDoesNotCapture() async throws {
        let suite = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = temporaryJobRoot()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let camera = CameraDrivingSpy(startError: CaptureError.cameraPermissionDenied)
        let coordinator = RenderCoordinator(store: JobStore(root: root), processor: ProcessingSpy(),
                                            memory: MemoryPolicySpy(allowed: true))
        let model = CameraViewModel(settings: SettingsStore(defaults: defaults), camera: camera, coordinator: coordinator)
        await model.start()
        XCTAssertEqual(model.banner, "需要相机权限才能拍摄")
        XCTAssertTrue(model.showSettings)
        XCTAssertEqual(camera.captureCount, 0)
    }
}
