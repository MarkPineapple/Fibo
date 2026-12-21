import Metal
import UIKit
import XCTest
@testable import FilmCamera

private struct PreviewModelTestError: Error, CustomStringConvertible {
    let description: String
}

private actor PreviewAssetPreparerSpy: PreviewAssetPreparing {
    private typealias LoadContinuation = CheckedContinuation<PreviewAsset, Error>
    private struct RequestKey: Hashable {
        let recipeID: String
        let index: Int
    }

    private var pending: [UUID: (recipeID: String, continuation: LoadContinuation)] = [:]
    private var requestIDs: [String: [UUID]] = [:]
    private var waiters: [RequestKey: [CheckedContinuation<Void, Never>]] = [:]

    func load(recipeID: String, bundle: Bundle) async throws -> PreviewAsset {
        let requestID = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            pending[requestID] = (recipeID, continuation)
            let index = requestIDs[recipeID]?.count ?? 0
            requestIDs[recipeID, default: []].append(requestID)
            let observers = waiters.removeValue(forKey: RequestKey(recipeID: recipeID, index: index)) ?? []
            for observer in observers { observer.resume() }
        }
    }

    func waitForRequest(_ recipeID: String, index: Int = 0) async {
        if (requestIDs[recipeID]?.count ?? 0) > index { return }
        let key = RequestKey(recipeID: recipeID, index: index)
        await withCheckedContinuation { continuation in
            waiters[key, default: []].append(continuation)
        }
    }

    func finish(_ recipeID: String, requestIndex: Int = 0, with asset: PreviewAsset) {
        guard let requestID = requestIDs[recipeID]?[safe: requestIndex],
              let request = pending.removeValue(forKey: requestID) else {
            XCTFail("No pending request for \(recipeID) at \(requestIndex)")
            return
        }
        request.continuation.resume(returning: asset)
    }

    func fail(_ recipeID: String, requestIndex: Int = 0, with error: Error) {
        guard let requestID = requestIDs[recipeID]?[safe: requestIndex],
              let request = pending.removeValue(forKey: requestID) else {
            XCTFail("No pending request for \(recipeID) at \(requestIndex)")
            return
        }
        request.continuation.resume(throwing: error)
    }

    func loadCount(_ recipeID: String) -> Int {
        requestIDs[recipeID]?.count ?? 0
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private final class PreviewNotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var qualityValues: [PreviewQuality] = []
    private var memoryWarnings = 0

    var qualities: [PreviewQuality] { lock.lock(); defer { lock.unlock() }; return qualityValues }
    var memoryWarningCount: Int { lock.lock(); defer { lock.unlock() }; return memoryWarnings }

    func record(_ quality: PreviewQuality) {
        lock.lock()
        qualityValues.append(quality)
        lock.unlock()
    }

    func recordMemoryWarning() {
        lock.lock()
        memoryWarnings += 1
        lock.unlock()
    }
}

private final class PreviewThermalStateStub: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ProcessInfo.ThermalState

    init(_ initial: ProcessInfo.ThermalState = .nominal) {
        stored = initial
    }

    var state: ProcessInfo.ThermalState {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

@MainActor
final class CameraPreviewModelTests: XCTestCase {
    func testNewestRecipeWinsWhenOlderLoadFinishesLast() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let model = CameraPreviewModel(preparer: spy, notificationCenter: NotificationCenter())
        let assetA = try makeAsset(device: device, recipeID: "test.A", seed: 1)
        let assetB = try makeAsset(device: device, recipeID: "test.B", seed: 2)

        let taskA = model.select("test.A")
        await spy.waitForRequest("test.A")
        let taskB = model.select("test.B")
        await spy.waitForRequest("test.B")
        await spy.finish("test.B", with: assetB)
        await taskB.value
        XCTAssertTrue(model.activeAsset === assetB)
        XCTAssertEqual(model.status, .ready(recipeID: "test.B"))

        await spy.finish("test.A", with: assetA)
        await taskA.value
        XCTAssertTrue(model.activeAsset === assetB)
        XCTAssertEqual(model.activeAsset?.recipeID, "test.B")
        XCTAssertEqual(model.requestedRecipeID, "test.B")
        XCTAssertEqual(model.status, .ready(recipeID: "test.B"))
    }

    func testPreparingAndFailureKeepActiveAssetWithoutNativeFallback() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let model = CameraPreviewModel(preparer: spy, notificationCenter: NotificationCenter())
        let assetA = try makeAsset(device: device, recipeID: "test.A", seed: 1)
        let initial = model.select("test.A")
        await spy.waitForRequest("test.A")
        await spy.finish("test.A", with: assetA)
        await initial.value

        let preparing = model.select("test.B")
        await spy.waitForRequest("test.B")
        XCTAssertTrue(model.activeAsset === assetA)
        XCTAssertEqual(model.status, .preparing(recipeID: "test.B", showingRecipeID: "test.A"))
        XCTAssertFalse(model.showsNativePreview)
        XCTAssertTrue(model.previewMessage.contains("正在准备新预览，当前仍显示上一配方"))

        await spy.fail("test.B", with: PreviewModelTestError(description: "injected B failure"))
        await preparing.value
        XCTAssertTrue(model.activeAsset === assetA)
        XCTAssertFalse(model.showsNativePreview)
        XCTAssertEqual(
            model.status,
            .prepareFailed(recipeID: "test.B", showingRecipeID: "test.A", reason: "injected B failure")
        )
        XCTAssertTrue(model.previewMessage.contains("新预览准备失败，当前仍显示上一配方"))
        XCTAssertTrue(model.previewMessage.contains("injected B failure"))
        XCTAssertFalse(model.previewMessage.contains("原生取景"))
    }

    func testFirstLoadFailureUsesNativeFallbackWithActualReason() async throws {
        let spy = PreviewAssetPreparerSpy()
        let model = CameraPreviewModel(preparer: spy, notificationCenter: NotificationCenter())
        let task = model.select("test.A")
        await spy.waitForRequest("test.A")
        await spy.fail("test.A", with: PreviewModelTestError(description: "formal LUT missing"))

        await task.value
        XCTAssertNil(model.activeAsset)
        XCTAssertTrue(model.showsNativePreview)
        XCTAssertEqual(model.status, .nativeFallback(reason: "formal LUT missing"))
        XCTAssertTrue(model.previewMessage.contains("原生取景"))
        XCTAssertTrue(model.previewMessage.contains("formal LUT missing"))
    }

    func testInvalidInputUsesNativeUntilValidFrameArrives() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let model = CameraPreviewModel(preparer: spy, notificationCenter: NotificationCenter())
        let asset = try makeAsset(device: device, recipeID: "test.A", seed: 1)
        let task = model.select("test.A")
        await spy.waitForRequest("test.A")
        await spy.finish("test.A", with: asset)
        await task.value

        model.rejectInput(reason: "unsupported camera input")
        model.rejectInput(reason: "unsupported camera input")
        XCTAssertTrue(model.activeAsset === asset)
        XCTAssertTrue(model.showsNativePreview)
        XCTAssertFalse(model.metalRendererEnabled)
        XCTAssertEqual(model.status, .nativeFallback(reason: "unsupported camera input"))
        XCTAssertTrue(model.previewMessage.contains("unsupported camera input"))

        model.recoverInput()
        model.recoverInput()
        XCTAssertTrue(model.activeAsset === asset)
        XCTAssertFalse(model.showsNativePreview)
        XCTAssertTrue(model.metalRendererEnabled)
        XCTAssertEqual(model.status, .ready(recipeID: "test.A"))
        XCTAssertEqual(model.previewMessage, "胶片近似预览，成片以完整精算为准")
    }

    func testBackgroundForegroundReloadRejectsStaleGeneration() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let model = CameraPreviewModel(preparer: spy, notificationCenter: NotificationCenter())
        let assetA = try makeAsset(device: device, recipeID: "test.A", seed: 1)
        let staleB = try makeAsset(device: device, recipeID: "test.B", seed: 11)
        let currentB = try makeAsset(device: device, recipeID: "test.B", seed: 22)
        let initial = model.select("test.A")
        await spy.waitForRequest("test.A")
        await spy.finish("test.A", with: assetA)
        await initial.value

        let staleTask = model.select("test.B")
        await spy.waitForRequest("test.B")
        model.background()
        XCTAssertFalse(model.isForeground)
        XCTAssertFalse(model.metalRendererEnabled)
        let currentTask = try XCTUnwrap(model.foreground())
        await spy.waitForRequest("test.B", index: 1)

        await spy.finish("test.B", requestIndex: 0, with: staleB)
        await staleTask.value
        XCTAssertTrue(model.activeAsset === assetA)
        XCTAssertEqual(model.requestedRecipeID, "test.B")

        await spy.finish("test.B", requestIndex: 1, with: currentB)
        await currentTask.value
        XCTAssertTrue(model.isForeground)
        XCTAssertTrue(model.activeAsset === currentB)
        XCTAssertEqual(model.activeAsset?.previewSeed, 22)
        XCTAssertEqual(model.status, .ready(recipeID: "test.B"))
        XCTAssertTrue(model.metalRendererEnabled)
        let count = await spy.loadCount("test.B")
        XCTAssertEqual(count, 2)
    }

    func testSettingsAndQualityNotificationsDoNotReloadOrChangeCaptureWire() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let center = NotificationCenter()
        let thermal = PreviewThermalStateStub()
        let recorder = PreviewNotificationRecorder()
        let thermalApplied = expectation(description: "thermal quality applied")
        let memoryApplied = expectation(description: "memory cache flush requested")
        let spy = PreviewAssetPreparerSpy()
        let model = CameraPreviewModel(
            preparer: spy,
            notificationCenter: center,
            thermalState: { thermal.state },
            qualityHandler: { quality in
                recorder.record(quality)
                if !quality.effectsAllowed && quality.drawableScale == 1 {
                    thermalApplied.fulfill()
                }
            },
            memoryWarningHandler: {
                recorder.recordMemoryWarning()
                memoryApplied.fulfill()
            }
        )
        let asset = try makeAsset(device: device, recipeID: "test.A", seed: 77)
        let task = model.select("test.A")
        await spy.waitForRequest("test.A")
        await spy.finish("test.A", with: asset)
        await task.value

        var settings = CaptureSettings(exposureCompensationEV: 0.5, grainEnabled: true, halationEnabled: true)
        let originalSettings = settings
        let wireBefore = try Daylight250D.wire(settings: settings, grainSeed: 99)
        for exposure in [-1.0, 0.0, 1.0] {
            settings = CaptureSettings(
                exposureCompensationEV: exposure,
                grainEnabled: exposure != 0,
                halationEnabled: exposure == 0
            )
            let uniforms = PreviewUniforms.make(
                settings: settings,
                quality: model.quality,
                seed: model.activeAsset?.previewSeed ?? 0
            )
            XCTAssertEqual(uniforms.exposureEV, Float(exposure))
            XCTAssertEqual(uniforms.seed, 77)
        }
        settings = originalSettings
        var count = await spy.loadCount("test.A")
        XCTAssertEqual(count, 1)

        thermal.state = .serious
        center.post(name: ProcessInfo.processInfo.thermalStateDidChangeNotification, object: nil)
        await fulfillment(of: [thermalApplied], timeout: 1)
        XCTAssertEqual(model.quality, PreviewQuality(effectsAllowed: false, drawableScale: 1))
        XCTAssertEqual(settings, originalSettings)
        var wireAfter = try Daylight250D.wire(settings: settings, grainSeed: 99)
        XCTAssertEqual(wireBefore, wireAfter)

        thermal.state = .nominal
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await fulfillment(of: [memoryApplied], timeout: 1)
        XCTAssertEqual(model.quality, PreviewQuality(effectsAllowed: false, drawableScale: 0.60))
        XCTAssertEqual(recorder.memoryWarningCount, 1)
        XCTAssertEqual(settings, originalSettings)
        wireAfter = try Daylight250D.wire(settings: settings, grainSeed: 99)
        XCTAssertEqual(wireBefore, wireAfter)
        count = await spy.loadCount("test.A")
        XCTAssertEqual(count, 1)
        XCTAssertGreaterThanOrEqual(recorder.qualities.count, 2)
    }

    func testModelDeinitStopsNotificationCallbacks() async throws {
        let center = NotificationCenter()
        let recorder = PreviewNotificationRecorder()
        let unexpected = expectation(description: "destroyed model notification callback")
        unexpected.isInverted = true
        var model: CameraPreviewModel? = CameraPreviewModel(
            preparer: PreviewAssetPreparerSpy(),
            notificationCenter: center,
            qualityHandler: { quality in
                recorder.record(quality)
                unexpected.fulfill()
            },
            memoryWarningHandler: {
                recorder.recordMemoryWarning()
                unexpected.fulfill()
            }
        )
        weak var weakModel = model
        model = nil
        XCTAssertNil(weakModel)

        center.post(name: ProcessInfo.processInfo.thermalStateDidChangeNotification, object: nil)
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await fulfillment(of: [unexpected], timeout: 0.1)
        XCTAssertTrue(recorder.qualities.isEmpty)
        XCTAssertEqual(recorder.memoryWarningCount, 0)
    }

    private func makeAsset(device: MTLDevice, recipeID: String, seed: UInt32) throws -> PreviewAsset {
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
        return PreviewAsset(
            recipeID: recipeID,
            previewSeed: seed,
            grainStrength: 0,
            halationStrength: 0,
            halationThreshold: 0,
            halationRadius: 0,
            lutTexture: texture
        )
    }
}
