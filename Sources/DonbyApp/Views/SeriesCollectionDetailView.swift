import SwiftUI
import DonbyCore
import DonbyNetwork

public struct SeriesCollectionDetailView: View {
    struct IndexedSeriesPart: Identifiable {
        let orderIndex: Int
        let part: SeriesCollectionPart
        var id: String { part.id }
    }

    public let initialItem: EmbyItem
    @EnvironmentObject var appState: AppState

    @State var observedDownloadIndex: DonbyDownloadStatusIndex = DonbyDownloadManager.shared.statusIndex
    @State var collection: SeriesCollectionInfo?
    @State var isLoading: Bool = false
    @State var loadError: String? = nil
    @State var isOverviewExpanded: Bool = false
    @State var refreshToken: Int = 0

    @MainActor
    public init(initialItem: EmbyItem) {
        self.initialItem = initialItem
        let cached = AppState.sharedInstance?.cachedSeriesCollection(forItemId: initialItem.id)
        self._collection = State(initialValue: cached)
    }

    var effectiveServer: EmbyServerConfig? {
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

    var indexedParts: [IndexedSeriesPart] {
        guard let parts = collection?.parts else { return [] }
        return parts.enumerated().map { IndexedSeriesPart(orderIndex: $0.offset + 1, part: $0.element) }
    }

    var shouldShowContinueWatching: Bool {
        guard let c = collection, let nextPart = c.nextPlayablePart else { return false }
        if (nextPart.matchedItem?.progressFraction ?? 0) > 0.01 { return true }
        return c.playedCount > 0 && c.playedCount < c.availableCount
    }

    public var body: some View {
        let style = appState.surfaceStyle
        let canvasCol = DonbyGlassPalette.canvas(for: style)
        let artwork = heroArtworkResolution

        return GeometryReader { viewportGeo in
            let heroHeight = min(
                max(440, min(viewportGeo.size.width * 0.42, viewportGeo.size.height * 0.64)),
                680
            )

            ZStack(alignment: .top) {
                canvasCol
                    .ignoresSafeArea(.container, edges: .top)

                if !style.isFrosted {
                    HeroTopEdgeBackdropView(
                        server: artwork.server,
                        item: artwork.item,
                        viewportAspect: viewportGeo.size.width / max(1, heroHeight)
                    )
                    .frame(width: viewportGeo.size.width, height: 240)
                    .allowsHitTesting(false)
                }

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        heroHeaderSection(
                            heroHeight: heroHeight,
                            artworkItem: artwork.item,
                            artworkServer: artwork.server,
                            canvasCol: canvasCol
                        )

                        contentSection
                            .padding(.top, 10)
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

    // MARK: - Parts Grid

    @ViewBuilder
    private var contentSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isLoading && collection == nil {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.t("collection.label.001", "正在加载合集影片..."))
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
                        Text(L10n.t("collection.label.002", "合集加载失败"))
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
                        Text(L10n.t("common.retry", "重试"))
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
                        .fill(DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.75)
                )
                .padding(.horizontal, 28)
            } else if let c = collection {
                if c.parts.isEmpty {
                    emptyStateView(message: L10n.t("collection.message.003", "该合集暂无影片"))
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 148, maximum: 172), spacing: 18)],
                        alignment: .leading,
                        spacing: 22
                    ) {
                        ForEach(indexedParts) { indexed in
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
                            Label(L10n.f("collection.label.004", "在 %@ 中打开", "\(alt.serverName)"), systemImage: "server.rack")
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
            appState.showToast(L10n.f("collection.toast.005", "当前已登录服务器未收录《%@》", "\(part.displayTitle)"), icon: "film")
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
                        }
                        .padding(7)
                        Spacer()
                        HStack(alignment: .bottom, spacing: 4) {
                            Spacer()
                            smokedGlassPill(L10n.t("collection.text.006", "未收录"), weight: .semibold, fillOpacity: 0.64)
                        }
                        .padding(7)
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

                    Text(part.displayYear.map(String.init) ?? L10n.t("collection.text.007", "电影"))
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
            loadError = L10n.t("collection.text.008", "未能获取该合集的影片列表")
        }
    }
}
