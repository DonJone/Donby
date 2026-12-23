import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

// MARK: - Offline Library Poster Card

struct OfflineLibraryGroupCard: View, Equatable {
    let group: OfflineLibraryGroup
    let server: EmbyServerConfig?
    let isWatched: Bool
    let progressFraction: Double
    let isLightMode: Bool
    let accentColor: Color
    let overlayAccentColor: Color
    let onOpen: () -> Void
    let onPlay: () -> Void
    let onPlayFromBeginning: () -> Void
    let onOpenDetail: () -> Void
    let onRevealInFinder: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.group == rhs.group
            && lhs.server == rhs.server
            && lhs.isWatched == rhs.isWatched
            && lhs.progressFraction == rhs.progressFraction
            && lhs.isLightMode == rhs.isLightMode
            && lhs.accentColor == rhs.accentColor
            && lhs.overlayAccentColor == rhs.overlayAccentColor
    }

    private var subtitleText: String {
        let sizeText = group.totalSizeBytes > 0 ? DownloadRowByteFormatter.string(from: group.totalSizeBytes) : nil
        if group.isSeries {
            return sizeText.map { L10n.f("downloads.series.text.002", "剧集 · %1$@ 集 · %2$@", "\(group.downloadedEpisodeCount)", "\($0)") } ?? L10n.f("downloads.series.text.001", "剧集 · %@ 集", "\(group.downloadedEpisodeCount)")
        }
        return sizeText.map { L10n.f("downloads.series.text.004", "电影 · %@", "\($0)") } ?? L10n.t("downloads.series.text.003", "电影")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack {
                Color.clear
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .overlay {
                        MediaArtworkView(server: server, item: group.displayItem, kind: .primary, maxWidth: 360)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                LinearGradient(
                    colors: [.clear, .black.opacity(0.64)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .allowsHitTesting(false)

                VStack(spacing: 0) {
                    HStack(alignment: .top) {
                        Spacer()
                        if isWatched {
                            DonbyWatchedBadgeView(size: 18)
                        }
                    }
                    .padding(7)

                    Spacer()

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 4) {
                            let badgeText = group.isSeries
                                ? L10n.f("downloads.series.text.005", "%@ 集", "\(group.downloadedEpisodeCount)")
                                : (group.displayItem.resolutionBadge ?? L10n.t("downloads.series.text.006", "已下载"))
                            DonbyDownloadedBadgePill(
                                text: badgeText,
                                isCompleted: true,
                                accentColor: overlayAccentColor,
                                fontSize: 9.5
                            )
                            Spacer()
                        }

                        if !group.isSeries && progressFraction > 0.01 && progressFraction < 0.99 {
                            FractionalProgressBar(
                                fraction: progressFraction,
                                color: overlayAccentColor,
                                height: 3,
                                trackColor: Color.white.opacity(0.28)
                            )
                        }
                    }
                    .padding(7)
                }
                .allowsHitTesting(false)

                if isHovered && !group.isSeries {
                    Color.black.opacity(0.18)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .allowsHitTesting(false)
                    ZStack {
                        Circle()
                            .fill(Color.black.opacity(0.62))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.30), lineWidth: 0.75))
                            .frame(width: 40, height: 40)
                        PlayVectorIcon(size: 14, color: .white)
                            .offset(x: 1)
                    }
                    .allowsHitTesting(false)
                }

                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isHovered ? accentColor.opacity(0.88) : DonbyGlassPalette.separator(isLight: isLightMode),
                        lineWidth: isHovered ? 1.5 : 0.65
                    )
                    .allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(group.displayItem.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                    .lineLimit(1)

                Text(subtitleText)
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovered in
            if isHovered != hovered { isHovered = hovered }
        }
        .onTapGesture { onOpen() }
        .contextMenu {
            Button(group.isSeries ? L10n.t("downloads.series.text.008", "继续播放") : L10n.t("downloads.series.text.007", "离线播放")) { onPlay() }
            if group.isSeries {
                Button(L10n.t("downloads.series.action.009", "浏览剧集")) { onOpen() }
            } else {
                Button(L10n.t("downloads.series.action.010", "从头播放")) { onPlayFromBeginning() }
            }
            Button(L10n.t("downloads.series.action.011", "查看在线详情")) { onOpenDetail() }
            Button(L10n.t("downloads.series.action.012", "在访达中显示")) { onRevealInFinder() }
            Divider()
            Button(L10n.t("downloads.series.action.013", "删除离线文件"), role: .destructive) { onDelete() }
        }
    }
}

// MARK: - Series Drill-Down Header & Body

struct DownloadsSeriesBreadcrumbHeader: View {
    @EnvironmentObject private var appState: AppState
    let group: OfflineLibraryGroup
    let isRefreshing: Bool
    @Binding var searchQuery: String
    let onBack: () -> Void
    let onRefresh: () -> Void
    let onOpenDetail: () -> Void
    let onRevealInFinder: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if appState.isSidebarCollapsed {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        appState.isSidebarCollapsed = false
                    }
                } label: {
                    DonbyToolbarCircleView(systemName: "sidebar.left")
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .focusable(false)
                .padding(.leading, appState.collapsedSidebarLeadingPadding)
            }

            Button(action: onBack) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                    Text(L10n.t("downloads.series.text.006", "已下载"))
                        .font(.system(size: 13.5, weight: .medium))
                }
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(minHeight: 28)
                .background(appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.08))
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()

            Text("/")
                .font(.system(size: 13))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode).opacity(0.6))
                .fixedSize()

            Text(group.displayItem.name)
                .font(.system(size: 15.5, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .lineLimit(1)
                .truncationMode(.tail)

            let sizeText = group.totalSizeBytes > 0 ? " · \(DownloadRowByteFormatter.string(from: group.totalSizeBytes))" : ""
            Text(L10n.f("downloads.series.label.014", "%1$@ 集%2$@", "\(group.downloadedEpisodeCount)", "\(sizeText)"))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                .lineLimit(1)
                .fixedSize()

            Spacer(minLength: 4)

            DonbySearchPillField(placeholder: L10n.t("downloads.series.placeholder.015", "筛选剧集"), text: $searchQuery, width: 150)

            Button(action: onOpenDetail) {
                Text(L10n.t("downloads.series.label.016", "查看详情"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(minHeight: 28)
                    .donbyLiquidGlassCapsule()
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(L10n.t("downloads.series.action.011", "查看在线详情"))

            HStack(spacing: 6) {
                ToolbarVectorButton(tooltip: L10n.t("downloads.series.text.017", "在访达中显示剧集目录"), action: onRevealInFinder) { hovered in
                    let iconColor = appState.isLightMode ? (hovered ? Color.black : Color(white: 0.32)) : (hovered ? .white : Color(white: 0.88))
                    FinderRevealVectorIcon(size: 14.5, color: iconColor)
                }

                ToolbarVectorButton(tooltip: L10n.t("downloads.series.text.018", "刷新离线媒体库"), action: onRefresh) { hovered in
                    let iconColor = appState.isLightMode ? (hovered ? Color.black : Color(white: 0.32)) : (hovered ? .white : Color(white: 0.88))
                    RefreshVectorIcon(size: 14.5, color: iconColor, isSpinning: isRefreshing)
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .frame(height: 54)
        .background(DonbyGlassPalette.canvas(for: appState.surfaceStyle))
        .overlay(
            Rectangle()
                .fill(DonbyGlassPalette.separator(for: appState.surfaceStyle))
                .frame(height: 0.6),
            alignment: .bottom
        )
    }
}

struct DownloadsSeriesDetailView: View {
    @EnvironmentObject private var appState: AppState
    let group: OfflineLibraryGroup
    let server: EmbyServerConfig?
    let entriesByItemId: [String: DownloadEntry]
    let watchProgressByItemId: [String: Double]
    let watchedItemIds: Set<String>
    @Binding var searchQuery: String
    let onPlayEpisode: (EmbyItem, Bool) -> Void
    let onOpenOnlineDetail: (EmbyItem) -> Void
    let onRevealEpisodeInFinder: (EmbyItem) -> Void
    let onDeleteEpisode: (EmbyItem) -> Void
    let onDeleteSeries: () -> Void

    @State private var selectedSeason: Int = 1

    private var availableSeasons: [Int] {
        group.sortedSeasonNumbers
    }

    private var activeSeason: Int {
        availableSeasons.contains(selectedSeason) ? selectedSeason : (availableSeasons.first ?? 1)
    }

    private var sortedEpisodesInActiveSeason: [EmbyItem] {
        let raw = group.episodesBySeason[activeSeason] ?? []
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty ? raw : raw.filter { ep in
            ep.name.lowercased().contains(q)
                || (ep.episodeCodeString?.lowercased().contains(q) ?? false)
                || (ep.overview?.lowercased().contains(q) ?? false)
        }
        return filtered.sorted { a, b in
            let idxA = a.indexNumber ?? Int.max
            let idxB = b.indexNumber ?? Int.max
            if idxA != idxB { return idxA < idxB }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private var nextPlayableEpisode: EmbyItem? {
        for season in availableSeasons {
            let eps = (group.episodesBySeason[season] ?? []).sorted {
                ($0.indexNumber ?? Int.max) < ($1.indexNumber ?? Int.max)
            }
            if let unwatched = eps.first(where: { !isEpisodeWatched($0) }) { return unwatched }
        }
        guard let firstSeason = availableSeasons.first else { return nil }
        return (group.episodesBySeason[firstSeason] ?? []).sorted {
            ($0.indexNumber ?? Int.max) < ($1.indexNumber ?? Int.max)
        }.first
    }

    private func isEpisodeWatched(_ ep: EmbyItem) -> Bool {
        watchedItemIds.contains(ep.id) || ep.userData?.played == true || ep.progressFraction >= 0.90
    }

    private func episodeProgress(_ ep: EmbyItem) -> Double {
        max(ep.progressFraction, watchProgressByItemId[ep.id] ?? 0)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                seriesSummaryBar

                if availableSeasons.count > 1 || availableSeasons.first == 0 {
                    DonbySegmentedControl(
                        options: availableSeasons,
                        selection: Binding(get: { activeSeason }, set: { selectedSeason = $0 }),
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor,
                        fontSize: 12,
                        horizontalPadding: 12,
                        verticalPadding: 5,
                        title: { $0 == 0 ? L10n.t("downloads.series.text.020", "特别篇") : L10n.f("downloads.series.text.019", "第 %@ 季", "\($0)") }
                    )
                    .monospacedDigit()
                }

                if sortedEpisodesInActiveSeason.isEmpty {
                    let hasQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    VStack(spacing: 10) {
                        Text(L10n.t("downloads.series.label.021", "当前筛选无匹配剧集"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        if hasQuery {
                            Button {
                                searchQuery = ""
                            } label: {
                                Text(L10n.t("downloads.series.label.022", "清空筛选"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(appState.accentTextColor)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 26)
                                    .background(appState.accentColor)
                                    .clipShape(Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(sortedEpisodesInActiveSeason) { ep in
                            let entry = entriesByItemId[ep.id]
                            OfflineEpisodeRowCard(
                                episode: ep,
                                server: server,
                                isWatched: isEpisodeWatched(ep),
                                progressFraction: episodeProgress(ep),
                                subtitleCount: entry?.offlineSubtitles.count ?? 0,
                                isLightMode: appState.isLightMode,
                                accentColor: appState.accentColor,
                                accentTextColor: appState.accentTextColor,
                                overlayAccentColor: appState.overlayAccentColor,
                                onPlay: { onPlayEpisode(ep, false) },
                                onPlayFromBeginning: { onPlayEpisode(ep, true) },
                                onOpenDetail: { onOpenOnlineDetail(ep) },
                                onRevealInFinder: { onRevealEpisodeInFinder(ep) },
                                onDelete: { onDeleteEpisode(ep) }
                            )
                            .equatable()
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .padding(.bottom, 24)
        }
        .onAppear {
            if let next = nextPlayableEpisode, let s = next.parentIndexNumber, availableSeasons.contains(s) {
                selectedSeason = s
            } else if let first = availableSeasons.first {
                selectedSeason = first
            }
        }
    }

    private var seriesSummaryBar: some View {
        HStack(alignment: .center, spacing: 16) {
            MediaArtworkView(server: server, item: group.displayItem, kind: .primary, maxWidth: 240)
                .frame(width: 64, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6)
                )

            VStack(alignment: .leading, spacing: 5) {
                Text(group.displayItem.name)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .lineLimit(1)

                let metaParts: [String] = [
                    group.displayItem.productionYear.map { "\($0)" },
                    group.displayItem.genres?.prefix(2).joined(separator: " / "),
                    group.serverName.isEmpty ? nil : group.serverName
                ].compactMap { $0 }

                if !metaParts.isEmpty {
                    Text(metaParts.joined(separator: " · "))
                        .font(.system(size: 12))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .lineLimit(1)
                }

                if let overview = group.displayItem.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                    Text(overview)
                        .font(.system(size: 12))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 16)

            HStack(spacing: 8) {
                if let nextEp = nextPlayableEpisode {
                    let hasResume = episodeProgress(nextEp) > 0.02 && !isEpisodeWatched(nextEp)
                    let code = nextEp.episodeCodeString ?? ""
                    Button {
                        onPlayEpisode(nextEp, false)
                    } label: {
                        HStack(spacing: 6) {
                            PlayVectorIcon(size: 11.5, color: appState.accentTextColor)
                            Text(hasResume ? L10n.f("downloads.series.text.024", "继续 %@", "\(code)") : (code.isEmpty ? L10n.t("common.play", "播放") : L10n.f("downloads.series.text.023", "播放 %@", "\(code)")))
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundStyle(appState.accentTextColor)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .frame(minHeight: 30)
                        .background(appState.accentColor)
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                ToolbarVectorButton(tooltip: L10n.t("downloads.series.text.025", "删除整部剧集离线文件"), action: onDeleteSeries) { hovered in
                    TrashVectorIcon(
                        size: 14,
                        color: hovered ? DownloadSemanticColor.errorRed : DownloadSemanticColor.errorRed.opacity(0.82)
                    )
                }
            }
        }
    }
}

private struct OfflineEpisodeRowCard: View, Equatable {
    @Environment(\.donbySurfaceStyle) private var surfaceStyle
    let episode: EmbyItem
    let server: EmbyServerConfig?
    let isWatched: Bool
    let progressFraction: Double
    let subtitleCount: Int
    let isLightMode: Bool
    let accentColor: Color
    let accentTextColor: Color
    let overlayAccentColor: Color
    let onPlay: () -> Void
    let onPlayFromBeginning: () -> Void
    let onOpenDetail: () -> Void
    let onRevealInFinder: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.episode == rhs.episode
            && lhs.server == rhs.server
            && lhs.isWatched == rhs.isWatched
            && lhs.progressFraction == rhs.progressFraction
            && lhs.subtitleCount == rhs.subtitleCount
            && lhs.isLightMode == rhs.isLightMode
            && lhs.accentColor == rhs.accentColor
            && lhs.accentTextColor == rhs.accentTextColor
            && lhs.overlayAccentColor == rhs.overlayAccentColor
    }

    private var metadataLine: String {
        var parts: [String] = []
        if let runtime = episode.runtimeMinutesString { parts.append(runtime) }
        if let badge = episode.resolutionBadge, !badge.isEmpty { parts.append(badge) }
        if let size = episode.mediaSources?.first?.size, size > 0 {
            parts.append(DownloadRowByteFormatter.string(from: size))
        }
        if subtitleCount > 0 { parts.append(L10n.f("downloads.series.text.026", "%@ 份字幕", "\(subtitleCount)")) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                MediaArtworkView(server: server, item: episode, kind: .thumb, maxWidth: 360)
                    .frame(width: 156, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

                LinearGradient(
                    colors: [.black.opacity(0.32), .clear, .black.opacity(0.58)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .allowsHitTesting(false)

                VStack(spacing: 0) {
                    HStack {
                        if let code = episode.episodeCodeString {
                            Text(code)
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2.5)
                                .background(Color.black.opacity(0.68))
                                .clipShape(Capsule())
                        }
                        Spacer()
                        if isWatched {
                            DonbyWatchedBadgeView(size: 18)
                        }
                    }
                    .padding(6)

                    Spacer()

                    if progressFraction > 0.01 && progressFraction < 0.99 {
                        FractionalProgressBar(
                            fraction: progressFraction,
                            color: overlayAccentColor,
                            height: 3,
                            trackColor: Color.white.opacity(0.30)
                        )
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                    }
                }
                .allowsHitTesting(false)

                if isHovered {
                    ZStack {
                        Circle()
                            .fill(Color.black.opacity(0.62))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.30), lineWidth: 0.75))
                            .frame(width: 34, height: 34)
                        PlayVectorIcon(size: 12, color: .white)
                            .offset(x: 1)
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(width: 156, height: 88)
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.separator(isLight: isLightMode), lineWidth: 0.6)
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(episode.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                    .lineLimit(1)

                if !metadataLine.isEmpty {
                    Text(metadataLine)
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                        .lineLimit(1)
                }

                if let overview = episode.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                    Text(overview)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                ToolbarVectorButton(tooltip: L10n.t("downloads.series.action.012", "在访达中显示"), action: onRevealInFinder) { hovered in
                    let col = isLightMode ? (hovered ? Color.black : Color(white: 0.34)) : (hovered ? .white : Color(white: 0.85))
                    FinderRevealVectorIcon(size: 13.5, color: col)
                }

                Button(action: onPlay) {
                    HStack(spacing: 5) {
                        PlayVectorIcon(size: 11, color: accentTextColor)
                        Text(progressFraction > 0.02 && !isWatched ? L10n.t("downloads.series.text.027", "继续") : L10n.t("common.play", "播放"))
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(accentTextColor)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 6)
                    .frame(minHeight: 26)
                    .background(accentColor)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                ToolbarVectorButton(tooltip: L10n.t("downloads.series.text.028", "删除此集离线文件"), action: onDelete) { hovered in
                    TrashVectorIcon(
                        size: 13.5,
                        color: hovered ? DownloadSemanticColor.errorRed : DownloadSemanticColor.errorRed.opacity(0.82)
                    )
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(DonbyGlassPalette.cardBackground(for: surfaceStyle))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isHovered ? accentColor.opacity(0.35) : DonbyGlassPalette.cardBorder(for: surfaceStyle),
                    lineWidth: isHovered ? 0.85 : 0.65
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { isHovered = $0 }
        .onTapGesture { onPlay() }
        .contextMenu {
            Button(L10n.t("downloads.series.text.007", "离线播放")) { onPlay() }
            Button(L10n.t("downloads.series.action.010", "从头播放")) { onPlayFromBeginning() }
            Button(L10n.t("downloads.series.action.011", "查看在线详情")) { onOpenDetail() }
            Button(L10n.t("downloads.series.action.012", "在访达中显示")) { onRevealInFinder() }
            Divider()
            Button(L10n.t("downloads.series.text.028", "删除此集离线文件"), role: .destructive) { onDelete() }
        }
    }
}

// MARK: - Queue Series Grouping Helper

enum DownloadsQueueFilter: String, CaseIterable, Hashable {
    case all = "全部"
    case active = "进行中"
    case paused = "已暂停"
    case completed = "已完成"
    case failed = "失败"
    var localizedTitle: String { L10n.t("downloads.queue_filter.\(self)", rawValue) }
}

enum DownloadsQueueDisplayItem: Identifiable {
    case single(DownloadEntry)
    case seriesGroup(key: String, title: String, entries: [DownloadEntry])

    var id: String {
        switch self {
        case .single(let e): return "s:\(e.assetKey)"
        case .seriesGroup(let key, _, _): return "g:\(key)"
        }
    }

    static func build(entries: [DownloadEntry], filter: DownloadsQueueFilter, searchQuery: String) -> [DownloadsQueueDisplayItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = entries.filter { entry in
            switch filter {
            case .all: break
            case .active: if entry.status != .downloading && entry.status != .queued { return false }
            case .paused: if entry.status != .paused { return false }
            case .completed: if entry.status != .completed { return false }
            case .failed: if entry.status != .failed { return false }
            }
            if q.isEmpty { return true }
            return entry.title.lowercased().contains(q)
                || (entry.subtitle?.lowercased().contains(q) ?? false)
                || (entry.itemSnapshot.seriesName?.lowercased().contains(q) ?? false)
                || entry.serverName.lowercased().contains(q)
        }

        var seriesBuckets: [String: (title: String, entries: [DownloadEntry])] = [:]
        var orderedTokens: [(isSeries: Bool, key: String, entry: DownloadEntry?)] = []
        var seenSeriesKeys: Set<String> = []

        for entry in filtered {
            let snap = entry.itemSnapshot
            let sKey: String? = {
                if let sid = snap.seriesId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty { return "\(entry.serverId.uuidString)|\(sid)" }
                if let sName = snap.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines), !sName.isEmpty { return "\(entry.serverId.uuidString)|name:\(sName.lowercased())" }
                return nil
            }()
            if let sKey {
                let sTitle = (snap.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? entry.title
                if seriesBuckets[sKey] == nil { seriesBuckets[sKey] = (sTitle, [entry]) }
                else { seriesBuckets[sKey]?.entries.append(entry) }
                if seenSeriesKeys.insert(sKey).inserted { orderedTokens.append((true, sKey, nil)) }
            } else {
                orderedTokens.append((false, entry.assetKey, entry))
            }
        }

        var result: [DownloadsQueueDisplayItem] = []
        for token in orderedTokens {
            if token.isSeries, let bucket = seriesBuckets[token.key] {
                if bucket.entries.count >= 2 {
                    let sortedEps = bucket.entries.sorted { a, b in
                        let sA = a.itemSnapshot.parentIndexNumber ?? 1, sB = b.itemSnapshot.parentIndexNumber ?? 1
                        if sA != sB { return sA < sB }
                        let eA = a.itemSnapshot.indexNumber ?? Int.max, eB = b.itemSnapshot.indexNumber ?? Int.max
                        if eA != eB { return eA < eB }
                        return a.title.localizedStandardCompare(b.title) == .orderedAscending
                    }
                    result.append(.seriesGroup(key: token.key, title: bucket.title, entries: sortedEps))
                } else if let only = bucket.entries.first {
                    result.append(.single(only))
                }
            } else if let entry = token.entry {
                result.append(.single(entry))
            }
        }
        return result
    }
}

