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
            XCTFail("performChanges must throw")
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
    private var preparedOperations = Set<UUID>()
    private var cancelledOperations = Set<UUID>()
    private(set) var preparedOperationIDs: [UUID] = []
    private(set) var renderedSourceIDs: [UUID] = []
    private(set) var renderedOperationIDs: [UUID] = []
    private(set) var cancelCount = 0

    init(render: @escaping (CapturedSource) throws -> RenderedPhoto) {
        renderHandler = render
    }

    func prepare(operation: UUID) {
        preparedOperations.insert(operation)
        preparedOperationIDs.append(operation)
    }

    func render(_ source: CapturedSource, operation: UUID) async throws -> RenderedPhoto {
        defer {
            preparedOperations.remove(operation)
            cancelledOperations.remove(operation)
        }
        guard preparedOperations.contains(operation) else { throw EngineError.failed("operation was not prepared") }
        if cancelledOperations.contains(operation) { throw EngineError.cancelled }
        renderedSourceIDs.append(source.id)
        renderedOperationIDs.append(operation)
        return try renderHandler(source)
    }

    func cancel() {
        cancelCount += 1
        for operation in preparedOperations { cancelledOperations.insert(operation) }
    }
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
        let operation = UUID()

        processor.prepare(operation: operation)
        let result = try await processor.process(source, operation: operation)

        XCTAssertEqual(renderer.preparedOperationIDs, [operation])
        XCTAssertEqual(renderer.renderedSourceIDs, [source.id])
        XCTAssertEqual(renderer.renderedOperationIDs, [operation])
        XCTAssertEqual(photos.savedURLs, [result.fileURL])
        XCTAssertEqual(result.fileURL, sourceURL.deletingLastPathComponent().appendingPathComponent("final.heic"))
        XCTAssertEqual(result.assetLocalIdentifier, "asset-processor")
        XCTAssertEqual(result.metrics, metrics)
        XCTAssertEqual(result.outputMetrics, OutputMetrics(width: 4032, height: 3024))
    }

    func testProcessorPropagatesSourceMetadataFailureWithoutPhotosSave() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sourceURL = folder.appendingPathComponent("missing.heic")
        let source = CapturedSource(
            id: UUID(), url: sourceURL, settings: CaptureSettings(), recipeID: "original.daylight_250d",
            grainSeed: 42, codec: "heic", width: 4032, height: 3024, createdAt: Date()
        )
        let image = try FixtureImages.displayP3Image12MP()
        let metrics = RenderMetrics(rowStridePixels: 4032, engineMilliseconds: 1,
                                    peakFootprint: 1, engineHeldBytes: 1)
        let renderer = CaptureRendererSpy { _ in RenderedPhoto(image: image, metrics: metrics) }
        let photos = PhotoSavingSpy { _ in
            XCTFail("metadata failure must not save Photos")
            return "unexpected"
        }
        let processor = CaptureProcessor(renderer: renderer, photos: photos)
        let operation = UUID()
        processor.prepare(operation: operation)

        do {
            _ = try await processor.process(source, operation: operation)
            XCTFail("metadata failure must propagate")
        } catch {
            XCTAssertEqual(error as? CaptureError, .failed("无法读取原始照片元数据"))
        }

        XCTAssertTrue(photos.savedURLs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("final.heic").path))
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

    func testProcessorCancelAfterPrepareBeforeProcessDoesNotWriteOrSavePhotos() async throws {
        let operation = UUID()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = CapturedSource(
            id: operation, url: folder.appendingPathComponent("source.heic"),
            settings: CaptureSettings(), recipeID: "original.portrait_400", grainSeed: 77, codec: "heic",
            width: 4032, height: 3024, createdAt: Date()
        )
        let renderer = CaptureRendererSpy { _ in
            XCTFail("a cancelled renderer must not enter its render handler")
            throw CaptureError.failed("render must not run")
        }
        let photos = PhotoSavingSpy { _ in
            XCTFail("a cancelled process must not save Photos")
            return "unexpected"
        }
        let processor = CaptureProcessor(renderer: renderer, photos: photos)

        processor.prepare(operation: operation)
        processor.cancel()
        do {
            _ = try await processor.process(source, operation: operation)
            XCTFail("prepared cancellation must throw at the renderer entry")
        } catch EngineError.cancelled {
            // Expected: the operation was registered before cancellation.
        }

        XCTAssertEqual(renderer.preparedOperationIDs, [operation])
        XCTAssertTrue(renderer.renderedSourceIDs.isEmpty)
        XCTAssertTrue(photos.savedURLs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("final.heic").path))
    }
}
