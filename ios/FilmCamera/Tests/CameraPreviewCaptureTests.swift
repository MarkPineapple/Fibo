import AVFoundation
import CoreVideo
import XCTest
@testable import FilmCamera

private final class PreviewSinkSpy: PreviewFrameConsuming, @unchecked Sendable {
    let firstFrame = XCTestExpectation(description: "first real preview frame")
    private let lock = NSLock()
    private var storedFrame: PreviewFrame?
    private var rejectionReasons: [String] = []

    var latestFrame: PreviewFrame? {
        lock.lock()
        defer { lock.unlock() }
        return storedFrame
    }

    var rejections: [String] {
        lock.lock()
        defer { lock.unlock() }
        return rejectionReasons
    }

    func consume(_ frame: PreviewFrame) {
        lock.lock()
        let isFirst = storedFrame == nil
        storedFrame = frame
        lock.unlock()
        if isFirst { firstFrame.fulfill() }
    }

    func rejectPreviewFrame(reason: String) {
        lock.lock()
        rejectionReasons.append(reason)
        lock.unlock()
    }
}

final class CameraPreviewCaptureTests: XCTestCase {
    func testRealCameraDeliversStrictP3FrameWithoutChangingPhotoOutput() async throws {
        let controller = CameraController()
        let sink = PreviewSinkSpy()
        controller.previewSink = sink
        try await controller.start()
        do {
            await fulfillment(of: [sink.firstFrame], timeout: 10)
            let frame = try XCTUnwrap(sink.latestFrame)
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

            let photoOutput = try XCTUnwrap(controller.session.outputs.compactMap {
                $0 as? AVCapturePhotoOutput
            }.first)
            XCTAssertEqual(photoOutput.maxPhotoDimensions.width, 4032)
            XCTAssertEqual(photoOutput.maxPhotoDimensions.height, 3024)

            let videoOutput = try XCTUnwrap(controller.session.outputs.compactMap {
                $0 as? AVCaptureVideoDataOutput
            }.first)
            XCTAssertTrue(videoOutput.alwaysDiscardsLateVideoFrames)
            XCTAssertTrue(videoOutput.sampleBufferDelegate === controller)
            XCTAssertEqual(
                videoOutput.sampleBufferDelegateQueue?.label,
                "org.spektralab.ios.FilmCamera.preview-input"
            )
            await controller.stop()
        } catch {
            await controller.stop()
            throw error
        }
    }
}
