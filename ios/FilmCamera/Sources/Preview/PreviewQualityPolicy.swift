import Foundation

struct PreviewQuality: Equatable, Sendable {
    let effectsAllowed: Bool
    let drawableScale: Double
}

enum PreviewQualityPolicy {
    static func resolve(
        thermalState: ProcessInfo.ThermalState,
        memoryWarning: Bool
    ) -> PreviewQuality {
        if thermalState == .critical || memoryWarning {
            // Policy input only: this is not a measured performance or capture setting.
            return PreviewQuality(effectsAllowed: false, drawableScale: 0.60)
        }
        if thermalState == .serious {
            return PreviewQuality(effectsAllowed: false, drawableScale: 1.0)
        }
        return PreviewQuality(effectsAllowed: true, drawableScale: 1.0)
    }
}
