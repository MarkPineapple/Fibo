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
    static let currentSchemaVersion = 2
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
    let schemaVersion: Int

    private enum CodingKeys: String, CodingKey {
        case id, url, settings, recipeID, grainSeed, codec, width, height, createdAt, schemaVersion
    }

    init(
        id: UUID,
        url: URL,
        settings: CaptureSettings,
        recipeID: String,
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
        self.schemaVersion = Self.currentSchemaVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSchemaVersion: Int
        if container.contains(.schemaVersion) {
            decodedSchemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        } else {
            decodedSchemaVersion = 1
        }
        guard (1...Self.currentSchemaVersion).contains(decodedSchemaVersion) else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "unsupported captured source schema version \(decodedSchemaVersion)"
            )
        }
        let decodedRecipeID: String
        if decodedSchemaVersion == 1 {
            // Only a genuinely absent v1 key may infer the historical daylight recipe.
            if container.contains(.recipeID) {
                decodedRecipeID = try container.decode(String.self, forKey: .recipeID)
            } else {
                decodedRecipeID = Self.historicalDaylightRecipeID
            }
        } else {
            decodedRecipeID = try container.decode(String.self, forKey: .recipeID)
        }
        guard !decodedRecipeID.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .recipeID,
                in: container,
                debugDescription: "captured source recipe ID must not be empty"
            )
        }

        id = try container.decode(UUID.self, forKey: .id)
        url = try container.decode(URL.self, forKey: .url)
        settings = try container.decode(CaptureSettings.self, forKey: .settings)
        recipeID = decodedRecipeID
        grainSeed = try container.decode(Int.self, forKey: .grainSeed)
        codec = try container.decode(String.self, forKey: .codec)
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        schemaVersion = Self.currentSchemaVersion
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(url, forKey: .url)
        try container.encode(settings, forKey: .settings)
        try container.encode(recipeID, forKey: .recipeID)
        try container.encode(grainSeed, forKey: .grainSeed)
        try container.encode(codec, forKey: .codec)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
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

    func store(data: Data, settings: CaptureSettings, recipeID: String, grainSeed: Int,
               codec: String, width: Int, height: Int) throws -> CapturedSource {
        let id = UUID()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("\(id.uuidString).\(codec)")
        try data.write(to: url, options: .atomic)
        return CapturedSource(
            id: id, url: url, settings: settings, recipeID: recipeID, grainSeed: grainSeed,
            codec: codec, width: width, height: height, createdAt: Date()
        )
    }
}
