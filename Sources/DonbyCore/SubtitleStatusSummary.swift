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
            return L10n.t("subtitle.mode.off", "已关闭")
        case .single:
            return L10n.t("subtitle.mode.single", "单字幕")
        case .singleBilingual:
            return L10n.t("subtitle.mode.bilingualTrack", "单轨双语")
        case .dualSynthesized:
            return L10n.t("subtitle.mode.dualComposite", "双字幕合成")
        case .secondaryOnly:
            return L10n.t("subtitle.mode.secondaryOnly", "仅副字幕")
        }
    }

    public var synthesisCaption: String? {
        guard case .dualSynthesized(_, _, let dualLayoutMode, let primaryOnTop) = self else {
            return nil
        }
        if dualLayoutMode == 1 {
            return L10n.t("subtitle.mode.dual.detailBottomTop", "由主字幕（底部）与副字幕（顶部）实时合成")
        }
        return primaryOnTop
            ? L10n.t("subtitle.mode.dual.detailPrimaryTop", "由主字幕（上）与副字幕（下）实时合成")
            : L10n.t("subtitle.mode.dual.detailSecondaryTop", "由副字幕（上）与主字幕（下）实时合成")
    }

    /// Lines rendered inside the bottom HUD subtitle menu status section.
    public var menuStatusLines: [String] {
        switch self {
        case .off:
            return [L10n.t("subtitle.summary.off", "已关闭字幕")]
        case .single(let track):
            return [L10n.f("subtitle.summary.single", "单字幕: %@", String(describing: track.displayTitle))]
        case .singleBilingual(let track):
            return [L10n.f("subtitle.summary.bilingual", "单轨双语: %@", String(describing: track.displayTitle))]
        case .dualSynthesized(let pri, let sec, _, _):
            return [
                L10n.t("subtitle.summary.dualHeader", "双字幕合成 (主 + 副)"),
                L10n.f("subtitle.summary.primary", "主: %@", String(describing: pri.displayTitle)),
                L10n.f("subtitle.summary.secondary", "副: %@", String(describing: sec.displayTitle))
            ]
        case .secondaryOnly(let sec):
            return [L10n.f("subtitle.summary.secondaryOnly", "仅副字幕: %@", String(describing: sec.displayTitle))]
        }
    }

    /// Tooltip text for the bottom HUD subtitle button.
    public var hudTooltipText: String {
        switch self {
        case .off:
            return L10n.t("subtitle.picker.off", "字幕选择 · 已关闭")
        case .single(let track):
            return L10n.f("subtitle.picker.single", "字幕选择 · %@", String(describing: track.label))
        case .singleBilingual(let track):
            return L10n.f("subtitle.picker.bilingual", "字幕选择 · 单轨双语: %@", String(describing: track.label))
        case .dualSynthesized(let pri, let sec, _, _):
            return L10n.f("subtitle.picker.dual", "字幕选择 · 双字幕合成: %1$@ + %2$@", String(describing: pri.label), String(describing: sec.label))
        case .secondaryOnly(let sec):
            return L10n.f("subtitle.picker.secondaryOnly", "字幕选择 · 仅副字幕: %@", String(describing: sec.label))
        }
    }
}
