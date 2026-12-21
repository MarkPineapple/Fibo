import CoreVideo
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

    func load(recipeID: String) async throws -> PreviewAsset {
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
        let recipeStore = try RecipeStore(bundle: .main)
        let oldID = "original.daylight_250d"
        let newID = "original.portrait_400"
        let spy = PreviewAssetPreparerSpy()
        let model = CameraPreviewModel(
            requestedRecipeID: oldID,
            recipeStore: recipeStore,
            preparer: spy,
            notificationCenter: NotificationCenter()
        )
        let assetA = try makeAsset(device: device, recipeID: oldID, seed: 1)
        let initial = model.select(oldID)
        await spy.waitForRequest(oldID)
        await spy.finish(oldID, with: assetA)
        await initial.value

        let preparing = model.select(newID)
        await spy.waitForRequest(newID)
        XCTAssertTrue(model.activeAsset === assetA)
        XCTAssertEqual(model.status, .preparing(recipeID: newID, showingRecipeID: oldID))
        XCTAssertFalse(model.showsNativePreview)
        XCTAssertEqual(model.recipeDisplayName, "人像 400")
        XCTAssertTrue(model.previewMessage.contains("正在准备人像 400"))
        XCTAssertTrue(model.previewMessage.contains("当前仍显示日光 250D"))
        XCTAssertTrue(model.previewMessage.contains("新拍摄使用人像 400"))

        await spy.fail(newID, with: PreviewModelTestError(description: "injected B failure"))
        await preparing.value
        XCTAssertTrue(model.activeAsset === assetA)
        XCTAssertFalse(model.showsNativePreview)
        XCTAssertEqual(
            model.status,
            .prepareFailed(recipeID: newID, showingRecipeID: oldID, reason: "injected B failure")
        )
        XCTAssertTrue(model.previewMessage.contains("人像 400预览准备失败"))
        XCTAssertTrue(model.previewMessage.contains("当前仍显示日光 250D"))
        XCTAssertTrue(model.previewMessage.contains("新拍摄使用人像 400"))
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
        XCTAssertFalse(model.previewMessage.contains("上一配方"))
        XCTAssertFalse(model.previewMessage.contains("当前仍显示"))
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
        let recipeStore = try RecipeStore(bundle: .main)
        let wireBefore = try recipeStore.wire(
            recipeID: "original.daylight_250d", settings: settings, grainSeed: 99
        )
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
        var wireAfter = try recipeStore.wire(recipeID: "original.daylight_250d", settings: settings, grainSeed: 99)
        XCTAssertEqual(wireBefore, wireAfter)

        thermal.state = .nominal
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await fulfillment(of: [memoryApplied], timeout: 1)
        XCTAssertEqual(model.quality, PreviewQuality(effectsAllowed: false, drawableScale: 0.60))
        XCTAssertEqual(recorder.memoryWarningCount, 1)
        XCTAssertEqual(settings, originalSettings)
        wireAfter = try recipeStore.wire(recipeID: "original.daylight_250d", settings: settings, grainSeed: 99)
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

    func testRendererInitializationFailureUsesActualReasonAndNativePreview() throws {
        let reason = String(describing: PreviewRendererError.missingLibrary)
        let model = CameraPreviewModel(
            preparer: PreviewAssetPreparerSpy(),
            notificationCenter: NotificationCenter(),
            rendererUnavailableReason: reason
        )

        XCTAssertNil(model.activeAsset)
        XCTAssertTrue(model.showsNativePreview)
        XCTAssertFalse(model.metalRendererEnabled)
        XCTAssertFalse(model.canReloadPreview)
        XCTAssertEqual(model.status, .nativeFallback(reason: reason))
        XCTAssertEqual(model.previewMessage, "原生取景：\(reason)")
    }

    func testPendingGPURejectionSurvivesInactiveActiveAndReloadRequiresNewerRealGPUCommand() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let renderer = try MetalPreviewRenderer(device: device)
        let model = CameraPreviewModel(
            preparer: spy,
            notificationCenter: NotificationCenter(),
            reloadHandler: { [weak renderer] in renderer?.prepareForReload() }
        )
        let oldAsset = try makeAsset(device: device, recipeID: "test.A", seed: 1)
        let initial = model.select("test.A")
        await spy.waitForRequest("test.A")
        await spy.finish("test.A", with: oldAsset)
        await initial.value
        let newAsset = try makeAsset(device: device, recipeID: "test.A", seed: 2)
        let view = MetalCameraPreviewView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), device: nil)
        connectPreviewInputCallbacks(renderer: renderer, previewModel: model)
        synchronizePreview(renderer: renderer, view: view, asset: oldAsset, model: model)
        let failedCommandID = renderer.makeCommandIDForTesting()
        renderer.simulateCommandFailureForTesting(
            reason: "reload required", asset: oldAsset, commandID: failedCommandID
        )

        // Do not commit the pending failure. Both lifecycle changes must supersede that
        // delivery and re-deliver the still-current rejection without any new GPU success.
        model.inactive()
        renderer.setRenderingEnabled(false)
        XCTAssertNil(model.foreground())
        renderer.setRenderingEnabled(true)
        await drainMainQueue()

        XCTAssertTrue(model.activeAsset === oldAsset)
        XCTAssertEqual(model.status, .nativeFallback(reason: "reload required"))
        XCTAssertTrue(model.showsNativePreview)
        XCTAssertTrue(model.canReloadPreview)
        XCTAssertFalse(renderer.isRenderingEnabledForTesting)
        XCTAssertEqual(renderer.currentGPURejectionForTesting()?.commandID, failedCommandID)
        XCTAssertEqual(renderer.currentGPURejectionForTesting()?.reason, "reload required")

        let reload = model.reloadPreview()
        XCTAssertNil(model.activeAsset)
        XCTAssertNil(renderer.activeAssetForTesting())
        XCTAssertNil(renderer.currentGPURejectionForTesting())
        XCTAssertTrue(model.showsNativePreview)
        XCTAssertEqual(model.status, .preparing(recipeID: "test.A", showingRecipeID: nil))
        XCTAssertFalse(model.canReloadPreview)
        let staleCommandID = renderer.makeCommandIDForTesting()
        renderer.simulateCommandFailureForTesting(
            reason: "late old-asset failure", asset: oldAsset, commandID: staleCommandID
        )
        XCTAssertEqual(model.status, .preparing(recipeID: "test.A", showingRecipeID: nil))
        await spy.waitForRequest("test.A", index: 1)
        await spy.finish("test.A", requestIndex: 1, with: newAsset)
        await reload.value
        XCTAssertTrue(model.activeAsset === newAsset)

        // Activation alone is not recovery. Drive the real SwiftUI synchronization path,
        // then require a strictly newer, completed Metal command before asserting recovery.
        synchronizePreview(renderer: renderer, view: view, asset: newAsset, model: model)
        let success = try renderer.renderOffscreenForTesting(
            frame: try makeFrame(),
            asset: newAsset,
            uniforms: PreviewUniforms.make(
                settings: CaptureSettings(), quality: model.quality, seed: newAsset.previewSeed
            ),
            orientation: .landscapeRight,
            outputSize: CGSize(width: 2, height: 2)
        )
        XCTAssertGreaterThan(success.commandID, failedCommandID)
        success.commandBuffer.waitUntilCompleted()
        XCTAssertEqual(success.commandBuffer.status, .completed)
        XCTAssertNil(success.commandBuffer.error)
        await drainMainQueue()

        XCTAssertEqual(model.status, .ready(recipeID: "test.A"))
        XCTAssertFalse(model.showsNativePreview)
        XCTAssertFalse(model.canReloadPreview)
        XCTAssertTrue(renderer.isRenderingEnabledForTesting)
        XCTAssertNil(renderer.currentGPURejectionForTesting())
        let count = await spy.loadCount("test.A")
        XCTAssertEqual(count, 2)

        let nextFailure = renderer.makeCommandIDForTesting()
        renderer.simulateCommandFailureForTesting(
            reason: "failure after real recovery", asset: newAsset, commandID: nextFailure
        )
        await drainMainQueue()
        XCTAssertEqual(model.status, .nativeFallback(reason: "failure after real recovery"))
        XCTAssertTrue(model.showsNativePreview)
        XCTAssertTrue(model.canReloadPreview)
        XCTAssertFalse(renderer.isRenderingEnabledForTesting)
        XCTAssertEqual(renderer.currentGPURejectionForTesting()?.commandID, nextFailure)
    }

    private func synchronizePreview(
        renderer: MetalPreviewRenderer,
        view: MetalCameraPreviewView,
        asset: PreviewAsset,
        model: CameraPreviewModel
    ) {
        MetalCameraPreview(
            renderer: renderer,
            asset: asset,
            uniforms: PreviewUniforms.make(
                settings: CaptureSettings(), quality: model.quality, seed: asset.previewSeed
            ),
            quality: model.quality,
            renderingEnabled: model.metalRendererEnabled,
            orientationSource: CameraPreviewOrientationSource()
        ).synchronize(view)
    }

    private func drainMainQueue() async {
        let drained = expectation(description: "preview main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 1)
    }

    private func makeFrame() throws -> PreviewFrame {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            2,
            2,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            [kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(pixelBuffer)
        CVBufferSetAttachment(
            pixelBuffer, kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer, kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer, kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB, .shouldPropagate
        )
        return PreviewFrame(
            pixelBuffer: pixelBuffer,
            format: try PreviewInputFormat.inspect(pixelBuffer)
        )
    }

    func testStaleRejectionDeliveryAfterActivateDoesNotChangeModel() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let (model, oldAsset) = try await makeReadyModel(device: device, spy: spy)
        let newAsset = try makeAsset(device: device, recipeID: "test.B", seed: 2)
        let renderer = try MetalPreviewRenderer(device: device)
        connectPreviewInputCallbacks(renderer: renderer, previewModel: model)
        renderer.activate(oldAsset)
        let failedCommandID = renderer.makeCommandIDForTesting()
        renderer.simulateCommandFailureForTesting(
            reason: "stale after activate", asset: oldAsset, commandID: failedCommandID
        )
        let staleToken = renderer.currentRejectionTokenForTesting()

        renderer.activate(newAsset)
        renderer.rejectionHandler?(staleToken, "stale after activate")

        XCTAssertEqual(model.status, .ready(recipeID: "test.A"))
        XCTAssertFalse(model.showsNativePreview)
    }

    func testStaleRejectionDeliveryAfterRecoveryDoesNotChangeModel() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let (model, asset) = try await makeReadyModel(device: device, spy: spy)
        let renderer = try MetalPreviewRenderer(device: device)
        connectPreviewInputCallbacks(renderer: renderer, previewModel: model)
        renderer.activate(asset)
        let failedCommandID = renderer.makeCommandIDForTesting()
        renderer.simulateCommandFailureForTesting(
            reason: "stale after recovery", asset: asset, commandID: failedCommandID
        )
        let staleToken = renderer.currentRejectionTokenForTesting()
        let successfulCommandID = renderer.makeCommandIDForTesting()

        renderer.simulateCommandSuccessForTesting(asset: asset, commandID: successfulCommandID)
        renderer.rejectionHandler?(staleToken, "stale after recovery")

        XCTAssertEqual(model.status, .ready(recipeID: "test.A"))
        XCTAssertFalse(model.showsNativePreview)
    }

    func testStaleRecoveryDeliveryAfterNewRejectionDoesNotRecoverModel() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let (model, asset) = try await makeReadyModel(device: device, spy: spy)
        let renderer = try MetalPreviewRenderer(device: device)
        connectPreviewInputCallbacks(renderer: renderer, previewModel: model)
        renderer.activate(asset)
        renderer.rejectPreviewFrame(reason: "old rejection")
        let oldRejectionToken = renderer.currentRejectionTokenForTesting()
        renderer.rejectionHandler?(oldRejectionToken, "old rejection")
        renderer.simulateValidFrameForTesting()
        let staleRecoveryToken = renderer.currentRejectionTokenForTesting()

        renderer.rejectPreviewFrame(reason: "new rejection")
        let newRejectionToken = renderer.currentRejectionTokenForTesting()
        renderer.rejectionHandler?(newRejectionToken, "new rejection")
        renderer.validFrameHandler?(staleRecoveryToken)

        XCTAssertEqual(model.status, .nativeFallback(reason: "new rejection"))
        XCTAssertTrue(model.showsNativePreview)
        XCTAssertFalse(renderer.isRenderingEnabledForTesting)
    }

    func testInactiveSwiftUIUpdateCannotEnableRenderer() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let (model, asset) = try await makeReadyModel(device: device, spy: spy)
        let renderer = try MetalPreviewRenderer(device: device)
        let view = MetalCameraPreviewView(frame: .zero, device: nil)
        renderer.activate(asset)
        renderer.setRenderingEnabled(true)
        model.inactive()
        let inactivePreview = MetalCameraPreview(
            renderer: renderer,
            asset: asset,
            uniforms: PreviewUniforms.make(settings: CaptureSettings(), quality: model.quality, seed: asset.previewSeed),
            quality: model.quality,
            renderingEnabled: model.metalRendererEnabled,
            orientationSource: CameraPreviewOrientationSource()
        )

        inactivePreview.synchronize(view)

        XCTAssertFalse(renderer.isRenderingEnabledForTesting)
        XCTAssertTrue(model.isForeground)
        XCTAssertNil(model.foreground())
        let activePreview = MetalCameraPreview(
            renderer: renderer,
            asset: asset,
            uniforms: PreviewUniforms.make(settings: CaptureSettings(), quality: model.quality, seed: asset.previewSeed),
            quality: model.quality,
            renderingEnabled: model.metalRendererEnabled,
            orientationSource: CameraPreviewOrientationSource()
        )
        activePreview.synchronize(view)
        XCTAssertTrue(renderer.isRenderingEnabledForTesting)
        let count = await spy.loadCount("test.A")
        XCTAssertEqual(count, 1)
    }

    func testInactiveValidRecoveryCannotEnableRenderer() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let (model, asset) = try await makeReadyModel(device: device, spy: spy)
        let renderer = try MetalPreviewRenderer(device: device)
        connectPreviewInputCallbacks(renderer: renderer, previewModel: model)
        renderer.activate(asset)
        renderer.rejectPreviewFrame(reason: "rejected before inactive")
        let rejectionToken = renderer.currentRejectionTokenForTesting()
        renderer.rejectionHandler?(rejectionToken, "rejected before inactive")
        model.inactive()
        renderer.simulateValidFrameForTesting()
        let recoveryToken = renderer.currentRejectionTokenForTesting()

        renderer.validFrameHandler?(recoveryToken)

        XCTAssertEqual(model.status, .ready(recipeID: "test.A"))
        XCTAssertFalse(model.showsNativePreview)
        XCTAssertTrue(model.isForeground)
        XCTAssertFalse(model.metalRendererEnabled)
        XCTAssertFalse(renderer.isRenderingEnabledForTesting)
        XCTAssertNil(model.foreground())
        XCTAssertTrue(model.metalRendererEnabled)
    }

    func testValidFrameDuringRejectionCommitRecoversAndReenablesRenderer() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let (model, asset) = try await makeReadyModel(device: device, spy: spy)
        let renderer = try MetalPreviewRenderer(device: device)
        connectPreviewInputCallbacks(renderer: renderer, previewModel: model)
        let rejectionHandler = renderer.rejectionHandler
        let validFrameHandler = renderer.validFrameHandler
        renderer.rejectionHandler = nil
        renderer.validFrameHandler = nil
        renderer.activate(asset)
        renderer.rejectPreviewFrame(reason: "rejection commit")
        let rejectionToken = renderer.currentRejectionTokenForTesting()
        let commitGate = renderer.installDeliveryCommitGateForTesting()
        let eventAttempted = renderer.installCameraEventSignalForTesting()
        let commitReturned = expectation(description: "rejection commit returned")
        let cameraEventFinished = expectation(description: "valid camera event finished")
        let cameraQueue = DispatchQueue(label: "CameraPreviewModelTests.valid-camera")
        let releaseQueue = DispatchQueue(label: "CameraPreviewModelTests.valid-release")

        DispatchQueue.main.async {
            rejectionHandler?(rejectionToken, "rejection commit")
            commitReturned.fulfill()
        }
        cameraQueue.async {
            commitGate.entered.wait()
            renderer.simulateValidFrameForTesting()
            DispatchQueue.main.async { cameraEventFinished.fulfill() }
        }
        releaseQueue.async {
            eventAttempted.wait()
            commitGate.resume.signal()
        }
        await fulfillment(of: [commitReturned, cameraEventFinished], timeout: 1)

        let recoveryToken = renderer.currentRejectionTokenForTesting()
        validFrameHandler?(recoveryToken)

        XCTAssertEqual(model.status, .ready(recipeID: "test.A"))
        XCTAssertFalse(model.showsNativePreview)
        XCTAssertTrue(model.metalRendererEnabled)
        XCTAssertTrue(renderer.isRenderingEnabledForTesting)
    }

    func testRejectionDuringRecoveryCommitEndsRejectedAndDisabled() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let spy = PreviewAssetPreparerSpy()
        let (model, asset) = try await makeReadyModel(device: device, spy: spy)
        let renderer = try MetalPreviewRenderer(device: device)
        connectPreviewInputCallbacks(renderer: renderer, previewModel: model)
        let rejectionHandler = renderer.rejectionHandler
        let validFrameHandler = renderer.validFrameHandler
        renderer.rejectionHandler = nil
        renderer.validFrameHandler = nil
        renderer.activate(asset)
        renderer.rejectPreviewFrame(reason: "initial rejection")
        let initialToken = renderer.currentRejectionTokenForTesting()
        rejectionHandler?(initialToken, "initial rejection")
        XCTAssertFalse(renderer.isRenderingEnabledForTesting)
        renderer.simulateValidFrameForTesting()
        let recoveryToken = renderer.currentRejectionTokenForTesting()
        let commitGate = renderer.installDeliveryCommitGateForTesting()
        let eventAttempted = renderer.installCameraEventSignalForTesting()
        let commitReturned = expectation(description: "recovery commit returned")
        let cameraEventFinished = expectation(description: "new rejection camera event finished")
        let cameraQueue = DispatchQueue(label: "CameraPreviewModelTests.rejection-camera")
        let releaseQueue = DispatchQueue(label: "CameraPreviewModelTests.rejection-release")

        DispatchQueue.main.async {
            validFrameHandler?(recoveryToken)
            commitReturned.fulfill()
        }
        cameraQueue.async {
            commitGate.entered.wait()
            renderer.rejectPreviewFrame(reason: "new rejection during recovery")
            DispatchQueue.main.async { cameraEventFinished.fulfill() }
        }
        releaseQueue.async {
            eventAttempted.wait()
            commitGate.resume.signal()
        }
        await fulfillment(of: [commitReturned, cameraEventFinished], timeout: 1)

        let newRejectionToken = renderer.currentRejectionTokenForTesting()
        rejectionHandler?(newRejectionToken, "new rejection during recovery")

        XCTAssertEqual(model.status, .nativeFallback(reason: "new rejection during recovery"))
        XCTAssertTrue(model.showsNativePreview)
        XCTAssertFalse(model.metalRendererEnabled)
        XCTAssertFalse(renderer.isRenderingEnabledForTesting)
    }

    private func makeReadyModel(
        device: MTLDevice,
        spy: PreviewAssetPreparerSpy,
        recipeID: String = "test.A"
    ) async throws -> (CameraPreviewModel, PreviewAsset) {
        let model = CameraPreviewModel(preparer: spy, notificationCenter: NotificationCenter())
        let asset = try makeAsset(device: device, recipeID: recipeID, seed: 1)
        let task = model.select(recipeID)
        await spy.waitForRequest(recipeID)
        await spy.finish(recipeID, with: asset)
        await task.value
        return (model, asset)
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
