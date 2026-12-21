import AVFoundation
import CoreVideo
import XCTest
@testable import FilmCamera

private final class PreviewSinkSpy: PreviewFrameConsuming, @unchecked Sendable {
    private let lock = NSLock()
    private var storedFrame: PreviewFrame?
    private var storedFrameGeneration: Int?
    private var rejectionReasons: [String] = []
    private var generation = 0
    private var framesInGeneration = 0
    private var firstFrameExpectation: XCTestExpectation?
    private var recordedFirstFrameGenerations: [Int] = []

    var latestFrame: PreviewFrame? {
        lock.lock()
        defer { lock.unlock() }
        return storedFrame
    }

    var latestFrameGeneration: Int? {
        lock.lock()
        defer { lock.unlock() }
        return storedFrameGeneration
    }

    var firstFrameGenerations: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return recordedFirstFrameGenerations
    }

    var rejections: [String] {
        lock.lock()
        defer { lock.unlock() }
        return rejectionReasons
    }

    func expectFirstFrameInNextGeneration() -> XCTestExpectation {
        lock.lock()
        generation += 1
        framesInGeneration = 0
        let expectation = XCTestExpectation(
            description: "generation \(generation) first real preview frame"
        )
        firstFrameExpectation = expectation
        lock.unlock()
        return expectation
    }

    func consume(_ frame: PreviewFrame) {
        lock.lock()
        storedFrame = frame
        storedFrameGeneration = generation
        framesInGeneration += 1
        let isFirst = framesInGeneration == 1
        let expectation = isFirst ? firstFrameExpectation : nil
        if isFirst {
            recordedFirstFrameGenerations.append(generation)
            firstFrameExpectation = nil
        }
        lock.unlock()
        expectation?.fulfill()
    }

    func rejectPreviewFrame(reason: String) {
        lock.lock()
        rejectionReasons.append(reason)
        lock.unlock()
    }
}

private enum InjectedPreviewLockError: Error {
    case failed
}

final class CameraPreviewCaptureTests: XCTestCase {
    func testRealCameraDeliversStrictP3FrameWithoutChangingPhotoOutput() async throws {
        let controller = CameraController()
        let sink = PreviewSinkSpy()
        controller.previewSink = sink
        let firstFrame = sink.expectFirstFrameInNextGeneration()
        do {
            try await controller.start()
            XCTAssertTrue(controller.session.isRunning)
            await fulfillment(of: [firstFrame], timeout: 10)
            let frame = try XCTUnwrap(sink.latestFrame)
            XCTAssertEqual(sink.latestFrameGeneration, 1)
            XCTAssertEqual(frame.format.pixelFormat, PreviewInputFormat.fullRange420)
            XCTAssertTrue(sink.rejections.isEmpty)

            let device = try XCTUnwrap(AVCaptureDevice.default(
                .builtInWideAngleCamera,
                for: .video,
                position: .back
            ))
            XCTAssertTrue(
                device.activeFormat.supportedColorSpaces.contains(.P3_D65),
                "baseline device does not support the required P3_D65 video input"
            )
            XCTAssertEqual(device.activeColorSpace, .P3_D65)

            let attachments = CVBufferGetAttachments(frame.pixelBuffer, .shouldPropagate)
            print("First real preview frame attachments: \(String(describing: attachments))")

            try assertPhotoOutputRemains12MP(in: controller)
            let videoOutput = try requireVideoOutput(in: controller)
            XCTAssertTrue(videoOutput.alwaysDiscardsLateVideoFrames)
            XCTAssertTrue(videoOutput.sampleBufferDelegate === controller)
            XCTAssertEqual(
                videoOutput.sampleBufferCallbackQueue?.label,
                "org.spektralab.ios.FilmCamera.preview-input"
            )

            let source = try await captureReal12MP(from: controller)
            defer { try? FileManager.default.removeItem(at: source.url) }
            await controller.stop()
            XCTAssertFalse(controller.session.isRunning)
        } catch {
            await controller.stop()
            throw error
        }
    }

    func testUnsupportedP3FallsBackToReal12MPCapture() async throws {
        var negotiation = PreviewCapabilityNegotiation.live
        negotiation.supportsP3 = { _ in false }
        try await assertPreviewFallback(negotiation: negotiation)
    }

    func testUnavailableFullRangeFallsBackToReal12MPCapture() async throws {
        var negotiation = PreviewCapabilityNegotiation.live
        negotiation.supportsFullRange420 = { _ in false }
        try await assertPreviewFallback(negotiation: negotiation)
    }

    func testCannotAddPreviewOutputFallsBackToReal12MPCapture() async throws {
        var negotiation = PreviewCapabilityNegotiation.live
        negotiation.canAddOutput = { _, _ in false }
        try await assertPreviewFallback(negotiation: negotiation)
    }

    func testPreviewLockFailureFallsBackToReal12MPCapture() async throws {
        var negotiation = PreviewCapabilityNegotiation.live
        negotiation.lockDevice = { _ in throw InjectedPreviewLockError.failed }
        try await assertPreviewFallback(negotiation: negotiation)
    }

    func testStopStartDeliversNewFirstFrameAndStopsAgain() async throws {
        let controller = CameraController()
        let sink = PreviewSinkSpy()
        controller.previewSink = sink
        let firstFrame = sink.expectFirstFrameInNextGeneration()
        do {
            try await controller.start()
            XCTAssertTrue(controller.session.isRunning)
            await fulfillment(of: [firstFrame], timeout: 10)
            XCTAssertEqual(sink.latestFrameGeneration, 1)

            await controller.stop()
            XCTAssertFalse(controller.session.isRunning)
            try await drainPreviewCallbacks(for: controller)

            let secondGenerationFirstFrame = sink.expectFirstFrameInNextGeneration()
            try await controller.start()
            XCTAssertTrue(controller.session.isRunning)
            await fulfillment(of: [secondGenerationFirstFrame], timeout: 10)
            XCTAssertEqual(sink.latestFrameGeneration, 2)
            XCTAssertEqual(sink.firstFrameGenerations, [1, 2])

            await controller.stop()
            XCTAssertFalse(controller.session.isRunning)
        } catch {
            await controller.stop()
            throw error
        }
    }

    private func assertPreviewFallback(
        negotiation: PreviewCapabilityNegotiation,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let controller = CameraController(previewNegotiation: negotiation)
        let sink = PreviewSinkSpy()
        controller.previewSink = sink
        do {
            try await controller.start()
            XCTAssertTrue(controller.session.isRunning, file: file, line: line)
            try assertPhotoOutputRemains12MP(in: controller, file: file, line: line)
            XCTAssertFalse(
                controller.session.outputs.contains { $0 is AVCaptureVideoDataOutput },
                file: file,
                line: line
            )
            XCTAssertFalse(sink.rejections.isEmpty, file: file, line: line)

            let source = try await captureReal12MP(from: controller, file: file, line: line)
            defer { try? FileManager.default.removeItem(at: source.url) }
            await controller.stop()
            XCTAssertFalse(controller.session.isRunning, file: file, line: line)
        } catch {
            await controller.stop()
            throw error
        }
    }

    private func assertPhotoOutputRemains12MP(
        in controller: CameraController,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let photoOutput = try XCTUnwrap(controller.session.outputs.compactMap {
            $0 as? AVCapturePhotoOutput
        }.first, file: file, line: line)
        XCTAssertEqual(photoOutput.maxPhotoDimensions.width, 4032, file: file, line: line)
        XCTAssertEqual(photoOutput.maxPhotoDimensions.height, 3024, file: file, line: line)
    }

    private func requireVideoOutput(
        in controller: CameraController,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> AVCaptureVideoDataOutput {
        try XCTUnwrap(controller.session.outputs.compactMap {
            $0 as? AVCaptureVideoDataOutput
        }.first, file: file, line: line)
    }

    private func captureReal12MP(
        from controller: CameraController,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> CapturedSource {
        let source = try await controller.capture(
            settings: CaptureSettings(),
            recipeID: "original.tungsten_500t",
            grainSeed: 7,
            orientation: .landscapeRight
        )
        XCTAssertEqual(source.recipeID, "original.tungsten_500t", file: file, line: line)
        XCTAssertEqual(source.schemaVersion, 2, file: file, line: line)
        XCTAssertEqual(source.width, 4032, file: file, line: line)
        XCTAssertEqual(source.height, 3024, file: file, line: line)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: source.url.path),
            file: file,
            line: line
        )
        return source
    }

    private func drainPreviewCallbacks(for controller: CameraController) async throws {
        let videoOutput = try requireVideoOutput(in: controller)
        let callbackQueue = try XCTUnwrap(videoOutput.sampleBufferCallbackQueue)
        await withCheckedContinuation { continuation in
            callbackQueue.async {
                continuation.resume()
            }
        }
    }
}
