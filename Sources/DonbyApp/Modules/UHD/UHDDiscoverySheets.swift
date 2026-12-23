#if canImport(DonbyUHDModule)
import SwiftUI
import DonbyCore
import DonbyNetwork
import DonbyUHDModule

// MARK: - Anime Calendar Sheet

public struct UHDAnimeCalendarSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    public let server: EmbyServerConfig

    @State private var mode: UHDLibraryMode
    @State private var days: [UHDAnimeCalendarDay] = (1...7).map { UHDAnimeCalendarDay(weekday: $0, total: 0) }
    @State private var selectedWeekday: Int = UHDAnimeCalendarDay.todayShanghaiWeekday()
    @State private var entries: [UHDAnimeCalendarEntry] = []
    @State private var isLoading: Bool = false
    @State private var errorMessage: String? = nil

    public init(server: EmbyServerConfig, initialMode: UHDLibraryMode = .anime) {
        self.server = server
        self._mode = State(initialValue: initialMode)
    }

    public var body: some View {
        let todayWD = UHDAnimeCalendarDay.todayShanghaiWeekday()
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(mode.calendarTitle)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Spacer()
                HStack(spacing: 4) {
                    ForEach(UHDLibraryMode.allCases) { targetMode in
                        let isSelected = (mode == targetMode)
                        Button {
                            guard mode != targetMode else { return }
                            mode = targetMode
                        } label: {
                            HStack(spacing: 5) {
                                UHDLibraryModeIcon(
                                    mode: targetMode,
                                    size: 12.5,
                                    color: isSelected ? appState.accentTextColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode)
                                )
                                Text(targetMode.displayTitle)
                                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            }
                            .foregroundStyle(isSelected ? appState.accentTextColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .frame(minHeight: 24)
                            .background(
                                Capsule().fill(isSelected ? appState.accentColor : Color.clear)
                            )
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(
                    Capsule().fill(DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
                )
                .overlay(
                    Capsule().strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6)
                )

                ToolbarVectorButton(tooltip: L10n.t("uhd.common.close", "关闭"), action: { dismiss() }) { hovered in
                    let col = appState.isLightMode ? (hovered ? Color.black : Color(white: 0.35)) : (hovered ? .white : Color(white: 0.72))
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(col)
                }
            }

            HStack(spacing: 6) {
                ForEach(days) { day in
                    let isSelected = (day.weekday == selectedWeekday)
                    let isToday = (day.weekday == todayWD)
                    Button {
                        selectedWeekday = day.weekday
                    } label: {
                        VStack(spacing: 2) {
                            Text(isToday ? L10n.f("uhd.schedule.today_suffix", "%@·今", String(describing: day.shortTitle)) : day.shortTitle)
                                .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                            Text("\(day.total)")
                                .font(.system(size: 10, design: .monospaced))
                                .opacity(0.75)
                        }
                        .foregroundStyle(isSelected ? appState.accentTextColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected ? appState.accentColor : DonbyGlassPalette.cardBackground(for: appState.surfaceStyle))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isSelected ? appState.accentColor : DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(.vertical, 8)
            } else if isLoading && entries.isEmpty {
                VStack { Spacer(); ProgressView(); Spacer() }
                    .frame(maxWidth: .infinity, minHeight: 340)
            } else if entries.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "calendar")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    Text(L10n.t("uhd.schedule.empty", "当天暂无排期"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    Spacer()
                }
                .frame(maxWidth: .infinity, minHeight: 340)
            } else {
                ScrollView(showsIndicators: false) {
                    DonbyDownloadStatusObserver(store: appState.downloadStatusStore) { statusIndex in
                        let appearance = appState.cardAppearance(downloadStatusIndex: statusIndex)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 146, maximum: 165), spacing: 14)], alignment: .leading, spacing: 16) {
                            ForEach(entries) { entry in
                                ZStack(alignment: .topTrailing) {
                                    PosterCardView(
                                        item: entry.item,
                                        width: 148,
                                        appearance: appearance,
                                        onSelect: {
                                            dismiss()
                                            appState.openDetail(for: entry.item, serverId: server.id)
                                        },
                                        onPlay: {
                                            let targetServer = server
                                            dismiss()
                                            Task { await appState.startPlayback(item: entry.item, serverOverride: targetServer) }
                                        }
                                    )
                                    .equatable()

                                    Text(entry.schedule.badgeText)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2.5)
                                        .background(Color.black.opacity(0.72))
                                        .clipShape(Capsule())
                                        .padding(6)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .frame(minHeight: 360, maxHeight: 480)
            }
        }
        .padding(22)
        .frame(width: 780)
        .background(DonbyWindowBackdrop(style: appState.surfaceStyle, role: .sheet))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.8)
        )
        .task(id: mode) {
            if let fetchedDays = try? await UHDStreamClient.shared.fetchAnimeCalendarDays(server: server, mode: mode), !fetchedDays.isEmpty {
                days = fetchedDays
            } else {
                days = (1...7).map { UHDAnimeCalendarDay(weekday: $0, total: 0) }
            }
        }
        .task(id: "\(mode.rawValue)-\(selectedWeekday)") {
            isLoading = true
            errorMessage = nil
            defer { isLoading = false }
            do {
                let fetched = try await UHDStreamClient.shared.fetchAnimeCalendarItems(server: server, weekday: selectedWeekday, mode: mode)
                guard !Task.isCancelled else { return }
                entries = fetched
            } catch is CancellationError {
                return
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                return
            } catch {
                errorMessage = L10n.f("uhd.common.load_failed", "加载失败: %@", error.localizedDescription)
            }
        }
    }
}

// MARK: - Favorites Browser Sheet

public struct UHDFavoritesSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    public let server: EmbyServerConfig

    private enum FavTab: String, CaseIterable, Identifiable {
        case movie = "电影"
        case tv = "剧集"
        case person = "人物"
        var id: String { rawValue }
        var displayTitle: String {
            switch self {
            case .movie: return L10n.t("uhd.favorites.tab.movie", "电影")
            case .tv: return L10n.t("uhd.favorites.tab.tv", "剧集")
            case .person: return L10n.t("uhd.favorites.tab.person", "人物")
            }
        }
        var apiType: String {
            switch self {
            case .movie: return "movie"
            case .tv: return "tv"
            case .person: return "person"
            }
        }
    }

    @State private var tab: FavTab = .movie
    @State private var mediaItems: [EmbyItem] = []
    @State private var persons: [UHDPersonDetail] = []
    @State private var totalCount: Int = 0
    @State private var nextCursor: String? = nil
    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var loadGeneration: UInt64 = 0

    public init(server: EmbyServerConfig) {
        self.server = server
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    Text(L10n.t("uhd.favorites.title", "我的收藏"))
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    if totalCount > 0 {
                        Text("\(totalCount)")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                }
                Spacer()
                DonbySegmentedControl(
                    options: FavTab.allCases,
                    selection: $tab,
                    isLightMode: appState.isLightMode,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    fontSize: 12,
                    horizontalPadding: 13,
                    verticalPadding: 5,
                    title: { $0.displayTitle }
                )

                ToolbarVectorButton(tooltip: L10n.t("uhd.common.close", "关闭"), action: { dismiss() }) { hovered in
                    let col = appState.isLightMode ? (hovered ? Color.black : Color(white: 0.35)) : (hovered ? .white : Color(white: 0.72))
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(col)
                }
            }

            Divider().opacity(appState.isLightMode ? 0.30 : 0.12)

            if isLoading && mediaItems.isEmpty && persons.isEmpty {
                VStack { Spacer(); ProgressView(); Spacer() }
                    .frame(maxWidth: .infinity, minHeight: 360)
            } else if tab == .person {
                if persons.isEmpty {
                    emptyPlaceholder(L10n.t("uhd.favorites.empty_person", "暂无收藏人物"))
                } else {
                    ScrollView(showsIndicators: false) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 105, maximum: 125), spacing: 16)], alignment: .leading, spacing: 16) {
                            ForEach(persons) { p in
                                let embyPerson = EmbyPerson(id: p.id, name: p.name, role: nil, type: "Actor", primaryImageTag: nil, uhdImageURL: p.imageURL)
                                Button {
                                    dismiss()
                                    appState.openPerson(embyPerson, sourceServer: server)
                                } label: {
                                    VStack(spacing: 7) {
                                        PersonAvatarView(server: server, person: embyPerson, fallbackServers: appState.loggedInServers, width: 88, height: 112, accentColor: appState.accentColor)
                                        Text(p.name)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                                            .lineLimit(1)
                                    }
                                    .frame(width: 100)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                        loadMoreFooter
                    }
                    .frame(minHeight: 360, maxHeight: 470)
                }
            } else {
                if mediaItems.isEmpty {
                    emptyPlaceholder(L10n.f("uhd.favorites.empty_generic", "暂无收藏%@", tab.displayTitle))
                } else {
                    ScrollView(showsIndicators: false) {
                        DonbyDownloadStatusObserver(store: appState.downloadStatusStore) { statusIndex in
                            let appearance = appState.cardAppearance(downloadStatusIndex: statusIndex)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 146, maximum: 165), spacing: 14)], alignment: .leading, spacing: 16) {
                                ForEach(mediaItems) { item in
                                    PosterCardView(
                                        item: item,
                                        width: 148,
                                        appearance: appearance,
                                        onSelect: {
                                            dismiss()
                                            appState.openDetail(for: item, serverId: server.id)
                                        },
                                        onPlay: {
                                            let targetServer = server
                                            dismiss()
                                            Task { await appState.startPlayback(item: item, serverOverride: targetServer) }
                                        }
                                    )
                                    .equatable()
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        loadMoreFooter
                    }
                    .frame(minHeight: 360, maxHeight: 470)
                }
            }
        }
        .padding(22)
        .frame(width: 780)
        .background(DonbyWindowBackdrop(style: appState.surfaceStyle, role: .sheet))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.8)
        )
        .task(id: tab) {
            await loadPage(reset: true)
        }
    }

    @ViewBuilder
    private var loadMoreFooter: some View {
        if let nextCursor, !nextCursor.isEmpty {
            HStack {
                Spacer()
                Button {
                    Task { await loadPage(reset: false) }
                } label: {
                    HStack(spacing: 6) {
                        if isLoadingMore { ProgressView().controlSize(.small) }
                        Text(L10n.t("uhd.common.load_more", "加载更多"))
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
            .padding(.top, 10)
        }
    }

    private func emptyPlaceholder(_ msg: String) -> some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "heart")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            Text(msg)
                .font(.system(size: 13))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 340)
    }

    private func loadPage(reset: Bool) async {
        let gen: UInt64
        let cursorSnapshot: String?
        if reset {
            loadGeneration &+= 1
            gen = loadGeneration
            cursorSnapshot = nil
            isLoading = true
            isLoadingMore = false
            nextCursor = nil
        } else {
            guard !isLoadingMore, let currentCursor = nextCursor, !currentCursor.isEmpty else { return }
            gen = loadGeneration
            cursorSnapshot = currentCursor
            isLoadingMore = true
        }
        defer {
            if gen == loadGeneration {
                isLoading = false
                isLoadingMore = false
            }
        }
        if tab == .person {
            if let res = try? await UHDStreamClient.shared.fetchFavoritePersons(server: server, limit: 40, cursor: cursorSnapshot) {
                guard gen == loadGeneration, !Task.isCancelled else { return }
                if reset { persons = res.items } else { persons.append(contentsOf: res.items) }
                totalCount = res.total
                nextCursor = res.nextCursor
                let mapped = res.items.map {
                    EmbyPerson(id: $0.id, name: $0.name, role: nil, type: "Actor", primaryImageTag: nil, uhdImageURL: $0.imageURL)
                }
                Task.detached(priority: .utility) {
                    await PersonAvatarIndex.shared.record(people: mapped, server: server)
                }
            }
        } else {
            if let res = try? await UHDStreamClient.shared.fetchFavorites(server: server, type: tab.apiType, limit: 36, cursor: cursorSnapshot) {
                guard gen == loadGeneration, !Task.isCancelled else { return }
                if reset { mediaItems = res.items } else { mediaItems.append(contentsOf: res.items) }
                totalCount = res.total
                nextCursor = res.nextCursor
            }
        }
    }
}
#endif
