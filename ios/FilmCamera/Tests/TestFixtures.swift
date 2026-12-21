import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import FilmCamera

enum FixtureError: Error { case encodingFailed }

enum FixtureImages {
    private static func image(width: Int, height: Int, bytes: [UInt8], space: CGColorSpace) throws -> CGImage {
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height,
                                  bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw FixtureError.encodingFailed
        }
        return image
    }

    private static func write(_ image: CGImage, type: UTType, properties: [CFString: Any] = [:]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("fixture.\(type == .jpeg ? "jpg" : "heic")")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw FixtureError.encodingFailed
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw FixtureError.encodingFailed }
        return url
    }

    static func twoPixelJPEG(orientation: Int) throws -> URL {
        let image = try image(width: 2, height: 1,
                              bytes: [255, 255, 255, 255, 0, 0, 0, 255],
                              space: CGColorSpace(name: CGColorSpace.sRGB)!)
        return try write(image, type: .jpeg, properties: [
            kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 1.0
        ])
    }

    static func displayP3Image12MP() throws -> CGImage {
        let width = 4032, height = 3024
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let gray = UInt8((x * 255 / (width - 1) + y) & 255)
                if (x / 512 + y / 512).isMultiple(of: 2) {
                    bytes[offset] = gray; bytes[offset + 1] = gray; bytes[offset + 2] = gray
                } else {
                    bytes[offset] = gray; bytes[offset + 1] = 255 - gray; bytes[offset + 2] = UInt8((x + y) & 255)
                }
            }
        }
        return try image(width: width, height: height, bytes: bytes,
                         space: CGColorSpace(name: CGColorSpace.displayP3)!)
    }

    static func displayP3HEIC12MP() throws -> URL {
        try write(displayP3Image12MP(), type: .heic)
    }

    static func metadataHEIC12MP() throws -> URL {
        try write(displayP3Image12MP(), type: .heic, properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:11:24 12:00:00",
                kCGImagePropertyExifMakerNote: Data([1, 2, 3, 4])
            ],
            kCGImagePropertyExifAuxDictionary: [kCGImagePropertyExifAuxLensModel: "Fixture Lens"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 31.2304, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 121.4737, kCGImagePropertyGPSLongitudeRef: "E"
            ],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFOrientation: 6]
        ])
    }
}

enum FixtureSources {
    static func make(url: URL, recipeID: String = "original.daylight_250d") throws -> CapturedSource {
        let info = try CapturedSource.inspect(Data(contentsOf: url))
        return CapturedSource(id: UUID(), url: url,
                              settings: CaptureSettings(exposureCompensationEV: 0.5, grainEnabled: true, halationEnabled: true),
                              recipeID: recipeID, grainSeed: 42,
                              codec: info.codec, width: info.width, height: info.height, createdAt: Date())
    }
}
