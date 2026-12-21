import XCTest
@testable import FilmCamera

@MainActor
final class RecipeAndSettingsTests: XCTestCase {
    func testCanonicalRecipePreservesEveryFullWireField() throws {
        let store = try RecipeStore(bundle: .main)
        let settings = CaptureSettings(
            exposureCompensationEV: 1.5,
            grainEnabled: false,
            halationEnabled: true
        )
        let data = try XCTUnwrap(
            store.wire(recipeID: "original.daylight_250d", settings: settings, grainSeed: 42).data(using: .utf8)
        )
        let actual = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let expected: [String: Any] = [
            "product_defaults": true,
            "film_stock": "kodak_vision3_250d",
            "print_stock": "kodak_2383",
            "film_format_mm": 36.0,
            "input_color_space": "ProPhoto RGB",
            "input_cctf_decoding": false,
            "output_color_space": "ProPhoto RGB",
            "output_cctf_encoding": true,
            "auto_exposure": true,
            "auto_exposure_method": "balanced",
            "exposure_compensation_ev": 1.5,
            "grain_active": false,
            "grain_sublayers_active": false,
            "grain_amount": 1.0,
            "grain_seed": 42,
            "halation_active": true,
            "halation_amount": 1.0,
            "halation_scatter_amount": 1.0,
            "antihalation_removed": false,
            "glare_active": true,
            "glare_amount": 1.0,
            "print_exposure": 1.0,
            "filter_shift_scale": 40.0,
            "preflash_exposure": 0.0,
            "scan_film": false,
            "extended_dynamic_range": false
        ]
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertEqual(Set(actual.keys), Set(expected.keys))
        for (key, expectedValue) in expected {
            let actualValue = try XCTUnwrap(actual[key], key)
            switch expectedValue {
            case let expectedBool as Bool:
                let actualBool = try XCTUnwrap(actualValue as? Bool, key)
                XCTAssertEqual(actualBool, expectedBool, key)
            case let expectedDouble as Double:
                let actualDouble = try XCTUnwrap(actualValue as? Double, key)
                XCTAssertEqual(actualDouble, expectedDouble, key)
            case let expectedInt as Int:
                let actualInt = try XCTUnwrap(actualValue as? Int, key)
                XCTAssertEqual(actualInt, expectedInt, key)
            case let expectedString as String:
                let actualString = try XCTUnwrap(actualValue as? String, key)
                XCTAssertEqual(actualString, expectedString, key)
            default:
                XCTFail("Unsupported expected value type for \(key)")
            }
        }
        XCTAssertNil(actual["lut_mode"])
    }

    func testSettingsAreClampedAndPersistInInjectedSuite() throws {
        let name = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = SettingsStore(defaults: defaults)
        first.update(exposureCompensationEV: 9, grainEnabled: false, halationEnabled: false)
        XCTAssertEqual(first.settings.exposureCompensationEV, 2.0)
        let second = SettingsStore(defaults: defaults)
        XCTAssertEqual(second.settings, CaptureSettings(exposureCompensationEV: 2, grainEnabled: false, halationEnabled: false))
    }

    func testNonFiniteExposureDefaultsToZeroAndPersistsAfterUpdate() throws {
        for value in [Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertEqual(CaptureSettings(exposureCompensationEV: value).exposureCompensationEV, 0)
            let name = "FilmCameraTests.Settings.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let first = SettingsStore(defaults: defaults)
            first.update(exposureCompensationEV: value, grainEnabled: false, halationEnabled: false)
            XCTAssertEqual(first.settings.exposureCompensationEV, 0)
            let second = SettingsStore(defaults: defaults)
            XCTAssertEqual(second.settings, CaptureSettings(exposureCompensationEV: 0, grainEnabled: false, halationEnabled: false))
        }
    }

    func testNegativeExposureIsClampedAndPersisted() throws {
        let name = "FilmCameraTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = SettingsStore(defaults: defaults)
        first.update(exposureCompensationEV: -9, grainEnabled: false, halationEnabled: false)
        XCTAssertEqual(first.settings.exposureCompensationEV, -2.0)
        let second = SettingsStore(defaults: defaults)
        XCTAssertEqual(second.settings, CaptureSettings(exposureCompensationEV: -2, grainEnabled: false, halationEnabled: false))
    }

    func testQualityChangesOnlyPreviewUniformsAndFullWireIsUnaffected() throws {
        let store = try RecipeStore(bundle: .main)
        let settings = CaptureSettings(
            exposureCompensationEV: 1.0,
            grainEnabled: true,
            halationEnabled: true
        )
        let before = try store.wire(recipeID: "original.daylight_250d", settings: settings, grainSeed: 42)
        let quality = PreviewQualityPolicy.resolve(
            thermalState: .critical,
            memoryWarning: true
        )
        let uniforms = PreviewUniforms.make(
            settings: settings,
            quality: quality,
            seed: 250003
        )
        let after = try store.wire(recipeID: "original.daylight_250d", settings: settings, grainSeed: 42)

        XCTAssertFalse(quality.effectsAllowed)
        XCTAssertLessThan(quality.drawableScale, 1)
        XCTAssertEqual(uniforms.flags & 0b11, 0)
        XCTAssertEqual(uniforms.exposureEV, 1.0)
        XCTAssertEqual(uniforms.seed, 250003)
        XCTAssertEqual(before, after)

        let wire = try XCTUnwrap(after.data(using: .utf8))
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: wire) as? [String: Any]
        )
        XCTAssertEqual(object["grain_seed"] as? Int, 42)
        XCTAssertEqual(object["grain_active"] as? Bool, true)
        XCTAssertEqual(object["grain_sublayers_active"] as? Bool, true)
        XCTAssertEqual(object["halation_active"] as? Bool, true)
        XCTAssertEqual(object["glare_active"] as? Bool, true)
        XCTAssertEqual(object["exposure_compensation_ev"] as? Double, 1.0)
    }
}
