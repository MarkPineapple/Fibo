import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FilmCamera

final class HEICWriterTests: XCTestCase {
    func testHEICIsUprightP3AndCarriesOnlyAllowedMetadata() throws {
        let source = try FixtureImages.metadataHEIC12MP()
        let image = try FixtureImages.displayP3Image12MP()
        let output = source.deletingLastPathComponent().appendingPathComponent("final.heic")
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let sourceFile = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let sourceProperties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(sourceFile, 0, nil) as? [CFString: Any])
        XCTAssertEqual((sourceProperties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 6)
        let sourceEXIF = try XCTUnwrap(sourceProperties[kCGImagePropertyExifDictionary] as? [CFString: Any])
        let sourceMakerNote = try XCTUnwrap(sourceEXIF[kCGImagePropertyExifMakerNote] as? Data)
        XCTAssertFalse(sourceMakerNote.isEmpty)
        let sourceTIFF = try XCTUnwrap(sourceProperties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        XCTAssertEqual((sourceTIFF[kCGImagePropertyTIFFOrientation] as? NSNumber)?.intValue, 6)

        let outputMetrics = try HEICWriter.write(image, source: source, to: output)
        XCTAssertEqual(outputMetrics, OutputMetrics(width: 4032, height: 3024))

        let file = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let container = try XCTUnwrap(CGImageSourceGetType(file).flatMap { UTType($0 as String) })
        XCTAssertTrue(container.conforms(to: .heic) || container.conforms(to: .heif))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any])
        XCTAssertEqual((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1, 1)
        XCTAssertEqual((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 4032)
        XCTAssertEqual((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 3024)
        XCTAssertEqual((properties[kCGImagePropertyDepth] as? NSNumber)?.intValue, 8)
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNotNil(exif?[kCGImagePropertyExifDateTimeOriginal])
        XCTAssertNil(exif?[kCGImagePropertyExifMakerNote])
        XCTAssertNotNil(properties[kCGImagePropertyGPSDictionary])
        let aux = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any]
        XCTAssertEqual(aux?[kCGImagePropertyExifAuxLensModel] as? String, "Fixture Lens")
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertEqual((tiff?[kCGImagePropertyTIFFOrientation] as? NSNumber)?.intValue ?? 1, 1)
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(file, 0, nil))
        XCTAssertTrue(CFEqual(decoded.colorSpace, CGColorSpace(name: CGColorSpace.displayP3)))
        XCTAssertEqual(decoded.alphaInfo, .noneSkipLast)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: output.deletingLastPathComponent().path)
        XCTAssertFalse(leftovers.contains { $0.contains(".partial-") })
    }

    func testMissingSourceMetadataFailsWithoutCreatingOutput() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("missing.heic")
        let output = folder.appendingPathComponent("final.heic")
        let image = try FixtureImages.displayP3Image12MP()

        XCTAssertThrowsError(try HEICWriter.write(image, source: source, to: output)) { error in
            XCTAssertEqual(error as? CaptureError, .failed("无法读取原始照片元数据"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testRejectsNonDisplayP3InputWithoutReplacingExistingOutput() throws {
        let source = try FixtureImages.metadataHEIC12MP()
        let invalidURL = try FixtureImages.twoPixelJPEG(orientation: 1)
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        defer { try? FileManager.default.removeItem(at: invalidURL.deletingLastPathComponent()) }
        let invalidFile = try XCTUnwrap(CGImageSourceCreateWithURL(invalidURL as CFURL, nil))
        let invalidImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(invalidFile, 0, nil))
        let output = source.deletingLastPathComponent().appendingPathComponent("final.heic")
        let existing = Data("existing-output".utf8)
        try existing.write(to: output)

        XCTAssertThrowsError(try HEICWriter.write(invalidImage, source: source, to: output)) { error in
            XCTAssertEqual(error as? CaptureError,
                           .failed("render is not tightly packed opaque 8-bit Display P3"))
        }
        XCTAssertEqual(try Data(contentsOf: output), existing)
    }
}
