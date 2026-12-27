import Foundation

/// Session-only dynamic range mapping target for the player color pipeline.
public enum PlayerDynamicRangeTarget: String, CaseIterable, Identifiable, Sendable, Equatable {
    case auto
    case dolbyVision
    case hdr10
    case sdr

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .auto: return L10n.t("color.mode.auto", "自动")
        case .dolbyVision: return "Dolby Vision"
        case .hdr10: return "HDR10"
        case .sdr: return "SDR"
        }
    }
}

/// Session-only dynamic range expansion / tone boost intensity.
public enum PlayerDynamicRangeBoost: String, CaseIterable, Identifiable, Sendable, Equatable {
    case off
    case low
    case medium
    case high

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .off: return L10n.t("color.level.off", "关闭")
        case .low: return L10n.t("color.level.low", "低")
        case .medium: return L10n.t("color.level.medium", "中")
        case .high: return L10n.t("color.level.high", "高")
        }
    }
}

/// Session-only color rendition mode applied after dynamic range mapping and boost.
public enum PlayerColorMode: String, CaseIterable, Identifiable, Sendable, Equatable {
    case original
    case bright
    case vivid
    case cinemaWarm
    case anime
    case bwFilm
    case highContrastBW

    public var id: String { rawValue }

    /// Vivid/bright color filter presets grouped between `.original` and monochrome looks.
    public static let vividColorModes: [PlayerColorMode] = [
        .bright,
        .vivid,
        .cinemaWarm,
        .anime
    ]

    /// Monochrome film presets shown in the bottom section of the color mode menu.
    public static let monochromeModes: [PlayerColorMode] = [
        .bwFilm,
        .highContrastBW
    ]

    public var displayTitle: String {
        switch self {
        case .original: return L10n.t("color.look.original", "原盘映射")
        case .bright: return L10n.t("color.look.bright", "明亮通透")
        case .vivid: return L10n.t("color.look.vivid", "鲜明生动")
        case .cinemaWarm: return L10n.t("color.look.cinemaWarm", "影院艳丽")
        case .anime: return L10n.t("color.look.anime", "动漫绚彩")
        case .bwFilm: return L10n.t("color.look.bwFilm", "黑白胶片")
        case .highContrastBW: return L10n.t("color.look.highContrastBW", "高对比黑白")
        }
    }
}

/// Session-only procedural surface texture mode applied at the final rendering stage.
public enum PlayerTextureMode: String, CaseIterable, Identifiable, Sendable, Equatable {
    case off
    case screen
    case filmGrain

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .off: return L10n.t("color.texture.off", "关闭")
        case .screen: return L10n.t("color.texture.screen", "幕布纹理")
        case .filmGrain: return L10n.t("color.texture.filmGrain", "胶片颗粒")
        }
    }
}

/// Session-only strength preset for procedural screen texture and film grain.
public enum PlayerTextureStrength: String, CaseIterable, Identifiable, Sendable, Equatable {
    case low
    case medium
    case high

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .low: return L10n.t("color.level.low", "低")
        case .medium: return L10n.t("color.level.medium", "中")
        case .high: return L10n.t("color.level.high", "高")
        }
    }
}

/// Session-scoped Super Frame interpolation engine selection.
/// Display order intentionally places `.aiRIFE` above `.opticalFlow`.
public enum PlayerSuperFrameEngine: UInt32, Sendable, Equatable, CaseIterable, Codable {
    case off = 0
    case aiRIFE = 1
    case opticalFlow = 2

    /// Localization catalog key consumed by `L10n.t(_:_:)`.
    public var localizationKey: String {
        switch self {
        case .off: return "player.superFrame.off"
        case .aiRIFE: return "player.superFrame.engine.aiRIFE"
        case .opticalFlow: return "player.superFrame.engine.opticalFlow"
        }
    }

    /// Fallback title used when `localizationKey` has no catalog entry yet.
    public var defaultChineseTitle: String {
        switch self {
        case .off: return "关闭"
        case .aiRIFE: return "AI 超帧 (RIFE)"
        case .opticalFlow: return "光流超帧"
        }
    }

    public var displayTitle: String {
        L10n.t(localizationKey, defaultChineseTitle)
    }
}

/// Session-scoped Super Frame target output frame rate tier.
public enum PlayerSuperFrameTargetFPS: UInt32, Sendable, Equatable, CaseIterable, Codable {
    case fps60 = 1
    case fps120 = 2

    public var fpsValue: Int { self == .fps60 ? 60 : 120 }
    public var superFrameMode: PlayerSuperFrameMode { self == .fps60 ? .fps60 : .fps120 }
    public var localizationKey: String { self == .fps60 ? "player.superFrame.fps60" : "player.superFrame.fps120" }
    public var defaultChineseTitle: String { self == .fps60 ? "60 fps" : "120 fps" }
    public var displayTitle: String { L10n.t(localizationKey, defaultChineseTitle) }
}

/// Session-scoped Super Frame (motion-compensated frame interpolation) target frame rate.
/// Every active tier runs the full high-precision interpolation pipeline; tiers differ only in
/// target output pacing (`60 fps` vs native up to `120 fps`).
public enum PlayerSuperFrameMode: UInt32, Sendable, Equatable, CaseIterable, Codable {
    case off = 0
    case fps60 = 1
    case fps120 = 2

    /// Target output frame rate in frames per second (`nil` when `.off`).
    public var targetFPS: Int? {
        switch self {
        case .off: return nil
        case .fps60: return 60
        case .fps120: return 120
        }
    }

    /// Localization catalog key consumed by `L10n.t(_:_:)`.
    public var localizationKey: String {
        switch self {
        case .off: return "player.superFrame.off"
        case .fps60: return "player.superFrame.fps60"
        case .fps120: return "player.superFrame.fps120"
        }
    }

    /// Fallback title used when `localizationKey` has no catalog entry yet.
    public var defaultChineseTitle: String {
        switch self {
        case .off: return "关闭"
        case .fps60: return "60 fps"
        case .fps120: return "120 fps"
        }
    }

    public var displayTitle: String {
        L10n.t(localizationKey, defaultChineseTitle)
    }
}

/// Session-scoped real-time GPU super-resolution engine selection.
/// Display order places Apple's native low-level `.metalFX` above `.anime4K`.
public enum PlayerSuperResolutionEngine: UInt32, Sendable, Equatable, CaseIterable, Codable, Identifiable {
    case off = 0
    case metalFX = 1
    case anime4K = 2

    public var id: UInt32 { rawValue }

    public var localizationKey: String {
        switch self {
        case .off: return "player.superResolution.off"
        case .metalFX: return "player.superResolution.engine.metalFX"
        case .anime4K: return "player.superResolution.engine.anime4K"
        }
    }

    public var defaultChineseTitle: String {
        switch self {
        case .off: return "关闭"
        case .metalFX: return "Apple MetalFX"
        case .anime4K: return "Anime4K"
        }
    }

    public var displayTitle: String {
        L10n.t(localizationKey, defaultChineseTitle)
    }
}

/// Official bloc97/Anime4K v4.0.1 restoration and upscaling preset.
public enum PlayerAnime4KPreset: UInt32, Sendable, Equatable, CaseIterable, Codable, Identifiable {
    /// Mode A: Clamp_Highlights -> Restore_CNN_M -> Upscale_CNN_x2_M (sharp line restoration).
    case modeA = 0
    /// Mode B: Clamp_Highlights -> Restore_CNN_Soft_M -> Upscale_CNN_x2_M (balanced soft restoration).
    case modeB = 1
    /// Mode C: Clamp_Highlights -> Upscale_Denoise_CNN_x2_M (denoise + upscale for noisy/SD anime).
    case modeC = 2

    public var id: UInt32 { rawValue }

    public var localizationKey: String {
        switch self {
        case .modeA: return "player.superResolution.anime4K.modeA"
        case .modeB: return "player.superResolution.anime4K.modeB"
        case .modeC: return "player.superResolution.anime4K.modeC"
        }
    }

    public var shortLocalizationKey: String {
        switch self {
        case .modeA: return "player.superResolution.anime4K.modeA.short"
        case .modeB: return "player.superResolution.anime4K.modeB.short"
        case .modeC: return "player.superResolution.anime4K.modeC.short"
        }
    }

    public var defaultChineseTitle: String {
        switch self {
        case .modeA: return "模式 A (锐利还原)"
        case .modeB: return "模式 B (柔和均衡)"
        case .modeC: return "模式 C (降噪超分)"
        }
    }

    public var defaultChineseShortTitle: String {
        switch self {
        case .modeA: return "模式 A"
        case .modeB: return "模式 B"
        case .modeC: return "模式 C"
        }
    }

    public var displayTitle: String {
        L10n.t(localizationKey, defaultChineseTitle)
    }

    public var shortDisplayTitle: String {
        L10n.t(shortLocalizationKey, defaultChineseShortTitle)
    }
}

/// In-memory player color management state scoped to the active playback window.
/// The struct itself is not persisted. `PlayerEnhancementPreferences` seeds every field
/// from the last user choice at session start.
public struct PlayerColorPipelineState: Sendable, Equatable {
    public var dynamicRange: PlayerDynamicRangeTarget
    public var dynamicRangeBoost: PlayerDynamicRangeBoost
    public var colorMode: PlayerColorMode
    public var textureMode: PlayerTextureMode
    /// Remembered internally even when `textureMode == .off`.
    public var textureStrength: PlayerTextureStrength
    /// Session-only Super Frame engine; sanitized to `.off` when unsupported or no video track.
    public var superFrameEngine: PlayerSuperFrameEngine
    /// Remembered internally even when `superFrameEngine == .off`.
    public var superFrameTargetFPS: PlayerSuperFrameTargetFPS
    /// Session-only Super Resolution engine; sanitized to `.off` when unsupported or no video track.
    public var superResolutionEngine: PlayerSuperResolutionEngine
    /// Remembered internally even when `superResolutionEngine != .anime4K`.
    public var anime4KPreset: PlayerAnime4KPreset

    /// Backwards-compatible bridge combining `superFrameEngine` and `superFrameTargetFPS`.
    public var superFrameMode: PlayerSuperFrameMode {
        get { superFrameEngine == .off ? .off : superFrameTargetFPS.superFrameMode }
        set {
            switch newValue {
            case .off:
                superFrameEngine = .off
            case .fps60:
                superFrameTargetFPS = .fps60
                if superFrameEngine == .off { superFrameEngine = .opticalFlow }
            case .fps120:
                superFrameTargetFPS = .fps120
                if superFrameEngine == .off { superFrameEngine = .opticalFlow }
            }
        }
    }

    public init(
        dynamicRange: PlayerDynamicRangeTarget = .auto,
        dynamicRangeBoost: PlayerDynamicRangeBoost = .off,
        colorMode: PlayerColorMode = .original,
        textureMode: PlayerTextureMode = .off,
        textureStrength: PlayerTextureStrength = .medium,
        superFrameMode: PlayerSuperFrameMode = .off,
        superFrameEngine: PlayerSuperFrameEngine? = nil,
        superFrameTargetFPS: PlayerSuperFrameTargetFPS? = nil,
        superResolutionEngine: PlayerSuperResolutionEngine = .off,
        anime4KPreset: PlayerAnime4KPreset = .modeA
    ) {
        self.dynamicRange = dynamicRange
        self.dynamicRangeBoost = dynamicRangeBoost
        self.colorMode = colorMode
        self.textureMode = textureMode
        self.textureStrength = textureStrength
        self.superFrameEngine = superFrameEngine ?? (superFrameMode == .off ? .off : .opticalFlow)
        self.superFrameTargetFPS = superFrameTargetFPS ?? (superFrameMode == .fps120 ? .fps120 : .fps60)
        self.superResolutionEngine = superResolutionEngine
        self.anime4KPreset = anime4KPreset
    }

    /// True when all active pipeline stages match the unmodified master mapping.
    /// Changing `textureStrength` while `textureMode == .off`, `superFrameTargetFPS`
    /// while `superFrameEngine == .off`, or `anime4KPreset` while `superResolutionEngine == .off`
    /// still counts as default.
    public var isDefault: Bool {
        dynamicRange == .auto
            && dynamicRangeBoost == .off
            && colorMode == .original
            && textureMode == .off
            && superFrameEngine == .off
            && superResolutionEngine == .off
    }

    /// Resets all pipeline fields back to their initial defaults.
    public mutating func resetToDefault() {
        dynamicRange = .auto
        dynamicRangeBoost = .off
        colorMode = .original
        textureMode = .off
        textureStrength = .medium
        superFrameEngine = .off
        superFrameTargetFPS = .fps60
        superResolutionEngine = .off
        anime4KPreset = .modeA
    }

    /// Returns whether a dynamic range target is valid for the current video stream.
    public static func isDynamicRangeTargetAvailable(
        _ target: PlayerDynamicRangeTarget,
        isDolbyVision: Bool,
        isHDR: Bool
    ) -> Bool {
        switch target {
        case .auto, .sdr:
            return true
        case .dolbyVision:
            return isDolbyVision
        case .hdr10:
            return isDolbyVision || isHDR
        }
    }

    /// Keeps state untouched until a decoded video track is ready (`hasVideoTrack == true`);
    /// once ready, falls back an unsupported `dynamicRange` target to `.auto` while
    /// preserving boost, color mode, texture mode, and remembered texture strength.
    /// Independent of `hasVideoTrack`, `superFrameEngine` is forced to `.off` whenever
    /// `superFrameCapable` is false or there is no video track yet, and downgraded from
    /// `.aiRIFE` to `.opticalFlow` when `aiSuperFrameCapable` is false. Likewise,
    /// `superResolutionEngine` is forced to `.off` when there is no video track or the
    /// selected engine is unsupported, while preserving `anime4KPreset`.
    public func sanitized(
        isDolbyVision: Bool,
        isHDR: Bool,
        hasVideoTrack: Bool,
        superFrameCapable: Bool = true,
        aiSuperFrameCapable: Bool = true,
        metalFXCapable: Bool = true,
        anime4KCapable: Bool = true
    ) -> PlayerColorPipelineState {
        var copy = self
        if !superFrameCapable || !hasVideoTrack {
            copy.superFrameEngine = .off
        } else if copy.superFrameEngine == .aiRIFE && !aiSuperFrameCapable {
            copy.superFrameEngine = .opticalFlow
        }
        if !hasVideoTrack {
            copy.superResolutionEngine = .off
        } else if copy.superResolutionEngine == .metalFX && !metalFXCapable {
            copy.superResolutionEngine = .off
        } else if copy.superResolutionEngine == .anime4K && !anime4KCapable {
            copy.superResolutionEngine = .off
        }
        guard hasVideoTrack else { return copy }
        guard !Self.isDynamicRangeTargetAvailable(
            dynamicRange,
            isDolbyVision: isDolbyVision,
            isHDR: isHDR
        ) else {
            return copy
        }
        copy.dynamicRange = .auto
        return copy
    }

    /// Value summary shown next to the Super Resolution submenu entry in the decoder menu.
    public func superResolutionMenuSummary(metalFXCapable: Bool, anime4KCapable: Bool) -> String {
        switch superResolutionEngine {
        case .off:
            return L10n.t("player.superResolution.off", "关闭")
        case .metalFX:
            guard metalFXCapable else { return L10n.t("player.superResolution.off", "关闭") }
            return L10n.t("player.superResolution.summary.metalFX", "MetalFX")
        case .anime4K:
            guard anime4KCapable else { return L10n.t("player.superResolution.off", "关闭") }
            return L10n.f("player.superResolution.summary.anime4K", "Anime4K · %@", anime4KPreset.shortDisplayTitle)
        }
    }

    /// Value summary shown next to the Super Frame submenu entry in the decoder menu.
    public func superFrameMenuSummary(aiModelReady: Bool, aiCapable: Bool) -> String {
        switch superFrameEngine {
        case .off:
            return L10n.t("player.superFrame.off", "关闭")
        case .opticalFlow:
            return L10n.f("player.superFrame.summary.optical", "光流超帧 · %@", superFrameTargetFPS.displayTitle)
        case .aiRIFE:
            if !aiCapable {
                return L10n.f("player.superFrame.summary.optical", "光流超帧 · %@", superFrameTargetFPS.displayTitle)
            }
            if aiModelReady {
                return L10n.f("player.superFrame.summary.ai", "AI 超帧 · %@", superFrameTargetFPS.displayTitle)
            }
            return L10n.f("player.superFrame.summary.opticalFallback", "光流 · %@", superFrameTargetFPS.displayTitle)
        }
    }

    /// Value summary shown next to the Texture submenu entry in the decoder menu.
    public var textureMenuValueTitle: String {
        guard textureMode != .off else { return PlayerTextureMode.off.displayTitle }
        return "\(textureMode.displayTitle)(\(textureStrength.displayTitle))"
    }

    /// Readout for the Stream Info drawer (`原盘映射` when default, or pipeline-ordered active stages).
    public var drawerSummary: String {
        guard !isDefault else { return PlayerColorMode.original.displayTitle }
        var parts: [String] = []
        if dynamicRange != .auto {
            parts.append(dynamicRange.displayTitle)
        }
        if dynamicRangeBoost != .off {
            parts.append(L10n.f("color.summary.boost", "提升(%@)", String(describing: dynamicRangeBoost.displayTitle)))
        }
        if superFrameEngine != .off {
            let superFrameSummary = superFrameMenuSummary(aiModelReady: true, aiCapable: true)
            parts.append("\(L10n.t("player.superFrame.title", "超帧"))(\(superFrameSummary))")
        }
        if superResolutionEngine != .off {
            let srSummary = superResolutionMenuSummary(metalFXCapable: true, anime4KCapable: true)
            parts.append("\(L10n.t("player.superResolution.title", "超分"))(\(srSummary))")
        }
        if colorMode != .original {
            parts.append(colorMode.displayTitle)
        }
        if textureMode != .off {
            parts.append("\(textureMode.displayTitle)(\(textureStrength.displayTitle))")
        }
        return parts.joined(separator: " · ")
    }
}
