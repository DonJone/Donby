import SwiftUI
import DonbyCore
import DonbyNetwork

public struct PersonSheetTarget: Identifiable, Sendable {
    public let id: String
    public let person: EmbyPerson
    public let sourceServer: EmbyServerConfig?

    public init(person: EmbyPerson, sourceServer: EmbyServerConfig?) {
        self.person = person
        self.sourceServer = sourceServer
        self.id = "\(sourceServer?.id.uuidString ?? "all"):\(person.id):\(person.name)"
    }
}

/// Native cross-server Person Homepage displaying metadata, biography, favorite state,
/// and filmography aggregated across all logged-in servers (Emby, Jellyfin, and extensions).
public struct PersonDetailSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    public let target: PersonSheetTarget

    @State private var orderedServers: [EmbyServerConfig] = []
    @State private var resultsByServerId: [UUID: PersonServerWorksResult] = [:]
    @State private var loadingMoreServerIds: Set<UUID> = []
    @State private var mediaTypeFilter: String = ""
    @State private var selectedServerFilterKey: String = "all"
    @State private var sortBy: String = "release_date"
    @State private var isLoading: Bool = false
    @State private var completedServerCount: Int = 0
    @State private var loadGeneration: UInt64 = 0
    @State private var isBioExpanded: Bool = false
    @State private var isTogglingFav: Bool = false
    @State private var avatarRefreshToken: Int = 0

    public init(target: PersonSheetTarget) {
        self.target = target
    }

    private var allServerResults: [PersonServerWorksResult] {
        orderedServers.compactMap { resultsByServerId[$0.id] }
    }

    private var nonEmptyServerResults: [PersonServerWorksResult] {
        allServerResults.filter { !$0.items.isEmpty }
    }

    private var displayedServerResults: [PersonServerWorksResult] {
        if selectedServerFilterKey == "all" {
            return nonEmptyServerResults
        }
        return nonEmptyServerResults.filter { $0.server.id.uuidString == selectedServerFilterKey }
    }

    private var totalDisplayedItems: Int {
        displayedServerResults.reduce(0) { $0 + $1.items.count }
    }

    private var hasAnyMore: Bool {
        displayedServerResults.contains { $0.hasMore }
    }

    private var primaryProfile: DonbyPersonProfile? {
        if let srcId = target.sourceServer?.id, let p = resultsByServerId[srcId]?.profile {
            return p
        }
        return allServerResults.compactMap(\.profile).first
    }

    private var mergedTmdbId: String? {
        allServerResults.compactMap { $0.profile?.tmdbId }.first { !$0.isEmpty }
    }

    private var mergedImdbId: String? {
        allServerResults.compactMap { $0.profile?.imdbId }.first { !$0.isEmpty }
    }

    private var mergedOverview: String? {
        allServerResults
            .compactMap { $0.profile?.overview?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private var favoriteTarget: (server: EmbyServerConfig, personId: String, isFavorite: Bool)? {
        if let srcId = target.sourceServer?.id,
           let res = resultsByServerId[srcId],
           let profile = res.profile,
           profile.supportsFavorite,
           let pid = res.resolvedPersonId, !pid.isEmpty {
            return (res.server, pid, profile.isFavorite ?? false)
        }
        for res in allServerResults {
            if let profile = res.profile,
               profile.supportsFavorite,
               let pid = res.resolvedPersonId, !pid.isEmpty {
                return (res.server, pid, profile.isFavorite ?? false)
            }
        }
        return nil
    }

    private var serverFilterOptions: [String] {
        ["all"] + orderedServers.map { $0.id.uuidString }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection

            if let bio = mergedOverview {
                bioSection(bio)
            }

            controlsBar

            Divider().opacity(appState.isLightMode ? 0.30 : 0.12)

            contentSection
        }
        .padding(20)
        .frame(minWidth: 740, minHeight: 560)
        .background(DonbyWindowBackdrop(style: appState.surfaceStyle, role: .sheet))
        .task(id: target.id) {
            await loadAllServers()
        }
        .onChange(of: mediaTypeFilter) { _ in
            Task { await loadAllServers() }
        }
        .onChange(of: sortBy) { _ in
            Task { await loadAllServers() }
        }
    }

    private var headerSection: some View {
        HStack(spacing: 14) {
            PersonAvatarView(
                server: target.sourceServer,
                person: target.person,
                fallbackServers: appState.loggedInServers,
                width: 64,
                height: 84,
                accentColor: appState.accentColor,
                refreshToken: avatarRefreshToken
            )

            VStack(alignment: .leading, spacing: 5) {
                Text(primaryProfile?.name ?? target.person.name)
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

                HStack(spacing: 8) {
                    Text(personMetaSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                    if isLoading && !orderedServers.isEmpty {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
            }

            Spacer()

            if let fav = favoriteTarget {
                Button {
                    guard !isTogglingFav else { return }
                    Task { await toggleFavorite(fav) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: fav.isFavorite ? "heart.fill" : "heart")
                            .foregroundStyle(fav.isFavorite ? appState.accentColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Text(fav.isFavorite ? L10n.t("person.text.002", "已收藏") : L10n.t("person.text.001", "收藏"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .donbyLiquidGlassCapsule()
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            ToolbarVectorButton(tooltip: L10n.t("common.close", "关闭"), action: { dismiss() }) { hovered in
                let col = appState.isLightMode ? (hovered ? Color.black : Color(white: 0.35)) : (hovered ? .white : Color(white: 0.72))
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(col)
            }
        }
    }

    private var personMetaSummary: String {
        var parts: [String] = []
        if let tmdb = mergedTmdbId { parts.append("TMDB \(tmdb)") }
        if let imdb = mergedImdbId { parts.append("IMDb \(imdb)") }
        let matchedServerCount = nonEmptyServerResults.count
        if orderedServers.count > 1 && matchedServerCount > 0 {
            parts.append(L10n.f("person.text.003", "命中 %1$@/%2$@ 个服务器", "\(matchedServerCount)", "\(orderedServers.count)"))
        }
        if isLoading && totalDisplayedItems == 0 {
            parts.append(L10n.t("person.text.004", "正在聚合已登录服务器资源..."))
        } else {
            parts.append(L10n.f("person.text.005", "共 %1$@%2$@ 部作品", "\(totalDisplayedItems)", "\(hasAnyMore ? "+" : "")"))
        }
        return parts.joined(separator: " · ")
    }

    private func bioSection(_ bio: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(bio)
                .font(.system(size: 12))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                .lineLimit(isBioExpanded ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            if bio.count > 110 {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { isBioExpanded.toggle() }
                } label: {
                    Text(isBioExpanded ? L10n.t("person.text.007", "收起简介") : L10n.t("person.text.006", "展开简介"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(appState.accentColor)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var controlsBar: some View {
        HStack(spacing: 10) {
            DonbySegmentedControl(
                options: ["", "movie", "tv"],
                selection: $mediaTypeFilter,
                isLightMode: appState.isLightMode,
                accentColor: appState.accentColor,
                accentTextColor: appState.accentTextColor,
                fontSize: 12,
                horizontalPadding: 12,
                verticalPadding: 5,
                title: { key in
                    switch key {
                    case "movie": return L10n.t("person.text.008", "电影")
                    case "tv": return L10n.t("person.text.009", "剧集")
                    default: return L10n.t("common.all", "全部")
                    }
                }
            )

            Spacer()

            if orderedServers.count > 1 {
                DonbyGlassMenuPicker(
                    options: serverFilterOptions,
                    selection: $selectedServerFilterKey,
                    isLightMode: appState.isLightMode,
                    accentColor: appState.accentColor,
                    width: 168
                ) { key in
                    if key == "all" { return L10n.f("person.text.010", "全部服务器 (%@)", "\(orderedServers.count)") }
                    if let srv = orderedServers.first(where: { $0.id.uuidString == key }) {
                        let count = resultsByServerId[srv.id]?.items.count ?? 0
                        return count > 0 ? "\(srv.sidebarDisplayTitle) (\(count))" : srv.sidebarDisplayTitle
                    }
                    return L10n.t("person.text.011", "全部服务器")
                }
            }

            DonbyGlassMenuPicker(
                options: ["release_date", "rating", "date_added", "title"],
                selection: $sortBy,
                isLightMode: appState.isLightMode,
                accentColor: appState.accentColor,
                width: 132
            ) { key in
                switch key {
                case "rating": return L10n.t("person.text.012", "评分")
                case "date_added": return L10n.t("person.text.013", "最新入库")
                case "title": return L10n.t("person.text.014", "名称")
                default: return L10n.t("person.text.015", "发行日期")
                }
            }
        }
    }

    @ViewBuilder
    private var contentSection: some View {
        if isLoading && displayedServerResults.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                Text(L10n.f("person.label.016", "正在从 %@ 个已登录服务器加载作品...", "\(orderedServers.count)"))
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                Spacer()
            }
            .frame(maxWidth: .infinity, minHeight: 340)
        } else if displayedServerResults.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Text(orderedServers.isEmpty ? L10n.t("person.text.018", "当前没有已登录的服务器") : L10n.t("person.text.017", "暂无相关作品"))
                    .font(.system(size: 13))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                Spacer()
            }
            .frame(maxWidth: .infinity, minHeight: 340)
        } else {
            ScrollView(showsIndicators: false) {
                DonbyDownloadStatusObserver(store: appState.downloadStatusStore) { statusIndex in
                    VStack(alignment: .leading, spacing: 22) {
                        ForEach(displayedServerResults) { group in
                            serverWorksSection(group: group, statusIndex: statusIndex)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .frame(minHeight: 340, maxHeight: 520)
        }
    }

    private func serverWorksSection(
        group: PersonServerWorksResult,
        statusIndex: DonbyDownloadStatusIndex
    ) -> some View {
        let appearance = appState.cardAppearance(for: group.server, downloadStatusIndex: statusIndex)
        let isLoadingMore = loadingMoreServerIds.contains(group.server.id)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: group.server.type == .jellyfin ? "server.rack" : "play.tv")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(appState.accentColor)
                Text(group.server.sidebarDisplayTitle)
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text(L10n.f("person.label.019", "%1$@%2$@ 部", "\(group.items.count)", "\(group.hasMore ? "+" : "")"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(
                            appState.isLightMode
                                ? Color.black.opacity(0.06)
                                : Color.white.opacity(0.08)
                        )
                    )
                Spacer()
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 146, maximum: 165), spacing: 14)],
                alignment: .leading,
                spacing: 16
            ) {
                ForEach(group.items) { item in
                    PosterCardView(
                        item: item,
                        width: 148,
                        appearance: appearance,
                        onSelect: {
                            dismiss()
                            appState.openDetail(for: item, serverId: group.server.id)
                        },
                        onPlay: {
                            let targetServer = group.server
                            dismiss()
                            Task { await appState.startPlayback(item: item, serverOverride: targetServer) }
                        }
                    )
                    .equatable()
                }
            }

            if group.hasMore {
                HStack {
                    Spacer()
                    Button {
                        Task { await loadMore(for: group.server.id) }
                    } label: {
                        HStack(spacing: 6) {
                            if isLoadingMore { ProgressView().controlSize(.small) }
                            Text(L10n.t("person.label.020", "加载更多"))
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .donbyLiquidGlassCapsule()
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoadingMore)
                    Spacer()
                }
                .padding(.top, 2)
            }
        }
    }

    private func loadAllServers() async {
        loadGeneration &+= 1
        let gen = loadGeneration
        let servers = PersonCatalogService.orderedLoggedInServers(
            sourceServer: target.sourceServer,
            allServers: appState.servers
        )
        orderedServers = servers
        if selectedServerFilterKey != "all",
           !servers.contains(where: { $0.id.uuidString == selectedServerFilterKey }) {
            selectedServerFilterKey = "all"
        }
        resultsByServerId.removeAll()
        completedServerCount = 0
        guard !servers.isEmpty else {
            isLoading = false
            return
        }

        isLoading = true
        defer {
            if gen == loadGeneration { isLoading = false }
        }

        let person = target.person
        let sourceServer = target.sourceServer
        let mediaTypeArg = mediaTypeFilter.isEmpty ? nil : mediaTypeFilter
        let currentSortBy = sortBy

        await withTaskGroup(of: PersonServerWorksResult.self) { group in
            for srv in servers {
                group.addTask {
                    await PersonCatalogService.fetchServerWorks(
                        server: srv,
                        person: person,
                        sourceServer: sourceServer,
                        mediaType: mediaTypeArg,
                        sortBy: currentSortBy
                    )
                }
            }
            for await result in group {
                guard gen == loadGeneration else { return }
                resultsByServerId[result.server.id] = result
                completedServerCount += 1
                if let p = result.profile,
                   (p.imageURL?.isEmpty == false || p.primaryImageTag?.isEmpty == false) {
                    avatarRefreshToken += 1
                }
            }
        }
    }

    private func loadMore(for serverId: UUID) async {
        guard !loadingMoreServerIds.contains(serverId),
              let existing = resultsByServerId[serverId],
              existing.hasMore else { return }
        let gen = loadGeneration
        loadingMoreServerIds.insert(serverId)
        defer { loadingMoreServerIds.remove(serverId) }

        let mediaTypeArg = mediaTypeFilter.isEmpty ? nil : mediaTypeFilter
        let updated = await PersonCatalogService.loadMoreWorks(
            for: existing,
            personName: target.person.name,
            mediaType: mediaTypeArg,
            sortBy: sortBy
        )
        guard gen == loadGeneration else { return }
        resultsByServerId[serverId] = updated
    }

    private func toggleFavorite(_ fav: (server: EmbyServerConfig, personId: String, isFavorite: Bool)) async {
        isTogglingFav = true
        defer { isTogglingFav = false }
        let nextFav = !fav.isFavorite
        let ok = await PersonCatalogService.setPersonFavorite(
            server: fav.server,
            personId: fav.personId,
            isFavorite: nextFav
        )
        if ok, var res = resultsByServerId[fav.server.id], var profile = res.profile {
            profile.isFavorite = nextFav
            res = PersonServerWorksResult(
                server: res.server,
                resolvedPersonId: res.resolvedPersonId,
                profile: profile,
                items: res.items,
                totalCount: res.totalCount,
                nextCursor: res.nextCursor,
                nextStartIndex: res.nextStartIndex,
                hasMore: res.hasMore,
                errorMessage: res.errorMessage
            )
            resultsByServerId[fav.server.id] = res
            appState.showToast(
                nextFav ? L10n.f("person.text.022", "已收藏 %@", "\(target.person.name)") : L10n.t("person.text.021", "已取消收藏"),
                icon: nextFav ? "heart.fill" : "heart.slash"
            )
        }
    }
}
