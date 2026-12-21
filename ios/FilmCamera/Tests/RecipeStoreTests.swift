import XCTest
@testable import FilmCamera

final class RecipeStoreTests: XCTestCase {
    private let recipeIDs = [
        "original.daylight_250d",
        "original.portrait_400",
        "original.tungsten_500t",
    ]

    func testFixedCatalogOrderAndDisplayNamesWithSpaces() throws {
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }

        let store = try fixture.makeStore()

        XCTAssertEqual(store.defaultRecipeID, "original.daylight_250d")
        XCTAssertEqual(store.orderedRecipes.map(\.id), recipeIDs)
        XCTAssertEqual(store.orderedRecipes.map(\.displayName), ["日光 250D", "人像 400", "灯光 500T"])
    }

    func testUnknownRecipeIDFailsWithoutExternalLookup() throws {
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }
        let store = try fixture.makeStore()

        for id in ["unknown.recipe", "", "../original.daylight_250d"] {
            XCTAssertThrowsError(try store.recipe(id: id), "accepted unknown recipe \(id)")
            XCTAssertThrowsError(
                try store.wire(recipeID: id, settings: CaptureSettings(), grainSeed: 42),
                "accepted external recipe \(id)"
            )
        }
    }

    func testEveryRecipeWireKeeps26FieldsAndOnlyDynamicOverrides() throws {
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }
        let store = try fixture.makeStore()
        let settings = CaptureSettings(
            exposureCompensationEV: -1.25,
            grainEnabled: false,
            halationEnabled: false
        )

        for id in recipeIDs {
            let recipeURL = try XCTUnwrap(fixture.bundle.url(
                forResource: id,
                withExtension: "json",
                subdirectory: "Resources/Recipes"
            ))
            let raw = try Data(contentsOf: recipeURL)
            let root = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: raw) as? [String: Any]
            )
            var expected = try XCTUnwrap(root["wire"] as? [String: Any])
            expected["exposure_compensation_ev"] = -1.25
            expected["grain_active"] = false
            expected["grain_sublayers_active"] = false
            expected["grain_seed"] = 42
            expected["halation_active"] = false
            expected["glare_active"] = false

            let wire = try store.wire(recipeID: id, settings: settings, grainSeed: 42)
            let actual = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any]
            )

            XCTAssertEqual(actual.count, 26, id)
            XCTAssertNil(actual["lut_mode"], id)
            XCTAssertTrue(NSDictionary(dictionary: actual).isEqual(to: expected), id)
        }
    }

    func testMaterialSHATamperingFailsStoreInitialization() throws {
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }
        let materialURL = fixture.engineResourcesURL.appendingPathComponent(
            "profiles/kodak_2383.json"
        )
        var changed = try Data(contentsOf: materialURL)
        changed[changed.startIndex] ^= 1
        try changed.write(to: materialURL)

        XCTAssertThrowsError(try fixture.makeStore())
    }

    func testRecipeAndLUTSHATamperingFailValidatedPreview() throws {
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }

        var changedRecipe = fixture.recipeRaw
        changedRecipe.append(0x20)
        try changedRecipe.write(to: fixture.recipeURL)
        XCTAssertThrowsError(try fixture.makeStore().validatedPreview(recipeID: fixture.recipeID))

        try fixture.restore()
        var changedLUT = fixture.lutData
        changedLUT[100] ^= 1
        try changedLUT.write(to: fixture.lutURL)
        XCTAssertThrowsError(try fixture.makeStore().validatedPreview(recipeID: fixture.recipeID))
    }

    func testValidatedPreviewBindsRecipeManifestAndExactLUTBytes() throws {
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }

        let validated = try fixture.makeStore().validatedPreview(recipeID: fixture.recipeID)

        XCTAssertEqual(validated.recipeID, fixture.recipeID)
        XCTAssertEqual(validated.recipeSHA256, fixture.manifest["recipe_sha256"] as? String)
        XCTAssertEqual(validated.lutSHA256, fixture.manifest["lut_sha256"] as? String)
        XCTAssertEqual(validated.lutSize, 33)
        XCTAssertEqual(validated.lutData, fixture.lutData)
        XCTAssertEqual(validated.lutData.count, 431244)
        XCTAssertEqual(validated.previewSeed, 250003)
        XCTAssertEqual(validated.grainStrength, 0.025)
        XCTAssertEqual(validated.halationStrength, 0.08)
        XCTAssertEqual(validated.halationThreshold, 0.72)
        XCTAssertEqual(validated.halationRadius, 2)
    }

    func testWireRejectsNonPositiveAndOversizedSeeds() throws {
        let fixture = try PreviewAssetFixture()
        defer { fixture.cleanup() }
        let store = try fixture.makeStore()

        for seed in [0, -1, Int(Int32.max) + 1] {
            XCTAssertThrowsError(try store.wire(
                recipeID: "original.daylight_250d",
                settings: CaptureSettings(),
                grainSeed: seed
            ))
        }
    }
}
