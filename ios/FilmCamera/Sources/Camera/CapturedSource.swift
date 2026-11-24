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
    let id: UUID
    var url: URL
    let settings: CaptureSettings
    let grainSeed: Int
    let codec: String
    let width: Int
    let height: Int
    let createdAt: Date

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
