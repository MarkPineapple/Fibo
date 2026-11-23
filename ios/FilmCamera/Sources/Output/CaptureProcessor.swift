import Foundation

struct ProcessedCapture {
    let assetLocalIdentifier: String
    let fileURL: URL
    let metrics: RenderMetrics
}

protocol CaptureProcessing: AnyObject {
    func process(_ source: CapturedSource) async throws -> ProcessedCapture
    func cancel()
}

final class CaptureProcessor: CaptureProcessing {
    private let renderer: CaptureRendering
    private let photos: PhotoSaving

    init(renderer: CaptureRendering, photos: PhotoSaving) {
        self.renderer = renderer
        self.photos = photos
    }

    func process(_ source: CapturedSource) async throws -> ProcessedCapture {
        let rendered = try await renderer.render(source)
        let output = source.url.deletingLastPathComponent().appendingPathComponent("final.heic")
        try HEICWriter.write(rendered.image, source: source.url, to: output)
        let identifier = try await photos.saveHEIC(at: output)
        return ProcessedCapture(assetLocalIdentifier: identifier, fileURL: output, metrics: rendered.metrics)
    }

    func cancel() { renderer.cancel() }
}
