import CoreImage
import CoreGraphics
import Foundation
import Metal

final class PhotoDecoder {
    private let device: MTLDevice
    private let context: CIContext
    private let linearProPhoto: CGColorSpace = {
        let d50: [CGFloat] = [0.9642, 1.0, 0.8249]
        let black: [CGFloat] = [0, 0, 0]
        let gamma: [CGFloat] = [1, 1, 1]
        let matrix: [CGFloat] = [0.7976749, 0.2880402, 0.0,
                                 0.1351917, 0.7118741, 0.0,
                                 0.0313534, 0.0000857, 0.8252100]
        return CGColorSpace(calibratedRGBWhitePoint: d50, blackPoint: black, gamma: gamma, matrix: matrix)!
    }()

    init(device: MTLDevice) {
        self.device = device
        context = CIContext(mtlDevice: device, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
            .highQualityDownsample: true
        ])
    }

    func decode(_ url: URL, require12MP: Bool = true,
                cancelled: () -> Bool = { false }) throws -> DecodedFrame {
        defer { context.clearCaches() }
        guard let source = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw EngineError.failed("ordinary HEIC/JPEG decode failed")
        }
        let extent = source.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        guard width > 0, height > 0 else { throw EngineError.failed("empty photo") }
        if require12MP && !CapturedSource.is12MP(width: width, height: height) {
            throw CaptureError.unsupported12MP
        }
        guard width <= Int.max / 16 / max(height, 1) else { throw EngineError.resource("photo dimensions overflow") }
        let bytes = width * height * 16
        guard bytes <= device.maxBufferLength,
              let buffer = device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw EngineError.resource("no shared RGBA float32 decode buffer")
        }
        let image = source.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        let rowBytes = width * 16
        let bands = max(1, min(height, Int((Double(width * height) / 4_000_000).rounded(.up))))
        for band in 0..<bands {
            if cancelled() { throw EngineError.cancelled }
            autoreleasepool {
                let r0 = height * band / bands
                let r1 = height * (band + 1) / bands
                context.render(image, toBitmap: buffer.contents() + r0 * rowBytes,
                               rowBytes: rowBytes,
                               bounds: CGRect(x: 0, y: height - r1, width: width, height: r1 - r0),
                               format: .RGBAf, colorSpace: linearProPhoto)
            }
        }
        return DecodedFrame(buffer: buffer, size: PixelSize(width: width, height: height), channels: 4)
    }
}
