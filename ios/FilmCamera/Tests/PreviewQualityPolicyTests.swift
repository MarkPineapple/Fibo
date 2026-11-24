import XCTest
@testable import FilmCamera

final class PreviewQualityPolicyTests: XCTestCase {
    func testNominalAndFairAllowEffectsAtFullDrawableScale() {
        for state in [ProcessInfo.ThermalState.nominal, .fair] {
            let quality = PreviewQualityPolicy.resolve(
                thermalState: state,
                memoryWarning: false
            )
            XCTAssertTrue(quality.effectsAllowed)
            XCTAssertEqual(quality.drawableScale, 1)
        }
    }

    func testSeriousDisablesEffectsWithoutReducingDrawableScale() {
        let quality = PreviewQualityPolicy.resolve(
            thermalState: .serious,
            memoryWarning: false
        )
        XCTAssertFalse(quality.effectsAllowed)
        XCTAssertEqual(quality.drawableScale, 1)
    }

    func testCriticalAndMemoryWarningReducePreviewAndRecoveryRestoresCurrentThermalScale() {
        let critical = PreviewQualityPolicy.resolve(
            thermalState: .critical,
            memoryWarning: false
        )
        XCTAssertFalse(critical.effectsAllowed)
        XCTAssertEqual(critical.drawableScale, 0.60)

        let warning = PreviewQualityPolicy.resolve(
            thermalState: .nominal,
            memoryWarning: true
        )
        XCTAssertFalse(warning.effectsAllowed)
        XCTAssertEqual(warning.drawableScale, 0.60)

        let recovered = PreviewQualityPolicy.resolve(
            thermalState: .fair,
            memoryWarning: false
        )
        XCTAssertTrue(recovered.effectsAllowed)
        XCTAssertEqual(recovered.drawableScale, 1)

        let stillSerious = PreviewQualityPolicy.resolve(
            thermalState: .serious,
            memoryWarning: false
        )
        XCTAssertFalse(stillSerious.effectsAllowed)
        XCTAssertEqual(stillSerious.drawableScale, 1)
    }

    func testUniformFlagsFollowUserSwitchesAndQualityCanOnlyClearThem() {
        let settingsCases = [
            CaptureSettings(exposureCompensationEV: 1, grainEnabled: false, halationEnabled: false),
            CaptureSettings(exposureCompensationEV: 1, grainEnabled: true, halationEnabled: false),
            CaptureSettings(exposureCompensationEV: 1, grainEnabled: false, halationEnabled: true),
            CaptureSettings(exposureCompensationEV: 1, grainEnabled: true, halationEnabled: true),
        ]
        for settings in settingsCases {
            for effectsAllowed in [false, true] {
                let quality = PreviewQuality(
                    effectsAllowed: effectsAllowed,
                    drawableScale: effectsAllowed ? 1 : 0.60
                )
                let uniforms = PreviewUniforms.make(
                    settings: settings,
                    quality: quality,
                    seed: 250003
                )
                let userFlags = UInt32(settings.grainEnabled ? 1 : 0)
                    | UInt32(settings.halationEnabled ? 2 : 0)
                let expected = effectsAllowed ? userFlags : 0
                XCTAssertEqual(uniforms.flags, expected)
                XCTAssertEqual(uniforms.flags & ~UInt32(0b11), 0)
                XCTAssertEqual(uniforms.exposureEV, 1)
                XCTAssertEqual(uniforms.seed, 250003)
            }
        }
    }
}
