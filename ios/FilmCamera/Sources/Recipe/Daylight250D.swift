import Foundation

enum RecipeError: Error { case invalidSeed }

enum Daylight250D {
    static let id = "original.daylight_250d"
    static let displayName = "日光 250D"
    static let inputMode = "display-referred HEIC/JPEG; source ICC + orientation; linear ProPhoto decode"
    static let scenePlacement = "SpektraLab engine auto_exposure=balanced; not RAW recovery"

    static func wire(settings: CaptureSettings, grainSeed: Int) throws -> String {
        guard (1...Int(Int32.max)).contains(grainSeed) else { throw RecipeError.invalidSeed }
        let wire: [String: Any] = [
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
            "exposure_compensation_ev": settings.exposureCompensationEV,
            "grain_active": settings.grainEnabled,
            "grain_sublayers_active": settings.grainEnabled,
            "grain_amount": 1.0,
            "grain_seed": grainSeed,
            "halation_active": settings.halationEnabled,
            "halation_amount": 1.0,
            "halation_scatter_amount": 1.0,
            "antihalation_removed": false,
            "glare_active": settings.halationEnabled,
            "glare_amount": 1.0,
            "print_exposure": 1.0,
            "filter_shift_scale": 40.0,
            "preflash_exposure": 0.0,
            "scan_film": false,
            "extended_dynamic_range": false
        ]
        let data = try JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}
