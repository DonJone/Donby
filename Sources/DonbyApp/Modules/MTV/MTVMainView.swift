import SwiftUI
import DonbyCore

public struct MTVMainView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var viewModel: MTVViewModel

    private enum AggregateMode: Hashable {
        case aggregate
        case single
    }

    private var aggregateModeBinding: Binding<AggregateMode> {
        Binding(
            get: { viewModel.isAggregateServersEnabled ? .aggregate : .single },
            set: { viewModel.setAggregateServersEnabled($0 == .aggregate) }
        )
    }

    private let gridColumns = [
        GridItem(.adaptive(minimum: 250, maximum: 360), spacing: 18)
    ]

    public init(viewModel: MTVViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let style = appState.surfaceStyle
        let isLight = appState.isLightMode

        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 22) {
                headerBar(style: style, isLight: isLight)

                librarySectionBar(style: style, isLight: isLight)

                if !viewModel.isAggregateServersEnabled && !viewModel.sources.isEmpty {
                    singleSourceCapsuleStrip(style: style, isLight: isLight)
                }

                switch viewModel.activeSection {
                case .stage:
                    if !viewModel.artists.isEmpty {
                        artistAvatarStrip(style: style, isLight: isLight)
                    }

                    filterRow(style: style, isLight: isLight)

                    stageGridSection(style: style, isLight: isLight)

                    playlistAndQueueSummarySection(style: style, isLight: isLight)

                case .artists:
                    MTVArtistDirectoryView(viewModel: viewModel)

                case .unmatched:
                    MTVUnmatchedTriageView(viewModel: viewModel)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, appState.isWindowFullScreen ? 18 : 26)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(DonbyGlassPalette.canvas(for: style))
        .onAppear {
            viewModel.bindAppStateIfNeeded(appState)
            if !viewModel.hasLoadedOnce && !viewModel.isLoading {
                viewModel.refreshCatalog(appState: appState)
            }
        }
    }

    // MARK: - Top Header Bar

    private func headerBar(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                if appState.isSidebarCollapsed {
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            appState.isSidebarCollapsed = false
                        }
                    } label: {
                        DonbyToolbarCircleView(systemName: "sidebar.left")
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("mtv.home.title", "MTV 舞台"))
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Text(headerSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }

                Spacer(minLength: 12)

                DonbySegmentedControl(
                    options: [AggregateMode.aggregate, AggregateMode.single],
                    selection: aggregateModeBinding,
                    isLightMode: isLight,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    fontSize: 11.5,
                    horizontalPadding: 10,
                    verticalPadding: 4.5
                ) { mode in
                    switch mode {
                    case .aggregate: return L10n.t("mtv.mode.aggregate", "跨服聚合")
                    case .single: return L10n.t("mtv.mode.single", "单服隔离")
                    }
                }

                LiquidGlassCapsuleButton(
                    title: L10n.t("mtv.action.roam", "随机漫游"),
                    systemImage: "shuffle",
                    tint: appState.accentColor,
                    textColorOverride: appState.accentTextColor,
                    horizontalPadding: 14,
                    verticalPadding: 6.5,
                    fontSize: 12,
                    smokedDark: !isLight
                ) {
                    viewModel.playRandomRoam(appState: appState)
                }
            }

            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    TextField(L10n.t("mtv.search.placeholder", "搜索演唱会、MV、歌手或专辑..."), text: $viewModel.searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    if !viewModel.searchText.isEmpty {
                        Button {
                            viewModel.searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DonbyGlassPalette.cardBackground(for: style))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7)
                )

                LiquidGlassCapsuleButton(
                    title: L10n.t("mtv.action.queueAndPlaylists", "歌单与队列"),
                    systemImage: "list.bullet.rectangle",
                    horizontalPadding: 12,
                    verticalPadding: 6,
                    fontSize: 11.5,
                    smokedDark: !isLight
                ) {
                    viewModel.showPlaylistsSheet = true
                }

                LiquidGlassCapsuleButton(
                    title: L10n.t("mtv.action.externalSources", "外部源"),
                    systemImage: "plus.circle",
                    horizontalPadding: 12,
                    verticalPadding: 6,
                    fontSize: 11.5,
                    smokedDark: !isLight
                ) {
                    viewModel.showExternalSourcesSheet = true
                }

                Button {
                    viewModel.refreshCatalog(appState: appState)
                } label: {
                    Group {
                        if viewModel.isLoading {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                        }
                    }
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(DonbyGlassPalette.cardBackground(for: style)))
                    .overlay(Circle().strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .help(L10n.t("mtv.action.refresh", "刷新内容"))
            }
        }
    }

    private var headerSubtitle: String {
        let count = viewModel.filteredItems.count
        let srcCount = viewModel.activeSources.count
        if viewModel.isAggregateServersEnabled {
            return L10n.f("mtv.home.subtitleAggregate", "跨服聚合模式 · %ld 个源 · %ld 项内容", srcCount, count)
        }
        let currentName = viewModel.activeSources.first?.displayName ?? L10n.t("mtv.source.none", "未选择")
        return L10n.f("mtv.home.subtitleSingle", "单服隔离模式 · %@ · %ld 项内容", currentName, count)
    }

    private func librarySectionBar(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        HStack(spacing: 12) {
            DonbySegmentedControl(
                options: MTVLibrarySection.allCases,
                selection: $viewModel.activeSection,
                isLightMode: isLight,
                accentColor: appState.accentColor,
                accentTextColor: appState.accentTextColor,
                fontSize: 12,
                horizontalPadding: 12,
                verticalPadding: 5.5
            ) { section in
                switch section {
                case .stage:
                    return L10n.t("mtv.section.stage", "舞台精选")
                case .artists:
                    return L10n.f("mtv.section.artistsTab", "艺人库 (%ld)", viewModel.artists.count)
                case .unmatched:
                    let count = viewModel.unmatchedItems.count
                    return count > 0
                        ? L10n.f("mtv.section.unmatchedTab", "待整理 (%ld)", count)
                        : L10n.t("mtv.section.unmatchedEmpty", "待整理")
                }
            }

            if viewModel.isEnrichingMetadata {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(L10n.t("mtv.status.enriching", "正在识别艺人..."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }
            }

            Spacer(minLength: 8)

            if viewModel.activeSection == .stage {
                Menu {
                    ForEach(MTVSortOption.allCases) { opt in
                        Button {
                            viewModel.sortOption = opt
                        } label: {
                            if viewModel.sortOption == opt {
                                Label(opt.displayTitle, systemImage: "checkmark")
                            } else {
                                Text(opt.displayTitle)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                        Text(viewModel.sortOption.displayTitle)
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(DonbyGlassPalette.cardBackground(for: style)))
                    .overlay(Capsule().strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    // MARK: - Single Source Capsule Strip

    private func singleSourceCapsuleStrip(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(viewModel.sources) { source in
                    let isSelected = viewModel.selectedSingleSourceId == source.id
                    Button {
                        viewModel.selectSingleSource(source.id)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: source.kind.systemImage)
                                .font(.system(size: 11, weight: .semibold))
                            Text(source.displayName)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        }
                        .foregroundStyle(
                            isSelected
                                ? appState.accentTextColor
                                : DonbyGlassPalette.primaryText(for: style)
                        )
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule().fill(
                                isSelected
                                    ? appState.accentColor
                                    : DonbyGlassPalette.cardBackground(for: style)
                            )
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                isSelected ? Color.clear : DonbyGlassPalette.cardBorder(for: style),
                                lineWidth: 0.7
                            )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Artist Avatar Strip

    private func artistAvatarStrip(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.t("mtv.section.artists", "歌手与艺人"))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                if viewModel.selectedArtistId != nil {
                    Button {
                        viewModel.selectedArtistId = nil
                    } label: {
                        Text(L10n.t("mtv.action.clearArtist", "显示全部"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(appState.accentColor)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(viewModel.artists.prefix(24)) { artist in
                        let isSelected = viewModel.selectedArtistId == artist.id
                        VStack(spacing: 6) {
                            MTVArtistPortraitCircle(
                                artist: artist,
                                size: 56,
                                style: style,
                                isSelected: isSelected,
                                accentColor: appState.accentColor
                            )

                            Text(artist.name)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(
                                    isSelected ? appState.accentColor : DonbyGlassPalette.primaryText(for: style)
                                )
                                .lineLimit(1)
                                .frame(width: 68)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if viewModel.selectedArtistId == artist.id {
                                viewModel.presentedArtist = artist
                            } else {
                                viewModel.selectedArtistId = artist.id
                            }
                        }
                        .contextMenu {
                            Button {
                                viewModel.presentedArtist = artist
                            } label: {
                                Label(L10n.t("mtv.action.openArtistSheet", "查看跨服艺人详情"), systemImage: "person.crop.circle")
                            }
                            Button {
                                viewModel.selectedArtistId = artist.id
                            } label: {
                                Label(L10n.t("mtv.action.filterArtist", "仅看该艺人"), systemImage: "line.3.horizontal.decrease.circle")
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Content Kind Filter Row

    private func filterRow(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        HStack(spacing: 8) {
            filterPill(title: L10n.t("mtv.filter.all", "全部"), isSelected: viewModel.selectedKind == nil, style: style) {
                viewModel.selectedKind = nil
            }
            ForEach(MTVContentKind.allCases) { kind in
                filterPill(
                    title: kind.displayTitle,
                    systemImage: kind.systemImage,
                    isSelected: viewModel.selectedKind == kind,
                    style: style
                ) {
                    viewModel.selectedKind = kind
                }
            }
            Spacer()
        }
    }

    private func filterPill(
        title: String,
        systemImage: String? = nil,
        isSelected: Bool,
        style: DonbySurfaceStyle,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
            }
            .foregroundStyle(isSelected ? appState.accentTextColor : DonbyGlassPalette.primaryText(for: style))
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(
                    isSelected ? appState.accentColor : DonbyGlassPalette.cardBackground(for: style)
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    isSelected ? Color.clear : DonbyGlassPalette.cardBorder(for: style),
                    lineWidth: 0.7
                )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 16:9 Stage Grid

    @ViewBuilder
    private func stageGridSection(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        let displayed = viewModel.filteredItems
        if viewModel.isLoading && displayed.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text(L10n.t("mtv.loading", "正在聚合跨服舞台内容..."))
                    .font(.system(size: 13))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
            }
            .frame(maxWidth: .infinity, minHeight: 240)
        } else if displayed.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "music.mic")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style).opacity(0.65))
                Text(viewModel.statusMessage ?? L10n.t("mtv.empty.filtered", "当前筛选条件下没有匹配内容。"))
                    .font(.system(size: 13.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    LiquidGlassCapsuleButton(
                        title: L10n.t("mtv.action.addExternalSource", "配置外部音源"),
                        systemImage: "plus.circle",
                        horizontalPadding: 14,
                        verticalPadding: 6.5,
                        fontSize: 12,
                        smokedDark: !isLight
                    ) {
                        viewModel.showExternalSourcesSheet = true
                    }
                    LiquidGlassCapsuleButton(
                        title: L10n.t("mtv.action.refresh", "重新扫描"),
                        systemImage: "arrow.clockwise",
                        horizontalPadding: 14,
                        verticalPadding: 6.5,
                        fontSize: 12,
                        smokedDark: !isLight
                    ) {
                        viewModel.refreshCatalog(appState: appState)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 240)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DonbyGlassPalette.cardBackground(for: style))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7)
            )
        } else {
            LazyVGrid(columns: gridColumns, spacing: 18) {
                ForEach(displayed) { item in
                    MTVStageCardView(item: item, viewModel: viewModel)
                }
            }
        }
    }

    // MARK: - Playlists & Queue Summary

    private func playlistAndQueueSummarySection(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.t("mtv.section.playlistsQueue", "我的歌单与待播队列"))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                Spacer()
                Button {
                    viewModel.showPlaylistsSheet = true
                } label: {
                    Text(L10n.t("mtv.action.manageAll", "管理全部"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(appState.accentColor)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 14) {
                summaryTile(
                    icon: "list.bullet.indent",
                    title: L10n.t("mtv.queue.title", "待播队列"),
                    subtitle: L10n.f("mtv.queue.count", "%ld 首待播放", viewModel.upNextQueue.count),
                    style: style
                ) {
                    viewModel.showPlaylistsSheet = true
                }

                summaryTile(
                    icon: "music.note.list",
                    title: L10n.t("mtv.playlists.title", "自定义歌单"),
                    subtitle: L10n.f("mtv.playlists.count", "%ld 个歌单", viewModel.customPlaylists.count),
                    style: style
                ) {
                    viewModel.showPlaylistsSheet = true
                }

                Spacer(minLength: 0)
            }
        }
    }

    private func summaryTile(
        icon: String,
        title: String,
        subtitle: String,
        style: DonbySurfaceStyle,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(appState.accentColor)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(appState.accentColor.opacity(0.14)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
            }
            .padding(14)
            .frame(maxWidth: 280)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DonbyGlassPalette.cardBackground(for: style))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 16:9 Stage Card

struct MTVStageCardView: View {
    @EnvironmentObject private var appState: AppState
    let item: MTVMediaItem
    @ObservedObject var viewModel: MTVViewModel
    @State private var isHovered: Bool = false

    var body: some View {
        let style = appState.surfaceStyle

        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DonbyGlassPalette.cardBackground(for: style))
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)

                if let url = item.backdropURL ?? item.artworkURL, !url.isEmpty {
                    MediaArtworkView(
                        server: nil,
                        item: EmbyItem(id: "mtv-card-\(item.id)", name: item.title, uhdPosterURL: url, uhdBackdropURL: url),
                        kind: .backdrop,
                        maxWidth: 720
                    )
                    .aspectRatio(16.0 / 9.0, contentMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    ZStack {
                        LinearGradient(
                            colors: [appState.accentColor.opacity(0.28), Color.black.opacity(0.55)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Image(systemName: item.contentKind.systemImage)
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                // Bottom scrim + badges
                HStack(spacing: 6) {
                    badgePill(item.sourceName)
                    if let q = item.qualityBadge, !q.isEmpty {
                        badgePill(q)
                    } else if let c = item.codecBadge, !c.isEmpty {
                        badgePill(c)
                    }
                    Spacer()
                    if let duration = item.durationSeconds, duration > 0 {
                        badgePill(MTVFormatters.formatDuration(duration))
                    }
                }
                .padding(8)
                .background(
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.68)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                )

                if isHovered {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.32))
                        HStack(spacing: 12) {
                            Button {
                                viewModel.playItem(item, appState: appState)
                            } label: {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(appState.accentTextColor)
                                    .frame(width: 42, height: 42)
                                    .background(Circle().fill(appState.accentColor))
                            }
                            .buttonStyle(.plain)

                            Button {
                                viewModel.enqueueItem(item)
                                appState.showToast(L10n.f("mtv.toast.enqueued", "已加入待播：%@", item.title), icon: "text.badge.plus")
                            } label: {
                                Image(systemName: "text.badge.plus")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .background(Circle().fill(Color.black.opacity(0.55)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .transition(.opacity)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onTapGesture {
                viewModel.playItem(item, appState: appState)
            }
            .onHover { hovered in
                withAnimation(.easeOut(duration: 0.14)) {
                    isHovered = hovered
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(item.artist.isEmpty ? L10n.t("mtv.artist.unmatched", "待识别艺人") : item.artist)
                        .font(.system(size: 11.5))
                        .foregroundStyle(
                            item.artist.isEmpty
                                ? DonbyGlassPalette.secondaryText(for: style).opacity(0.65)
                                : DonbyGlassPalette.secondaryText(for: style)
                        )
                        .lineLimit(1)
                    if !item.chapters.isEmpty {
                        Text(L10n.f("mtv.card.chapters", "%ld 章节", item.chapters.count))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(appState.accentColor)
                    }
                }
            }
            .padding(.horizontal, 2)
        }
        .contextMenu {
            Button {
                viewModel.playItem(item, appState: appState)
            } label: {
                Label(L10n.t("mtv.action.playNow", "立即播放"), systemImage: "play.fill")
            }
            Button {
                viewModel.enqueueNext(item)
            } label: {
                Label(L10n.t("mtv.action.playNext", "下一首播放"), systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button {
                viewModel.enqueueItem(item)
            } label: {
                Label(L10n.t("mtv.action.enqueue", "加入待播队列"), systemImage: "text.badge.plus")
            }
            Divider()
            Button {
                viewModel.editingMetadataItem = item
            } label: {
                Label(L10n.t("mtv.action.editMetadataFull", "编辑艺人 / 元数据..."), systemImage: "pencil")
            }
            if !viewModel.customPlaylists.isEmpty {
                Menu(L10n.t("mtv.action.addToPlaylist", "添加到歌单")) {
                    ForEach(viewModel.customPlaylists) { pl in
                        Button(pl.name) {
                            viewModel.addItem(item, toPlaylist: pl.id)
                        }
                    }
                }
            }
        }
    }

    private func badgePill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.black.opacity(0.62)))
            .lineLimit(1)
    }
}
