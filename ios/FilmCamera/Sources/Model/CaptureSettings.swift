import Foundation
import Observation

struct CaptureSettings: Codable, Equatable, Sendable {
    var exposureCompensationEV: Double
    var grainEnabled: Bool
    var halationEnabled: Bool

    init(exposureCompensationEV: Double = 0, grainEnabled: Bool = true, halationEnabled: Bool = true) {
        let finiteExposureCompensationEV = exposureCompensationEV.isFinite ? exposureCompensationEV : 0
        self.exposureCompensationEV = min(max(finiteExposureCompensationEV, -2), 2)
        self.grainEnabled = grainEnabled
        self.halationEnabled = halationEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case exposureCompensationEV, grainEnabled, halationEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(exposureCompensationEV: try c.decodeIfPresent(Double.self, forKey: .exposureCompensationEV) ?? 0,
                  grainEnabled: try c.decodeIfPresent(Bool.self, forKey: .grainEnabled) ?? true,
                  halationEnabled: try c.decodeIfPresent(Bool.self, forKey: .halationEnabled) ?? true)
    }
}

@Observable
@MainActor
final class SettingsStore {
    private(set) var settings: CaptureSettings
    private let defaults: UserDefaults
    private let key = "FilmCamera.captureSettings.v1"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode(CaptureSettings.self, from: data) {
            settings = saved
        } else {
            settings = CaptureSettings()
        }
    }

    func update(exposureCompensationEV: Double? = nil, grainEnabled: Bool? = nil, halationEnabled: Bool? = nil) {
        settings = CaptureSettings(
            exposureCompensationEV: exposureCompensationEV ?? settings.exposureCompensationEV,
            grainEnabled: grainEnabled ?? settings.grainEnabled,
            halationEnabled: halationEnabled ?? settings.halationEnabled)
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: key)
        }
    }
}
