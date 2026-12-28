import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyMTVModule

// MARK: - Local UI Models (Wave 2 Wire Target: DonbyMTVModule.MTVPlaylistStore / MTVExternalSourceStore)

public struct MTVUIPlaylistEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let item: MTVMediaItem
    public let chapterTitle: String?
    public let startSeconds: Double?
    public let endSeconds: Double?
    public let addedAt: Date

    public init(
        id: String = UUID().uuidString,
        item: MTVMediaItem,
        chapterTitle: String? = nil,
        startSeconds: Double? = nil,
        endSeconds: Double? = nil,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.item = item
        self.chapterTitle = chapterTitle
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.addedAt = addedAt
    }

    public var isChapterSlice: Bool {
        startSeconds != nil
    }
}

public struct MTVUIPlaylist: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public var entries: [MTVUIPlaylistEntry]
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        entries: [MTVUIPlaylistEntry] = [],
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.entries = entries
        self.updatedAt = updatedAt
    }
}

/// Non-secret external source draft metadata for UI management before Wave 2 Vault wiring.
/// Secrets (passwords, bearer tokens, API keys) are NEVER persisted here.
public struct MTVExternalSourceDraft: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var kind: MTVSourceKind
    public var name: String
    public var baseURLString: String
    public var username: String
    public var isEnabled: Bool
    public var note: String

    public init(
        id: String = UUID().uuidString,
        kind: MTVSourceKind,
        name: String,
        baseURLString: String,
        username: String = "",
        isEnabled: Bool = true,
        note: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.baseURLString = baseURLString
        self.username = username
        self.isEnabled = isEnabled
        self.note = note
    }
}

// MARK: - MTV View Model

@MainActor
public final class MTVViewModel: ObservableObject {
    public static let shared = MTVViewModel()

    private static let disabledSourcesKey = "donby.module.mtv.disabledSourceIds.v1"
    private static let selectedSingleSourceKey = "donby.module.mtv.selectedSingleSourceId.v1"
    private static let uhdCustomPartitionsKey = "donby.module.mtv.uhdCustomPartitions.v1"
    private static let localPlaylistsKey = "donby.module.mtv.uiPlaylists.v1"
    private static let externalDraftsKey = "donby.module.mtv.externalDrafts.v1"
    private static let appleMusicEnabledKey = "donby.module.mtv.appleMusic.enabled.v1"
    private static let appleMusicCountryKey = "donby.module.mtv.appleMusic.country.v1"

    private let defaults: UserDefaults

    @Published public var isEnabled: Bool
    @Published public var isAggregateServersEnabled: Bool
    @Published public var disabledSourceIds: Set<String>
    @Published public var selectedSingleSourceId: String?
    @Published public var customUHDPartitionsByServerId: [String: [String]]

    @Published public var sources: [MTVSourceDescriptor] = []
    @Published public var items: [MTVMediaItem] = []
    @Published public var artists: [MTVArtistSummary] = []

    @Published public var selectedKind: MTVContentKind? = nil
    @Published public var selectedArtistId: String? = nil
    @Published public var searchText: String = ""
    @Published public var activeSection: MTVLibrarySection = .stage
    @Published public var sortOption: MTVSortOption = .defaultOrder
    @Published public var isEnrichingMetadata: Bool = false

    @Published public var isLoading: Bool = false
    @Published public var hasLoadedOnce: Bool = false
    @Published public var statusMessage: String? = nil

    @Published public var upNextQueue: [MTVMediaItem] = []
    @Published public var customPlaylists: [MTVUIPlaylist] = []

    // External source non-secret drafts (synced to MTVExternalSourceStore + Vault)
    @Published public var externalDrafts: [MTVExternalSourceDraft] = []
    @Published public var appleMusicEnabled: Bool = false
    @Published public var appleMusicCountry: String = "cn"

    // Transient secret inputs held only in memory until Vault save callback
    public var onCommitExternalSecret: ((String, String) -> Void)?
    public var onDeleteExternalSecret: ((String) -> Void)?

    // Sheet presentation state
    @Published public var presentedArtist: MTVArtistSummary? = nil
    @Published public var editingMetadataItem: MTVMediaItem? = nil
    @Published public var showPlaylistsSheet: Bool = false
    @Published public var showExternalSourcesSheet: Bool = false
    @Published public var showUHDPartitionSheet: Bool = false

    private weak var boundAppState: AppState?
    private var refreshTask: Task<Void, Never>?
    var enrichmentTask: Task<Void, Never>?
    private var rawFetchedItems: [MTVMediaItem] = []

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = defaults.object(forKey: DonbyMTVModule.enabledDefaultsKey) as? Bool ?? true
        self.isAggregateServersEnabled = defaults.object(forKey: DonbyMTVModule.aggregateServersDefaultsKey) as? Bool ?? true
        let disabledArr = defaults.stringArray(forKey: Self.disabledSourcesKey) ?? []
        self.disabledSourceIds = Set(disabledArr)
        self.selectedSingleSourceId = defaults.string(forKey: Self.selectedSingleSourceKey)
        if let dict = defaults.dictionary(forKey: Self.uhdCustomPartitionsKey) as? [String: [String]] {
            self.customUHDPartitionsByServerId = dict
        } else {
            self.customUHDPartitionsByServerId = [:]
        }
        self.appleMusicEnabled = defaults.bool(forKey: Self.appleMusicEnabledKey)
        self.appleMusicCountry = defaults.string(forKey: Self.appleMusicCountryKey) ?? "cn"
        loadLocalPlaylists()
        loadExternalDrafts()
    }

    public func bindAppStateIfNeeded(_ appState: AppState) {
        guard boundAppState !== appState else { return }
        boundAppState = appState
        DonbyMTVSourceRegistry.shared.registerHostSnapshotProvider { [weak appState] in
            guard let appState else { return MTVHostContextSnapshot() }
            return await MainActor.run {
                Self.makeHostSnapshot(from: appState)
            }
        }
    }

    public static func makeHostSnapshot(from appState: AppState) -> MTVHostContextSnapshot {
        let offlineSnapshots: [MTVOfflineDownloadSnapshot] = DonbyDownloadManager.shared.entries.compactMap { entry in
            guard entry.status == .completed,
                  let localPath = entry.localVideoFilePath,
                  !localPath.isEmpty else {
                return nil
            }
            let durationSec = entry.itemSnapshot.runTimeTicks.map { Double($0) / 10_000_000.0 }
            return MTVOfflineDownloadSnapshot(
                itemId: entry.itemId,
                title: entry.title,
                seriesName: entry.subtitle,
                localPath: localPath,
                artworkPath: entry.localPosterPath ?? entry.localThumbPath,
                durationSeconds: durationSec,
                addedAt: entry.createdAt
            )
        }
        return MTVHostContextSnapshot(
            servers: appState.servers,
            localFolders: appState.localFolders,
            offlineDownloads: offlineSnapshots
        )
    }

    // MARK: - Settings Mutations

    public func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: DonbyMTVModule.enabledDefaultsKey)
        DonbyMTVExtensionCenter.shared.notifyStateChanged()
    }

    public func setAggregateServersEnabled(_ enabled: Bool) {
        guard isAggregateServersEnabled != enabled else { return }
        isAggregateServersEnabled = enabled
        defaults.set(enabled, forKey: DonbyMTVModule.aggregateServersDefaultsKey)
        if !enabled && (selectedSingleSourceId == nil || !sources.contains(where: { $0.id == selectedSingleSourceId })) {
            selectedSingleSourceId = sources.first(where: { !disabledSourceIds.contains($0.id) })?.id ?? sources.first?.id
            defaults.set(selectedSingleSourceId, forKey: Self.selectedSingleSourceKey)
        }
        DonbyMTVExtensionCenter.shared.notifyStateChanged()
        if let appState = boundAppState {
            refreshCatalog(appState: appState)
        }
    }

    public func toggleSourceEnabled(_ sourceId: String) {
        if disabledSourceIds.contains(sourceId) {
            disabledSourceIds.remove(sourceId)
        } else {
            disabledSourceIds.insert(sourceId)
        }
        defaults.set(Array(disabledSourceIds).sorted(), forKey: Self.disabledSourcesKey)
        if let appState = boundAppState {
            refreshCatalog(appState: appState)
        }
    }

    public func selectSingleSource(_ sourceId: String?) {
        selectedSingleSourceId = sourceId
        defaults.set(sourceId, forKey: Self.selectedSingleSourceKey)
        if !isAggregateServersEnabled, let appState = boundAppState {
            refreshCatalog(appState: appState)
        }
    }

    public func setCustomUHDPartitions(serverId: String, partitionIds: [String]) {
        if partitionIds.isEmpty {
            customUHDPartitionsByServerId.removeValue(forKey: serverId)
        } else {
            customUHDPartitionsByServerId[serverId] = partitionIds
        }
        defaults.set(customUHDPartitionsByServerId, forKey: Self.uhdCustomPartitionsKey)
        if let appState = boundAppState {
            refreshCatalog(appState: appState)
        }
    }

    // MARK: - Catalog Loading & Filtering

    public func refreshCatalog(appState: AppState) {
        bindAppStateIfNeeded(appState)
        refreshTask?.cancel()
        isLoading = true
        statusMessage = nil

        let aggregate = isAggregateServersEnabled
        let disabled = disabledSourceIds
        let singleId = selectedSingleSourceId
        let customPartitions = customUHDPartitionsByServerId
        let hostSnapshot = Self.makeHostSnapshot(from: appState)

        refreshTask = Task { [weak self] in
            // WAVE2-WIRE: replace local aggregation with MTVCatalogAggregator
            let providers = DonbyMTVSourceRegistry.shared.allProviders()
            var discovered: [MTVSourceDescriptor] = []
            var fetchedItems: [MTVMediaItem] = []

            for provider in providers {
                if Task.isCancelled { return }
                let providerSources = await provider.discoverSources(host: hostSnapshot)
                discovered.append(contentsOf: providerSources)
            }

            let effectiveSingleId: String? = {
                if let singleId, discovered.contains(where: { $0.id == singleId }) {
                    return singleId
                }
                return discovered.first(where: { !disabled.contains($0.id) })?.id ?? discovered.first?.id
            }()

            let activeSources: [MTVSourceDescriptor]
            if aggregate {
                activeSources = discovered.filter { $0.isAvailable && !disabled.contains($0.id) }
            } else if let effectiveSingleId, let matched = discovered.first(where: { $0.id == effectiveSingleId && $0.isAvailable }) {
                activeSources = [matched]
            } else {
                activeSources = []
            }

            for source in activeSources {
                if Task.isCancelled { return }
                guard let provider = DonbyMTVSourceRegistry.shared.provider(for: source.kind) else { continue }
                let partitionIds: Set<String>? = {
                    guard source.kind == .uhd, let sid = source.serverId?.uuidString,
                          let list = customPartitions[sid], !list.isEmpty else {
                        return nil
                    }
                    return Set(list)
                }()
                do {
                    let sourceItems = try await provider.fetchItems(
                        for: source,
                        selectedPartitionIds: partitionIds,
                        host: hostSnapshot
                    )
                    fetchedItems.append(contentsOf: sourceItems)
                } catch {
                    DonbyLogger.shared.log(
                        "MTV source fetch failed [\(source.displayName)]: \(error.localizedDescription)",
                        level: .warning,
                        subsystem: "MTV"
                    )
                }
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.sources = discovered
                if self.selectedSingleSourceId == nil || !discovered.contains(where: { $0.id == self.selectedSingleSourceId }) {
                    self.selectedSingleSourceId = effectiveSingleId
                }
                self.rawFetchedItems = fetchedItems
                self.recomputeResolvedCatalog()
                self.isLoading = false
                self.hasLoadedOnce = true
                if discovered.isEmpty {
                    self.statusMessage = L10n.t("mtv.empty.noSources", "尚未发现可用音源或演唱会源，请在设置中启用服务器或添加外部源。")
                }
                self.triggerBackgroundEnrichment(hostSnapshot: hostSnapshot)
            }
        }
    }

    public func recomputeResolvedCatalog() {
        let resolved = applyMetadataResolution(to: rawFetchedItems)
        let deduped = isAggregateServersEnabled ? Self.deduplicate(resolved) : resolved
        self.items = deduped
        self.artists = Self.buildArtistSummaries(from: deduped)
    }

    public var activeSources: [MTVSourceDescriptor] {
        if isAggregateServersEnabled {
            return sources.filter { $0.isAvailable && !disabledSourceIds.contains($0.id) }
        }
        guard let selectedSingleSourceId else { return [] }
        return sources.filter { $0.id == selectedSingleSourceId }
    }

    public var filteredItems: [MTVMediaItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let selectedArtistNorm = selectedArtistId.flatMap { id in
            artists.first(where: { $0.id == id })?.normalizedName
        }

        let filtered = items.filter { item in
            if !isAggregateServersEnabled, let sid = selectedSingleSourceId, item.sourceId != sid {
                return false
            }
            if let kind = selectedKind, item.contentKind != kind {
                return false
            }
            if let artistNorm = selectedArtistNorm {
                if MTVMediaItem.normalizeToken(item.artist) != artistNorm {
                    return false
                }
            }
            if !query.isEmpty {
                let haystack = "\(item.title) \(item.originalTitle ?? "") \(item.artist) \(item.album ?? "") \(item.sourceName)".lowercased()
                if !haystack.contains(query) {
                    return false
                }
            }
            return true
        }
        return sortedFilteredItems(filtered)
    }

    public func artistItems(for artist: MTVArtistSummary) -> (concerts: [MTVMediaItem], musicVideos: [MTVMediaItem], audioTracks: [MTVMediaItem]) {
        let norm = artist.normalizedName
        let matched = items.filter { MTVMediaItem.normalizeToken($0.artist) == norm }
        return (
            matched.filter { $0.contentKind == .concert },
            matched.filter { $0.contentKind == .musicVideo },
            matched.filter { $0.contentKind == .audioTrack }
        )
    }

    // MARK: - Playback & Random Roam

    public func playItem(_ item: MTVMediaItem, appState: AppState, startSeconds: Double = 0) {
        bindAppStateIfNeeded(appState)

        // Apple Music Route A opens native Music.app via validated deep link
        if item.sourceKind == .appleMusic {
            if let raw = item.playbackHint.externalDeepLinkURLString,
               let url = URL(string: raw),
               let validated = try? AppleMusicScriptController.validateDeepLinkURL(url) {
                NSWorkspace.shared.open(validated)
                appState.showToast(L10n.f("mtv.toast.openAppleMusic", "正在 Apple Music 打开：%@", item.title), icon: "music.note")
            } else {
                appState.showToast(L10n.t("mtv.toast.noAppleMusicLink", "未找到可用的 Apple Music 链接"), icon: "exclamationmark.triangle.fill", isError: true)
            }
            return
        }

        Task { [weak self] in
            guard let self else { return }
            let hostSnapshot = Self.makeHostSnapshot(from: appState)
            var resolvedResource: ResolvedPlaybackResource?

            if let provider = DonbyMTVSourceRegistry.shared.provider(for: item.sourceKind) {
                do {
                    resolvedResource = try await provider.resolvePlayback(for: item, host: hostSnapshot)
                } catch {
                    DonbyLogger.shared.log(
                        "MTV resolvePlayback error [\(item.title)]: \(error.localizedDescription)",
                        level: .warning,
                        subsystem: "MTV"
                    )
                }
            }

            if resolvedResource == nil {
                resolvedResource = Self.fallbackPlaybackResource(for: item)
            }

            guard let resource = resolvedResource else {
                appState.showToast(
                    L10n.f("mtv.toast.resolveFailed", "无法解析播放地址：%@", item.title),
                    icon: "exclamationmark.triangle.fill",
                    isError: true
                )
                return
            }

            let targetServer: EmbyServerConfig = {
                if let sid = item.playbackHint.embyServerId,
                   let found = appState.servers.first(where: { $0.id == sid }) {
                    return found
                }
                return EmbyServerConfig(
                    name: item.sourceName,
                    type: .emby,
                    host: "",
                    port: 0,
                    isHttps: false,
                    username: "mtv"
                )
            }()

            let embyItem = Self.makeEmbyItem(from: item)
            appState.activePlayback = ActivePlaybackSession(
                server: targetServer,
                item: embyItem,
                episodesQueue: [embyItem],
                resource: resource,
                startPositionSeconds: startSeconds
            )
            // Keep selected item visible in console logs without secrets
            DonbyLogger.shared.log(
                "MTV playback started: \(item.title) [\(item.sourceKind.rawValue)]",
                level: .info,
                subsystem: "MTV"
            )
            _ = self
        }
    }

    public func playRandomRoam(appState: AppState) {
        let pool = filteredItems.filter { $0.sourceKind != .appleMusic }
        let fallbackPool = pool.isEmpty ? items.filter { $0.sourceKind != .appleMusic } : pool
        guard let picked = fallbackPool.randomElement() else {
            appState.showToast(L10n.t("mtv.toast.noPlayable", "当前没有可随机漫游的曲目"), icon: "shuffle")
            return
        }
        playItem(picked, appState: appState)
    }

    // MARK: - Up Next Queue & Playlists

    public func enqueueItem(_ item: MTVMediaItem) {
        upNextQueue.append(item)
    }

    public func enqueueNext(_ item: MTVMediaItem) {
        upNextQueue.insert(item, at: 0)
    }

    public func removeFromQueue(at offsets: IndexSet) {
        upNextQueue.remove(atOffsets: offsets)
    }

    public func removeFromQueue(itemId: String) {
        if let idx = upNextQueue.firstIndex(where: { $0.id == itemId }) {
            upNextQueue.remove(at: idx)
        }
    }

    public func moveQueueItem(from source: IndexSet, to destination: Int) {
        upNextQueue.move(fromOffsets: source, toOffset: destination)
    }

    public func clearQueue() {
        upNextQueue.removeAll()
    }

    public func playNextFromQueue(appState: AppState) {
        guard !upNextQueue.isEmpty else { return }
        let next = upNextQueue.removeFirst()
        playItem(next, appState: appState)
    }

    public func createPlaylist(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        customPlaylists.append(MTVUIPlaylist(name: trimmed))
        saveLocalPlaylists()
    }

    public func deletePlaylist(id: String) {
        customPlaylists.removeAll { $0.id == id }
        saveLocalPlaylists()
    }

    public func addItem(_ item: MTVMediaItem, toPlaylist playlistId: String) {
        guard let idx = customPlaylists.firstIndex(where: { $0.id == playlistId }) else { return }
        let entry = MTVUIPlaylistEntry(item: item)
        customPlaylists[idx].entries.append(entry)
        customPlaylists[idx].updatedAt = Date()
        saveLocalPlaylists()
    }

    public func removeEntry(id entryId: String, fromPlaylist playlistId: String) {
        guard let idx = customPlaylists.firstIndex(where: { $0.id == playlistId }) else { return }
        customPlaylists[idx].entries.removeAll { $0.id == entryId }
        customPlaylists[idx].updatedAt = Date()
        saveLocalPlaylists()
    }

    // MARK: - External Source Drafts (Non-Secret + Vault Sync in MTVViewModel+ExternalSources.swift)

    public func upsertExternalDraft(_ draft: MTVExternalSourceDraft, secretInput: String? = nil) {
        if let idx = externalDrafts.firstIndex(where: { $0.id == draft.id }) {
            externalDrafts[idx] = draft
        } else {
            externalDrafts.append(draft)
        }
        saveExternalDrafts()
        syncExternalDraftToStore(draft, secretInput: secretInput)
    }

    public func deleteExternalDraft(id: String) {
        let existing = externalDrafts.first(where: { $0.id == id })
        externalDrafts.removeAll { $0.id == id }
        saveExternalDrafts()
        removeExternalDraftFromStore(id: id, kind: existing?.kind)
    }

    public func drafts(for kind: MTVSourceKind) -> [MTVExternalSourceDraft] {
        externalDrafts.filter { $0.kind == kind }
    }

    public func setAppleMusicConfig(enabled: Bool, country: String) {
        appleMusicEnabled = enabled
        let sanitized = country.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        appleMusicCountry = sanitized.isEmpty ? "cn" : sanitized
        defaults.set(appleMusicEnabled, forKey: Self.appleMusicEnabledKey)
        defaults.set(appleMusicCountry, forKey: Self.appleMusicCountryKey)
        syncAppleMusicConfigToStore(enabled: appleMusicEnabled, country: appleMusicCountry)
    }

    // MARK: - Private Helpers

    private func loadLocalPlaylists() {
        guard let data = defaults.data(forKey: Self.localPlaylistsKey),
              let decoded = try? JSONDecoder().decode([MTVUIPlaylist].self, from: data) else {
            customPlaylists = []
            return
        }
        customPlaylists = decoded
    }

    private func saveLocalPlaylists() {
        if let data = try? JSONEncoder().encode(customPlaylists) {
            defaults.set(data, forKey: Self.localPlaylistsKey)
        }
    }

    private func loadExternalDrafts() {
        guard let data = defaults.data(forKey: Self.externalDraftsKey),
              let decoded = try? JSONDecoder().decode([MTVExternalSourceDraft].self, from: data) else {
            externalDrafts = []
            return
        }
        externalDrafts = decoded
    }

    private func saveExternalDrafts() {
        if let data = try? JSONEncoder().encode(externalDrafts) {
            defaults.set(data, forKey: Self.externalDraftsKey)
        }
    }

    private static func deduplicate(_ list: [MTVMediaItem]) -> [MTVMediaItem] {
        var bestByKey: [String: MTVMediaItem] = [:]
        var order: [String] = []
        for item in list {
            if let existing = bestByKey[item.dedupKey] {
                if metadataScore(item) > metadataScore(existing) {
                    bestByKey[item.dedupKey] = item
                }
            } else {
                bestByKey[item.dedupKey] = item
                order.append(item.dedupKey)
            }
        }
        return order.compactMap { bestByKey[$0] }
    }

    private static func metadataScore(_ item: MTVMediaItem) -> Int {
        var score = 0
        if !item.chapters.isEmpty { score += 4 }
        if item.artworkURL != nil { score += 2 }
        if item.backdropURL != nil { score += 2 }
        if item.qualityBadge != nil { score += 1 }
        if item.codecBadge != nil { score += 1 }
        return score
    }

    private static func buildArtistSummaries(from items: [MTVMediaItem]) -> [MTVArtistSummary] {
        struct Bucket {
            var name: String
            var avatarURL: String?
            var concerts: Int = 0
            var mvs: Int = 0
            var audios: Int = 0
            var sourceIds: Set<String> = []
        }
        var map: [String: Bucket] = [:]
        for item in items {
            guard item.artistConfidence != .unmatched else { continue }
            let trimmed = item.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let norm = MTVMediaItem.normalizeToken(trimmed)
            guard !norm.isEmpty else { continue }
            // Prefer real performer portrait (`artistAvatarURL`); never pollute artist portraits with random movie/concert posters.
            let portraitURL: String? = {
                if let url = item.artistAvatarURL, !url.isEmpty { return url }
                if item.contentKind == .audioTrack, let art = item.artworkURL, !art.isEmpty { return art }
                return nil
            }()
            var bucket = map[norm] ?? Bucket(name: trimmed, avatarURL: portraitURL)
            if bucket.avatarURL == nil, let portraitURL { bucket.avatarURL = portraitURL }
            switch item.contentKind {
            case .concert: bucket.concerts += 1
            case .musicVideo: bucket.mvs += 1
            case .audioTrack: bucket.audios += 1
            }
            bucket.sourceIds.insert(item.sourceId)
            map[norm] = bucket
        }
        return map.map { norm, b in
            MTVArtistSummary(
                name: b.name,
                normalizedName: norm,
                avatarURL: b.avatarURL,
                itemCount: b.concerts + b.mvs + b.audios,
                concertCount: b.concerts,
                musicVideoCount: b.mvs,
                audioTrackCount: b.audios,
                sourceIds: Array(b.sourceIds).sorted()
            )
        }
        .sorted { $0.itemCount > $1.itemCount || ($0.itemCount == $1.itemCount && $0.name < $1.name) }
    }

    private static func fallbackPlaybackResource(for item: MTVMediaItem) -> ResolvedPlaybackResource? {
        let resolvedURL: URL?
        if let localPath = item.playbackHint.localPath, !localPath.isEmpty {
            resolvedURL = URL(fileURLWithPath: localPath)
        } else if let urlStr = item.playbackHint.streamURLString, let parsed = URL(string: urlStr) {
            resolvedURL = parsed
        } else {
            resolvedURL = nil
        }
        guard let url = resolvedURL else { return nil }
        let ext = url.pathExtension.lowercased()
        let mediaSource = MediaSourceInfo(
            id: item.id,
            name: item.title,
            path: url.isFileURL ? url.path : url.absoluteString,
            sourceProtocol: url.isFileURL ? "File" : "Http",
            container: ext.isEmpty ? nil : ext,
            supportsDirectPlay: true,
            supportsDirectStream: true,
            isRemote: !url.isFileURL,
            mediaStreams: []
        )
        return ResolvedPlaybackResource(
            streamURL: url,
            originStreamURL: url,
            localOriginFileURL: url.isFileURL ? url : nil,
            downloadURL: nil,
            headers: item.playbackHint.headers,
            playSessionId: "mtv-\(UUID().uuidString.prefix(8))",
            mediaSource: mediaSource,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: "mtv-direct"
        )
    }

    private static func makeEmbyItem(from item: MTVMediaItem) -> EmbyItem {
        let ticks = item.durationSeconds.map { Int64($0 * 10_000_000.0) }
        let chapters: [EmbyChapterInfo]? = item.chapters.isEmpty ? nil : item.chapters.map { ch in
            EmbyChapterInfo(
                startPositionTicks: Int64(ch.startSeconds * 10_000_000.0),
                name: ch.title
            )
        }
        return EmbyItem(
            id: item.id,
            name: item.title,
            type: item.contentKind == .audioTrack ? "Audio" : "Video",
            overview: item.overview,
            productionYear: item.year,
            runTimeTicks: ticks,
            path: item.playbackHint.localPath ?? item.playbackHint.streamURLString,
            seriesName: item.artist.isEmpty ? nil : item.artist,
            chapters: chapters,
            uhdPosterURL: item.artworkURL,
            uhdBackdropURL: item.backdropURL
        )
    }
}

// MARK: - Formatting Helpers

public enum MTVFormatters {
    public static func formatDuration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "--:--" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
