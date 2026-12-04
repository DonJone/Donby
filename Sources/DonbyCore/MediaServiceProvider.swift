import Foundation

public enum DonbyPlaybackReportKind: String, Sendable {
    case progress
    case stopped
    case finished
}

/// Unified cross-server person profile metadata returned by standard Emby/Jellyfin or extension providers.
public struct DonbyPersonProfile: Equatable, Sendable {
    public let id: String
    public let name: String
    public let overview: String?
    public let tmdbId: String?
    public let imdbId: String?
    public let imageURL: String?
    public let primaryImageTag: String?
    public var isFavorite: Bool?
    public let supportsFavorite: Bool

    public init(
        id: String,
        name: String,
        overview: String? = nil,
        tmdbId: String? = nil,
        imdbId: String? = nil,
        imageURL: String? = nil,
        primaryImageTag: String? = nil,
        isFavorite: Bool? = nil,
        supportsFavorite: Bool = false
    ) {
        self.id = id
        self.name = name
        self.overview = overview
        self.tmdbId = tmdbId
        self.imdbId = imdbId
        self.imageURL = imageURL
        self.primaryImageTag = primaryImageTag
        self.isFavorite = isFavorite
        self.supportsFavorite = supportsFavorite
    }
}

/// Paginated filmography page for a person from one server.
public struct DonbyPersonWorksPage: Sendable {
    public let items: [EmbyItem]
    public let totalCount: Int?
    public let nextCursor: String?
    public let hasMore: Bool

    public init(items: [EmbyItem], totalCount: Int? = nil, nextCursor: String? = nil, hasMore: Bool = false) {
        self.items = items
        self.totalCount = totalCount
        self.nextCursor = nextCursor
        self.hasMore = hasMore
    }
}

/// Extension seam allowing optional service modules (such as DonbyUHDModule)
/// to register protocol-specific API providers without hard-coupling DonbyCore or DonbyNetwork.
public protocol DonbyMediaServiceProvider: Sendable {
    var serverType: ServerType { get }

    func fetchItemDetail(server: EmbyServerConfig, item: EmbyItem) async throws -> EmbyItem
    func resolvePlaybackResource(
        server: EmbyServerConfig,
        item: EmbyItem,
        preferredSourceId: String?,
        preferredPreset: PreferredVersionPreset,
        enable302Cache: Bool
    ) async throws -> ResolvedPlaybackResource
    func fetchSeasons(server: EmbyServerConfig, tvId: String) async throws -> [EmbyItem]
    func fetchSeasonEpisodes(
        server: EmbyServerConfig,
        tvId: String,
        seasonId: String,
        seasonNumber: Int?,
        seriesName: String?
    ) async throws -> [EmbyItem]
    func search(server: EmbyServerConfig, query: String, limit: Int) async throws -> (items: [EmbyItem], truncated: Bool)
    func prewarmPlayback(server: EmbyServerConfig, item: EmbyItem?) async
    func reportPlayback(
        server: EmbyServerConfig,
        kind: DonbyPlaybackReportKind,
        item: EmbyItem,
        assetId: String,
        positionSeconds: Double
    ) async
    func setFavorite(server: EmbyServerConfig, item: EmbyItem, isFavorite: Bool) async throws
    func setPlayed(server: EmbyServerConfig, item: EmbyItem, isPlayed: Bool) async throws
    func pingLine(server: EmbyServerConfig, line: ServerLineInfo?) async -> Int?
    func invalidateCaches(serverId: UUID) async
    func prewarmEdgeRoutes(server: EmbyServerConfig) async -> [URL]
    func fetchPersonProfile(server: EmbyServerConfig, personId: String) async throws -> DonbyPersonProfile?
    func fetchPersonWorks(
        server: EmbyServerConfig,
        personId: String,
        mediaType: String?,
        sortBy: String,
        limit: Int,
        cursor: String?
    ) async throws -> DonbyPersonWorksPage
    func setPersonFavorite(server: EmbyServerConfig, personId: String, isFavorite: Bool) async throws -> Bool
    func searchByTmdbId(server: EmbyServerConfig, tmdbId: Int, mediaType: String?) async -> [EmbyItem]
}

public extension DonbyMediaServiceProvider {
    func prewarmEdgeRoutes(server: EmbyServerConfig) async -> [URL] {
        []
    }

    func fetchPersonProfile(server: EmbyServerConfig, personId: String) async throws -> DonbyPersonProfile? {
        nil
    }

    func fetchPersonWorks(
        server: EmbyServerConfig,
        personId: String,
        mediaType: String?,
        sortBy: String,
        limit: Int,
        cursor: String?
    ) async throws -> DonbyPersonWorksPage {
        DonbyPersonWorksPage(items: [], totalCount: 0, nextCursor: nil, hasMore: false)
    }

    func setPersonFavorite(server: EmbyServerConfig, personId: String, isFavorite: Bool) async throws -> Bool {
        false
    }

    func searchByTmdbId(server: EmbyServerConfig, tmdbId: Int, mediaType: String?) async -> [EmbyItem] {
        []
    }
}

/// Thread-safe runtime registry for optional media service modules.
public final class DonbyMediaServiceRegistry: @unchecked Sendable {
    public static let shared = DonbyMediaServiceRegistry()

    private let lock = NSLock()
    private var providers: [ServerType: DonbyMediaServiceProvider] = [:]

    private init() {}

    public func register(_ provider: DonbyMediaServiceProvider) {
        lock.lock()
        providers[provider.serverType] = provider
        lock.unlock()
    }

    public func unregister(serverType: ServerType) {
        lock.lock()
        providers.removeValue(forKey: serverType)
        lock.unlock()
    }

    public func provider(for serverType: ServerType) -> DonbyMediaServiceProvider? {
        lock.lock()
        defer { lock.unlock() }
        return providers[serverType]
    }

    public func isRegistered(_ serverType: ServerType) -> Bool {
        provider(for: serverType) != nil
    }
}

/// Tracks provisional enablement of an optional extension service inside the Add/Edit Server flow:
/// clicking a disabled extension enables it provisionally, committing a server keeps it enabled,
/// and switching away or cancelling reverts it to disabled.
public struct DonbyExtensionProvisionalState: Equatable, Sendable {
    public let wasEnabledOnOpen: Bool
    public private(set) var hasProvisionallyEnabled: Bool = false
    public private(set) var didCommit: Bool = false

    public init(wasEnabledOnOpen: Bool) {
        self.wasEnabledOnOpen = wasEnabledOnOpen
    }

    /// Returns the desired extension enabled state if a change is needed, or `nil` if no change is needed.
    public mutating func handleSelection(isExtensionType: Bool, isExtensionAvailable: Bool, currentlyEnabled: Bool) -> Bool? {
        guard isExtensionAvailable else { return nil }
        if isExtensionType {
            if !currentlyEnabled {
                hasProvisionallyEnabled = true
                return true
            }
            return nil
        } else if hasProvisionallyEnabled && !wasEnabledOnOpen {
            hasProvisionallyEnabled = false
            return false
        }
        return nil
    }

    public mutating func markCommitted() {
        didCommit = true
        hasProvisionallyEnabled = false
    }

    /// Returns `false` if the provisional activation should be reverted on cancel/dismiss, or `nil` otherwise.
    public mutating func revertIfAbandoned() -> Bool? {
        guard !didCommit, hasProvisionallyEnabled, !wasEnabledOnOpen else {
            return nil
        }
        hasProvisionallyEnabled = false
        return false
    }
}

public extension EmbyServerConfig {
    /// Finds an existing configured UHDNow server belonging to the same account (matching by non-empty `userId`,
    /// or case-insensitive `username` fallback when `userId` is unavailable on either record).
    static func matchingUHDAccountIndex(
        for candidate: EmbyServerConfig,
        in existingServers: [EmbyServerConfig]
    ) -> Int? {
        guard candidate.type == .uhdNative else { return nil }
        let candUserId = candidate.userId.trimmingCharacters(in: .whitespacesAndNewlines)
        let candUsername = candidate.username.trimmingCharacters(in: .whitespacesAndNewlines)

        if !candUserId.isEmpty {
            if let idx = existingServers.firstIndex(where: { existing in
                existing.type == .uhdNative
                    && !existing.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && existing.userId.trimmingCharacters(in: .whitespacesAndNewlines) == candUserId
            }) {
                return idx
            }
        }

        if !candUsername.isEmpty {
            return existingServers.firstIndex { existing in
                existing.type == .uhdNative
                    && !existing.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && existing.username.trimmingCharacters(in: .whitespacesAndNewlines)
                        .caseInsensitiveCompare(candUsername) == .orderedSame
            }
        }
        return nil
    }

    /// Reuses an existing UHDNow server's identity and local preferences when re-authenticating the same account.
    func mergedWithExistingUHDAccount(_ existing: EmbyServerConfig) -> EmbyServerConfig {
        var merged = self
        merged.id = existing.id
        let existingName = existing.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !existingName.isEmpty && (merged.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || merged.name == "UHDNow") {
            merged.name = existing.name
        }
        if merged.note.isEmpty && !existing.note.isEmpty {
            merged.note = existing.note
        }
        merged.isDefaultHome = existing.isDefaultHome
        if merged.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !existing.username.isEmpty {
            merged.username = existing.username
        }
        if merged.userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !existing.userId.isEmpty {
            merged.userId = existing.userId
        }
        let manualExisting = existing.backupLines.filter { !$0.isAutoSynced }
        if !manualExisting.isEmpty {
            let existingURLs = Set(merged.backupLines.map(\.url))
            merged.backupLines.append(contentsOf: manualExisting.filter { !existingURLs.contains($0.url) })
        }
        if let prevLineId = existing.selectedLineId,
           let prevLine = existing.backupLines.first(where: { $0.id == prevLineId }) {
            if let matched = merged.backupLines.first(where: {
                ($0.domainId != nil && $0.domainId == prevLine.domainId) || $0.url == prevLine.url
            }) {
                merged.selectedLineId = matched.id
            }
        }
        return merged
    }
}
