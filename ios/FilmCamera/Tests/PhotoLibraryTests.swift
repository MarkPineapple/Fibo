import CoreGraphics
import Foundation
import ImageIO
import Photos
import XCTest
@testable import FilmCamera

final class PhotoLibraryTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/unused-by-injected-save.heic")

    func testAuthorizedReturnsAssetIdentifier() async throws {
        let library = SystemPhotoLibrary(requestAuthorization: { .authorized }, performSave: { _ in "asset-1" })
        XCTAssertEqual(try await library.saveHEIC(at: url), "asset-1")
    }

    func testDeniedDoesNotAttemptSave() async {
        let library = SystemPhotoLibrary(requestAuthorization: { .denied }, performSave: { _ in
            XCTFail("denied authorization must not reach performChanges"); return "unexpected"
        })
        do {
            _ = try await library.saveHEIC(at: url)
            XCTFail("denied authorization must throw")
        } catch {
            XCTAssertEqual(error as? CaptureError, .photoPermissionDenied)
        }
    }

    func testPerformChangesErrorIsPropagated() async {
        let library = SystemPhotoLibrary(requestAuthorization: { .authorized }, performSave: { _ in
            throw CaptureError.failed("injected performChanges failure")
        })
        do {
            _ = try await library.saveHEIC(at: url)
            XCTFail("performChanges error must throw")
        } catch {
            XCTAssertEqual(error as? CaptureError, .failed("injected performChanges failure"))
        }
    }

    func testMissingAssetIdentifierIsAnError() async {
        let library = SystemPhotoLibrary(requestAuthorization: { .authorized }, performSave: { _ in nil })
        do {
            _ = try await library.saveHEIC(at: url)
            XCTFail("missing asset id must throw")
        } catch {
            XCTAssertEqual(error as? CaptureError, .failed("Photos returned no asset identifier"))
        }
    }
}

private final class CaptureRendererSpy: CaptureRendering {
    private let renderHandler: (CapturedSource) throws -> RenderedPhoto
    private(set) var renderedSourceIDs: [UUID] = []
    private(set) var cancelCount = 0

    init(render: @escaping (CapturedSource) throws -> RenderedPhoto) {
        renderHandler = render
    }

    func render(_ source: CapturedSource) async throws -> RenderedPhoto {
        renderedSourceIDs.append(source.id)
        return try renderHandler(source)
    }

    func cancel() { cancelCount += 1 }
}

private final class PhotoSavingSpy: PhotoSaving {
    private let saveHandler: (URL) async throws -> String
    private(set) var savedURLs: [URL] = []

    init(save: @escaping (URL) async throws -> String) {
        saveHandler = save
    }

    func saveHEIC(at url: URL) async throws -> String {
        savedURLs.append(url)
        return try await saveHandler(url)
    }
}

final class CaptureProcessorTests: XCTestCase {
    func testProcessorRendersWritesHEICThenSavesThatFile() async throws {
        let sourceURL = try FixtureImages.metadataHEIC12MP()
        defer { try? FileManager.default.removeItem(at: sourceURL.deletingLastPathComponent()) }
        let source = try FixtureSources.make(url: sourceURL)
        let image = try FixtureImages.displayP3Image12MP()
        let metrics = RenderMetrics(rowStridePixels: 4032, engineMilliseconds: 12.5,
                                    peakFootprint: 100, engineHeldBytes: 200)
        let renderer = CaptureRendererSpy { _ in RenderedPhoto(image: image, metrics: metrics) }
        let photos = PhotoSavingSpy { url in
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            let file = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any])
            XCTAssertEqual((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 4032)
            return "asset-processor"
        }
        let processor = CaptureProcessor(renderer: renderer, photos: photos)

        let result = try await processor.process(source)

        XCTAssertEqual(renderer.renderedSourceIDs, [source.id])
        XCTAssertEqual(photos.savedURLs, [result.fileURL])
        XCTAssertEqual(result.fileURL, sourceURL.deletingLastPathComponent().appendingPathComponent("final.heic"))
        XCTAssertEqual(result.assetLocalIdentifier, "asset-processor")
        XCTAssertEqual(result.metrics, metrics)
    }

    func testProcessorCancelOnlyForwardsToRenderer() throws {
        let renderer = CaptureRendererSpy { _ in throw CaptureError.failed("render must not run") }
        let photos = PhotoSavingSpy { _ in
            XCTFail("cancel must not save")
            return "unexpected"
        }
        let processor = CaptureProcessor(renderer: renderer, photos: photos)

        processor.cancel()

        XCTAssertEqual(renderer.cancelCount, 1)
        XCTAssertTrue(renderer.renderedSourceIDs.isEmpty)
        XCTAssertTrue(photos.savedURLs.isEmpty)
    }
}
