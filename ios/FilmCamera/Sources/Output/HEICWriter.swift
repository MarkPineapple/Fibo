import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum HEICWriter {
    static let quality = 0.90

    @discardableResult
    static func write(_ image: CGImage, source: URL, to url: URL) throws -> OutputMetrics {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.bytesPerRow == image.width * 4,
              image.alphaInfo == .noneSkipLast,
              let space = image.colorSpace,
              CFEqual(space, CGColorSpace(name: CGColorSpace.displayP3)) else {
            throw CaptureError.failed("render is not tightly packed opaque 8-bit Display P3")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).partial-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: partial) }
        guard let destination = CGImageDestinationCreateWithURL(partial as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
            throw CaptureError.failed("HEIC encoder is unavailable")
        }
        var properties = try metadata(from: source)
        properties[kCGImagePropertyOrientation] = 1
        properties[kCGImageDestinationLossyCompressionQuality] = quality
        properties[kCGImageDestinationEmbedThumbnail] = false
        var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        tiff[kCGImagePropertyTIFFSoftware] = "胶片相机"
        tiff[kCGImagePropertyTIFFOrientation] = 1
        properties[kCGImagePropertyTIFFDictionary] = tiff
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CaptureError.failed("HEIC encoding failed") }
        let outputMetrics = try readBack(partial, expected: image)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: url)
        }
        return outputMetrics
    }

    private static func metadata(from source: URL) throws -> [CFString: Any] {
        guard let file = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let all = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any] else {
            throw CaptureError.failed("无法读取原始照片元数据")
        }
        var out: [CFString: Any] = [:]
        if var exif = all[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            for key in [kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension,
                        kCGImagePropertyExifColorSpace, kCGImagePropertyExifMakerNote,
                        kCGImagePropertyExifUserComment] { exif[key] = nil }
            out[kCGImagePropertyExifDictionary] = exif
        }
        if var tiff = all[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            for key in [kCGImagePropertyTIFFOrientation, kCGImagePropertyTIFFXResolution,
                        kCGImagePropertyTIFFYResolution, kCGImagePropertyTIFFResolutionUnit,
                        kCGImagePropertyTIFFCompression, kCGImagePropertyTIFFPhotometricInterpretation,
                        kCGImagePropertyTIFFSoftware, kCGImagePropertyTIFFTileWidth,
                        kCGImagePropertyTIFFTileLength] { tiff[key] = nil }
            out[kCGImagePropertyTIFFDictionary] = tiff
        }
        for key in [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
            if let value = all[key] { out[key] = value }
        }
        if let aux = all[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] {
            let allowed: [CFString] = [kCGImagePropertyExifAuxLensInfo, kCGImagePropertyExifAuxLensModel,
                                       kCGImagePropertyExifAuxLensID, kCGImagePropertyExifAuxLensSerialNumber,
                                       kCGImagePropertyExifAuxFirmware, kCGImagePropertyExifAuxFlashCompensation,
                                       kCGImagePropertyExifAuxImageNumber]
            var kept: [CFString: Any] = [:]
            for key in allowed { if let value = aux[key] { kept[key] = value } }
            if !kept.isEmpty { out[kCGImagePropertyExifAuxDictionary] = kept }
        }
        return out
    }

    private static func readBack(_ url: URL, expected image: CGImage) throws -> OutputMetrics {
        guard let file = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any],
              let kind = CGImageSourceGetType(file).flatMap({ UTType($0 as String) }),
              kind.conforms(to: .heic) || kind.conforms(to: .heif),
              ((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1,
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width == image.width, height == image.height,
              (properties[kCGImagePropertyDepth] as? NSNumber)?.intValue == 8,
              let decoded = CGImageSourceCreateImageAtIndex(file, 0, nil),
              let space = decoded.colorSpace,
              decoded.alphaInfo == .noneSkipLast,
              CFEqual(space, CGColorSpace(name: CGColorSpace.displayP3)) else {
            throw CaptureError.failed("HEIC read-back does not match orientation, dimensions, depth, alpha, container or Display P3")
        }
        return OutputMetrics(width: width, height: height)
    }
}
