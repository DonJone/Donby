import Foundation
import DonbyCore

// MARK: - M3U / JSON / STRM Parsed Entry

public struct MTVParsedPlaylistEntry: Equatable, Hashable, Sendable {
    public let title: String
    public let artist: String
    public let album: String?
    public let groupTitle: String?
    public let artworkURL: String?
    public let durationSeconds: Double?
    public let year: Int?
    public let streamURLString: String?
    public let localPath: String?
    public let headers: [String: String]
    public let contentKind: MTVContentKind?
    public let qualityBadge: String?

    public init(
        title: String, artist: String, album: String? = nil, groupTitle: String? = nil,
        artworkURL: String? = nil, durationSeconds: Double? = nil, year: Int? = nil,
        streamURLString: String? = nil, localPath: String? = nil,
        headers: [String: String] = [:], contentKind: MTVContentKind? = nil, qualityBadge: String? = nil
    ) {
        self.title = title; self.artist = artist; self.album = album; self.groupTitle = groupTitle
        self.artworkURL = artworkURL; self.durationSeconds = durationSeconds; self.year = year
        self.streamURLString = streamURLString; self.localPath = localPath
        self.headers = headers; self.contentKind = contentKind; self.qualityBadge = qualityBadge
    }
}

public enum MTVM3UProviderError: LocalizedError, Equatable, Sendable {
    case invalidLocation(String)
    case httpStatus(Int)
    case unreadableFile(String)
    case invalidJSONPayload
    case disallowedLocalTargetFromRemotePlaylist

    public var errorDescription: String? {
        switch self {
        case .invalidLocation(let raw):
            return "Invalid playlist location: \(PlaybackDiagnosticsRedactor.redact(raw))"
        case .httpStatus(let code):
            return "Playlist HTTP error: \(code)"
        case .unreadableFile(let reason):
            return "Failed to read local playlist file: \(reason)"
        case .invalidJSONPayload:
            return "Invalid JSON playlist format"
        case .disallowedLocalTargetFromRemotePlaylist:
            return "Remote playlist entries cannot target local filesystem paths"
        }
    }
}

// MARK: - M3U / JSON / STRM Provider

public final class M3UPlaylistMTVProvider: DonbyMTVSourceCatalogProvider, @unchecked Sendable {
    public typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let allowedNetworkSchemes: Set<String> = [
        "http", "https", "rtsp", "rtmp", "rtmps", "mms", "mmsh", "srt"
    ]
    private static let audioExtensions: Set<String> = [
        "flac", "alac", "wav", "aiff", "aif", "dsf", "dff", "m4a", "mp3", "aac", "ogg", "opus"
    ]
    private static let concertKeywords: [String] = [
        "concert", "live", "tour", "unplugged", "演唱会", "巡演", "现场", "音乐会", "实况"
    ]

    public let sourceKind: MTVSourceKind = .m3u
    private let store: MTVExternalSourceStore
    private let fetcher: DataFetcher

    public init(store: MTVExternalSourceStore = .shared, session: URLSession = .shared) {
        self.store = store
        self.fetcher = { request in try await session.data(for: request) }
    }

    public init(store: MTVExternalSourceStore, fetcher: @escaping DataFetcher) {
        self.store = store
        self.fetcher = fetcher
    }

    // MARK: - Pure Parsers (M3U / JSON / STRM)

    public static func detectFormat(
        configured: MTVM3USourceFormat,
        location: String,
        content: String
    ) -> MTVM3USourceFormat {
        if configured != .auto {
            return configured
        }
        let lowerLocation = location.lowercased()
        let pathOnly = URL(string: location)?.path.lowercased() ?? lowerLocation
        if pathOnly.hasSuffix(".strm") {
            return .strm
        }
        if pathOnly.hasSuffix(".json") {
            return .json
        }
        if pathOnly.hasSuffix(".m3u") || pathOnly.hasSuffix(".m3u8") {
            return .m3u
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            return .json
        }
        if trimmed.uppercased().contains("#EXTM3U") || trimmed.uppercased().contains("#EXTINF") {
            return .m3u
        }
        return .strm
    }

    public static func parseM3U(
        _ content: String,
        baseDirectoryURL: URL? = nil,
        allowLocalTargets: Bool = false
    ) -> [MTVParsedPlaylistEntry] {
        let lines = content.components(separatedBy: .newlines)
        var entries: [MTVParsedPlaylistEntry] = []

        var pendingTitle: String?
        var pendingArtist: String?
        var pendingAlbum: String?
        var pendingGroup: String?
        var pendingLogo: String?
        var pendingDuration: Double?
        var pendingYear: Int?
        var pendingKind: MTVContentKind?
        var pendingHeaders: [String: String] = [:]

        func resetPending() {
            pendingTitle = nil
            pendingArtist = nil
            pendingAlbum = nil
            pendingGroup = nil
            pendingLogo = nil
            pendingDuration = nil
            pendingYear = nil
            pendingKind = nil
            pendingHeaders = [:]
        }

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            let upper = line.uppercased()
            if upper.hasPrefix("#EXTM3U") {
                continue
            }

            if upper.hasPrefix("#EXTINF:") {
                let parsed = parseExtInfLine(line)
                pendingDuration = parsed.duration
                pendingTitle = parsed.title
                pendingArtist = parsed.attributes["artist"] ?? parsed.attributes["tvg-artist"]
                pendingAlbum = parsed.attributes["album"]
                pendingGroup = parsed.attributes["group-title"] ?? pendingGroup
                pendingLogo = parsed.attributes["tvg-logo"] ?? parsed.attributes["logo"]
                if let yearStr = parsed.attributes["year"], let parsedYear = Int(yearStr) {
                    pendingYear = parsedYear
                }
                if let kindRaw = parsed.attributes["content-kind"] ?? parsed.attributes["type"] {
                    pendingKind = parseContentKindToken(kindRaw)
                }
                continue
            }

            if upper.hasPrefix("#EXTGRP:") {
                let grp = String(line.dropFirst("#EXTGRP:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !grp.isEmpty {
                    pendingGroup = grp
                }
                continue
            }

            if upper.hasPrefix("#EXTVLCOPT:") {
                let opt = String(line.dropFirst("#EXTVLCOPT:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if opt.lowercased().hasPrefix("http-user-agent=") {
                    let value = String(opt.dropFirst("http-user-agent=".count))
                    if !value.isEmpty { pendingHeaders["User-Agent"] = value }
                } else if opt.lowercased().hasPrefix("http-referrer=") {
                    let value = String(opt.dropFirst("http-referrer=".count))
                    if !value.isEmpty { pendingHeaders["Referer"] = value }
                }
                continue
            }

            if line.hasPrefix("#") {
                continue
            }

            // Media target line
            let (rawTarget, pipeHeaders) = splitPipeHeaders(line)
            var mergedHeaders = pendingHeaders
            for (k, v) in pipeHeaders {
                mergedHeaders[k] = v
            }

            guard let resolved = resolveEntryTarget(
                rawTarget,
                baseDirectoryURL: baseDirectoryURL,
                allowLocalTargets: allowLocalTargets
            ) else {
                resetPending()
                continue
            }

            let rawTitle = pendingTitle ?? defaultTitle(fromTarget: rawTarget)
            let (artist, title) = splitArtistAndTitle(rawTitle: rawTitle, explicitArtist: pendingArtist, groupTitle: pendingGroup)
            entries.append(MTVParsedPlaylistEntry(
                title: title, artist: artist, album: pendingAlbum, groupTitle: pendingGroup,
                artworkURL: sanitizeArtworkURL(pendingLogo), durationSeconds: pendingDuration,
                year: pendingYear, streamURLString: resolved.streamURLString,
                localPath: resolved.localPath, headers: mergedHeaders, contentKind: pendingKind
            ))
            resetPending()
        }

        return entries
    }

    public static func parseJSONPlaylist(
        _ data: Data,
        baseDirectoryURL: URL? = nil,
        allowLocalTargets: Bool = false
    ) throws -> [MTVParsedPlaylistEntry] {
        let jsonObject = try JSONSerialization.jsonObject(with: data, options: [])
        let rawItems: [[String: Any]]
        if let array = jsonObject as? [[String: Any]] {
            rawItems = array
        } else if let dict = jsonObject as? [String: Any] {
            if let items = dict["items"] as? [[String: Any]] {
                rawItems = items
            } else if let tracks = dict["tracks"] as? [[String: Any]] {
                rawItems = tracks
            } else if let playlist = dict["playlist"] as? [[String: Any]] {
                rawItems = playlist
            } else {
                throw MTVM3UProviderError.invalidJSONPayload
            }
        } else {
            throw MTVM3UProviderError.invalidJSONPayload
        }

        var entries: [MTVParsedPlaylistEntry] = []
        for item in rawItems {
            let targetRaw = firstString(in: item, keys: ["url", "streamUrl", "stream_url", "src", "path"])
            guard let targetRaw, !targetRaw.isEmpty else { continue }

            let (cleanTarget, pipeHeaders) = splitPipeHeaders(targetRaw)
            guard let resolved = resolveEntryTarget(
                cleanTarget,
                baseDirectoryURL: baseDirectoryURL,
                allowLocalTargets: allowLocalTargets
            ) else {
                continue
            }

            var headers = pipeHeaders
            if let dictHeaders = item["headers"] as? [String: String] {
                for (k, v) in dictHeaders {
                    headers[k] = v
                }
            }

            let rawTitle = firstString(in: item, keys: ["title", "name"]) ?? defaultTitle(fromTarget: cleanTarget)
            let explicitArtist = firstString(in: item, keys: ["artist", "singer", "author"])
            let groupTitle = firstString(in: item, keys: ["group", "groupTitle", "group-title", "category"])
            let album = firstString(in: item, keys: ["album"])
            let artwork = sanitizeArtworkURL(firstString(in: item, keys: ["artwork", "artworkURL", "artworkUrl", "logo", "cover", "poster", "tvg-logo"]))
            let quality = firstString(in: item, keys: ["quality", "qualityBadge"])
            let kindToken = firstString(in: item, keys: ["contentKind", "kind", "type"])

            let duration: Double? = {
                let raw: Double?
                if let d = item["durationSeconds"] as? Double { raw = d }
                else if let d = item["duration"] as? Double { raw = d }
                else if let i = item["duration"] as? Int { raw = Double(i) }
                else { raw = nil }
                guard let raw,
                      raw.isFinite,
                      raw > 0,
                      (raw * 10_000_000.0).isFinite,
                      Int64(exactly: (raw * 10_000_000.0).rounded(.towardZero)) != nil else {
                    return nil
                }
                return raw
            }()
            let year: Int? = {
                if let y = item["year"] as? Int { return y }
                if let ys = item["year"] as? String { return Int(ys) }
                return nil
            }()

            let (artist, title) = splitArtistAndTitle(rawTitle: rawTitle, explicitArtist: explicitArtist, groupTitle: groupTitle)
            entries.append(MTVParsedPlaylistEntry(
                title: title, artist: artist, album: album, groupTitle: groupTitle,
                artworkURL: artwork, durationSeconds: duration, year: year,
                streamURLString: resolved.streamURLString, localPath: resolved.localPath,
                headers: headers, contentKind: kindToken.flatMap(parseContentKindToken), qualityBadge: quality
            ))
        }
        return entries
    }

    public static func parseStrmFile(
        at fileURL: URL,
        fallbackTitle: String? = nil,
        fallbackArtist: String? = nil
    ) throws -> MTVParsedPlaylistEntry {
        let resolved = try StrmFileParser.resolve(fileURL: fileURL)
        let stem = (fileURL.lastPathComponent as NSString).deletingPathExtension
        let rawTitle = (fallbackTitle?.isEmpty == false) ? fallbackTitle! : stem
        let (artist, title) = splitArtistAndTitle(rawTitle: rawTitle, explicitArtist: fallbackArtist, groupTitle: nil)
        return MTVParsedPlaylistEntry(
            title: title,
            artist: artist,
            streamURLString: resolved.isRemote ? resolved.targetURL.absoluteString : nil,
            localPath: resolved.isRemote ? nil : resolved.targetURL.path,
            headers: resolved.headers
        )
    }

    public static func parseStrmContent(
        _ content: String,
        sourceName: String,
        baseDirectoryURL: URL,
        allowLocalTargets: Bool
    ) throws -> MTVParsedPlaylistEntry {
        let parsed = try StrmFileParser.parseContent(content, relativeTo: baseDirectoryURL)
        if !parsed.isRemote && !allowLocalTargets {
            throw MTVM3UProviderError.disallowedLocalTargetFromRemotePlaylist
        }
        let (artist, title) = splitArtistAndTitle(rawTitle: sourceName, explicitArtist: nil, groupTitle: nil)
        return MTVParsedPlaylistEntry(
            title: title,
            artist: artist,
            streamURLString: parsed.isRemote ? parsed.targetURL.absoluteString : nil,
            localPath: parsed.isRemote ? nil : parsed.targetURL.path,
            headers: parsed.headers
        )
    }

    // MARK: - DonbyMTVSourceCatalogProvider

    public func discoverSources(host: MTVHostContextSnapshot) async -> [MTVSourceDescriptor] {
        store.loadM3USources()
            .filter(\.isEnabled)
            .map { config in
                let subtitle: String
                if config.isRemoteURL {
                    subtitle = URL(string: config.location)?.host ?? "Remote Playlist"
                } else {
                    subtitle = (config.location as NSString).lastPathComponent
                }
                return MTVSourceDescriptor(
                    id: config.sourceId,
                    kind: .m3u,
                    displayName: config.name.isEmpty ? "Playlist" : config.name,
                    subtitle: subtitle,
                    isAvailable: !config.location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
    }

    public func fetchItems(
        for source: MTVSourceDescriptor,
        selectedPartitionIds: Set<String>?,
        host: MTVHostContextSnapshot
    ) async throws -> [MTVMediaItem] {
        guard let config = store.m3uSource(forSourceId: source.id) else {
            return []
        }
        let entries = try await loadEntries(for: config)
        let allowedGroups = selectedPartitionIds?.isEmpty == false ? selectedPartitionIds : nil

        var items: [MTVMediaItem] = []
        for (idx, entry) in entries.enumerated() {
            if let allowedGroups {
                let group = entry.groupTitle ?? ""
                if !allowedGroups.contains(group) {
                    continue
                }
            }
            items.append(Self.makeMediaItem(entry: entry, index: idx, config: config))
        }
        return items
    }

    public func resolvePlayback(
        for item: MTVMediaItem,
        host: MTVHostContextSnapshot
    ) async throws -> ResolvedPlaybackResource? {
        guard item.sourceKind == .m3u else { return nil }

        if let localPath = item.playbackHint.localPath, !localPath.isEmpty {
            let localURL = URL(fileURLWithPath: localPath)
            let ext = localURL.pathExtension.lowercased()
            if ext == "strm" {
                let strm = try StrmFileParser.resolve(fileURL: localURL)
                let mediaSource = MediaSourceInfo(
                    id: item.id,
                    name: item.title,
                    path: strm.targetURL.absoluteString,
                    sourceProtocol: strm.isRemote ? "Http" : "File",
                    supportsDirectPlay: true,
                    supportsDirectStream: true,
                    supportsTranscoding: false,
                    isRemote: strm.isRemote,
                    requiredHttpHeaders: strm.headers.isEmpty ? nil : strm.headers
                )
                return ResolvedPlaybackResource(
                    streamURL: strm.targetURL,
                    originStreamURL: strm.isRemote ? strm.targetURL : nil,
                    localOriginFileURL: localURL,
                    headers: strm.headers,
                    playSessionId: "m3u-strm-\(UUID().uuidString)",
                    mediaSource: mediaSource,
                    subtitleURLs: [],
                    isDirectStream: true,
                    routeNote: "m3u-strm|\(PlaybackDiagnosticsRedactor.redact(strm.targetURL.absoluteString))",
                    strmUsePath: true
                )
            }

            let mediaSource = MediaSourceInfo(
                id: item.id,
                name: item.title,
                path: localURL.path,
                sourceProtocol: "File",
                container: ext.isEmpty ? nil : ext,
                supportsDirectPlay: true,
                supportsDirectStream: true,
                supportsTranscoding: false,
                isRemote: false
            )
            return ResolvedPlaybackResource(
                streamURL: localURL,
                localOriginFileURL: localURL,
                headers: [:],
                playSessionId: "m3u-local-\(UUID().uuidString)",
                mediaSource: mediaSource,
                subtitleURLs: [],
                isDirectStream: true,
                routeNote: "m3u-local-file"
            )
        }

        guard let streamString = item.playbackHint.streamURLString,
              let streamURL = URL(string: streamString) else {
            return nil
        }

        let safeHeaders = ResolvedPlaybackResource.sanitizedHeaders(
            item.playbackHint.headers,
            forTargetURL: streamURL,
            originURL: streamURL
        )
        let ext = (streamURL.lastPathComponent as NSString).pathExtension.lowercased()
        let mediaSource = MediaSourceInfo(
            id: item.id,
            name: item.title,
            path: streamURL.absoluteString,
            sourceProtocol: "Http",
            container: ext.isEmpty ? nil : ext,
            supportsDirectPlay: true,
            supportsDirectStream: true,
            supportsTranscoding: false,
            isRemote: true,
            requiredHttpHeaders: safeHeaders.isEmpty ? nil : safeHeaders
        )
        return ResolvedPlaybackResource(
            streamURL: streamURL,
            originStreamURL: streamURL,
            headers: safeHeaders,
            playSessionId: "m3u-remote-\(UUID().uuidString)",
            mediaSource: mediaSource,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: "m3u-stream|\(PlaybackDiagnosticsRedactor.redact(streamURL.absoluteString))"
        )
    }

    // MARK: - Private Loading & Classification

    private func loadEntries(for config: MTVM3USourceConfig) async throws -> [MTVParsedPlaylistEntry] {
        let trimmedLocation = config.location.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLocation.isEmpty else {
            throw MTVM3UProviderError.invalidLocation(config.location)
        }

        if config.isRemoteURL {
            guard let url = URL(string: trimmedLocation),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                throw MTVM3UProviderError.invalidLocation(config.location)
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 20
            let (data, response) = try await fetcher(request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                DonbyLogger.shared.log(
                    "M3U remote fetch failed HTTP \(http.statusCode) url=\(PlaybackDiagnosticsRedactor.redact(url.absoluteString))",
                    level: .warning,
                    subsystem: "MTV"
                )
                throw MTVM3UProviderError.httpStatus(http.statusCode)
            }
            let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            let format = Self.detectFormat(configured: config.format, location: trimmedLocation, content: text)
            switch format {
            case .m3u, .auto:
                return Self.parseM3U(text, baseDirectoryURL: nil, allowLocalTargets: false)
            case .json:
                return try Self.parseJSONPlaylist(data, baseDirectoryURL: nil, allowLocalTargets: false)
            case .strm:
                let entry = try Self.parseStrmContent(
                    text,
                    sourceName: config.name,
                    baseDirectoryURL: URL(fileURLWithPath: "/"),
                    allowLocalTargets: false
                )
                return [entry]
            }
        }

        let fileURL: URL = {
            if trimmedLocation.lowercased().hasPrefix("file://"), let parsed = URL(string: trimmedLocation) {
                return parsed
            }
            return URL(fileURLWithPath: (trimmedLocation as NSString).expandingTildeInPath)
        }()

        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw MTVM3UProviderError.unreadableFile(error.localizedDescription)
        }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let format = Self.detectFormat(configured: config.format, location: fileURL.path, content: text)
        let baseDir = fileURL.deletingLastPathComponent()

        switch format {
        case .strm:
            return [try Self.parseStrmFile(at: fileURL, fallbackTitle: config.name)]
        case .json:
            return try Self.parseJSONPlaylist(data, baseDirectoryURL: baseDir, allowLocalTargets: true)
        case .m3u, .auto:
            return Self.parseM3U(text, baseDirectoryURL: baseDir, allowLocalTargets: true)
        }
    }

    private static func makeMediaItem(
        entry: MTVParsedPlaylistEntry,
        index: Int,
        config: MTVM3USourceConfig
    ) -> MTVMediaItem {
        let targetForExt = entry.localPath ?? entry.streamURLString ?? ""
        let ext = ((URL(string: targetForExt)?.path ?? targetForExt) as NSString).pathExtension.lowercased()
        let isAudio = audioExtensions.contains(ext)

        let kind: MTVContentKind = {
            if let explicit = entry.contentKind ?? config.defaultContentKind {
                return explicit
            }
            if isAudio {
                return .audioTrack
            }
            let combined = "\(entry.title) \(entry.groupTitle ?? "")".lowercased()
            if concertKeywords.contains(where: { combined.contains($0) }) {
                return .concert
            }
            return .musicVideo
        }()

        let hint = MTVPlaybackHint(
            streamURLString: entry.streamURLString,
            headers: entry.headers,
            localPath: entry.localPath,
            isAudioOnly: kind == .audioTrack,
            isBlurayISO: ext == "iso"
        )

        return MTVMediaItem(
            id: "\(config.sourceId):entry:\(index)",
            sourceId: config.sourceId,
            sourceKind: .m3u,
            sourceName: config.name.isEmpty ? "Playlist" : config.name,
            contentKind: kind,
            title: entry.title,
            artist: entry.artist,
            album: entry.album ?? entry.groupTitle,
            year: entry.year,
            durationSeconds: entry.durationSeconds,
            artworkURL: entry.artworkURL,
            qualityBadge: entry.qualityBadge ?? (ext.isEmpty ? nil : ext.uppercased()),
            codecBadge: ext.isEmpty ? nil : ext.uppercased(),
            playbackHint: hint
        )
    }

    // MARK: - EXTINF & Target Parsing Helpers

    private struct ExtInfParsed {
        let duration: Double?
        let attributes: [String: String]
        let title: String
    }

    private static func parseExtInfLine(_ line: String) -> ExtInfParsed {
        let body = String(line.dropFirst("#EXTINF:".count))
        // Find the first comma OUTSIDE double quotes.
        var inQuotes = false
        var commaIndex: String.Index?
        var idx = body.startIndex
        while idx < body.endIndex {
            let ch = body[idx]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                commaIndex = idx
                break
            }
            idx = body.index(after: idx)
        }

        let headerPart: String
        let titlePart: String
        if let commaIndex {
            headerPart = String(body[..<commaIndex]).trimmingCharacters(in: .whitespaces)
            titlePart = String(body[body.index(after: commaIndex)...]).trimmingCharacters(in: .whitespaces)
        } else {
            headerPart = body.trimmingCharacters(in: .whitespaces)
            titlePart = ""
        }

        var duration: Double?
        let parts = headerPart.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        if let first = parts.first,
           let parsed = Double(first),
           parsed.isFinite,
           parsed > 0,
           (parsed * 10_000_000.0).isFinite,
           Int64(exactly: (parsed * 10_000_000.0).rounded(.towardZero)) != nil {
            duration = parsed
        }

        var attributes: [String: String] = [:]
        if parts.count > 1 {
            let attrSegment = String(parts[1])
            let pattern = #"([A-Za-z0-9_-]+)\s*=\s*(?:"([^"]*)"|([^\s]+))"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let nsAttr = attrSegment as NSString
                let matches = regex.matches(in: attrSegment, range: NSRange(location: 0, length: nsAttr.length))
                for match in matches {
                    let key = nsAttr.substring(with: match.range(at: 1)).lowercased()
                    let valRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
                    if valRange.location != NSNotFound {
                        attributes[key] = nsAttr.substring(with: valRange).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }

        return ExtInfParsed(duration: duration, attributes: attributes, title: titlePart)
    }

    private static func splitPipeHeaders(_ rawLine: String) -> (String, [String: String]) {
        guard let pipeIdx = rawLine.firstIndex(of: "|") else {
            return (rawLine, [:])
        }
        let target = String(rawLine[..<pipeIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let query = String(rawLine[rawLine.index(after: pipeIdx)...])
        var headers: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            let val = String(kv[1]).removingPercentEncoding ?? String(kv[1])
            if !key.isEmpty && !val.isEmpty {
                headers[key] = val
            }
        }
        return (target, headers)
    }

    private static func resolveEntryTarget(
        _ rawTarget: String,
        baseDirectoryURL: URL?,
        allowLocalTargets: Bool
    ) -> (streamURLString: String?, localPath: String?)? {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), !scheme.isEmpty {
            if allowedNetworkSchemes.contains(scheme), url.host?.isEmpty == false {
                return (url.absoluteString, nil)
            }
            if scheme == "file" {
                guard allowLocalTargets else { return nil }
                return (nil, url.standardizedFileURL.path)
            }
            return nil
        }

        guard allowLocalTargets else { return nil }
        if trimmed.hasPrefix("/") {
            return (nil, URL(fileURLWithPath: trimmed).standardizedFileURL.path)
        }
        if let baseDirectoryURL {
            return (nil, URL(fileURLWithPath: trimmed, relativeTo: baseDirectoryURL).standardizedFileURL.path)
        }
        return nil
    }

    private static func splitArtistAndTitle(
        rawTitle: String,
        explicitArtist: String?,
        groupTitle: String?
    ) -> (artist: String, title: String) {
        let cleanTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicitArtist = explicitArtist?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitArtist.isEmpty {
            return (explicitArtist, cleanTitle.isEmpty ? "Untitled" : cleanTitle)
        }
        if let sep = cleanTitle.range(of: " - ") {
            let left = String(cleanTitle[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(cleanTitle[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty && !right.isEmpty {
                return (left, right)
            }
        }
        let fallbackArtist = (groupTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? groupTitle!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "Playlist"
        return (fallbackArtist, cleanTitle.isEmpty ? "Untitled" : cleanTitle)
    }

    private static func defaultTitle(fromTarget target: String) -> String {
        let path = URL(string: target)?.lastPathComponent ?? (target as NSString).lastPathComponent
        let stem = (path as NSString).deletingPathExtension
        return stem.isEmpty ? "Untitled" : stem
    }

    private static func sanitizeArtworkURL(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url.absoluteString
    }

    private static func parseContentKindToken(_ raw: String) -> MTVContentKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "concert", "live":
            return .concert
        case "mv", "musicvideo", "music_video", "video":
            return .musicVideo
        case "audio", "audiotrack", "audio_track", "music", "song":
            return .audioTrack
        default:
            return nil
        }
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}
