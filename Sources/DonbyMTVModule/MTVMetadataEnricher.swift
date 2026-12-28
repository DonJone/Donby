import Foundation
import DonbyCore
import DonbyNetwork

// MARK: - User Metadata Overrides & Artist Alias Store

public struct MTVItemMetadataOverride: Codable, Hashable, Sendable {
    public let itemId: String
    public var title: String?
    public var artist: String?
    public var album: String?
    public var year: Int?
    public var contentKind: MTVContentKind?
    public var updatedAt: Date

    public init(
        itemId: String,
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil,
        year: Int? = nil,
        contentKind: MTVContentKind? = nil,
        updatedAt: Date = Date()
    ) {
        self.itemId = itemId
        self.title = title
        self.artist = artist
        self.album = album
        self.year = year
        self.contentKind = contentKind
        self.updatedAt = updatedAt
    }
}

public final class MTVMetadataOverrideStore: @unchecked Sendable {
    public static let shared = MTVMetadataOverrideStore()

    private struct Envelope: Codable {
        var version: Int = 1
        var overrides: [String: MTVItemMetadataOverride] = [:]
        var artistAliases: [String: String] = [:]
    }

    private let lock = NSLock()
    private let fileURL: URL
    private var envelope: Envelope?

    public init(baseDirectoryURL: URL? = nil) {
        let base = baseDirectoryURL ?? DonbyStoragePaths.applicationSupportDirectoryURL
            .appendingPathComponent("Donby", isDirectory: true)
        self.fileURL = base.appendingPathComponent("mtv_metadata_overrides.v1.json")
    }

    public func override(for itemId: String) -> MTVItemMetadataOverride? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().overrides[itemId]
    }

    public func allOverrides() -> [String: MTVItemMetadataOverride] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().overrides
    }

    public func setOverride(_ override: MTVItemMetadataOverride) {
        lock.lock()
        var env = loadLocked()
        env.overrides[override.itemId] = override
        envelope = env
        persistLocked(env)
        lock.unlock()
    }

    public func removeOverride(for itemId: String) {
        lock.lock()
        var env = loadLocked()
        env.overrides.removeValue(forKey: itemId)
        envelope = env
        persistLocked(env)
        lock.unlock()
    }

    public func artistAliases() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().artistAliases
    }

    public func setArtistAlias(from rawAlias: String, to canonicalName: String) {
        let norm = MTVMediaItem.normalizeToken(rawAlias)
        let target = canonicalName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !norm.isEmpty, !target.isEmpty else { return }
        lock.lock()
        var env = loadLocked()
        env.artistAliases[norm] = target
        envelope = env
        persistLocked(env)
        lock.unlock()
    }

    private func loadLocked() -> Envelope {
        if let envelope { return envelope }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Envelope.self, from: data) {
            self.envelope = decoded
            return decoded
        }
        let fresh = Envelope()
        self.envelope = fresh
        return fresh
    }

    private func persistLocked(_ env: Envelope) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(env) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - Persistent Metadata & Artist Portrait Enrichment Cache

public final class MTVMetadataCacheStore: @unchecked Sendable {
    public static let shared = MTVMetadataCacheStore()

    private struct CacheEnvelope: Codable {
        var version: Int = 1
        var byItemId: [String: MTVEnrichedMetadata] = [:]
        var artistAvatars: [String: String] = [:]
    }

    private let lock = NSLock()
    private let fileURL: URL
    private var envelope: CacheEnvelope?

    public init(baseDirectoryURL: URL? = nil) {
        let base = baseDirectoryURL ?? DonbyStoragePaths.applicationSupportDirectoryURL
            .appendingPathComponent("Donby", isDirectory: true)
        self.fileURL = base.appendingPathComponent("mtv_metadata_cache.v1.json")
    }

    public func metadata(for itemId: String) -> MTVEnrichedMetadata? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().byItemId[itemId]
    }

    public func artistAvatar(for artistName: String) -> String? {
        let norm = MTVMediaItem.normalizeToken(artistName)
        guard !norm.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().artistAvatars[norm]
    }

    public func store(metadata: MTVEnrichedMetadata, for itemId: String) {
        lock.lock()
        var env = loadLocked()
        env.byItemId[itemId] = metadata
        if let artist = metadata.artist,
           let avatar = metadata.artistAvatarURL,
           !avatar.isEmpty {
            let norm = MTVMediaItem.normalizeToken(artist)
            if !norm.isEmpty {
                env.artistAvatars[norm] = avatar
            }
        }
        envelope = env
        persistLocked(env)
        lock.unlock()
    }

    public func storeArtistAvatar(_ url: String, for artistName: String) {
        let norm = MTVMediaItem.normalizeToken(artistName)
        guard !norm.isEmpty, !url.isEmpty else { return }
        lock.lock()
        var env = loadLocked()
        env.artistAvatars[norm] = url
        envelope = env
        persistLocked(env)
        lock.unlock()
    }

    private func loadLocked() -> CacheEnvelope {
        if let envelope { return envelope }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(CacheEnvelope.self, from: data) {
            self.envelope = decoded
            return decoded
        }
        let fresh = CacheEnvelope()
        self.envelope = fresh
        return fresh
    }

    private func persistLocked(_ env: CacheEnvelope) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(env) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - Background Metadata & Portrait Enricher (UHD Credits + Official iTunes Search API)

public actor MTVMetadataEnricher {
    public static let shared = MTVMetadataEnricher()

    private let session: URLSession
    private let cacheStore: MTVMetadataCacheStore

    public init(
        session: URLSession = DonbyNetworkSession.sharedURLSession,
        cacheStore: MTVMetadataCacheStore = .shared
    ) {
        self.session = session
        self.cacheStore = cacheStore
    }

    /// Enriches a batch of items (unmatched artists or missing portraits) with bounded concurrency.
    public func enrichItems(
        _ items: [MTVMediaItem],
        host: MTVHostContextSnapshot,
        maxItems: Int = 40
    ) async -> [String: MTVEnrichedMetadata] {
        let candidates = items.filter { item in
            if item.artistConfidence == .userManual { return false }
            if let existing = cacheStore.metadata(for: item.id),
               existing.artist != nil,
               existing.artistAvatarURL != nil {
                return false
            }
            return item.artistConfidence == .unmatched || item.artist.isEmpty || item.artistAvatarURL == nil
        }.prefix(maxItems)

        guard !candidates.isEmpty else { return [:] }

        var results: [String: MTVEnrichedMetadata] = [:]
        let bridge = DonbyMTVSourceRegistry.shared.uhdBridge()

        await withTaskGroup(of: (String, MTVEnrichedMetadata?).self) { group in
            var active = 0
            let maxConcurrent = 4

            for item in candidates {
                if active >= maxConcurrent {
                    if let (id, meta) = await group.next(), let meta {
                        results[id] = meta
                    }
                    active -= 1
                }
                active += 1
                group.addTask { [weak self] in
                    guard let self else { return (item.id, nil) }
                    let meta = await self.enrichSingle(item: item, host: host, uhdBridge: bridge)
                    return (item.id, meta)
                }
            }

            for await (id, meta) in group {
                if let meta {
                    results[id] = meta
                }
            }
        }
        return results
    }

    private func enrichSingle(
        item: MTVMediaItem,
        host: MTVHostContextSnapshot,
        uhdBridge: (any DonbyMTVUHDHostBridge)?
    ) async -> MTVEnrichedMetadata? {
        var resolvedArtist: String? = item.artist.isEmpty ? nil : item.artist
        var resolvedAvatar: String? = item.artistAvatarURL
        var resolvedOriginalTitle: String? = item.originalTitle
        var resolvedConfidence: MTVArtistConfidence = item.artistConfidence
        var sourceLabel: String? = nil

        if item.sourceKind == .uhd,
           let uhdBridge,
           let serverId = item.playbackHint.embyServerId,
           let server = host.servers.first(where: { $0.id == serverId }) {
            if let uhdMeta = await uhdBridge.enrichItemMetadata(server: server, item: item) {
                if let artist = MTVArtistResolver.sanitizeCandidate(uhdMeta.artist, blockedSourceNames: [item.sourceName]) {
                    resolvedArtist = MTVArtistResolver.canonicalizeArtistName(artist)
                    resolvedConfidence = uhdMeta.confidence
                    sourceLabel = uhdMeta.sourceLabel
                }
                if let avatar = uhdMeta.artistAvatarURL, !avatar.isEmpty {
                    resolvedAvatar = avatar
                }
                if let orig = uhdMeta.originalTitle, !orig.isEmpty {
                    resolvedOriginalTitle = orig
                }
            }
        }

        if resolvedArtist == nil || resolvedAvatar == nil {
            let queryTerm = resolvedArtist ?? item.originalTitle ?? item.title
            if let itunes = await queryITunesArtist(term: queryTerm, hasKnownArtist: resolvedArtist != nil) {
                if resolvedArtist == nil,
                   let foundArtist = MTVArtistResolver.sanitizeCandidate(itunes.artistName, blockedSourceNames: [item.sourceName]) {
                    resolvedArtist = MTVArtistResolver.canonicalizeArtistName(foundArtist)
                    resolvedConfidence = .enrichedAPI
                    sourceLabel = "iTunes"
                }
                if resolvedAvatar == nil, let art = itunes.artworkURL {
                    resolvedAvatar = art
                }
            }
        }

        guard resolvedArtist != nil || resolvedAvatar != nil || resolvedOriginalTitle != nil else {
            return nil
        }

        let meta = MTVEnrichedMetadata(
            artist: resolvedArtist,
            artistAvatarURL: resolvedAvatar,
            originalTitle: resolvedOriginalTitle,
            album: item.album,
            year: item.year,
            confidence: resolvedArtist == nil ? .unmatched : resolvedConfidence,
            sourceLabel: sourceLabel
        )
        cacheStore.store(metadata: meta, for: item.id)
        return meta
    }

    private struct ITunesSearchEnvelope: Decodable {
        let results: [ITunesEntry]
    }

    private struct ITunesEntry: Decodable {
        let artistName: String?
        let artworkUrl100: String?
    }

    private func queryITunesArtist(term: String, hasKnownArtist: Bool) async -> (artistName: String?, artworkURL: String?)? {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 2 else { return nil }

        var comps = URLComponents(string: "https://itunes.apple.com/search")
        comps?.queryItems = [
            URLQueryItem(name: "term", value: cleaned),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: hasKnownArtist ? "album,musicVideo,song" : "musicVideo,album,song"),
            URLQueryItem(name: "limit", value: "3")
        ]
        guard let url = comps?.url else { return nil }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(ITunesSearchEnvelope.self, from: data)
            guard let first = decoded.results.first else { return nil }
            let highResArt = first.artworkUrl100?
                .replacingOccurrences(of: "100x100bb", with: "400x400bb")
            return (first.artistName, highResArt)
        } catch {
            return nil
        }
    }
}
