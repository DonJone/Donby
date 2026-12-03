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
        case .auto: return "自动"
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
        case .off: return "关闭"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        }
    }
}

/// Session-only color rendition mode applied after dynamic range mapping and boost.
public enum PlayerColorMode: String, CaseIterable, Identifiable, Sendable, Equatable {
    case original
    case bwFilm
    case highContrastBW

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .original: return "原盘映射"
        case .bwFilm: return "黑白胶片"
        case .highContrastBW: return "高对比黑白"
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
        case .off: return "关闭"
        case .screen: return "幕布纹理"
        case .filmGrain: return "胶片颗粒"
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
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        }
    }
}

/// In-memory player color management state scoped to the active playback window.
/// Never persisted to UserDefaults; resets to default when the player closes.
public struct PlayerColorPipelineState: Sendable, Equatable {
    public var dynamicRange: PlayerDynamicRangeTarget
    public var dynamicRangeBoost: PlayerDynamicRangeBoost
    public var colorMode: PlayerColorMode
    public var textureMode: PlayerTextureMode
    /// Remembered internally even when `textureMode == .off`.
    public var textureStrength: PlayerTextureStrength

    public init(
        dynamicRange: PlayerDynamicRangeTarget = .auto,
        dynamicRangeBoost: PlayerDynamicRangeBoost = .off,
        colorMode: PlayerColorMode = .original,
        textureMode: PlayerTextureMode = .off,
        textureStrength: PlayerTextureStrength = .medium
    ) {
        self.dynamicRange = dynamicRange
        self.dynamicRangeBoost = dynamicRangeBoost
        self.colorMode = colorMode
        self.textureMode = textureMode
        self.textureStrength = textureStrength
    }

    /// True when all active pipeline stages match the unmodified master mapping.
    /// Changing `textureStrength` while `textureMode == .off` still counts as default.
    public var isDefault: Bool {
        dynamicRange == .auto
            && dynamicRangeBoost == .off
            && colorMode == .original
            && textureMode == .off
    }

    /// Resets all five state fields back to their initial defaults.
    public mutating func resetToDefault() {
        dynamicRange = .auto
        dynamicRangeBoost = .off
        colorMode = .original
        textureMode = .off
        textureStrength = .medium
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
    public func sanitized(
        isDolbyVision: Bool,
        isHDR: Bool,
        hasVideoTrack: Bool
    ) -> PlayerColorPipelineState {
        guard hasVideoTrack else { return self }
        guard !Self.isDynamicRangeTargetAvailable(
            dynamicRange,
            isDolbyVision: isDolbyVision,
            isHDR: isHDR
        ) else {
            return self
        }
        var copy = self
        copy.dynamicRange = .auto
        return copy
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
            parts.append("提升(\(dynamicRangeBoost.displayTitle))")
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
