import Foundation

// MARK: - MTV Unified Content & Source Contracts (Core-Owned, Zero Module Coupling)

public enum MTVContentKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case concert = "concert"
    case musicVideo = "musicVideo"
    case audioTrack = "audioTrack"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .concert: return L10n.t("mtv.kind.concert", "演唱会")
        case .musicVideo: return L10n.t("mtv.kind.mv", "MV")
        case .audioTrack: return L10n.t("mtv.kind.audio", "音频")
        }
    }

    public var systemImage: String {
        switch self {
        case .concert: return "music.mic"
        case .musicVideo: return "play.tv"
        case .audioTrack: return "waveform"
        }
    }
}

public enum MTVSourceKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case uhd = "uhd"
    case emby = "emby"
    case local = "local"
    case subsonic = "subsonic"
    case webdav = "webdav"
    case m3u = "m3u"
    case appleMusic = "appleMusic"

    public var id: String { rawValue }

    public var isHostSource: Bool {
        switch self {
        case .uhd, .emby, .local: return true
        case .subsonic, .webdav, .m3u, .appleMusic: return false
        }
    }

    public var displayTitle: String {
        switch self {
        case .uhd: return "UHDNow"
        case .emby: return "Emby / Jellyfin"
        case .local: return L10n.t("mtv.source.local", "本地与离线")
        case .subsonic: return "OpenSubsonic / Navidrome"
        case .webdav: return "WebDAV / Alist"
        case .m3u: return "M3U / JSON / STRM"
        case .appleMusic: return "Apple Music"
        }
    }

    public var systemImage: String {
        switch self {
        case .uhd: return "sparkles.tv"
        case .emby: return "server.rack"
        case .local: return "folder"
        case .subsonic: return "hifispeaker.2"
        case .webdav: return "externaldrive.connected.to.line.below"
        case .m3u: return "list.bullet.rectangle"
        case .appleMusic: return "music.note"
        }
    }
}

public struct MTVSourceDescriptor: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: MTVSourceKind
    public let displayName: String
    public let subtitle: String?
    public let serverId: UUID?
    public let isAvailable: Bool

    public init(
        id: String,
        kind: MTVSourceKind,
        displayName: String,
        subtitle: String? = nil,
        serverId: UUID? = nil,
        isAvailable: Bool = true
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.subtitle = subtitle
        self.serverId = serverId
        self.isAvailable = isAvailable
    }
}

public struct MTVLibraryPartitionOption: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let sourceId: String
    public let title: String
    public let subtitle: String?
    public let isAutoMatchedConcert: Bool

    public init(
        id: String,
        sourceId: String,
        title: String,
        subtitle: String? = nil,
        isAutoMatchedConcert: Bool = false
    ) {
        self.id = id
        self.sourceId = sourceId
        self.title = title
        self.subtitle = subtitle
        self.isAutoMatchedConcert = isAutoMatchedConcert
    }
}

public struct MTVChapterTrack: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let index: Int
    public let title: String
    public let artist: String?
    public let startSeconds: Double
    public let endSeconds: Double?

    public init(
        id: String? = nil,
        index: Int,
        title: String,
        artist: String? = nil,
        startSeconds: Double,
        endSeconds: Double? = nil
    ) {
        self.id = id ?? "ch-\(index)-\(Int(startSeconds * 10))"
        self.index = index
        self.title = title
        self.artist = artist
        self.startSeconds = max(0, startSeconds)
        self.endSeconds = endSeconds
    }

    public var durationSeconds: Double? {
        guard let endSeconds, endSeconds > startSeconds else { return nil }
        return endSeconds - startSeconds
    }
}

public struct MTVPlaybackHint: Codable, Hashable, Sendable {
    public let streamURLString: String?
    public let headers: [String: String]
    public let localPath: String?
    public let isAudioOnly: Bool
    public let isBlurayISO: Bool
    public let embyServerId: UUID?
    public let embyItemId: String?
    public let externalDeepLinkURLString: String?
    public let appleMusicTrackName: String?
    public let appleMusicArtistName: String?

    public init(
        streamURLString: String? = nil,
        headers: [String: String] = [:],
        localPath: String? = nil,
        isAudioOnly: Bool = false,
        isBlurayISO: Bool = false,
        embyServerId: UUID? = nil,
        embyItemId: String? = nil,
        externalDeepLinkURLString: String? = nil,
        appleMusicTrackName: String? = nil,
        appleMusicArtistName: String? = nil
    ) {
        self.streamURLString = streamURLString
        self.headers = headers
        self.localPath = localPath
        self.isAudioOnly = isAudioOnly
        self.isBlurayISO = isBlurayISO
        self.embyServerId = embyServerId
        self.embyItemId = embyItemId
        self.externalDeepLinkURLString = externalDeepLinkURLString
        self.appleMusicTrackName = appleMusicTrackName
        self.appleMusicArtistName = appleMusicArtistName
    }
}

public enum MTVArtistConfidence: String, Codable, Hashable, Sendable {
    case userManual = "userManual"
    case verifiedCredits = "verifiedCredits"
    case enrichedAPI = "enrichedAPI"
    case titleParsed = "titleParsed"
    case unmatched = "unmatched"

    public var isResolved: Bool {
        self != .unmatched
    }
}

public struct MTVEnrichedMetadata: Codable, Hashable, Sendable {
    public let artist: String?
    public let artistAvatarURL: String?
    public let originalTitle: String?
    public let album: String?
    public let year: Int?
    public let confidence: MTVArtistConfidence
    public let sourceLabel: String?

    public init(
        artist: String? = nil,
        artistAvatarURL: String? = nil,
        originalTitle: String? = nil,
        album: String? = nil,
        year: Int? = nil,
        confidence: MTVArtistConfidence = .enrichedAPI,
        sourceLabel: String? = nil
    ) {
        self.artist = artist
        self.artistAvatarURL = artistAvatarURL
        self.originalTitle = originalTitle
        self.album = album
        self.year = year
        self.confidence = confidence
        self.sourceLabel = sourceLabel
    }
}

public struct MTVMediaItem: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let sourceId: String
    public let sourceKind: MTVSourceKind
    public let sourceName: String
    public let contentKind: MTVContentKind
    public let title: String
    public let originalTitle: String?
    public let artist: String
    public let artistAvatarURL: String?
    public let artistConfidence: MTVArtistConfidence
    public let album: String?
    public let year: Int?
    public let durationSeconds: Double?
    public let artworkURL: String?
    public let backdropURL: String?
    public let overview: String?
    public let qualityBadge: String?
    public let codecBadge: String?
    public let chapters: [MTVChapterTrack]
    public let playbackHint: MTVPlaybackHint
    public let addedAt: Date?
    public let dedupKey: String

    public init(
        id: String,
        sourceId: String,
        sourceKind: MTVSourceKind,
        sourceName: String,
        contentKind: MTVContentKind,
        title: String,
        originalTitle: String? = nil,
        artist: String,
        artistAvatarURL: String? = nil,
        artistConfidence: MTVArtistConfidence? = nil,
        album: String? = nil,
        year: Int? = nil,
        durationSeconds: Double? = nil,
        artworkURL: String? = nil,
        backdropURL: String? = nil,
        overview: String? = nil,
        qualityBadge: String? = nil,
        codecBadge: String? = nil,
        chapters: [MTVChapterTrack] = [],
        playbackHint: MTVPlaybackHint = MTVPlaybackHint(),
        addedAt: Date? = nil,
        dedupKey: String? = nil
    ) {
        self.id = id
        self.sourceId = sourceId
        self.sourceKind = sourceKind
        self.sourceName = sourceName
        self.contentKind = contentKind
        self.title = title
        self.originalTitle = originalTitle
        self.artist = artist
        self.artistAvatarURL = artistAvatarURL
        if let artistConfidence {
            self.artistConfidence = artistConfidence
        } else {
            let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            self.artistConfidence = trimmed.isEmpty ? .unmatched : .titleParsed
        }
        self.album = album
        self.year = year
        self.durationSeconds = durationSeconds
        self.artworkURL = artworkURL
        self.backdropURL = backdropURL
        self.overview = overview
        self.qualityBadge = qualityBadge
        self.codecBadge = codecBadge
        self.chapters = chapters
        self.playbackHint = playbackHint
        self.addedAt = addedAt
        self.dedupKey = dedupKey ?? Self.makeDedupKey(
            contentKind: contentKind,
            artist: artist,
            title: title,
            year: year
        )
    }

    public func withResolvedMetadata(
        title: String? = nil,
        originalTitle: String? = nil,
        artist: String? = nil,
        artistAvatarURL: String? = nil,
        artistConfidence: MTVArtistConfidence? = nil,
        album: String? = nil,
        year: Int? = nil,
        contentKind: MTVContentKind? = nil
    ) -> MTVMediaItem {
        let nextTitle = title ?? self.title
        let nextArtist = artist ?? self.artist
        let nextYear = year ?? self.year
        let nextKind = contentKind ?? self.contentKind
        return MTVMediaItem(
            id: id,
            sourceId: sourceId,
            sourceKind: sourceKind,
            sourceName: sourceName,
            contentKind: nextKind,
            title: nextTitle,
            originalTitle: originalTitle ?? self.originalTitle,
            artist: nextArtist,
            artistAvatarURL: artistAvatarURL ?? self.artistAvatarURL,
            artistConfidence: artistConfidence ?? self.artistConfidence,
            album: album ?? self.album,
            year: nextYear,
            durationSeconds: durationSeconds,
            artworkURL: artworkURL,
            backdropURL: backdropURL,
            overview: overview,
            qualityBadge: qualityBadge,
            codecBadge: codecBadge,
            chapters: chapters,
            playbackHint: playbackHint,
            addedAt: addedAt
        )
    }

    public static func makeDedupKey(
        contentKind: MTVContentKind,
        artist: String,
        title: String,
        year: Int?
    ) -> String {
        let normArtist = normalizeToken(artist)
        let normTitle = normalizeToken(title)
        let yearPart = year.map(String.init) ?? ""
        return "\(contentKind.rawValue)|\(normArtist)|\(normTitle)|\(yearPart)"
    }

    public static func normalizeToken(_ raw: String) -> String {
        let folded = raw
            .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        let allowed = CharacterSet.alphanumerics
        let scalars = folded.unicodeScalars.filter { allowed.contains($0) || $0.value >= 0x4E00 }
        return String(String.UnicodeScalarView(scalars))
    }
}

public struct MTVArtistSummary: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let normalizedName: String
    public let avatarURL: String?
    public let itemCount: Int
    public let concertCount: Int
    public let musicVideoCount: Int
    public let audioTrackCount: Int
    public let sourceIds: [String]

    public init(
        id: String? = nil,
        name: String,
        normalizedName: String? = nil,
        avatarURL: String? = nil,
        itemCount: Int,
        concertCount: Int,
        musicVideoCount: Int,
        audioTrackCount: Int,
        sourceIds: [String]
    ) {
        let norm = normalizedName ?? MTVMediaItem.normalizeToken(name)
        self.id = id ?? (norm.isEmpty ? name : norm)
        self.name = name
        self.normalizedName = norm
        self.avatarURL = avatarURL
        self.itemCount = itemCount
        self.concertCount = concertCount
        self.musicVideoCount = musicVideoCount
        self.audioTrackCount = audioTrackCount
        self.sourceIds = sourceIds
    }
}

// MARK: - Host Snapshot & Optional Extension Bridges (Strict Extension Firewall)

public struct MTVOfflineDownloadSnapshot: Hashable, Sendable {
    public let itemId: String
    public let title: String
    public let seriesName: String?
    public let localPath: String
    public let artworkPath: String?
    public let durationSeconds: Double?
    public let addedAt: Date?

    public init(
        itemId: String,
        title: String,
        seriesName: String? = nil,
        localPath: String,
        artworkPath: String? = nil,
        durationSeconds: Double? = nil,
        addedAt: Date? = nil
    ) {
        self.itemId = itemId
        self.title = title
        self.seriesName = seriesName
        self.localPath = localPath
        self.artworkPath = artworkPath
        self.durationSeconds = durationSeconds
        self.addedAt = addedAt
    }
}

public struct MTVHostContextSnapshot: Sendable {
    public let servers: [EmbyServerConfig]
    public let localFolders: [LocalMediaFolder]
    public let offlineDownloads: [MTVOfflineDownloadSnapshot]

    public init(
        servers: [EmbyServerConfig] = [],
        localFolders: [LocalMediaFolder] = [],
        offlineDownloads: [MTVOfflineDownloadSnapshot] = []
    ) {
        self.servers = servers
        self.localFolders = localFolders
        self.offlineDownloads = offlineDownloads
    }
}

/// Optional runtime bridge registered by DonbyUHDModule (when compiled in) so DonbyMTVModule
/// can browse UHDNow concert partitions without ever importing DonbyUHDModule.
public protocol DonbyMTVUHDHostBridge: Sendable {
    func fetchPartitions(server: EmbyServerConfig) async -> [MTVLibraryPartitionOption]
    func fetchItems(
        server: EmbyServerConfig,
        partitionIds: Set<String>
    ) async throws -> [MTVMediaItem]
    func resolvePlayback(
        server: EmbyServerConfig,
        item: MTVMediaItem
    ) async throws -> ResolvedPlaybackResource?
    func enrichItemMetadata(
        server: EmbyServerConfig,
        item: MTVMediaItem
    ) async -> MTVEnrichedMetadata?
}

public extension DonbyMTVUHDHostBridge {
    func enrichItemMetadata(
        server: EmbyServerConfig,
        item: MTVMediaItem
    ) async -> MTVEnrichedMetadata? {
        nil
    }
}

public protocol DonbyMTVSourceCatalogProvider: Sendable {
    var sourceKind: MTVSourceKind { get }
    func discoverSources(host: MTVHostContextSnapshot) async -> [MTVSourceDescriptor]
    func fetchPartitions(for source: MTVSourceDescriptor, host: MTVHostContextSnapshot) async -> [MTVLibraryPartitionOption]
    func fetchItems(
        for source: MTVSourceDescriptor,
        selectedPartitionIds: Set<String>?,
        host: MTVHostContextSnapshot
    ) async throws -> [MTVMediaItem]
    func resolvePlayback(
        for item: MTVMediaItem,
        host: MTVHostContextSnapshot
    ) async throws -> ResolvedPlaybackResource?
}

public extension DonbyMTVSourceCatalogProvider {
    func fetchPartitions(for source: MTVSourceDescriptor, host: MTVHostContextSnapshot) async -> [MTVLibraryPartitionOption] {
        []
    }
}

/// Thread-safe runtime registry for MTV catalog providers and optional host bridges.
public final class DonbyMTVSourceRegistry: @unchecked Sendable {
    public static let shared = DonbyMTVSourceRegistry()

    private let lock = NSLock()
    private var providersByKind: [MTVSourceKind: any DonbyMTVSourceCatalogProvider] = [:]
    private var uhdBridgeStorage: (any DonbyMTVUHDHostBridge)?
    private var hostSnapshotProviderStorage: (@Sendable () async -> MTVHostContextSnapshot)?

    private init() {}

    public func register(_ provider: any DonbyMTVSourceCatalogProvider) {
        lock.lock()
        providersByKind[provider.sourceKind] = provider
        lock.unlock()
    }

    public func unregister(sourceKind: MTVSourceKind) {
        lock.lock()
        providersByKind.removeValue(forKey: sourceKind)
        lock.unlock()
    }

    public func provider(for kind: MTVSourceKind) -> (any DonbyMTVSourceCatalogProvider)? {
        lock.lock()
        defer { lock.unlock() }
        return providersByKind[kind]
    }

    public func allProviders() -> [any DonbyMTVSourceCatalogProvider] {
        lock.lock()
        let snapshot = providersByKind
        lock.unlock()
        return MTVSourceKind.allCases.compactMap { snapshot[$0] }
    }

    public func registerUHDBridge(_ bridge: (any DonbyMTVUHDHostBridge)?) {
        lock.lock()
        uhdBridgeStorage = bridge
        lock.unlock()
    }

    public func uhdBridge() -> (any DonbyMTVUHDHostBridge)? {
        lock.lock()
        defer { lock.unlock() }
        return uhdBridgeStorage
    }

    public func registerHostSnapshotProvider(_ provider: (@Sendable () async -> MTVHostContextSnapshot)?) {
        lock.lock()
        hostSnapshotProviderStorage = provider
        lock.unlock()
    }

    private func snapshotProvider() -> (@Sendable () async -> MTVHostContextSnapshot)? {
        lock.lock()
        defer { lock.unlock() }
        return hostSnapshotProviderStorage
    }

    public func currentHostSnapshot() async -> MTVHostContextSnapshot {
        if let fn = snapshotProvider() {
            return await fn()
        }
        return MTVHostContextSnapshot()
    }
}
