import AVFoundation
import Foundation

protocol CameraDriving: AnyObject {
    func start() async throws
    func stop() async
    func capture(settings: CaptureSettings, grainSeed: Int,
                 orientation: AVCaptureVideoOrientation) async throws -> CapturedSource
}

final class CameraController: NSObject, CameraDriving, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private struct PendingCapture {
        let settings: CaptureSettings
        let grainSeed: Int
        let continuation: CheckedContinuation<CapturedSource, Error>
        var source: CapturedSource?
        var processingError: Error?
    }

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "org.spektralab.ios.FilmCamera.camera", qos: .userInitiated)
    private let output = AVCapturePhotoOutput()
    private let inbox = SourceInbox()
    private var configured = false
    private var pending: [Int64: PendingCapture] = [:]

    func start() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw CaptureError.cameraPermissionDenied }
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    if !self.configured { try self.configure() }
                    if !self.session.isRunning { self.session.startRunning() }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.session.isRunning { self.session.stopRunning() }
                continuation.resume()
            }
        }
    }

    private func configure() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CaptureError.failed("rear wide camera is unavailable")
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw CaptureError.failed("camera session cannot accept photo input/output")
        }
        session.addInput(input)
        session.addOutput(output)
        let wanted = CMVideoDimensions(width: 4032, height: 3024)
        guard device.activeFormat.supportedMaxPhotoDimensions.contains(where: {
            $0.width == wanted.width && $0.height == wanted.height
        }) else { throw CaptureError.unsupported12MP }
        output.maxPhotoDimensions = wanted
        configured = true
    }

    func capture(settings: CaptureSettings, grainSeed: Int,
                 orientation: AVCaptureVideoOrientation) async throws -> CapturedSource {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.session.isRunning else {
                    continuation.resume(throwing: CaptureError.failed("camera is not running")); return
                }
                let codec: AVVideoCodecType = self.output.availablePhotoCodecTypes.contains(.hevc) ? .hevc : .jpeg
                guard self.output.availablePhotoCodecTypes.contains(codec) else {
                    continuation.resume(throwing: CaptureError.failed("HEIC/JPEG capture is unavailable")); return
                }
                let photoSettings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
                photoSettings.maxPhotoDimensions = CMVideoDimensions(width: 4032, height: 3024)
                if let connection = self.output.connection(with: .video), connection.isVideoOrientationSupported {
                    connection.videoOrientation = orientation
                }
                self.pending[photoSettings.uniqueID] = PendingCapture(
                    settings: settings, grainSeed: grainSeed, continuation: continuation)
                self.output.capturePhoto(with: photoSettings, delegate: self)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        queue.async {
            let id = photo.resolvedSettings.uniqueID
            guard var request = self.pending[id] else { return }
            do {
                if let error { throw error }
                guard let data = photo.fileDataRepresentation() else { throw CaptureError.failed("empty photo") }
                let info = try CapturedSource.inspect(data)
                request.source = try self.inbox.store(
                    data: data, settings: request.settings, grainSeed: request.grainSeed,
                    codec: info.codec, width: info.width, height: info.height)
            } catch {
                request.processingError = error
            }
            self.pending[id] = request
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        queue.async {
            guard let request = self.pending.removeValue(forKey: resolvedSettings.uniqueID) else { return }
            if let error {
                request.continuation.resume(throwing: error)
            } else if let processingError = request.processingError {
                request.continuation.resume(throwing: processingError)
            } else if let source = request.source {
                request.continuation.resume(returning: source)
            } else {
                request.continuation.resume(throwing: CaptureError.failed("capture finished without a photo"))
            }
        }
    }
}
