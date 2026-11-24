import CoreVideo

final class PreviewFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let format: PreviewInputFormat

    init(pixelBuffer: CVPixelBuffer, format: PreviewInputFormat) {
        self.pixelBuffer = pixelBuffer
        self.format = format
    }
}
