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

/// Partitioned indices for a subtitle track menu (expanded top items + overflow submenu items).
public struct SubtitleMenuPartition: Equatable, Sendable {
    public let expandedIndices: [Int]
    public let overflowIndices: [Int]

    public init(expandedIndices: [Int], overflowIndices: [Int]) {
        self.expandedIndices = expandedIndices
        self.overflowIndices = overflowIndices
    }
}

/// Partitions subtitle tracks so long menus keep 3-5 relevant tracks expanded and fold the rest into a submenu.
public enum SubtitleMenuPartitioner {
    public static let defaultMaxExpanded = 5

    public static func partition(
        candidates: [SubtitleTrackCandidate],
        selectedIndex: Int?,
        maxExpanded: Int = defaultMaxExpanded
    ) -> SubtitleMenuPartition {
        let limit = max(1, maxExpanded)
        guard candidates.count > limit else {
            return SubtitleMenuPartition(
                expandedIndices: Array(candidates.indices),
                overflowIndices: []
            )
        }

        let ranked = candidates.indices.sorted { lhs, rhs in
            let lp = priorityScore(for: candidates[lhs], isSelected: lhs == selectedIndex)
            let rp = priorityScore(for: candidates[rhs], isSelected: rhs == selectedIndex)
            if lp != rp { return lp > rp }
            return lhs < rhs
        }

        let expanded = Array(ranked.prefix(limit))
        let expandedSet = Set(expanded)
        let overflow = candidates.indices.filter { !expandedSet.contains($0) }
        return SubtitleMenuPartition(expandedIndices: expanded, overflowIndices: overflow)
    }

    private static func priorityScore(for candidate: SubtitleTrackCandidate, isSelected: Bool) -> Int {
        if isSelected { return 1_000 }
        var score = 0
        if candidate.isExternal { score += 200 }
        switch SubtitleLanguageBucket.detect(language: candidate.language, title: candidate.title) {
        case .simplifiedChinese: score += 100
        case .traditionalChinese: score += 90
        case .chineseGeneral: score += 80
        case .english: score += 70
        case .japanese: score += 50
        case .korean: score += 45
        default: break
        }
        if candidate.isDefault { score += 10 }
        return score
    }
}
