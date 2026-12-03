import Foundation

/// Compact summary of one active subtitle track (primary or secondary).
public struct ActiveSubtitleTrackSummary: Equatable, Sendable {
    public let label: String
    public let badge: String?
    public let isBilingual: Bool

    public init(label: String, badge: String? = nil, isBilingual: Bool = false) {
        self.label = label
        self.badge = badge
        self.isBilingual = isBilingual
    }

    /// Track label with optional `[BADGE]` suffix for menu or tooltip readouts.
    public var displayTitle: String {
        if let badge, !badge.isEmpty {
            return "\(label) [\(badge)]"
        }
        return label
    }
}

/// Active subtitle playback state shown in the player subtitle drawer and HUD menu.
public enum ActiveSubtitleStatus: Equatable, Sendable {
    case off
    case single(ActiveSubtitleTrackSummary)
    case singleBilingual(ActiveSubtitleTrackSummary)
    case dualSynthesized(
        primary: ActiveSubtitleTrackSummary,
        secondary: ActiveSubtitleTrackSummary,
        dualLayoutMode: Int,
        primaryOnTop: Bool
    )
    case secondaryOnly(ActiveSubtitleTrackSummary)

    public static func resolve(
        primary: ActiveSubtitleTrackSummary?,
        secondary: ActiveSubtitleTrackSummary?,
        dualLayoutMode: Int = 0,
        primaryOnTop: Bool = true
    ) -> ActiveSubtitleStatus {
        switch (primary, secondary) {
        case (nil, nil):
            return .off
        case (let pri?, nil):
            return pri.isBilingual ? .singleBilingual(pri) : .single(pri)
        case (let pri?, let sec?):
            return .dualSynthesized(
                primary: pri,
                secondary: sec,
                dualLayoutMode: dualLayoutMode,
                primaryOnTop: primaryOnTop
            )
        case (nil, let sec?):
            return .secondaryOnly(sec)
        }
    }

    public var isActive: Bool {
        if case .off = self { return false }
        return true
    }

    public var isDualSynthesized: Bool {
        if case .dualSynthesized = self { return true }
        return false
    }

    public var modeBadgeText: String {
        switch self {
        case .off:
            return "已关闭"
        case .single:
            return "单字幕"
        case .singleBilingual:
            return "单轨双语"
        case .dualSynthesized:
            return "双字幕合成"
        case .secondaryOnly:
            return "仅副字幕"
        }
    }

    public var synthesisCaption: String? {
        guard case .dualSynthesized(_, _, let dualLayoutMode, let primaryOnTop) = self else {
            return nil
        }
        if dualLayoutMode == 1 {
            return "由主字幕（底部）与副字幕（顶部）实时合成"
        }
        return primaryOnTop
            ? "由主字幕（上）与副字幕（下）实时合成"
            : "由副字幕（上）与主字幕（下）实时合成"
    }

    /// Lines rendered inside the bottom HUD subtitle menu status section.
    public var menuStatusLines: [String] {
        switch self {
        case .off:
            return ["已关闭字幕"]
        case .single(let track):
            return ["单字幕: \(track.displayTitle)"]
        case .singleBilingual(let track):
            return ["单轨双语: \(track.displayTitle)"]
        case .dualSynthesized(let pri, let sec, _, _):
            return [
                "双字幕合成 (主 + 副)",
                "主: \(pri.displayTitle)",
                "副: \(sec.displayTitle)"
            ]
        case .secondaryOnly(let sec):
            return ["仅副字幕: \(sec.displayTitle)"]
        }
    }

    /// Tooltip text for the bottom HUD subtitle button.
    public var hudTooltipText: String {
        switch self {
        case .off:
            return "字幕选择 · 已关闭"
        case .single(let track):
            return "字幕选择 · \(track.label)"
        case .singleBilingual(let track):
            return "字幕选择 · 单轨双语: \(track.label)"
        case .dualSynthesized(let pri, let sec, _, _):
            return "字幕选择 · 双字幕合成: \(pri.label) + \(sec.label)"
        case .secondaryOnly(let sec):
            return "字幕选择 · 仅副字幕: \(sec.label)"
        }
    }
}
