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
