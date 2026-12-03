import Foundation

public struct SubtitleResourceItem: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { "\(streamIndex ?? -1)|\(name)|\(url.absoluteString)" }
    public let name: String
    public let url: URL
    public let streamIndex: Int?
    public let codec: String?
    public let language: String?
    public let isExternal: Bool

    public init(
        name: String,
        url: URL,
        streamIndex: Int? = nil,
        codec: String? = nil,
        language: String? = nil,
        isExternal: Bool = true
    ) {
        self.name = name
        self.url = url
        self.streamIndex = streamIndex
        self.codec = codec
        self.language = language
        self.isExternal = isExternal
    }
}

public struct PlaybackStreamCandidate: Sendable, Hashable {
    public let url: URL
    public let routeNote: String
    public let isDirectStream: Bool

    public init(url: URL, routeNote: String, isDirectStream: Bool = true) {
        self.url = url
        self.routeNote = routeNote
        self.isDirectStream = isDirectStream
    }
}

public struct ResolvedPlaybackResource: Sendable, Equatable {
    public let streamURL: URL
    public let originStreamURL: URL?
    public let localOriginFileURL: URL?
    public let downloadURL: URL?
    public let headers: [String: String]
    public let playSessionId: String
    public let mediaSource: MediaSourceInfo
    public let subtitleURLs: [SubtitleResourceItem]
    public let isDirectStream: Bool
    public let routeNote: String
    public let fallbackCandidates: [PlaybackStreamCandidate]
    public let strmUsePath: Bool?
    public let cache302Enabled: Bool?
    public let defer302Probe: Bool?

    public init(
        streamURL: URL,
        originStreamURL: URL? = nil,
        localOriginFileURL: URL? = nil,
        downloadURL: URL? = nil,
        headers: [String: String],
        playSessionId: String,
        mediaSource: MediaSourceInfo,
        subtitleURLs: [SubtitleResourceItem],
        isDirectStream: Bool,
        routeNote: String,
        fallbackCandidates: [PlaybackStreamCandidate] = [],
        strmUsePath: Bool? = nil,
        cache302Enabled: Bool? = nil,
        defer302Probe: Bool? = nil
    ) {
        self.streamURL = streamURL
        self.originStreamURL = originStreamURL
        self.localOriginFileURL = localOriginFileURL
        self.downloadURL = downloadURL
        self.headers = headers
        self.playSessionId = playSessionId
        self.mediaSource = mediaSource
        self.subtitleURLs = subtitleURLs
        self.isDirectStream = isDirectStream
        self.routeNote = routeNote
        self.fallbackCandidates = fallbackCandidates
        self.strmUsePath = strmUsePath
        self.cache302Enabled = cache302Enabled
        self.defer302Probe = defer302Probe
    }

    public var diagnosticSummary: String {
        let safeRoute = PlaybackDiagnosticsRedactor.redact(routeNote)
        let proto = mediaSource.sourceProtocol ?? "nil"
        let remote = mediaSource.isRemote.map { $0 ? "true" : "false" } ?? "nil"
        let directPlay = mediaSource.supportsDirectPlay.map { $0 ? "true" : "false" } ?? "nil"
        let directStream = mediaSource.supportsDirectStream.map { $0 ? "true" : "false" } ?? "nil"
        let trimmedPath = (mediaSource.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasHttpPath = trimmedPath.hasPrefix("http://") || trimmedPath.hasPrefix("https://")
        let strmStr = strmUsePath.map { $0 ? "true" : "false" } ?? "nil"
        let cache302Str = cache302Enabled.map { $0 ? "true" : "false" } ?? "nil"
        let defer302Str = defer302Probe.map { $0 ? "true" : "false" } ?? "nil"
        let fallbackRouteNames = fallbackCandidates
            .map { PlaybackDiagnosticsRedactor.redact($0.routeNote) }
            .joined(separator: ", ")
        return "route=\(safeRoute) proto=\(proto) remote=\(remote) directPlay=\(directPlay) directStream=\(directStream) httpPath=\(hasHttpPath) strmUsePath=\(strmStr) cache302=\(cache302Str) defer302=\(defer302Str) fallbacks=\(fallbackCandidates.count) fallbackRoutes=[\(fallbackRouteNames)]"
    }

    public static func sanitizedHeaders(
        _ headers: [String: String],
        forTargetURL targetURL: URL,
        originURL: URL?
    ) -> [String: String] {
        let targetHost = targetURL.host?.lowercased()
        let originHost = originURL?.host?.lowercased()
        guard targetHost != originHost else { return headers }
        var filtered: [String: String] = [:]
        filtered.reserveCapacity(headers.count)
        for (key, value) in headers {
            let lowerKey = key.lowercased()
            if lowerKey == "authorization" || lowerKey == "x-emby-authorization" || lowerKey == "x-emby-token" {
                continue
            }
            filtered[key] = value
        }
        return filtered
    }

    public var isLocalOrOfflineMedia: Bool {
        if playSessionId.hasPrefix("offline-") {
            return true
        }
        let scheme = streamURL.scheme?.lowercased() ?? ""
        if streamURL.isFileURL || scheme == "file" {
            return true
        }
        if let unescaped = streamURL.absoluteString.removingPercentEncoding?.lowercased(),
           unescaped.hasPrefix("file://") {
            return true
        }
        if scheme.isEmpty && streamURL.path.hasPrefix("/") {
            return true
        }
        return false
    }
}
