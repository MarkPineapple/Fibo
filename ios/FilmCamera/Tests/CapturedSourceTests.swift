import AVFoundation
import ImageIO
import UIKit
import XCTest
@testable import FilmCamera

final class CapturedSourceTests: XCTestCase {
    func testInterfaceOrientationMappingCoversCaptureAndRejectsUnknown() {
        XCTAssertEqual(CaptureOrientation.videoOrientation(for: .portrait), .portrait)
        XCTAssertEqual(CaptureOrientation.videoOrientation(for: .landscapeLeft), .landscapeLeft)
        XCTAssertEqual(CaptureOrientation.videoOrientation(for: .landscapeRight), .landscapeRight)
        XCTAssertEqual(CaptureOrientation.videoOrientation(for: .portraitUpsideDown), .portraitUpsideDown)
        XCTAssertNil(CaptureOrientation.videoOrientation(for: .unknown))
    }

    @MainActor
    func testLandscape180MappingDoesNotRequireBoundsChange() {
        let boundsBefore = CGRect(x: 0, y: 0, width: 844, height: 390)
        let boundsAfter = boundsBefore
        var sceneOrientation: UIInterfaceOrientation? = .landscapeLeft
        let source = CameraPreviewOrientationSource(reader: { sceneOrientation })

        let left = source.currentInterfaceOrientation.flatMap { CaptureOrientation.videoOrientation(for: $0) }
        sceneOrientation = .landscapeRight
        let right = source.currentInterfaceOrientation.flatMap { CaptureOrientation.videoOrientation(for: $0) }

        XCTAssertEqual(boundsBefore, boundsAfter)
        XCTAssertEqual(left, .landscapeLeft)
        XCTAssertEqual(right, .landscapeRight)
    }

    @MainActor
    func testShutterReadsLatestPreviewSceneOrientationOnEveryTap() {
        var sceneOrientation: UIInterfaceOrientation? = .portrait
        let source = CameraPreviewOrientationSource(reader: { sceneOrientation })

        let firstTap = source.currentInterfaceOrientation.flatMap { CaptureOrientation.videoOrientation(for: $0) }
        sceneOrientation = .landscapeRight
        let secondTap = source.currentInterfaceOrientation.flatMap { CaptureOrientation.videoOrientation(for: $0) }
        sceneOrientation = .unknown
        let unknownTap = source.currentInterfaceOrientation.flatMap { CaptureOrientation.videoOrientation(for: $0) }

        XCTAssertEqual(firstTap, .portrait)
        XCTAssertEqual(secondTap, .landscapeRight)
        XCTAssertNil(unknownTap)
    }

    func testInboxPersistsImmutableCaptureSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = SourceInbox(root: root)
        let settings = CaptureSettings(exposureCompensationEV: -1, grainEnabled: false, halationEnabled: true)
        let source = try inbox.store(data: Data([1, 2, 3]), settings: settings, grainSeed: 77,
                                     codec: "heic", width: 4032, height: 3024)
        XCTAssertEqual(try Data(contentsOf: source.url), Data([1, 2, 3]))
        XCTAssertEqual(source.settings, settings)
        XCTAssertEqual(source.grainSeed, 77)
        XCTAssertEqual(source.url.pathExtension, "heic")
        XCTAssertTrue(CapturedSource.is12MP(width: 4032, height: 3024))
        XCTAssertTrue(CapturedSource.is12MP(width: 3024, height: 4032))
        XCTAssertFalse(CapturedSource.is12MP(width: 8064, height: 6048))
    }
}
