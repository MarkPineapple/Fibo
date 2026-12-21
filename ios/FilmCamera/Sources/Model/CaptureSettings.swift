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
    private(set) var selectedRecipeID: String
    let recipeStore: RecipeStore
    private let defaults: UserDefaults
    private let key = "FilmCamera.captureSettings.v1"
    private let selectionKey = "FilmCamera.selectedRecipe.v1"

    init(defaults: UserDefaults, recipeStore: RecipeStore) {
        self.defaults = defaults
        self.recipeStore = recipeStore
        if let data = defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode(CaptureSettings.self, from: data) {
            settings = saved
        } else {
            settings = CaptureSettings()
        }
        if let saved = defaults.string(forKey: selectionKey),
           (try? recipeStore.recipe(id: saved)) != nil {
            selectedRecipeID = saved
        } else {
            selectedRecipeID = recipeStore.defaultRecipeID
            defaults.set(recipeStore.defaultRecipeID, forKey: selectionKey)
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

    func selectRecipe(_ recipeID: String) throws {
        _ = try recipeStore.recipe(id: recipeID)
        selectedRecipeID = recipeID
        defaults.set(recipeID, forKey: selectionKey)
    }
}
