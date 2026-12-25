@testable import KSPlayer
import XCTest

final class DynamicHDRPolicyTest: XCTestCase {
    func testNominalAutomaticAllowsEnhancements() {
        let decision = DynamicHDRPolicy.evaluate(
            mode: .automatic,
            thermalState: .nominal,
            isLowPowerMode: false,
            playbackRate: 1.0
        )
        XCTAssertTrue(decision.allowSDRToHDR)
        XCTAssertTrue(decision.allowAnime4K)
        XCTAssertTrue(decision.allowGPUDeinterlace)
        XCTAssertTrue(decision.allowHDRSubtitles)
        XCTAssertFalse(decision.isThermalReliefActive)
        XCTAssertEqual(decision.reason, "nominal")
    }

    func testSeriousAndCriticalThermalStatesApplyRelief() {
        let serious = DynamicHDRPolicy.evaluate(
            mode: .automatic,
            thermalState: .serious,
            isLowPowerMode: false,
            playbackRate: 1.0
        )
        XCTAssertFalse(serious.allowSDRToHDR)
        XCTAssertFalse(serious.allowAnime4K)
        XCTAssertTrue(serious.allowGPUDeinterlace)
        XCTAssertFalse(serious.allowHDRSubtitles)
        XCTAssertTrue(serious.isThermalReliefActive)
        XCTAssertEqual(serious.reason, "thermal_serious")

        let critical = DynamicHDRPolicy.evaluate(
            mode: .automatic,
            thermalState: .critical,
            isLowPowerMode: false,
            playbackRate: 1.0
        )
        XCTAssertFalse(critical.allowSDRToHDR)
        XCTAssertFalse(critical.allowAnime4K)
        XCTAssertFalse(critical.allowGPUDeinterlace)
        XCTAssertFalse(critical.allowHDRSubtitles)
        XCTAssertTrue(critical.isThermalReliefActive)
        XCTAssertEqual(critical.reason, "thermal_critical")
    }

    func testLowPowerAndHighPlaybackRateTriggerRelief() {
        let lowPower = DynamicHDRPolicy.evaluate(
            mode: .automatic,
            thermalState: .nominal,
            isLowPowerMode: true,
            playbackRate: 1.0
        )
        XCTAssertTrue(lowPower.isThermalReliefActive)
        XCTAssertFalse(lowPower.allowSDRToHDR)
        XCTAssertEqual(lowPower.reason, "low_power_mode")

        let fast = DynamicHDRPolicy.evaluate(
            mode: .automatic,
            thermalState: .fair,
            isLowPowerMode: false,
            playbackRate: 2.0
        )
        XCTAssertTrue(fast.isThermalReliefActive)
        XCTAssertFalse(fast.allowAnime4K)
        XCTAssertEqual(fast.reason, "high_playback_rate")
    }

    func testAlwaysAndOffModesOverrideThermalState() {
        let always = DynamicHDRPolicy.evaluate(
            mode: .always,
            thermalState: .critical,
            isLowPowerMode: true,
            playbackRate: 2.0
        )
        XCTAssertTrue(always.allowSDRToHDR)
        XCTAssertTrue(always.allowAnime4K)
        XCTAssertTrue(always.allowGPUDeinterlace)
        XCTAssertTrue(always.allowHDRSubtitles)
        XCTAssertFalse(always.isThermalReliefActive)

        let off = DynamicHDRPolicy.evaluate(
            mode: .off,
            thermalState: .nominal,
            isLowPowerMode: false,
            playbackRate: 1.0
        )
        XCTAssertFalse(off.allowSDRToHDR)
        XCTAssertFalse(off.allowAnime4K)
        XCTAssertFalse(off.allowHDRSubtitles)
        XCTAssertTrue(off.allowGPUDeinterlace)
    }

    func testDefaultOptionEnums() {
        let options = KSOptions()
        XCTAssertTrue(options.enableLibassRendering)
        XCTAssertFalse(options.enableSDRToHDR)
        XCTAssertFalse(options.enableHDRSubtitles)
        XCTAssertEqual(options.dynamicHDRPolicyMode, .automatic)
        XCTAssertEqual(options.deinterlaceMode, .auto)
        XCTAssertEqual(options.anime4KPreset, .off)
        XCTAssertEqual(options.audioEnginePreference, .automatic)
        XCTAssertTrue(options.spatialAudioEnabled)
    }
}
