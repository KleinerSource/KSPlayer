import Foundation

public enum DynamicHDRPolicyMode: Int, Sendable {
    case automatic = 0
    case always = 1
    case off = 2
}

public struct DynamicHDRDecision: Equatable, Sendable {
    public let allowSDRToHDR: Bool
    public let allowAnime4K: Bool
    public let allowGPUDeinterlace: Bool
    public let allowHDRSubtitles: Bool
    public let isThermalReliefActive: Bool
    public let reason: String

    public init(
        allowSDRToHDR: Bool,
        allowAnime4K: Bool,
        allowGPUDeinterlace: Bool,
        allowHDRSubtitles: Bool,
        isThermalReliefActive: Bool,
        reason: String
    ) {
        self.allowSDRToHDR = allowSDRToHDR
        self.allowAnime4K = allowAnime4K
        self.allowGPUDeinterlace = allowGPUDeinterlace
        self.allowHDRSubtitles = allowHDRSubtitles
        self.isThermalReliefActive = isThermalReliefActive
        self.reason = reason
    }
}

/// Evaluates thermal state, low-power mode, and playback rate to smoothly step
/// down heavy GPU post-processing (SDR->HDR, Anime4K, HDR subtitles) before
/// frame drops or thermal throttling occur.
public struct DynamicHDRPolicy: Sendable {
    public static func evaluate(
        mode: DynamicHDRPolicyMode,
        thermalState: ProcessInfo.ThermalState,
        isLowPowerMode: Bool,
        playbackRate: Float
    ) -> DynamicHDRDecision {
        switch mode {
        case .off:
            return DynamicHDRDecision(
                allowSDRToHDR: false,
                allowAnime4K: false,
                allowGPUDeinterlace: true,
                allowHDRSubtitles: false,
                isThermalReliefActive: false,
                reason: "policy_off"
            )
        case .always:
            return DynamicHDRDecision(
                allowSDRToHDR: true,
                allowAnime4K: true,
                allowGPUDeinterlace: true,
                allowHDRSubtitles: true,
                isThermalReliefActive: false,
                reason: "policy_always"
            )
        case .automatic:
            if thermalState == .critical {
                return DynamicHDRDecision(
                    allowSDRToHDR: false,
                    allowAnime4K: false,
                    allowGPUDeinterlace: false,
                    allowHDRSubtitles: false,
                    isThermalReliefActive: true,
                    reason: "thermal_critical"
                )
            }
            if thermalState == .serious {
                return DynamicHDRDecision(
                    allowSDRToHDR: false,
                    allowAnime4K: false,
                    allowGPUDeinterlace: true,
                    allowHDRSubtitles: false,
                    isThermalReliefActive: true,
                    reason: "thermal_serious"
                )
            }
            if isLowPowerMode {
                return DynamicHDRDecision(
                    allowSDRToHDR: false,
                    allowAnime4K: false,
                    allowGPUDeinterlace: true,
                    allowHDRSubtitles: false,
                    isThermalReliefActive: true,
                    reason: "low_power_mode"
                )
            }
            if playbackRate > 1.5 {
                return DynamicHDRDecision(
                    allowSDRToHDR: false,
                    allowAnime4K: false,
                    allowGPUDeinterlace: true,
                    allowHDRSubtitles: false,
                    isThermalReliefActive: true,
                    reason: "high_playback_rate"
                )
            }
            return DynamicHDRDecision(
                allowSDRToHDR: true,
                allowAnime4K: true,
                allowGPUDeinterlace: true,
                allowHDRSubtitles: true,
                isThermalReliefActive: false,
                reason: "nominal"
            )
        }
    }

    public static func current(mode: DynamicHDRPolicyMode, playbackRate: Float = 1.0) -> DynamicHDRDecision {
        let info = ProcessInfo.processInfo
        return evaluate(
            mode: mode,
            thermalState: info.thermalState,
            isLowPowerMode: info.isLowPowerModeEnabled,
            playbackRate: playbackRate
        )
    }
}
