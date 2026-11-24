import Foundation

enum RecipeError: Error { case invalidSeed, invalidResource }

enum Daylight250D {
    static let id = "original.daylight_250d"
    static let displayName = "日光 250D"
    static let inputMode = "display-referred HEIC/JPEG; source ICC + orientation; linear ProPhoto decode"
    static let scenePlacement = "SpektraLab engine auto_exposure=balanced; not RAW recovery"

    private static let wireKeys: Set<String> = [
        "product_defaults", "film_stock", "print_stock", "film_format_mm",
        "input_color_space", "input_cctf_decoding", "output_color_space",
        "output_cctf_encoding", "auto_exposure", "auto_exposure_method",
        "exposure_compensation_ev", "grain_active", "grain_sublayers_active",
        "grain_amount", "grain_seed", "halation_active", "halation_amount",
        "halation_scatter_amount", "antihalation_removed", "glare_active",
        "glare_amount", "print_exposure", "filter_shift_scale",
        "preflash_exposure", "scan_film", "extended_dynamic_range"
    ]

    static func wire(settings: CaptureSettings, grainSeed: Int) throws -> String {
        guard (1...Int(Int32.max)).contains(grainSeed) else { throw RecipeError.invalidSeed }
        guard let url = Bundle.main.url(
                forResource: "original.daylight_250d",
                withExtension: "json",
                subdirectory: "Resources/Recipes"
              ),
              let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              root["id"] as? String == id,
              var wire = root["wire"] as? [String: Any],
              Set(wire.keys) == wireKeys else {
            throw RecipeError.invalidResource
        }

        wire["exposure_compensation_ev"] = settings.exposureCompensationEV
        wire["grain_active"] = settings.grainEnabled
        wire["grain_sublayers_active"] = settings.grainEnabled
        wire["grain_seed"] = grainSeed
        wire["halation_active"] = settings.halationEnabled
        wire["glare_active"] = settings.halationEnabled

        let data = try JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}
