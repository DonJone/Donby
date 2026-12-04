import SwiftUI
import DonbyCore
import DonbyNetwork

public struct SeriesCollectionDetailView: View {
    private enum SeriesPartFilter: String, CaseIterable, Hashable {
        case all
        case available
        case unwatched
    }

    private struct IndexedSeriesPart: Identifiable {
        let orderIndex: Int
        let part: SeriesCollectionPart
        var id: String { part.id }
    }

    public let initialItem: EmbyItem
    @EnvironmentObject private var appState: AppState

    @State private var observedDownloadIndex: DonbyDownloadStatusIndex = DonbyDownloadManager.shared.statusIndex
    @State private var collection: SeriesCollectionInfo?
    @State private var isLoading: Bool = false
    @State private var loadError: String? = nil
    @State private var selectedFilter: SeriesPartFilter = .all
    @State private var isOverviewExpanded: Bool = false
    @State private var refreshToken: Int = 0

    @MainActor
    public init(initialItem: EmbyItem) {
        self.initialItem = initialItem
        let cached = AppState.sharedInstance?.cachedSeriesCollection(forItemId: initialItem.id)
        self._collection = State(initialValue: cached)
    }

    private var effectiveServer: EmbyServerConfig? {
        appState.resolvedDetailServer(for: initialItem)
    }

    private var heroArtworkResolution: (item: EmbyItem, server: EmbyServerConfig?) {
        if let box = collection?.boxSetItem {
            let boxHasBackdrop = !(box.backdropImageTags?.isEmpty ?? true)
                || !(box.parentBackdropImageTags?.isEmpty ?? true)
                || !(box.uhdBackdropURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if boxHasBackdrop {
                let srv = (box.uhdBackdropURL?.isEmpty == false) ? nil : effectiveServer
                return (box, srv)
            }
            if let c = collection, let url = c.backdropURL, !url.isEmpty {
                return (c.makeSyntheticBoxSetItem(), nil)
            }
            return (box, effectiveServer)
        }
        if let c = collection {
            let synthetic = c.makeSyntheticBoxSetItem()
            if let url = synthetic.uhdBackdropURL, !url.isEmpty {
                return (synthetic, nil)
            }
            if let firstAvailable = c.parts.first(where: { $0.matchedItem != nil }),
               let matched = firstAvailable.matchedItem {
                let owning = appState.servers.first(where: { $0.id == firstAvailable.matchedServerId }) ?? effectiveServer
                return (matched, owning)
            }
            return (synthetic, effectiveServer)
        }
        let srv = (initialItem.id.hasPrefix("tmdb:") || (initialItem.uhdBackdropURL?.isEmpty == false))
            ? nil
            : effectiveServer
        return (initialItem, srv)
    }

    private var displayTitle: String {
        let name = collection?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? initialItem.name : name
    }

    private var displayOverview: String {
        let raw = collection?.overview ?? initialItem.overview ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var sourceCaption: String {
        switch collection?.source {
        case .hybrid:
            return "Emby 合集 · TMDB 系列"
        case .embyBoxSet:
            return "Emby 合集"
        case .tmdbCollection:
            return "TMDB 系列"
        case nil:
            return "系列合集"
        }
    }

    private var indexedParts: [IndexedSeriesPart] {
        guard let parts = collection?.parts else { return [] }
        return parts.enumerated().map { IndexedSeriesPart(orderIndex: $0.offset + 1, part: $0.element) }
    }

    private var filteredParts: [IndexedSeriesPart] {
        switch selectedFilter {
        case .all:
            return indexedParts
        case .available:
            return indexedParts.filter { $0.part.isAvailable }
        case .unwatched:
            return indexedParts.filter { $0.part.isAvailable && !$0.part.isPlayed }
        }
    }

    private var unwatchedAvailableCount: Int {
        collection?.parts.filter { $0.isAvailable && !$0.isPlayed }.count ?? 0
    }

    private func filterTitle(for filter: SeriesPartFilter) -> String {
        let total = collection?.totalCount ?? 0
        let available = collection?.availableCount ?? 0
        let unwatched = unwatchedAvailableCount
        switch filter {
        case .all:
            return "全部 (\(total))"
        case .available:
            return "已收录 (\(available))"
        case .unwatched:
            return "未观看 (\(unwatched))"
        }
    }

    private var shouldShowContinueWatching: Bool {
        guard let c = collection, let nextPart = c.nextPlayablePart else { return false }
        if (nextPart.matchedItem?.progressFraction ?? 0) > 0.01 { return true }
        return c.playedCount > 0 && c.playedCount < c.availableCount
    }

    public var body: some View {
        let canvasCol = DonbyGlassPalette.canvas(isLight: appState.isLightMode)
        let artwork = heroArtworkResolution

        return GeometryReader { viewportGeo in
            let heroHeight = min(
                max(360, min(viewportGeo.size.width * 0.36, viewportGeo.size.height * 0.52)),
                540
            )

            ZStack(alignment: .top) {
                canvasCol
                    .ignoresSafeArea(.container, edges: .top)

                HeroTopEdgeBackdropView(
                    server: artwork.server,
                    item: artwork.item,
                    viewportAspect: viewportGeo.size.width / max(1, heroHeight)
                )
                .frame(width: viewportGeo.size.width, height: 240)
                .allowsHitTesting(false)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        heroHeaderSection(
                            heroHeight: heroHeight,
                            artworkItem: artwork.item,
                            artworkServer: artwork.server,
                            canvasCol: canvasCol
                        )

                        contentSection
                            .padding(.top, 20)
                            .padding(.bottom, 48)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(canvasCol)
                    }
                    .background(DetailScrollViewTopInsetFix())
                }
                .scrollContentBackground(.hidden)
                .ignoresSafeArea(.container, edges: .top)

                floatingTopNavBar
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            if collection == nil, let cached = appState.cachedSeriesCollection(forItemId: initialItem.id) {
                collection = cached
            }
            let currentIndex = DonbyDownloadManager.shared.statusIndex
            if observedDownloadIndex != currentIndex {
                observedDownloadIndex = currentIndex
            }
        }
        .onReceive(DonbyDownloadManager.shared.$statusIndex) { nextIndex in
            if observedDownloadIndex != nextIndex {
                observedDownloadIndex = nextIndex
            }
        }
        .task(id: "\(initialItem.id)|\(refreshToken)") {
            await loadCollectionData()
        }
    }

    // MARK: - Hero Header

    private func heroHeaderSection(heroHeight: CGFloat, artworkItem: EmbyItem, artworkServer: EmbyServerConfig?, canvasCol: Color) -> some View {
        let light = appState.isLightMode
        return ZStack(alignment: .bottomLeading) {
            MediaArtworkView(server: artworkServer, item: artworkItem, kind: .backdrop, maxWidth: 3840, alignment: .top)
                .frame(maxWidth: .infinity)
                .frame(height: heroHeight)
                .clipped()

            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: 0.42),
                    .init(color: canvasCol.opacity(light ? 0.34 : 0.28), location: light ? 0.60 : 0.58),
                    .init(color: canvasCol.opacity(light ? 0.80 : 0.76), location: light ? 0.78 : 0.76),
                    .init(color: canvasCol.opacity(0.96), location: light ? 0.91 : 0.90),
                    .init(color: canvasCol, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: heroHeight)
            .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 12) {
                Spacer(minLength: 68)

                Text(sourceCaption)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: light))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule(style: .continuous).fill(light ? Color.black.opacity(0.06) : Color.white.opacity(0.10)))
                    .overlay(Capsule(style: .continuous).strokeBorder(DonbyGlassPalette.separator(isLight: light), lineWidth: 0.6))

                Text(displayTitle)
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: light))
                    .lineLimit(2)

                if let c = collection {
                    HStack(spacing: 14) {
                        Text("共 \(c.totalCount) 部 · 已收录 \(c.availableCount) 部 · 已观看 \(c.playedCount) 部")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: light))
                        if c.availableCount > 0 { seriesProgressBar(fraction: c.progressFraction) }
                    }
                }

                if !displayOverview.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(displayOverview)
                            .font(.system(size: 13))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: light))
                            .lineSpacing(3)
                            .lineLimit(isOverviewExpanded ? nil : 3)
                            .frame(maxWidth: 740, alignment: .leading)

                        if displayOverview.count > 110 {
                            Button {
                                withAnimation(.easeOut(duration: 0.16)) { isOverviewExpanded.toggle() }
                            } label: {
                                Text(isOverviewExpanded ? "收起" : "展开")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(appState.lightSurfaceAccentColor)
                                    .padding(.vertical, 2)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                HStack(spacing: 12) {
                    if let nextPart = collection?.nextPlayablePart, let targetItem = nextPart.matchedItem {
                        let targetServer = appState.servers.first(where: { $0.id == nextPart.matchedServerId }) ?? effectiveServer
                        LiquidGlassCapsuleButton(
                            title: shouldShowContinueWatching ? "继续观看" : "开始观看",
                            systemImage: "play.fill",
                            tint: appState.accentColor,
                            textColorOverride: appState.accentTextColor,
                            progressFraction: targetItem.progressFraction
                        ) {
                            Task { await appState.startPlayback(item: targetItem, serverOverride: targetServer) }
                        }
                    }

                    ToolbarVectorButton(tooltip: "刷新合集信息") {
                        refreshToken &+= 1
                    } icon: { _ in
                        RefreshVectorIcon(size: 14, color: DonbyGlassPalette.primaryText(isLight: light), isSpinning: isLoading)
                    }
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 22)
        }
        .frame(minHeight: heroHeight, alignment: .bottomLeading)
    }

    private func seriesProgressBar(fraction: Double) -> some View {
        let clamped = min(1.0, max(0.0, fraction))
        return ZStack(alignment: .leading) {
            Capsule(style: .continuous)
                .fill(appState.isLightMode ? Color.black.opacity(0.10) : Color.white.opacity(0.14))
                .frame(width: 136, height: 4)

            if clamped > 0 {
                Capsule(style: .continuous)
                    .fill(appState.accentColor)
                    .frame(width: max(4, 136 * clamped), height: 4)
            }
        }
    }

    // MARK: - Filter Bar & Parts Grid

    @ViewBuilder
    private var contentSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            if isLoading && collection == nil {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在加载合集影片...")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
                .padding(.horizontal, 28)
                .padding(.top, 12)
            } else if let err = loadError, collection == nil {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("合集加载失败")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Text(err)
                            .font(.system(size: 12))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                    Spacer()
                    Button {
                        refreshToken &+= 1
                    } label: {
                        Text("重试")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(appState.accentTextColor)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule(style: .continuous).fill(appState.accentColor))
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.75)
                )
                .padding(.horizontal, 28)
            } else if let c = collection {
                HStack(alignment: .center, spacing: 12) {
                    DonbySegmentedControl(
                        options: SeriesPartFilter.allCases,
                        selection: $selectedFilter,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor,
                        title: filterTitle(for:)
                    )

                    Spacer()

                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 28)

                if c.parts.isEmpty {
                    emptyStateView(message: "该合集暂无影片")
                } else if filteredParts.isEmpty {
                    emptyStateView(message: selectedFilter == .unwatched ? "已收录影片均已观看" : "当前筛选下暂无影片")
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 148, maximum: 172), spacing: 18)],
                        alignment: .leading,
                        spacing: 22
                    ) {
                        ForEach(filteredParts) { indexed in
                            partCard(indexed: indexed)
                        }
                    }
                    .padding(.horizontal, 28)
                }
            }
        }
    }

    @ViewBuilder
    private func partCard(indexed: IndexedSeriesPart) -> some View {
        let part = indexed.part
        if let matchedItem = part.matchedItem {
            let owningServer = appState.servers.first(where: { $0.id == part.matchedServerId }) ?? effectiveServer
            let showCrossServerBadge = part.matchedServerId != nil
                && part.matchedServerId != effectiveServer?.id
                && !(part.matchedServerName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

            VStack(alignment: .leading, spacing: 5) {
                ZStack(alignment: .topLeading) {
                    PosterCardView(
                        item: matchedItem,
                        width: 152,
                        appearance: appState.cardAppearance(
                            for: owningServer,
                            downloadStatusIndex: observedDownloadIndex
                        ),
                        onSelect: {
                            appState.openDetail(for: matchedItem, serverId: part.matchedServerId ?? owningServer?.id)
                        }
                    )

                    orderIndexPill(indexed.orderIndex)
                        .padding(7)
                        .allowsHitTesting(false)
                }

                if showCrossServerBadge, let serverName = part.matchedServerName {
                    smokedGlassPill(serverName, weight: .medium, fillOpacity: appState.isLightMode ? 0.62 : 0.54)
                        .lineLimit(1)
                }
            }
            .frame(width: 152, alignment: .leading)
            .contextMenu {
                if !part.alternateMatches.isEmpty {
                    ForEach(part.alternateMatches) { alt in
                        Button {
                            appState.openDetail(for: alt.item, serverId: alt.serverId)
                        } label: {
                            Label("在 \(alt.serverName) 中打开", systemImage: "server.rack")
                        }
                    }
                }
            }
        } else {
            unavailablePartCard(orderIndex: indexed.orderIndex, part: part)
        }
    }

    private func unavailablePartCard(orderIndex: Int, part: SeriesCollectionPart) -> some View {
        let syntheticItem = EmbyItem(
            id: "tmdb-movie-\(part.tmdbId ?? orderIndex)",
            name: part.displayTitle,
            type: "Movie",
            productionYear: part.displayYear,
            uhdPosterURL: part.posterURL
        )

        return Button {
            appState.showToast("当前已登录服务器未收录《\(part.displayTitle)》", icon: "film")
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(appState.isLightMode ? Color.black.opacity(0.06) : Color.white.opacity(0.06))

                    MediaArtworkView(server: nil, item: syntheticItem, kind: .primary, maxWidth: 420)
                        .frame(width: 152, height: 228)
                        .opacity(0.56)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                    VStack {
                        HStack(alignment: .top, spacing: 4) {
                            orderIndexPill(orderIndex)
                            Spacer()
                            smokedGlassPill("未收录", weight: .semibold, fillOpacity: 0.64)
                        }
                        .padding(7)
                        Spacer()
                    }
                }
                .frame(width: 152, height: 228)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.75)
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(part.displayTitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .lineLimit(1)

                    Text(part.displayYear.map(String.init) ?? "电影")
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .lineLimit(1)
                }
                .frame(width: 152, alignment: .leading)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func orderIndexPill(_ index: Int) -> some View {
        smokedGlassPill("#\(index)", weight: .bold, design: .rounded, fillOpacity: 0.62, horizontalPadding: 6.5)
    }

    private func smokedGlassPill(
        _ text: String,
        weight: Font.Weight = .semibold,
        design: Font.Design = .default,
        fillOpacity: Double = 0.62,
        horizontalPadding: CGFloat = 7
    ) -> some View {
        Text(text)
            .font(.system(size: 10, weight: weight, design: design))
            .foregroundStyle(Color.white.opacity(0.94))
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 2.5)
            .background(Capsule(style: .continuous).fill(Color.black.opacity(fillOpacity)))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
    }

    private func emptyStateView(message: String) -> some View {
        Text(message)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
    }

    // MARK: - Pinned Floating Top Nav Bar

    private var floatingTopNavBar: some View {
        HStack(spacing: 10) {
            if appState.isSidebarCollapsed {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        appState.isSidebarCollapsed = false
                    }
                } label: {
                    DonbyToolbarCircleView(systemName: "sidebar.left")
                }
                .buttonStyle(.plain)
                .focusable(false)
                .padding(.leading, appState.collapsedSidebarLeadingPadding)
            }

            HStack(spacing: 0) {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        appState.popDetail()
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(appState.isLightMode ? Color(red: 0.12, green: 0.12, blue: 0.14) : .white)
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Rectangle()
                    .fill(appState.isLightMode ? Color.black.opacity(0.10) : Color.white.opacity(0.14))
                    .frame(width: 0.75, height: 14)

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        appState.popToRootDetail()
                    }
                } label: {
                    Image(systemName: "house")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(appState.isLightMode ? Color(red: 0.12, green: 0.12, blue: 0.14) : .white)
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .clipShape(Capsule(style: .continuous))
            .donbyLiquidGlassCapsule()

            Spacer()
        }
        .padding(.horizontal, 28)
        .padding(.top, 16)
    }

    // MARK: - Data Loading

    private func loadCollectionData() async {
        let server = effectiveServer
        if collection == nil, let cached = appState.cachedSeriesCollection(forItemId: initialItem.id) {
            collection = cached
        }

        let isSyntheticTMDB = initialItem.id.hasPrefix("tmdb:")
        if isSyntheticTMDB && collection != nil && refreshToken == 0 {
            return
        }

        isLoading = true
        loadError = nil
        defer { isLoading = false }

        let allServers = appState.loggedInServers
        let resolved: SeriesCollectionInfo?

        if let existing = collection,
           existing.tmdbCollectionId != nil,
           let seedPart = existing.parts.first(where: { $0.matchedItem != nil }),
           let seedItem = seedPart.matchedItem {
            let seedServer = appState.servers.first(where: { $0.id == seedPart.matchedServerId }) ?? server
            resolved = await TMDBCollectionService.shared.resolveCollectionForItem(
                item: seedItem,
                server: seedServer,
                allLoggedInServers: allServers
            )
        } else if !isSyntheticTMDB {
            resolved = await TMDBCollectionService.shared.resolveCollectionForItem(
                item: initialItem,
                server: server,
                allLoggedInServers: allServers
            )
        } else {
            resolved = collection
        }

        guard !Task.isCancelled else { return }

        if let resolved {
            collection = resolved
            appState.storeSeriesCollection(resolved, forItemId: initialItem.id)
        } else if collection == nil {
            loadError = "未能获取该合集的影片列表"
        }
    }
}
