import XCTest
@testable import FilmCamera

@MainActor
final class RecipeAndSettingsTests: XCTestCase {
    func testWireUsesDaylight250DAndSnapshotsControls() throws {
        let settings = CaptureSettings(exposureCompensationEV: 1.5, grainEnabled: false, halationEnabled: true)
        let data = try XCTUnwrap(Daylight250D.wire(settings: settings, grainSeed: 42).data(using: .utf8))
        let wire = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(wire["film_stock"] as? String, "kodak_vision3_250d")
        XCTAssertEqual(wire["print_stock"] as? String, "kodak_2383")
        XCTAssertEqual(wire["input_color_space"] as? String, "ProPhoto RGB")
        XCTAssertEqual(wire["input_cctf_decoding"] as? Bool, false)
        XCTAssertEqual(wire["output_color_space"] as? String, "ProPhoto RGB")
        XCTAssertEqual(wire["output_cctf_encoding"] as? Bool, true)
        XCTAssertEqual(wire["auto_exposure"] as? Bool, true)
        XCTAssertEqual(wire["auto_exposure_method"] as? String, "balanced")
        XCTAssertEqual(wire["exposure_compensation_ev"] as? Double, 1.5)
        XCTAssertEqual(wire["grain_active"] as? Bool, false)
        XCTAssertEqual(wire["grain_sublayers_active"] as? Bool, false)
        XCTAssertEqual(wire["halation_active"] as? Bool, true)
        XCTAssertEqual(wire["glare_active"] as? Bool, true)
        XCTAssertEqual(wire["grain_seed"] as? Int, 42)
        XCTAssertEqual(wire["product_defaults"] as? Bool, true)
        XCTAssertEqual(wire["film_format_mm"] as? Double, 36.0)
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
}
