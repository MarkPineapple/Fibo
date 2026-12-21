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
        let source = try inbox.store(
            data: Data([1, 2, 3]), settings: settings, recipeID: "original.portrait_400", grainSeed: 77,
            codec: "heic", width: 4032, height: 3024
        )
        XCTAssertEqual(try Data(contentsOf: source.url), Data([1, 2, 3]))
        XCTAssertEqual(source.settings, settings)
        XCTAssertEqual(source.recipeID, "original.portrait_400")
        XCTAssertEqual(source.grainSeed, 77)
        XCTAssertEqual(source.schemaVersion, 2)
        XCTAssertEqual(source.url.pathExtension, "heic")
        XCTAssertTrue(CapturedSource.is12MP(width: 4032, height: 3024))
        XCTAssertTrue(CapturedSource.is12MP(width: 3024, height: 4032))
        XCTAssertFalse(CapturedSource.is12MP(width: 8064, height: 6048))

        let object = try encodedObject(source)
        XCTAssertEqual(object["schemaVersion"] as? Int, 2)
        XCTAssertEqual(object["recipeID"] as? String, "original.portrait_400")
    }

    func testLegacySourceWithoutRecipeIDDecodesAsHistoricalDaylight() throws {
        var object = try encodedObject(makeSource(recipeID: "original.portrait_400"))
        object.removeValue(forKey: "schemaVersion")
        object.removeValue(forKey: "recipeID")
        let legacy = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])

        let decoded = try JSONDecoder().decode(CapturedSource.self, from: legacy)

        XCTAssertEqual(decoded.schemaVersion, 2)
        XCTAssertEqual(decoded.recipeID, "original.daylight_250d")
        XCTAssertEqual(decoded.id, try XCTUnwrap(UUID(uuidString: object["id"] as? String ?? "")))
        XCTAssertEqual(decoded.settings, makeSource().settings)
        XCTAssertEqual(decoded.grainSeed, 77)

        let migrated = try encodedObject(decoded)
        XCTAssertEqual(migrated["schemaVersion"] as? Int, 2)
        XCTAssertEqual(migrated["recipeID"] as? String, "original.daylight_250d")
    }

    func testVersion1WithExplicitRecipePreservesItAndMigratesToVersion2() throws {
        var object = try encodedObject(makeSource(recipeID: "original.tungsten_500t"))
        object["schemaVersion"] = 1

        let decoded = try JSONDecoder().decode(
            CapturedSource.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertEqual(decoded.recipeID, "original.tungsten_500t")
        XCTAssertEqual(decoded.schemaVersion, 2)
        XCTAssertEqual(try encodedObject(decoded)["schemaVersion"] as? Int, 2)
    }

    func testVersion2RequiresRecipeID() throws {
        var object = try encodedObject(makeSource())
        object["schemaVersion"] = 2
        object.removeValue(forKey: "recipeID")

        XCTAssertThrowsError(try JSONDecoder().decode(
            CapturedSource.self,
            from: try JSONSerialization.data(withJSONObject: object)
        ))
    }

    func testExplicitNullSchemaVersionIsRejected() throws {
        var object = try encodedObject(makeSource())
        object["schemaVersion"] = NSNull()

        XCTAssertThrowsError(try JSONDecoder().decode(
            CapturedSource.self,
            from: try JSONSerialization.data(withJSONObject: object)
        ))
    }

    func testVersion1ExplicitNullRecipeIDIsRejected() throws {
        var object = try encodedObject(makeSource())
        object["schemaVersion"] = 1
        object["recipeID"] = NSNull()

        XCTAssertThrowsError(try JSONDecoder().decode(
            CapturedSource.self,
            from: try JSONSerialization.data(withJSONObject: object)
        ))
    }

    func testEmptyRecipeIDAndFutureSchemaAreRejected() throws {
        var empty = try encodedObject(makeSource())
        empty["schemaVersion"] = 2
        empty["recipeID"] = ""
        var future = try encodedObject(makeSource())
        future["schemaVersion"] = CapturedSource.currentSchemaVersion + 1

        for object in [empty, future] {
            XCTAssertThrowsError(try JSONDecoder().decode(
                CapturedSource.self,
                from: try JSONSerialization.data(withJSONObject: object)
            ))
        }
    }

    func testUnknownNonemptyRecipeIDSurvivesCodableRoundTrip() throws {
        let unknown = "original.retired_but_preserved"
        let decoded = try JSONDecoder().decode(
            CapturedSource.self,
            from: try JSONEncoder().encode(makeSource(recipeID: unknown))
        )

        XCTAssertEqual(decoded.recipeID, unknown)
        XCTAssertEqual(decoded.schemaVersion, 2)
    }

    private func makeSource(recipeID: String = "original.daylight_250d") -> CapturedSource {
        CapturedSource(
            id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            url: URL(fileURLWithPath: "/tmp/legacy.heic"),
            settings: CaptureSettings(exposureCompensationEV: 0.5, grainEnabled: false, halationEnabled: true),
            recipeID: recipeID,
            grainSeed: 77,
            codec: "heic",
            width: 4032,
            height: 3024,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private func encodedObject(_ source: CapturedSource) throws -> [String: Any] {
        try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as? [String: Any]
        )
    }
}
