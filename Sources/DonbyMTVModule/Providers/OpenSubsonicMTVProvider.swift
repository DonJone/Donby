import Foundation
import CryptoKit
import Security
import DonbyCore

// MARK: - OpenSubsonic / Navidrome Models & Auth

public struct OpenSubsonicAuthParams: Equatable, Sendable {
    public let username: String
    public let token: String
    public let salt: String
    public let apiVersion: String
    public let clientName: String

    public init(
        username: String,
        token: String,
        salt: String,
        apiVersion: String = "1.16.1",
        clientName: String = "Donby"
    ) {
        self.username = username
        self.token = token
        self.salt = salt
        self.apiVersion = apiVersion
        self.clientName = clientName
    }
}

public enum OpenSubsonicError: LocalizedError, Equatable, Sendable {
    case invalidServerURL(String)
    case missingCredentials(String)
    case httpStatus(Int)
    case serverError(code: Int, message: String)
    case invalidResponsePayload

    public var errorDescription: String? {
        switch self {
        case .invalidServerURL(let raw):
            return "Invalid OpenSubsonic server URL: \(PlaybackDiagnosticsRedactor.redact(raw))"
        case .missingCredentials(let name):
            return "Missing OpenSubsonic credentials for account: \(name)"
        case .httpStatus(let code):
            return "OpenSubsonic HTTP error: \(code)"
        case .serverError(let code, let message):
            return "OpenSubsonic API error (\(code)): \(message)"
        case .invalidResponsePayload:
            return "Invalid OpenSubsonic JSON response payload"
        }
    }
}

public struct OpenSubsonicPingResult: Equatable, Sendable {
    public let ok: Bool
    public let version: String?
    public let serverType: String?
    public let serverVersion: String?
    public let isOpenSubsonic: Bool
}

public struct OpenSubsonicArtist: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let albumCount: Int?
    public let coverArt: String?
    public let artistImageUrl: String?

    public init(id: String, name: String, albumCount: Int? = nil, coverArt: String? = nil, artistImageUrl: String? = nil) {
        self.id = id; self.name = name; self.albumCount = albumCount
        self.coverArt = coverArt; self.artistImageUrl = artistImageUrl
    }
}

public struct OpenSubsonicAlbum: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let artist: String?
    public let artistId: String?
    public let coverArt: String?
    public let songCount: Int?
    public let duration: Int?
    public let year: Int?
    public let genre: String?

    public init(
        id: String, name: String, artist: String? = nil, artistId: String? = nil,
        coverArt: String? = nil, songCount: Int? = nil, duration: Int? = nil,
        year: Int? = nil, genre: String? = nil
    ) {
        self.id = id; self.name = name; self.artist = artist; self.artistId = artistId
        self.coverArt = coverArt; self.songCount = songCount; self.duration = duration
        self.year = year; self.genre = genre
    }
}

public struct OpenSubsonicSong: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let album: String?
    public let artist: String?
    public let track: Int?
    public let year: Int?
    public let duration: Int?
    public let bitRate: Int?
    public let size: Int64?
    public let suffix: String?
    public let contentType: String?
    public let coverArt: String?
    public let isVideo: Bool?
    public let path: String?
    public let samplingRate: Int?
    public let bitDepth: Int?

    public init(
        id: String, title: String, album: String? = nil, artist: String? = nil,
        track: Int? = nil, year: Int? = nil, duration: Int? = nil, bitRate: Int? = nil,
        size: Int64? = nil, suffix: String? = nil, contentType: String? = nil,
        coverArt: String? = nil, isVideo: Bool? = nil, path: String? = nil,
        samplingRate: Int? = nil, bitDepth: Int? = nil
    ) {
        self.id = id; self.title = title; self.album = album; self.artist = artist
        self.track = track; self.year = year; self.duration = duration; self.bitRate = bitRate
        self.size = size; self.suffix = suffix; self.contentType = contentType
        self.coverArt = coverArt; self.isVideo = isVideo; self.path = path
        self.samplingRate = samplingRate; self.bitDepth = bitDepth
    }
}

public struct OpenSubsonicAlbumDetail: Equatable, Sendable {
    public let album: OpenSubsonicAlbum
    public let songs: [OpenSubsonicSong]
}

public struct OpenSubsonicPlaylist: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let songCount: Int?
    public let duration: Int?
    public let coverArt: String?
    public let comment: String?
}

public struct OpenSubsonicPlaylistDetail: Equatable, Sendable {
    public let playlist: OpenSubsonicPlaylist
    public let entries: [OpenSubsonicSong]
}

// MARK: - OpenSubsonic Provider

public final class OpenSubsonicMTVProvider: DonbyMTVSourceCatalogProvider, @unchecked Sendable {
    public typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public static let apiVersion = "1.16.1"
    public static let clientName = "Donby"
    private static let videoExtensions: Set<String> = ["mp4", "m4v", "mkv", "mov", "webm", "ts", "m2ts"]
    private static let losslessExtensions: Set<String> = ["flac", "alac", "wav", "aiff", "aif", "dsf", "dff", "ape", "wv"]

    public let sourceKind: MTVSourceKind = .subsonic
    private let store: MTVExternalSourceStore
    private let fetcher: DataFetcher

    public init(
        store: MTVExternalSourceStore = .shared,
        session: URLSession = .shared
    ) {
        self.store = store
        self.fetcher = { request in
            try await session.data(for: request)
        }
    }

    public init(
        store: MTVExternalSourceStore,
        fetcher: @escaping DataFetcher
    ) {
        self.store = store
        self.fetcher = fetcher
    }

    // MARK: - Salted MD5 Auth & URL Builders

    public static func generateSalt(byteCount: Int = 12) -> String {
        var bytes = [UInt8](repeating: 0, count: max(6, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func makeAuthParams(
        username: String,
        password: String,
        salt: String? = nil
    ) -> OpenSubsonicAuthParams {
        let effectiveSalt = (salt?.isEmpty == false) ? salt! : generateSalt()
        let digest = Insecure.MD5.hash(data: Data((password + effectiveSalt).utf8))
        let token = digest.map { String(format: "%02x", $0) }.joined()
        return OpenSubsonicAuthParams(
            username: username,
            token: token,
            salt: effectiveSalt,
            apiVersion: apiVersion,
            clientName: clientName
        )
    }

    public static func buildEndpointURL(
        baseURL: String,
        endpoint: String,
        auth: OpenSubsonicAuthParams,
        extraQueryItems: [URLQueryItem] = []
    ) -> URL? {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty else { return nil }
        let normalizedBase = trimmedBase.hasSuffix("/") ? String(trimmedBase.dropLast()) : trimmedBase
        guard let root = URL(string: normalizedBase),
              let scheme = root.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              root.host?.isEmpty == false else {
            return nil
        }

        let cleanEndpoint = endpoint.hasPrefix("/") ? String(endpoint.dropFirst()) : endpoint
        let restPath = normalizedBase.lowercased().hasSuffix("/rest")
            ? "\(normalizedBase)/\(cleanEndpoint)"
            : "\(normalizedBase)/rest/\(cleanEndpoint)"

        guard var components = URLComponents(string: restPath) else { return nil }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "u", value: auth.username),
            URLQueryItem(name: "t", value: auth.token),
            URLQueryItem(name: "s", value: auth.salt),
            URLQueryItem(name: "v", value: auth.apiVersion),
            URLQueryItem(name: "c", value: auth.clientName),
            URLQueryItem(name: "f", value: "json")
        ]
        items.append(contentsOf: extraQueryItems)
        components.queryItems = items
        return components.url
    }

    public static func buildCoverArtURL(
        baseURL: String,
        coverArtId: String,
        auth: OpenSubsonicAuthParams,
        size: Int? = 600
    ) -> URL? {
        guard !coverArtId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var extra = [URLQueryItem(name: "id", value: coverArtId)]
        if let size, size > 0 {
            extra.append(URLQueryItem(name: "size", value: String(size)))
        }
        return buildEndpointURL(baseURL: baseURL, endpoint: "getCoverArt", auth: auth, extraQueryItems: extra)
    }

    public static func buildStreamURL(
        baseURL: String,
        songId: String,
        auth: OpenSubsonicAuthParams,
        format: String = "raw"
    ) -> URL? {
        guard !songId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var extra = [URLQueryItem(name: "id", value: songId)]
        if !format.isEmpty {
            extra.append(URLQueryItem(name: "format", value: format))
        }
        return buildEndpointURL(baseURL: baseURL, endpoint: "stream", auth: auth, extraQueryItems: extra)
    }

    // MARK: - OpenSubsonic REST API Calls

    public func ping(
        account: MTVSubsonicAccountConfig,
        password: String
    ) async throws -> OpenSubsonicPingResult {
        let auth = Self.makeAuthParams(username: account.username, password: password)
        let data = try await requestEndpoint(baseURL: account.serverURL, endpoint: "ping", auth: auth)
        return try Self.decodePingResponse(data)
    }

    public func getArtists(
        account: MTVSubsonicAccountConfig,
        password: String
    ) async throws -> [OpenSubsonicArtist] {
        let auth = Self.makeAuthParams(username: account.username, password: password)
        let data = try await requestEndpoint(baseURL: account.serverURL, endpoint: "getArtists", auth: auth)
        return try Self.decodeArtistsResponse(data)
    }

    public func getAlbumList2(
        account: MTVSubsonicAccountConfig,
        password: String,
        type: String = "recent",
        size: Int = 40,
        offset: Int = 0
    ) async throws -> [OpenSubsonicAlbum] {
        let auth = Self.makeAuthParams(username: account.username, password: password)
        let extra = [
            URLQueryItem(name: "type", value: type),
            URLQueryItem(name: "size", value: String(min(max(1, size), 500))),
            URLQueryItem(name: "offset", value: String(max(0, offset)))
        ]
        let data = try await requestEndpoint(baseURL: account.serverURL, endpoint: "getAlbumList2", auth: auth, extraQueryItems: extra)
        return try Self.decodeAlbumList2Response(data)
    }

    public func getAlbum(
        account: MTVSubsonicAccountConfig,
        password: String,
        albumId: String
    ) async throws -> OpenSubsonicAlbumDetail {
        let auth = Self.makeAuthParams(username: account.username, password: password)
        let data = try await requestEndpoint(
            baseURL: account.serverURL,
            endpoint: "getAlbum",
            auth: auth,
            extraQueryItems: [URLQueryItem(name: "id", value: albumId)]
        )
        return try Self.decodeAlbumDetailResponse(data)
    }

    public func getPlaylists(
        account: MTVSubsonicAccountConfig,
        password: String
    ) async throws -> [OpenSubsonicPlaylist] {
        let auth = Self.makeAuthParams(username: account.username, password: password)
        let data = try await requestEndpoint(baseURL: account.serverURL, endpoint: "getPlaylists", auth: auth)
        return try Self.decodePlaylistsResponse(data)
    }

    public func getPlaylist(
        account: MTVSubsonicAccountConfig,
        password: String,
        playlistId: String
    ) async throws -> OpenSubsonicPlaylistDetail {
        let auth = Self.makeAuthParams(username: account.username, password: password)
        let data = try await requestEndpoint(
            baseURL: account.serverURL,
            endpoint: "getPlaylist",
            auth: auth,
            extraQueryItems: [URLQueryItem(name: "id", value: playlistId)]
        )
        return try Self.decodePlaylistDetailResponse(data)
    }

    // MARK: - DonbyMTVSourceCatalogProvider

    public func discoverSources(host: MTVHostContextSnapshot) async -> [MTVSourceDescriptor] {
        store.loadSubsonicAccounts()
            .filter(\.isEnabled)
            .map { account in
                let hostLabel = URL(string: account.serverURL)?.host ?? account.username
                return MTVSourceDescriptor(
                    id: account.sourceId,
                    kind: .subsonic,
                    displayName: account.name.isEmpty ? "OpenSubsonic" : account.name,
                    subtitle: hostLabel,
                    isAvailable: store.subsonicPassword(for: account.id) != nil
                )
            }
    }

    public func fetchPartitions(
        for source: MTVSourceDescriptor,
        host: MTVHostContextSnapshot
    ) async -> [MTVLibraryPartitionOption] {
        guard let account = store.subsonicAccount(forSourceId: source.id),
              let password = store.subsonicPassword(for: account.id) else {
            return []
        }

        var options: [MTVLibraryPartitionOption] = [
            MTVLibraryPartitionOption(
                id: "recent-albums",
                sourceId: source.id,
                title: "Recent Albums",
                subtitle: account.name,
                isAutoMatchedConcert: false
            )
        ]

        if let playlists = try? await getPlaylists(account: account, password: password) {
            for playlist in playlists {
                options.append(MTVLibraryPartitionOption(
                    id: "playlist:\(playlist.id)",
                    sourceId: source.id,
                    title: playlist.name,
                    subtitle: playlist.songCount.map { "\($0) tracks" },
                    isAutoMatchedConcert: false
                ))
            }
        }
        return options
    }

    public func fetchItems(
        for source: MTVSourceDescriptor,
        selectedPartitionIds: Set<String>?,
        host: MTVHostContextSnapshot
    ) async throws -> [MTVMediaItem] {
        guard let account = store.subsonicAccount(forSourceId: source.id) else {
            return []
        }
        guard let password = store.subsonicPassword(for: account.id) else {
            throw OpenSubsonicError.missingCredentials(account.name)
        }

        let coverAuth = Self.makeAuthParams(username: account.username, password: password)
        var songsById: [String: OpenSubsonicSong] = [:]
        var orderedSongIds: [String] = []

        func appendSongs(_ songs: [OpenSubsonicSong]) {
            for song in songs {
                if songsById[song.id] == nil {
                    songsById[song.id] = song
                    orderedSongIds.append(song.id)
                }
            }
        }

        let filter = selectedPartitionIds?.isEmpty == false ? selectedPartitionIds! : nil
        let includeRecent = filter == nil || filter!.contains("recent-albums")

        if includeRecent {
            let albums = try await getAlbumList2(account: account, password: password, type: "recent", size: 20)
            for album in albums.prefix(12) {
                if let detail = try? await getAlbum(account: account, password: password, albumId: album.id) {
                    appendSongs(detail.songs)
                }
            }
        }

        if let filter {
            let playlistIds = filter
                .filter { $0.hasPrefix("playlist:") }
                .map { String($0.dropFirst("playlist:".count)) }
            for playlistId in playlistIds {
                if let detail = try? await getPlaylist(account: account, password: password, playlistId: playlistId) {
                    appendSongs(detail.entries)
                }
            }
        } else if orderedSongIds.isEmpty {
            let playlists = (try? await getPlaylists(account: account, password: password)) ?? []
            for playlist in playlists.prefix(6) {
                if let detail = try? await getPlaylist(account: account, password: password, playlistId: playlist.id) {
                    appendSongs(detail.entries)
                }
            }
        }

        return orderedSongIds.compactMap { songId in
            guard let song = songsById[songId] else { return nil }
            return Self.makeMediaItem(song: song, account: account, coverAuth: coverAuth)
        }
    }

    public func resolvePlayback(
        for item: MTVMediaItem,
        host: MTVHostContextSnapshot
    ) async throws -> ResolvedPlaybackResource? {
        guard item.sourceKind == .subsonic,
              let account = store.subsonicAccount(forSourceId: item.sourceId) else {
            return nil
        }
        guard let password = store.subsonicPassword(for: account.id) else {
            throw OpenSubsonicError.missingCredentials(account.name)
        }
        guard let songId = Self.extractSongId(from: item) else {
            return nil
        }

        // Mint a fresh random salt & salted MD5 token on-demand from Vault credentials.
        let auth = Self.makeAuthParams(username: account.username, password: password)
        guard let streamURL = Self.buildStreamURL(baseURL: account.serverURL, songId: songId, auth: auth, format: "raw") else {
            throw OpenSubsonicError.invalidServerURL(account.serverURL)
        }

        let container = item.codecBadge?.lowercased()
        let durationTicks = item.durationSeconds.map { Int64($0 * 10_000_000.0) }
        let mediaSource = MediaSourceInfo(
            id: songId,
            name: item.title,
            path: nil,
            sourceProtocol: "Http",
            container: container,
            runTimeTicks: durationTicks,
            supportsDirectPlay: true,
            supportsDirectStream: true,
            supportsTranscoding: false,
            isRemote: true
        )

        let safeRoute = "subsonic-direct-raw|\(PlaybackDiagnosticsRedactor.redact(account.serverURL))"
        return ResolvedPlaybackResource(
            streamURL: streamURL,
            originStreamURL: streamURL,
            headers: [:],
            playSessionId: "subsonic-\(UUID().uuidString)",
            mediaSource: mediaSource,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: safeRoute
        )
    }

    // MARK: - Item Mapping & Decoding

    public static func makeMediaItem(
        song: OpenSubsonicSong,
        account: MTVSubsonicAccountConfig,
        coverAuth: OpenSubsonicAuthParams
    ) -> MTVMediaItem {
        let lowerSuffix = (song.suffix ?? "").lowercased()
        let isVideo = (song.isVideo == true)
            || videoExtensions.contains(lowerSuffix)
            || (song.contentType?.lowercased().hasPrefix("video/") == true)

        let contentKind: MTVContentKind
        if isVideo {
            let lowerTitle = "\(song.title) \(song.album ?? "")".lowercased()
            let concertHints = ["concert", "live", "tour", "unplugged", "演唱会", "巡演", "现场", "音乐会"]
            contentKind = concertHints.contains(where: { lowerTitle.contains($0) }) ? .concert : .musicVideo
        } else {
            contentKind = .audioTrack
        }

        let artworkURL = song.coverArt.flatMap {
            buildCoverArtURL(baseURL: account.serverURL, coverArtId: $0, auth: coverAuth, size: 600)?.absoluteString
        }

        let qualityBadge = computeQualityBadge(song: song, isVideo: isVideo)
        let codecBadge = lowerSuffix.isEmpty ? nil : lowerSuffix.uppercased()
        let artistName = (song.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? song.artist!
            : account.name

        // Do NOT persist salted stream URL inside MTVMediaItem.playbackHint; resolvePlayback mints a fresh salted URL from Vault.
        let hint = MTVPlaybackHint(
            streamURLString: nil,
            headers: [:],
            localPath: nil,
            isAudioOnly: !isVideo,
            isBlurayISO: false,
            embyItemId: song.id
        )

        return MTVMediaItem(
            id: "\(account.sourceId):song:\(song.id)",
            sourceId: account.sourceId,
            sourceKind: .subsonic,
            sourceName: account.name.isEmpty ? "OpenSubsonic" : account.name,
            contentKind: contentKind,
            title: song.title,
            artist: artistName,
            album: song.album,
            year: song.year,
            durationSeconds: song.duration.map(Double.init),
            artworkURL: artworkURL,
            qualityBadge: qualityBadge,
            codecBadge: codecBadge,
            playbackHint: hint
        )
    }

    private static func computeQualityBadge(song: OpenSubsonicSong, isVideo: Bool) -> String? {
        if isVideo { return "MV" }
        let ext = (song.suffix ?? "").lowercased()
        if let bitDepth = song.bitDepth, bitDepth >= 24, let sr = song.samplingRate, sr >= 88_200 {
            return "Hi-Res"
        }
        if losslessExtensions.contains(ext) {
            return ext == "dsf" || ext == "dff" ? "DSD" : "Lossless"
        }
        if let bitRate = song.bitRate, bitRate > 0 {
            return "\(bitRate)kbps"
        }
        return nil
    }

    private static func extractSongId(from item: MTVMediaItem) -> String? {
        if let id = item.playbackHint.embyItemId, !id.isEmpty {
            return id
        }
        let marker = ":song:"
        if let range = item.id.range(of: marker) {
            let songId = String(item.id[range.upperBound...])
            return songId.isEmpty ? nil : songId
        }
        return nil
    }

    // MARK: - Pure JSON Decoders

    public static func decodePingResponse(_ data: Data) throws -> OpenSubsonicPingResult {
        let envelope = try decodeEnvelope(data)
        return OpenSubsonicPingResult(
            ok: envelope.status == "ok",
            version: envelope.version,
            serverType: envelope.type,
            serverVersion: envelope.serverVersion,
            isOpenSubsonic: envelope.openSubsonic ?? false
        )
    }

    public static func decodeArtistsResponse(_ data: Data) throws -> [OpenSubsonicArtist] {
        let envelope = try decodeEnvelope(data)
        let indices = envelope.artists?.index ?? []
        return indices.flatMap { $0.artist ?? [] }
    }

    public static func decodeAlbumList2Response(_ data: Data) throws -> [OpenSubsonicAlbum] {
        let envelope = try decodeEnvelope(data)
        return envelope.albumList2?.album ?? []
    }

    public static func decodeAlbumDetailResponse(_ data: Data) throws -> OpenSubsonicAlbumDetail {
        let envelope = try decodeEnvelope(data)
        guard let raw = envelope.album else {
            throw OpenSubsonicError.invalidResponsePayload
        }
        let album = OpenSubsonicAlbum(
            id: raw.id,
            name: raw.name,
            artist: raw.artist,
            artistId: raw.artistId,
            coverArt: raw.coverArt,
            songCount: raw.songCount,
            duration: raw.duration,
            year: raw.year,
            genre: raw.genre
        )
        return OpenSubsonicAlbumDetail(album: album, songs: raw.song ?? [])
    }

    public static func decodePlaylistsResponse(_ data: Data) throws -> [OpenSubsonicPlaylist] {
        let envelope = try decodeEnvelope(data)
        return envelope.playlists?.playlist ?? []
    }

    public static func decodePlaylistDetailResponse(_ data: Data) throws -> OpenSubsonicPlaylistDetail {
        let envelope = try decodeEnvelope(data)
        guard let raw = envelope.playlist else {
            throw OpenSubsonicError.invalidResponsePayload
        }
        let playlist = OpenSubsonicPlaylist(
            id: raw.id,
            name: raw.name,
            songCount: raw.songCount,
            duration: raw.duration,
            coverArt: raw.coverArt,
            comment: raw.comment
        )
        return OpenSubsonicPlaylistDetail(playlist: playlist, entries: raw.entry ?? [])
    }

    private func requestEndpoint(
        baseURL: String,
        endpoint: String,
        auth: OpenSubsonicAuthParams,
        extraQueryItems: [URLQueryItem] = []
    ) async throws -> Data {
        guard let url = Self.buildEndpointURL(baseURL: baseURL, endpoint: endpoint, auth: auth, extraQueryItems: extraQueryItems) else {
            throw OpenSubsonicError.invalidServerURL(baseURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await fetcher(request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            DonbyLogger.shared.log(
                "OpenSubsonic \(endpoint) failed HTTP \(http.statusCode) url=\(PlaybackDiagnosticsRedactor.redact(url.absoluteString))",
                level: .warning,
                subsystem: "MTV"
            )
            throw OpenSubsonicError.httpStatus(http.statusCode)
        }
        return data
    }

    private static func decodeEnvelope(_ data: Data) throws -> SubsonicResponseBody {
        guard let root = try? JSONDecoder().decode(SubsonicResponseWrapper.self, from: data) else {
            throw OpenSubsonicError.invalidResponsePayload
        }
        let body = root.subsonicResponse
        if body.status != "ok" {
            throw OpenSubsonicError.serverError(
                code: body.error?.code ?? -1,
                message: body.error?.message ?? "Unknown OpenSubsonic error"
            )
        }
        return body
    }

    private struct SubsonicResponseWrapper: Decodable {
        let subsonicResponse: SubsonicResponseBody

        enum CodingKeys: String, CodingKey {
            case subsonicResponse = "subsonic-response"
        }
    }

    private struct SubsonicErrorPayload: Decodable {
        let code: Int?
        let message: String?
    }

    private struct SubsonicArtistIndex: Decodable {
        let name: String?
        let artist: [OpenSubsonicArtist]?
    }

    private struct SubsonicArtistsContainer: Decodable {
        let index: [SubsonicArtistIndex]?
    }

    private struct SubsonicAlbumListContainer: Decodable {
        let album: [OpenSubsonicAlbum]?
    }

    private struct SubsonicAlbumDetailRaw: Decodable {
        let id: String
        let name: String
        let artist: String?
        let artistId: String?
        let coverArt: String?
        let songCount: Int?
        let duration: Int?
        let year: Int?
        let genre: String?
        let song: [OpenSubsonicSong]?
    }

    private struct SubsonicPlaylistsContainer: Decodable {
        let playlist: [OpenSubsonicPlaylist]?
    }

    private struct SubsonicPlaylistDetailRaw: Decodable {
        let id: String
        let name: String
        let songCount: Int?
        let duration: Int?
        let coverArt: String?
        let comment: String?
        let entry: [OpenSubsonicSong]?
    }

    private struct SubsonicResponseBody: Decodable {
        let status: String
        let version: String?
        let type: String?
        let serverVersion: String?
        let openSubsonic: Bool?
        let error: SubsonicErrorPayload?
        let artists: SubsonicArtistsContainer?
        let albumList2: SubsonicAlbumListContainer?
        let album: SubsonicAlbumDetailRaw?
        let playlists: SubsonicPlaylistsContainer?
        let playlist: SubsonicPlaylistDetailRaw?
    }
}
