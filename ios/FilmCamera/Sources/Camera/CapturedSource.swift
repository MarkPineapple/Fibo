import AVFoundation
import Foundation
import ImageIO
import UIKit

enum CaptureOrientation {
    static func videoOrientation(for interfaceOrientation: UIInterfaceOrientation) -> AVCaptureVideoOrientation? {
        switch interfaceOrientation {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return nil
        }
    }
}

enum CaptureError: Error, Equatable {
    case cameraPermissionDenied, photoPermissionDenied, unsupported12MP, queueFull, cancelled
    case failed(String)
}

struct CapturedSource: Codable, Equatable, Sendable {
    private static let historicalDaylightRecipeID = "original.daylight_250d"

    let id: UUID
    var url: URL
    let settings: CaptureSettings
    let recipeID: String
    let grainSeed: Int
    let codec: String
    let width: Int
    let height: Int
    let createdAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, url, settings, recipeID, grainSeed, codec, width, height, createdAt
    }

    init(
        id: UUID,
        url: URL,
        settings: CaptureSettings,
        recipeID: String = Self.historicalDaylightRecipeID,
        grainSeed: Int,
        codec: String,
        width: Int,
        height: Int,
        createdAt: Date
    ) {
        self.id = id
        self.url = url
        self.settings = settings
        self.recipeID = recipeID
        self.grainSeed = grainSeed
        self.codec = codec
        self.width = width
        self.height = height
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        url = try container.decode(URL.self, forKey: .url)
        settings = try container.decode(CaptureSettings.self, forKey: .settings)
        // Transitional v1 compatibility only. Schema v2 validation belongs to the next task.
        recipeID = try container.decodeIfPresent(String.self, forKey: .recipeID)
            ?? Self.historicalDaylightRecipeID
        grainSeed = try container.decode(Int.self, forKey: .grainSeed)
        codec = try container.decode(String.self, forKey: .codec)
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
    }

    static func is12MP(width: Int, height: Int) -> Bool {
        (width == 4032 && height == 3024) || (width == 3024 && height == 4032)
    }

    static func inspect(_ data: Data) throws -> (width: Int, height: Int, codec: String) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              is12MP(width: width, height: height) else {
            throw CaptureError.unsupported12MP
        }
        guard let type = CGImageSourceGetType(source) as String?,
              type == "public.heic" || type == "public.heif" || type == "public.jpeg" else {
            throw CaptureError.failed("only ordinary HEIC/JPEG capture is supported")
        }
        return (width, height, type == "public.jpeg" ? "jpg" : "heic")
    }
}

struct SourceInbox {
    let root: URL

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FilmCamera/Inbox", isDirectory: true)
    }

    func store(data: Data, settings: CaptureSettings, grainSeed: Int,
               codec: String, width: Int, height: Int) throws -> CapturedSource {
        let id = UUID()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("\(id.uuidString).\(codec)")
        try data.write(to: url, options: .atomic)
        return CapturedSource(id: id, url: url, settings: settings, grainSeed: grainSeed,
                              codec: codec, width: width, height: height, createdAt: Date())
    }
}
