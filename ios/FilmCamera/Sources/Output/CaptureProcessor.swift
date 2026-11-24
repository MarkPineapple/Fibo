import Foundation

struct OutputMetrics: Equatable {
    let width: Int
    let height: Int
}

struct ProcessedCapture {
    let assetLocalIdentifier: String
    let fileURL: URL
    let metrics: RenderMetrics
    let outputMetrics: OutputMetrics?
}

protocol CaptureProcessing: AnyObject {
    func prepare(operation: UUID)
    func process(_ source: CapturedSource, operation: UUID) async throws -> ProcessedCapture
    func cancel()
}

final class CaptureProcessor: CaptureProcessing {
    private let renderer: CaptureRendering
    private let photos: PhotoSaving

    init(renderer: CaptureRendering, photos: PhotoSaving) {
        self.renderer = renderer
        self.photos = photos
    }

    func prepare(operation: UUID) { renderer.prepare(operation: operation) }

    func process(_ source: CapturedSource, operation: UUID) async throws -> ProcessedCapture {
        let rendered = try await renderer.render(source, operation: operation)
        let output = source.url.deletingLastPathComponent().appendingPathComponent("final.heic")
        let outputMetrics = try HEICWriter.write(rendered.image, source: source.url, to: output)
        let identifier = try await photos.saveHEIC(at: output)
        return ProcessedCapture(assetLocalIdentifier: identifier, fileURL: output,
                                metrics: rendered.metrics, outputMetrics: outputMetrics)
    }

    func cancel() { renderer.cancel() }
}
