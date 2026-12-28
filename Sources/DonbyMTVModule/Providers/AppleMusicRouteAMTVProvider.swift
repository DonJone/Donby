import Foundation
import DonbyCore

// MARK: - iTunes Search API Models (Ad-Hoc Safe, Zero MusicKit Entitlement)

public enum ITunesSearchEntity: String, CaseIterable, Sendable {
    case musicArtist = "musicArtist"
    case album = "album"
    case musicVideo = "musicVideo"
    case song = "song"
}

public struct ITunesSearchResultItem: Codable, Hashable, Sendable {
    public let wrapperType: String?
    public let kind: String?
    public let artistId: Int?
    public let collectionId: Int?
    public let trackId: Int?
    public let artistName: String?
    public let collectionName: String?
    public let trackName: String?
    public let artistViewUrl: String?
    public let collectionViewUrl: String?
    public let trackViewUrl: String?
    public let previewUrl: String?
    public let artworkUrl100: String?
    public let releaseDate: String?
    public let trackTimeMillis: Int?
    public let primaryGenreName: String?

    public init(
        wrapperType: String? = nil,
        kind: String? = nil,
        artistId: Int? = nil,
        collectionId: Int? = nil,
        trackId: Int? = nil,
        artistName: String? = nil,
        collectionName: String? = nil,
        trackName: String? = nil,
        artistViewUrl: String? = nil,
        collectionViewUrl: String? = nil,
        trackViewUrl: String? = nil,
        previewUrl: String? = nil,
        artworkUrl100: String? = nil,
        releaseDate: String? = nil,
        trackTimeMillis: Int? = nil,
        primaryGenreName: String? = nil
    ) {
        self.wrapperType = wrapperType
        self.kind = kind
        self.artistId = artistId
        self.collectionId = collectionId
        self.trackId = trackId
        self.artistName = artistName
        self.collectionName = collectionName
        self.trackName = trackName
        self.artistViewUrl = artistViewUrl
        self.collectionViewUrl = collectionViewUrl
        self.trackViewUrl = trackViewUrl
        self.previewUrl = previewUrl
        self.artworkUrl100 = artworkUrl100
        self.releaseDate = releaseDate
        self.trackTimeMillis = trackTimeMillis
        self.primaryGenreName = primaryGenreName
    }
}

public enum AppleMusicRouteAError: LocalizedError, Equatable, Sendable {
    case invalidSearchParameters
    case httpStatus(Int)
    case invalidResponsePayload

    public var errorDescription: String? {
        switch self {
        case .invalidSearchParameters:
            return "Invalid iTunes Search API parameters"
        case .httpStatus(let code):
            return "iTunes Search API HTTP error: \(code)"
        case .invalidResponsePayload:
            return "Invalid iTunes Search API JSON payload"
        }
    }
}

// MARK: - AppleScript Injection-Hardened Music.app Controller

public enum AppleMusicScriptError: LocalizedError, Equatable, Sendable {
    case invalidControlCharacter
    case emptyInput
    case inputTooLong(maxLength: Int)
    case invalidDeepLinkURL
    case executionFailed(exitCode: Int32, stderr: String)

    public var errorDescription: String? {
        switch self {
        case .invalidControlCharacter:
            return "AppleScript input contains disallowed control characters"
        case .emptyInput:
            return "AppleScript input cannot be empty"
        case .inputTooLong(let maxLength):
            return "AppleScript input exceeds maximum length (\(maxLength))"
        case .invalidDeepLinkURL:
            return "Invalid Apple Music deep-link URL"
        case .executionFailed(let code, let stderr):
            return "AppleScript execution failed (exit=\(code)): \(stderr)"
        }
    }
}

public struct AppleMusicCommandOutput: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Controls macOS `Music.app` via `/usr/bin/osascript` (stdin) and `/usr/bin/open` directly
/// with zero shell invocation and strict AppleScript literal escaping.
public final class AppleMusicScriptController: @unchecked Sendable {
    public typealias CommandRunner = @Sendable (_ executablePath: String, _ arguments: [String], _ stdinData: Data?) async throws -> AppleMusicCommandOutput

    public static let shared = AppleMusicScriptController()
    public static let maxInputLength = 256

    private static let allowedAppleHosts: Set<String> = [
        "music.apple.com",
        "itunes.apple.com",
        "geo.music.apple.com",
        "geo.itunes.apple.com"
    ]

    private let runner: CommandRunner

    public init(runner: CommandRunner? = nil) {
        self.runner = runner ?? { executablePath, arguments, stdinData in
            try await Self.defaultProcessRunner(
                executablePath: executablePath,
                arguments: arguments,
                stdinData: stdinData
            )
        }
    }

    /// Validates and escapes an untrusted string for safe embedding inside an AppleScript
    /// double-quoted string literal (`"..."`).
    ///
    /// Rejects `\0`, `\r`, `\n`, all ASCII/Unicode control characters (`Cc`), and Unicode
    /// line/paragraph separators (`U+2028`, `U+2029`). Escapes `\` first, then `"`.
    public static func escapeAppleScriptString(_ raw: String) throws -> String {
        guard raw.count <= maxInputLength else {
            throw AppleMusicScriptError.inputTooLong(maxLength: maxInputLength)
        }
        for scalar in raw.unicodeScalars {
            if scalar == "\0" || scalar == "\r" || scalar == "\n" {
                throw AppleMusicScriptError.invalidControlCharacter
            }
            if CharacterSet.controlCharacters.contains(scalar) {
                throw AppleMusicScriptError.invalidControlCharacter
            }
            if scalar.value == 0x2028 || scalar.value == 0x2029 {
                throw AppleMusicScriptError.invalidControlCharacter
            }
        }
        var escaped = ""
        escaped.reserveCapacity(raw.count + 8)
        for ch in raw {
            if ch == "\\" {
                escaped.append("\\\\")
            } else if ch == "\"" {
                escaped.append("\\\"")
            } else {
                escaped.append(ch)
            }
        }
        return escaped
    }

    /// Builds a hardened AppleScript snippet that activates `Music.app`, searches the user's
    /// library playlist for the escaped track/artist query, and plays the first match.
    public static func buildPlaySearchScript(
        trackName: String,
        artistName: String
    ) throws -> String {
        let escapedTrack = try escapeAppleScriptString(trackName)
        let escapedArtist = try escapeAppleScriptString(artistName)

        let trimmedTrack = escapedTrack.trimmingCharacters(in: .whitespaces)
        guard !trimmedTrack.isEmpty else {
            throw AppleMusicScriptError.emptyInput
        }
        let trimmedArtist = escapedArtist.trimmingCharacters(in: .whitespaces)
        let queryLiteral = trimmedArtist.isEmpty ? trimmedTrack : "\(trimmedTrack) \(trimmedArtist)"

        return """
        tell application "Music"
            activate
            set searchQuery to "\(queryLiteral)"
            set foundTracks to (search library playlist 1 for searchQuery)
            if (count of foundTracks) > 0 then
                play item 1 of foundTracks
            end if
        end tell
        """
    }

    public static func validateDeepLinkURL(_ url: URL) throws -> URL {
        let absolute = url.absoluteString
        _ = try escapeAppleScriptString(absolute)
        guard let scheme = url.scheme?.lowercased(),
              scheme == "music" || scheme == "https" else {
            throw AppleMusicScriptError.invalidDeepLinkURL
        }
        if let host = url.host?.lowercased(), !host.isEmpty {
            guard allowedAppleHosts.contains(host) else {
                throw AppleMusicScriptError.invalidDeepLinkURL
            }
        } else if scheme == "https" {
            throw AppleMusicScriptError.invalidDeepLinkURL
        }
        return url
    }

    // MARK: - Playback Control Operations

    public func play() async throws {
        try await runAppleScript("tell application \"Music\" to play")
    }

    public func pause() async throws {
        try await runAppleScript("tell application \"Music\" to pause")
    }

    public func togglePlayPause() async throws {
        try await runAppleScript("tell application \"Music\" to playpause")
    }

    public func nextTrack() async throws {
        try await runAppleScript("tell application \"Music\" to next track")
    }

    public func previousTrack() async throws {
        try await runAppleScript("tell application \"Music\" to previous track")
    }

    public func playSearch(trackName: String, artistName: String) async throws {
        let script = try Self.buildPlaySearchScript(trackName: trackName, artistName: artistName)
        try await runAppleScript(script)
    }

    public func openURL(_ url: URL) async throws {
        let validated = try Self.validateDeepLinkURL(url)
        let output = try await runner("/usr/bin/open", [validated.absoluteString], nil)
        guard output.exitCode == 0 else {
            throw AppleMusicScriptError.executionFailed(exitCode: output.exitCode, stderr: output.stderr)
        }
    }

    private func runAppleScript(_ script: String) async throws {
        // Pass AppleScript source via stdin (`-`) directly to `/usr/bin/osascript` with zero shell invocation.
        let output = try await runner("/usr/bin/osascript", ["-"], Data(script.utf8))
        guard output.exitCode == 0 else {
            throw AppleMusicScriptError.executionFailed(exitCode: output.exitCode, stderr: output.stderr)
        }
    }

    private static func defaultProcessRunner(
        executablePath: String,
        arguments: [String],
        stdinData: Data?
    ) async throws -> AppleMusicCommandOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let stdinPipe: Pipe?
                if stdinData != nil {
                    let pipe = Pipe()
                    process.standardInput = pipe
                    stdinPipe = pipe
                } else {
                    stdinPipe = nil
                }

                do {
                    try process.run()
                    if let stdinData, let stdinPipe {
                        stdinPipe.fileHandleForWriting.write(stdinData)
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                    process.waitUntilExit()
                    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    let result = AppleMusicCommandOutput(
                        exitCode: process.terminationStatus,
                        stdout: String(data: outData, encoding: .utf8) ?? "",
                        stderr: String(data: errData, encoding: .utf8) ?? ""
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - Apple Music Route A Catalog Provider

public final class AppleMusicRouteAMTVProvider: DonbyMTVSourceCatalogProvider, @unchecked Sendable {
    public typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public static let searchEndpoint = "https://itunes.apple.com/search"
    private static let allowedAppleWebHosts: Set<String> = [
        "music.apple.com",
        "itunes.apple.com",
        "geo.music.apple.com",
        "geo.itunes.apple.com"
    ]
    private static let concertKeywords: [String] = [
        "concert", "live", "tour", "unplugged", "演唱会", "巡演", "现场", "音乐会"
    ]

    public let sourceKind: MTVSourceKind = .appleMusic
    private let store: MTVExternalSourceStore
    private let fetcher: DataFetcher
    public let scriptController: AppleMusicScriptController

    public init(
        store: MTVExternalSourceStore = .shared,
        session: URLSession = .shared,
        scriptController: AppleMusicScriptController = .shared
    ) {
        self.store = store
        self.fetcher = { request in
            try await session.data(for: request)
        }
        self.scriptController = scriptController
    }

    public init(
        store: MTVExternalSourceStore,
        scriptController: AppleMusicScriptController = .shared,
        fetcher: @escaping DataFetcher
    ) {
        self.store = store
        self.scriptController = scriptController
        self.fetcher = fetcher
    }

    // MARK: - Official Public iTunes Search API

    public static func buildSearchURL(
        term: String,
        country: String = "CN",
        media: String = "music",
        entity: ITunesSearchEntity,
        limit: Int = 25
    ) -> URL? {
        let trimmedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTerm.isEmpty,
              var components = URLComponents(string: searchEndpoint) else {
            return nil
        }
        let normalizedCountry = country.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let effectiveCountry = normalizedCountry.count == 2 ? normalizedCountry : "US"
        let clampedLimit = min(max(1, limit), 200)

        components.queryItems = [
            URLQueryItem(name: "term", value: trimmedTerm),
            URLQueryItem(name: "country", value: effectiveCountry),
            URLQueryItem(name: "media", value: entity == .musicVideo ? "musicVideo" : media),
            URLQueryItem(name: "entity", value: entity.rawValue),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        return components.url
    }

    public static func decodeSearchResponse(_ data: Data) throws -> [ITunesSearchResultItem] {
        guard let decoded = try? JSONDecoder().decode(ITunesSearchEnvelope.self, from: data) else {
            throw AppleMusicRouteAError.invalidResponsePayload
        }
        return decoded.results
    }

    public static func buildMusicDeepLink(
        trackViewURL: String? = nil,
        collectionViewURL: String? = nil,
        artistViewURL: String? = nil,
        countryCode: String = "US",
        trackId: Int? = nil,
        collectionId: Int? = nil
    ) -> URL? {
        let candidates = [trackViewURL, collectionViewURL, artistViewURL].compactMap { $0 }
        for raw in candidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  (try? AppleMusicScriptController.escapeAppleScriptString(trimmed)) != nil,
                  var components = URLComponents(string: trimmed),
                  let host = components.host?.lowercased(),
                  allowedAppleWebHosts.contains(host) else {
                continue
            }
            components.scheme = "music"
            components.host = "music.apple.com"
            if let queryItems = components.queryItems {
                let safeItems = queryItems.filter { $0.name == "i" || $0.name == "l" }
                components.queryItems = safeItems.isEmpty ? nil : safeItems
            }
            if let url = components.url {
                return url
            }
        }

        let cc = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveCC = cc.count == 2 ? cc : "us"
        if let trackId, trackId > 0 {
            return URL(string: "music://music.apple.com/\(effectiveCC)/song/\(trackId)")
        }
        if let collectionId, collectionId > 0 {
            return URL(string: "music://music.apple.com/\(effectiveCC)/album/\(collectionId)")
        }
        return nil
    }

    public func search(
        term: String,
        entity: ITunesSearchEntity,
        country: String? = nil,
        limit: Int? = nil
    ) async throws -> [ITunesSearchResultItem] {
        let config = store.loadAppleMusicConfig()
        let effectiveCountry = country ?? config.countryCode
        let effectiveLimit = limit ?? config.searchLimit
        guard let url = Self.buildSearchURL(
            term: term,
            country: effectiveCountry,
            entity: entity,
            limit: effectiveLimit
        ) else {
            throw AppleMusicRouteAError.invalidSearchParameters
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await fetcher(request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            DonbyLogger.shared.log(
                "iTunes Search API failed HTTP \(http.statusCode) url=\(PlaybackDiagnosticsRedactor.redact(url.absoluteString))",
                level: .warning,
                subsystem: "MTV"
            )
            throw AppleMusicRouteAError.httpStatus(http.statusCode)
        }
        return try Self.decodeSearchResponse(data)
    }

    // MARK: - DonbyMTVSourceCatalogProvider

    public func discoverSources(host: MTVHostContextSnapshot) async -> [MTVSourceDescriptor] {
        let config = store.loadAppleMusicConfig()
        guard config.isEnabled else { return [] }
        return [
            MTVSourceDescriptor(
                id: MTVAppleMusicRouteAConfig.sourceId,
                kind: .appleMusic,
                displayName: "Apple Music",
                subtitle: "Route A (\(config.countryCode))",
                isAvailable: true
            )
        ]
    }

    public func fetchPartitions(
        for source: MTVSourceDescriptor,
        host: MTVHostContextSnapshot
    ) async -> [MTVLibraryPartitionOption] {
        guard source.id == MTVAppleMusicRouteAConfig.sourceId else { return [] }
        return [
            MTVLibraryPartitionOption(
                id: "musicVideo",
                sourceId: source.id,
                title: "Music Videos",
                subtitle: "iTunes Catalog",
                isAutoMatchedConcert: true
            ),
            MTVLibraryPartitionOption(
                id: "song",
                sourceId: source.id,
                title: "Songs",
                subtitle: "iTunes Catalog",
                isAutoMatchedConcert: false
            )
        ]
    }

    public func fetchItems(
        for source: MTVSourceDescriptor,
        selectedPartitionIds: Set<String>?,
        host: MTVHostContextSnapshot
    ) async throws -> [MTVMediaItem] {
        let config = store.loadAppleMusicConfig()
        guard config.isEnabled else { return [] }
        let query = config.defaultSearchTerm.isEmpty ? "Live Concert" : config.defaultSearchTerm

        let filter = selectedPartitionIds?.isEmpty == false ? selectedPartitionIds : nil
        let wantVideos = filter?.contains("musicVideo") ?? config.includeMusicVideos
        let wantSongs = filter?.contains("song") ?? config.includeSongs

        var results: [MTVMediaItem] = []
        var seenIds: Set<String> = []

        if wantVideos {
            let videos = try await search(term: query, entity: .musicVideo, country: config.countryCode, limit: config.searchLimit)
            for raw in videos {
                if let item = Self.makeMediaItem(from: raw, countryCode: config.countryCode),
                   seenIds.insert(item.id).inserted {
                    results.append(item)
                }
            }
        }
        if wantSongs {
            let songs = try await search(term: query, entity: .song, country: config.countryCode, limit: config.searchLimit)
            for raw in songs {
                if let item = Self.makeMediaItem(from: raw, countryCode: config.countryCode),
                   seenIds.insert(item.id).inserted {
                    results.append(item)
                }
            }
        }
        return results
    }

    public func resolvePlayback(
        for item: MTVMediaItem,
        host: MTVHostContextSnapshot
    ) async throws -> ResolvedPlaybackResource? {
        guard item.sourceKind == .appleMusic,
              let previewString = item.playbackHint.streamURLString,
              let previewURL = URL(string: previewString),
              let scheme = previewURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }

        let ext = (previewURL.lastPathComponent as NSString).pathExtension.lowercased()
        let mediaSource = MediaSourceInfo(
            id: item.id,
            name: item.title,
            path: previewURL.absoluteString,
            sourceProtocol: "Http",
            container: ext.isEmpty ? nil : ext,
            runTimeTicks: item.durationSeconds.map { Int64($0 * 10_000_000.0) },
            supportsDirectPlay: true,
            supportsDirectStream: true,
            supportsTranscoding: false,
            isRemote: true
        )
        return ResolvedPlaybackResource(
            streamURL: previewURL,
            originStreamURL: previewURL,
            headers: [:],
            playSessionId: "applemusic-preview-\(UUID().uuidString)",
            mediaSource: mediaSource,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: "apple-music-route-a-preview|\(PlaybackDiagnosticsRedactor.redact(previewURL.absoluteString))"
        )
    }

    // MARK: - Mapping Helpers

    public static func makeMediaItem(
        from raw: ITunesSearchResultItem,
        countryCode: String = "US"
    ) -> MTVMediaItem? {
        let title = (raw.trackName ?? raw.collectionName ?? raw.artistName ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        let artist = (raw.artistName ?? "Apple Music").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerKind = (raw.kind ?? raw.wrapperType ?? "").lowercased()
        let contentKind: MTVContentKind
        if lowerKind.contains("video") {
            let combined = "\(title) \(raw.collectionName ?? "")".lowercased()
            contentKind = concertKeywords.contains(where: { combined.contains($0) }) ? .concert : .musicVideo
        } else {
            contentKind = .audioTrack
        }

        let artworkURL = raw.artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
        let year: Int? = raw.releaseDate.flatMap { dateStr in
            dateStr.count >= 4 ? Int(dateStr.prefix(4)) : nil
        }
        let durationSeconds = raw.trackTimeMillis.map { Double($0) / 1000.0 }
        let deepLink = buildMusicDeepLink(
            trackViewURL: raw.trackViewUrl,
            collectionViewURL: raw.collectionViewUrl,
            artistViewURL: raw.artistViewUrl,
            countryCode: countryCode,
            trackId: raw.trackId,
            collectionId: raw.collectionId
        )

        let itemNumericId = raw.trackId ?? raw.collectionId ?? raw.artistId ?? abs(title.hashValue)
        let hint = MTVPlaybackHint(
            streamURLString: raw.previewUrl,
            headers: [:],
            localPath: nil,
            isAudioOnly: contentKind == .audioTrack,
            isBlurayISO: false,
            externalDeepLinkURLString: deepLink?.absoluteString,
            appleMusicTrackName: raw.trackName ?? title,
            appleMusicArtistName: artist
        )

        return MTVMediaItem(
            id: "\(MTVAppleMusicRouteAConfig.sourceId):\(lowerKind.isEmpty ? "item" : lowerKind):\(itemNumericId)",
            sourceId: MTVAppleMusicRouteAConfig.sourceId,
            sourceKind: .appleMusic,
            sourceName: "Apple Music",
            contentKind: contentKind,
            title: title,
            artist: artist,
            album: raw.collectionName,
            year: year,
            durationSeconds: durationSeconds,
            artworkURL: artworkURL,
            qualityBadge: contentKind == .audioTrack ? "Apple Music" : "MV",
            playbackHint: hint
        )
    }

    private struct ITunesSearchEnvelope: Decodable {
        let resultCount: Int?
        let results: [ITunesSearchResultItem]
    }
}
