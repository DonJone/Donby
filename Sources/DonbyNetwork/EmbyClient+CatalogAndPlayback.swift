import Foundation
import DonbyCore

private actor EmbyPlaybackInfoCache {
    static let shared = EmbyPlaybackInfoCache()
    private var entries: [String: (response: EmbyPlaybackInfoResponse, expiresAt: Date)] = [:]
    private static let maxEntries = 64

    private func makeKey(serverId: UUID, baseURL: String, itemId: String, mediaSourceId: String?) -> String {
        "\(serverId.uuidString)|\(baseURL)|\(itemId)|\(mediaSourceId ?? "")"
    }

    func get(serverId: UUID, baseURL: String, itemId: String, mediaSourceId: String?) -> EmbyPlaybackInfoResponse? {
        let key = makeKey(serverId: serverId, baseURL: baseURL, itemId: itemId, mediaSourceId: mediaSourceId)
        guard let hit = entries[key], hit.expiresAt > Date() else {
            entries.removeValue(forKey: key)
            return nil
        }
        return hit.response
    }

    func set(_ response: EmbyPlaybackInfoResponse, serverId: UUID, baseURL: String, itemId: String, mediaSourceId: String?, ttlSeconds: TimeInterval = 300) {
        let key = makeKey(serverId: serverId, baseURL: baseURL, itemId: itemId, mediaSourceId: mediaSourceId)
        let now = Date()
        if entries.count >= Self.maxEntries {
            entries = entries.filter { $0.value.expiresAt > now }
            if entries.count >= Self.maxEntries, let oldest = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                entries.removeValue(forKey: oldest)
            }
        }
        entries[key] = (response, now.addingTimeInterval(ttlSeconds))
    }

    func invalidate(serverId: UUID? = nil) {
        if let serverId {
            let prefix = "\(serverId.uuidString)|"
            entries = entries.filter { !$0.key.hasPrefix(prefix) }
        } else {
            entries.removeAll()
        }
    }
}

extension EmbyClient {
    private static func sanitizedStreamExtension(sourceContainer: String?, itemContainer: String?) -> String {
        let raw = (sourceContainer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? sourceContainer!
            : (itemContainer ?? "")
        let lower = raw.lowercased()
        let parts = lower.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if parts.isEmpty { return "mkv" }
        for preferred in ["mkv", "mp4", "mov", "m4v", "ts", "m2ts", "webm", "avi", "flv"] {
            if parts.contains(preferred) { return preferred }
        }
        if parts.contains("matroska") { return "mkv" }
        if parts.contains("mpegts") { return "ts" }
        let first = parts[0].filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return first.isEmpty ? "mkv" : first
    }

    public func fetchCounts(server: EmbyServerConfig) async throws -> EmbyCountsResponse {
        let query = server.userId.isEmpty ? [] : [URLQueryItem(name: "UserId", value: server.userId)]
        let req = try makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Items/Counts",
            queryItems: query,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type,
            timeout: 10
        )
        return try await requestJSON(EmbyCountsResponse.self, for: req)
    }

    public func fetchViews(server: EmbyServerConfig) async throws -> [EmbyItem] {
        var targetUserId = server.userId
        if targetUserId.isEmpty && !server.accessToken.isEmpty {
            let users = await fetchUsersWithToken(baseURL: server.activeBaseURL, token: server.accessToken, serverType: server.type)
            if let firstUser = users.first {
                targetUserId = firstUser.id
            }
        }

        let path = targetUserId.isEmpty ? "/Views" : "/Users/\(targetUserId)/Views"
        let req = try makeRequest(
            baseURL: server.activeBaseURL,
            path: path,
            token: server.accessToken,
            userId: targetUserId,
            serverType: server.type,
            includeTokenInQuery: true
        )
        return try await requestJSON(EmbyItemsResponse.self, for: req).items
    }

    public func fetchResumeItems(server: EmbyServerConfig, limit: Int = 16) async throws -> [EmbyItem] {
        let query = [
            URLQueryItem(name: "Limit", value: "\(limit)"),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "MediaTypes", value: "Video")
        ] + Self.standardBrowseQueryItems
        let req = try makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Users/\(server.userId)/Items/Resume",
            queryItems: query,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type
        )
        return try await requestJSON(EmbyItemsResponse.self, for: req).items
    }

    public func fetchNextUp(server: EmbyServerConfig, limit: Int = 16) async throws -> [EmbyItem] {
        let query = [
            URLQueryItem(name: "UserId", value: server.userId),
            URLQueryItem(name: "Limit", value: "\(limit)")
        ] + Self.standardBrowseQueryItems
        let req = try makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Shows/NextUp",
            queryItems: query,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type
        )
        return try await requestJSON(EmbyItemsResponse.self, for: req).items
    }

    public func fetchLatestItems(
        server: EmbyServerConfig,
        parentId: String,
        limit: Int = 18,
        hidePlayed: Bool = false
    ) async throws -> [EmbyItem] {
        var query = [
            URLQueryItem(name: "ParentId", value: parentId),
            URLQueryItem(name: "Limit", value: "\(limit)"),
            URLQueryItem(name: "GroupItems", value: "true")
        ] + Self.standardBrowseQueryItems
        if hidePlayed { query.append(URLQueryItem(name: "IsPlayed", value: "false")) }
        let req = try makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Users/\(server.userId)/Items/Latest",
            queryItems: query,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type
        )
        return try await requestJSON([EmbyItem].self, for: req)
    }

    public func fetchItems(
        server: EmbyServerConfig,
        parentId: String? = nil,
        includeItemTypes: String = "Movie,Series,Video",
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        filters: String? = nil,
        genres: String? = nil,
        isFavorite: Bool? = nil,
        searchTerm: String? = nil,
        startIndex: Int = 0,
        limit: Int = 60,
        recursive: Bool = true,
        collapseBoxSetItems: Bool? = nil
    ) async throws -> EmbyItemsResponse {
        var query = [
            URLQueryItem(name: "Recursive", value: recursive ? "true" : "false"),
            URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes),
            URLQueryItem(name: "SortBy", value: sortBy),
            URLQueryItem(name: "SortOrder", value: sortOrder),
            URLQueryItem(name: "StartIndex", value: "\(startIndex)"),
            URLQueryItem(name: "Limit", value: "\(limit)")
        ] + Self.standardBrowseQueryItems
        if let parentId, !parentId.isEmpty { query.append(URLQueryItem(name: "ParentId", value: parentId)) }
        if let filters, !filters.isEmpty { query.append(URLQueryItem(name: "Filters", value: filters)) }
        if let genres, !genres.isEmpty { query.append(URLQueryItem(name: "Genres", value: genres)) }
        if let isFavorite { query.append(URLQueryItem(name: "IsFavorite", value: isFavorite ? "true" : "false")) }
        if let searchTerm, !searchTerm.isEmpty { query.append(URLQueryItem(name: "SearchTerm", value: searchTerm)) }
        if collapseBoxSetItems == true {
            query.append(URLQueryItem(name: "CollapseBoxSetItems", value: "true"))
        }

        let req = try makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Users/\(server.userId)/Items",
            queryItems: query,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type
        )
        return try await requestJSON(EmbyItemsResponse.self, for: req)
    }

    public func fetchPlaybackInfo(
        server: EmbyServerConfig,
        itemId: String,
        mediaSourceId: String? = nil,
        audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil
    ) async throws -> EmbyPlaybackInfoResponse {
        let base = server.activeBaseURL
        if let cached = await EmbyPlaybackInfoCache.shared.get(serverId: server.id, baseURL: base, itemId: itemId, mediaSourceId: mediaSourceId),
           (audioStreamIndex == nil && subtitleStreamIndex == nil) || (cached.mediaSources?.allSatisfy { ($0.transcodingUrl ?? "").isEmpty } == true) {
            return cached
        }

        var query: [URLQueryItem] = [
            URLQueryItem(name: "UserId", value: server.userId),
            URLQueryItem(name: "AutoOpenLiveStream", value: "true"),
            URLQueryItem(name: "IsPlayback", value: "true")
        ]
        if let mediaSourceId, !mediaSourceId.isEmpty { query.append(URLQueryItem(name: "MediaSourceId", value: mediaSourceId)) }
        if let audioStreamIndex { query.append(URLQueryItem(name: "AudioStreamIndex", value: "\(audioStreamIndex)")) }
        if let subtitleStreamIndex { query.append(URLQueryItem(name: "SubtitleStreamIndex", value: "\(subtitleStreamIndex)")) }

        var candidateIds = [itemId]
        if itemId.count == 26 && itemId.hasPrefix("01") {
            candidateIds = ["e\(itemId)", "m\(itemId)", itemId]
        }
        var lastError: Error?
        for cid in candidateIds {
            do {
                let req = try makeRequest(
                    baseURL: base,
                    path: "/Items/\(cid)/PlaybackInfo",
                    method: "POST",
                    queryItems: query,
                    token: server.accessToken,
                    userId: server.userId,
                    serverType: server.type,
                    bodyData: deviceProfilePayloadData,
                    timeout: 15
                )
                let res = try await requestJSON(EmbyPlaybackInfoResponse.self, for: req, priority: .playback)
                if let sources = res.mediaSources, !sources.isEmpty {
                    await EmbyPlaybackInfoCache.shared.set(res, serverId: server.id, baseURL: base, itemId: itemId, mediaSourceId: mediaSourceId)
                    return res
                }
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        throw EmbyClientError.noPlayableStream
    }

    public func invalidatePlaybackCaches(serverId: UUID? = nil) async {
        await EmbyPlaybackInfoCache.shared.invalidate(serverId: serverId)
        if let serverId {
            PlaybackIntentCoordinator.shared.invalidateServer(serverId)
        }
    }

    public func prewarmPlaybackInfo(server: EmbyServerConfig, itemId: String, mediaSourceId: String? = nil) async {
        guard !isUHDNativeExtensionActive(for: server), !server.host.isEmpty else { return }
        let base = server.activeBaseURL
        if await EmbyPlaybackInfoCache.shared.get(serverId: server.id, baseURL: base, itemId: itemId, mediaSourceId: mediaSourceId) != nil {
            return
        }
        _ = try? await fetchPlaybackInfo(server: server, itemId: itemId, mediaSourceId: mediaSourceId)
    }

    public static func redirectCacheKey(
        serverId: UUID,
        itemId: String,
        mediaSourceId: String,
        baseURL: String
    ) -> String {
        "\(serverId.uuidString)|\(itemId)|\(mediaSourceId)|\(baseURL)"
    }

    public struct PlaybackRoutePlan: Sendable, Equatable {
        public let primaryURL: URL
        public let routeNote: String
        public let isDirectStream: Bool
        public let fallbackCandidates: [PlaybackStreamCandidate]

        public init(
            primaryURL: URL,
            routeNote: String,
            isDirectStream: Bool,
            fallbackCandidates: [PlaybackStreamCandidate]
        ) {
            self.primaryURL = primaryURL
            self.routeNote = routeNote
            self.isDirectStream = isDirectStream
            self.fallbackCandidates = fallbackCandidates
        }
    }

    private static func parseHTTPURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }
        if let direct = URL(string: trimmed) {
            return direct
        }
        var allowed = CharacterSet.urlFragmentAllowed
        allowed.insert(charactersIn: "%#")
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed),
           let url = URL(string: encoded) {
            return url
        }
        return nil
    }

    public static func isLikelyReachableHTTPStreamPath(_ rawPath: String) -> Bool {
        guard let url = parseHTTPURL(rawPath),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              var host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty else { return false }
        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host == "0.0.0.0"
            || host.hasPrefix("127.")
            || host == "::1"
            || host == "::"
            || host == "0:0:0:0:0:0:0:1" {
            return false
        }
        if host.contains(":") {
            return true
        }
        let trimmedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return trimmedHost.contains(".")
    }

    public static func planPlaybackRoutes(
        server: EmbyServerConfig,
        itemId: String,
        itemContainer: String?,
        selectedSource: MediaSourceInfo,
        playSessionId: String,
        deviceId: String,
        isUHDNativeActive: Bool = false
    ) -> PlaybackRoutePlan? {
        let baseURL = server.activeBaseURL
        let cleanBase = ServerLineInfo.normalizeBaseURL(baseURL)
        let rawPrefix = apiPrefixStatic(for: server.type)
        let effectivePrefix = cleanBase.lowercased().hasSuffix("/emby") ? "" : rawPrefix
        let encodedSourceId = selectedSource.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? selectedSource.id
        let sanitizedExt = sanitizedStreamExtension(sourceContainer: selectedSource.container, itemContainer: itemContainer)
        let fallbackDirectPlayURLString = "\(cleanBase)\(effectivePrefix)/Videos/\(itemId)/stream.\(sanitizedExt)?Static=true&MediaSourceId=\(encodedSourceId)&DeviceId=\(deviceId)&PlaySessionId=\(playSessionId)&api_key=\(server.accessToken)"

        let rawPath = selectedSource.path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parsedHTTPPathURL = parseHTTPURL(rawPath)
        let hasReachableHTTPPath = parsedHTTPPathURL != nil && isLikelyReachableHTTPStreamPath(rawPath)
        let isRemoteHTTPProtocol = (selectedSource.sourceProtocol?.lowercased() == "http") || (selectedSource.isRemote == true)
        let isStrmLike = isRemoteHTTPProtocol || selectedSource.id.lowercased().hasPrefix("mediasource_")

        var primaryURL: URL?
        var routeNote = "DirectStream (\(server.activeLineName))"
        var isDirectPlayOrStream = true

        if server.strmUsePath, let httpPathURL = parsedHTTPPathURL {
            primaryURL = httpPathURL
            routeNote = "STRM 原始直链"
        } else if let xOrigin = selectedSource.xOriginDirectStreamUrl, !xOrigin.isEmpty {
            let resolved = resolveRelativeOrAbsoluteURLStatic(xOrigin, baseURL: baseURL, token: server.accessToken, serverType: server.type)
            primaryURL = URL(string: resolved)
            routeNote = "UHD XOrigin (\(selectedSource.xRouteMode ?? server.activeLineName))"
        } else if selectedSource.supportsDirectStream == false && selectedSource.supportsDirectPlay != false {
            if isRemoteHTTPProtocol && hasReachableHTTPPath, let httpPathURL = parsedHTTPPathURL {
                primaryURL = httpPathURL
                routeNote = "STRM 原始直链"
            } else {
                primaryURL = URL(string: fallbackDirectPlayURLString)
                routeNote = "DirectPlay (\(server.activeLineName))"
            }
        } else if let direct = selectedSource.directStreamUrl, !direct.isEmpty {
            let resolved = resolveRelativeOrAbsoluteURLStatic(direct, baseURL: baseURL, token: server.accessToken, serverType: server.type)
            primaryURL = URL(string: resolved)
            if let mode = selectedSource.xRouteMode, !mode.isEmpty {
                routeNote = "UHD \(mode)"
            }
        } else if isRemoteHTTPProtocol && hasReachableHTTPPath, let httpPathURL = parsedHTTPPathURL {
            primaryURL = httpPathURL
            routeNote = "STRM 原始直链"
        } else if selectedSource.supportsDirectPlay != false {
            primaryURL = URL(string: fallbackDirectPlayURLString)
            routeNote = "DirectPlay (\(server.activeLineName))"
        } else if let transcode = selectedSource.transcodingUrl, !transcode.isEmpty {
            let resolved = resolveRelativeOrAbsoluteURLStatic(transcode, baseURL: baseURL, token: server.accessToken, serverType: server.type)
            primaryURL = URL(string: resolved)
            routeNote = "云端转码流"
            isDirectPlayOrStream = false
        } else {
            primaryURL = URL(string: fallbackDirectPlayURLString)
        }

        guard let resolvedPrimaryURL = primaryURL else { return nil }

        var fallbackCandidates: [PlaybackStreamCandidate] = []
        if !isUHDNativeActive {
            var seenURLs: Set<String> = [resolvedPrimaryURL.absoluteString]
            func appendCandidate(_ url: URL?, routeNote: String, isDirectStream: Bool = true) {
                guard let url else { return }
                let key = url.absoluteString
                guard !key.isEmpty, seenURLs.insert(key).inserted else { return }
                fallbackCandidates.append(PlaybackStreamCandidate(url: url, routeNote: routeNote, isDirectStream: isDirectStream))
            }

            if isStrmLike && hasReachableHTTPPath {
                appendCandidate(parsedHTTPPathURL, routeNote: "STRM 原始直链回退", isDirectStream: true)
            }

            appendCandidate(URL(string: fallbackDirectPlayURLString), routeNote: "DirectPlay Stream 回退", isDirectStream: true)

            if let direct = selectedSource.directStreamUrl, !direct.isEmpty {
                if let unprefixed = unprefixedRelativeURLIfEmbyPrepended(
                    direct,
                    baseURL: baseURL,
                    token: server.accessToken,
                    serverType: server.type
                ) {
                    appendCandidate(URL(string: unprefixed), routeNote: "DirectStream 原始路径回退", isDirectStream: true)
                }
                let resolvedDirect = resolveRelativeOrAbsoluteURLStatic(
                    direct,
                    baseURL: baseURL,
                    token: server.accessToken,
                    serverType: server.type
                )
                appendCandidate(URL(string: resolvedDirect), routeNote: "DirectStream 回退", isDirectStream: true)
            }

            if !isStrmLike && hasReachableHTTPPath {
                appendCandidate(parsedHTTPPathURL, routeNote: "HTTP 原始直链回退", isDirectStream: true)
            }

            if let transcode = selectedSource.transcodingUrl, !transcode.isEmpty {
                let resolvedTranscode = resolveRelativeOrAbsoluteURLStatic(
                    transcode,
                    baseURL: baseURL,
                    token: server.accessToken,
                    serverType: server.type
                )
                appendCandidate(URL(string: resolvedTranscode), routeNote: "云端转码流回退", isDirectStream: false)
            }
        }

        return PlaybackRoutePlan(
            primaryURL: resolvedPrimaryURL,
            routeNote: routeNote,
            isDirectStream: isDirectPlayOrStream,
            fallbackCandidates: fallbackCandidates
        )
    }

    public func resolvePlaybackResource(
        server: EmbyServerConfig,
        item: EmbyItem,
        preferredSourceId: String? = nil,
        preferredPreset: PreferredVersionPreset = .higherBitrate,
        audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil,
        enable302Cache: Bool = true,
        defer302ProbeWhenTurbo: Bool = false
    ) async throws -> ResolvedPlaybackResource {
        guard !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EmbyClientError.noPlayableStream
        }

        let effectivePreferredId: String? = {
            if let pref = preferredSourceId, !pref.isEmpty { return pref }
            return item.mediaSources?.preferredSource(for: preferredPreset)?.id
        }()

        var playbackInfo: EmbyPlaybackInfoResponse?
        var playbackInfoError: Error?
        do {
            playbackInfo = try await fetchPlaybackInfo(
                server: server,
                itemId: item.id,
                mediaSourceId: effectivePreferredId,
                audioStreamIndex: audioStreamIndex,
                subtitleStreamIndex: subtitleStreamIndex
            )
        } catch {
            playbackInfoError = error
            DonbyLogger.shared.log("Emby PlaybackInfo 请求失败，尝试回退 item.mediaSources: \(error.localizedDescription)", level: .warning, subsystem: "Network")
        }

        let allSources = playbackInfo?.mediaSources ?? item.mediaSources ?? []
        let resolvedSource: MediaSourceInfo? = {
            if let pref = preferredSourceId, !pref.isEmpty,
               let exact = allSources.first(where: { $0.id == pref }) {
                return exact
            }
            return allSources.preferredSource(for: preferredPreset) ?? allSources.first
        }()
        guard let selectedSource = resolvedSource else {
            throw playbackInfoError ?? EmbyClientError.noPlayableStream
        }

        let playSessionId = playbackInfo?.playSessionId ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let isUHDActive = isUHDNativeExtensionActive(for: server)
        guard let routePlan = Self.planPlaybackRoutes(
            server: server,
            itemId: item.id,
            itemContainer: item.container,
            selectedSource: selectedSource,
            playSessionId: playSessionId,
            deviceId: deviceId,
            isUHDNativeActive: isUHDActive
        ) else {
            throw EmbyClientError.noPlayableStream
        }

        let baseURL = server.activeBaseURL
        let prefix = apiPrefix(for: server.type)
        let encodedSourceId = selectedSource.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? selectedSource.id
        let initialURL = routePlan.primaryURL
        var originStreamURL = initialURL
        var routeNote = routePlan.routeNote
        var isDirectPlayOrStream = routePlan.isDirectStream
        var activeFallbackCandidates = routePlan.fallbackCandidates

        var headers = selectedSource.requiredHttpHeaders ?? [:]
        if headers["User-Agent"] == nil {
            headers["User-Agent"] = standardUserAgent
        }
        let primaryMatchesServerHost = initialURL.host?.lowercased() == URL(string: baseURL)?.host?.lowercased()
        if !isUHDActive, !server.accessToken.isEmpty, primaryMatchesServerHost {
            let authHeader = buildAuthorizationHeader(userId: server.userId, token: server.accessToken)
            if headers["X-Emby-Authorization"] == nil {
                headers["X-Emby-Authorization"] = authHeader
            }
            if headers["Authorization"] == nil {
                headers["Authorization"] = authHeader
            }
            if headers["X-Emby-Token"] == nil {
                headers["X-Emby-Token"] = server.accessToken
            }
        }

        var resolvedURL = initialURL
        let cache302Active = enable302Cache && server.cache302Request
        let cacheKey = Self.redirectCacheKey(
            serverId: server.id,
            itemId: item.id,
            mediaSourceId: selectedSource.id,
            baseURL: baseURL
        )
        if cache302Active {
            if let cached = await RedirectCacheStore.shared.cachedRedirect(for: cacheKey) {
                resolvedURL = cached
                routeNote += " · 302缓存命中"
            } else if !defer302ProbeWhenTurbo {
                let probe = await probe302Redirect(url: initialURL, headers: headers)
                if probe.isServerError5xx, !activeFallbackCandidates.isEmpty,
                   let promoted = await Self.promoteFallbackCandidateOn5xx(
                    primaryURL: initialURL,
                    primaryStatusCode: probe.statusCode,
                    fallbackCandidates: activeFallbackCandidates,
                    headers: headers,
                    probe: { [self] candURL, candHeaders in
                        await self.probe302Redirect(url: candURL, headers: candHeaders)
                    }
                   ) {
                    resolvedURL = promoted.streamURL
                    originStreamURL = promoted.originStreamURL
                    headers = promoted.headers
                    routeNote = promoted.routeNote
                    isDirectPlayOrStream = promoted.isDirectStream
                    activeFallbackCandidates = promoted.remainingFallbacks
                } else if let redirected = probe.redirectedURL, !probe.isServerError5xx, probe.statusCode < 400 {
                    resolvedURL = redirected
                    await RedirectCacheStore.shared.storeRedirect(redirected, for: cacheKey)
                    routeNote += " · 302直连"
                }
            }
        }

        var subtitleURLs: [SubtitleResourceItem] = []
        for stream in selectedSource.mediaStreams ?? [] where stream.type?.lowercased() == "subtitle" {
            let lowerCodec = (stream.codec ?? "").lowercased()
            let isBitmapSub = lowerCodec.contains("pgs") || lowerCodec.contains("dvd") || lowerCodec.contains("dvb") || lowerCodec.contains("vobsub")
            if isBitmapSub { continue }
            let isExt = (stream.isExternal == true)
            // Skip server-side DeliveryUrl for embedded subtitles: FFmpeg demuxes embedded tracks directly
            // and fetching embedded DeliveryUrl on anti-abuse servers with transcoding disabled stalls >15s.
            guard isExt, let deliv = stream.deliveryUrl, !deliv.isEmpty else { continue }
            let fullSub = resolveRelativeOrAbsoluteURL(deliv, baseURL: baseURL, token: server.accessToken, serverType: server.type)
            if let subURL = URL(string: fullSub) {
                subtitleURLs.append(SubtitleResourceItem(
                    name: stream.readableLabel,
                    url: subURL,
                    streamIndex: stream.index,
                    codec: stream.codec,
                    language: stream.language,
                    isExternal: true
                ))
            }
        }

        let finalFallbackCandidates = activeFallbackCandidates.filter {
            $0.url.absoluteString != resolvedURL.absoluteString
        }
        let embyDownloadURL = URL(string: "\(baseURL)\(prefix)/Items/\(item.id)/Download?MediaSourceId=\(encodedSourceId)&api_key=\(server.accessToken)")
        return ResolvedPlaybackResource(
            streamURL: resolvedURL,
            originStreamURL: originStreamURL,
            downloadURL: embyDownloadURL ?? resolvedURL,
            headers: headers,
            playSessionId: playSessionId,
            mediaSource: selectedSource,
            subtitleURLs: subtitleURLs,
            isDirectStream: isDirectPlayOrStream,
            routeNote: routeNote,
            fallbackCandidates: finalFallbackCandidates,
            strmUsePath: server.strmUsePath,
            cache302Enabled: cache302Active,
            defer302Probe: defer302ProbeWhenTurbo
        )
    }

    public func reportPlaybackStart(
        server: EmbyServerConfig,
        itemId: String,
        mediaSourceId: String,
        playSessionId: String,
        positionSeconds: Double
    ) async {
        await sendSessionPayload(server: server, path: "/Sessions/Playing", itemId: itemId, mediaSourceId: mediaSourceId, playSessionId: playSessionId, positionSeconds: positionSeconds, isPaused: false)
    }

    public func reportPlaybackProgress(
        server: EmbyServerConfig,
        itemId: String,
        mediaSourceId: String,
        playSessionId: String,
        positionSeconds: Double,
        isPaused: Bool
    ) async {
        await sendSessionPayload(server: server, path: "/Sessions/Playing/Progress", itemId: itemId, mediaSourceId: mediaSourceId, playSessionId: playSessionId, positionSeconds: positionSeconds, isPaused: isPaused)
    }

    public func reportPlaybackStopped(
        server: EmbyServerConfig,
        itemId: String,
        mediaSourceId: String,
        playSessionId: String,
        positionSeconds: Double
    ) async {
        await sendSessionPayload(server: server, path: "/Sessions/Playing/Stopped", itemId: itemId, mediaSourceId: mediaSourceId, playSessionId: playSessionId, positionSeconds: positionSeconds, isPaused: false)
    }

    private func sendSessionPayload(
        server: EmbyServerConfig,
        path: String,
        itemId: String,
        mediaSourceId: String,
        playSessionId: String,
        positionSeconds: Double,
        isPaused: Bool
    ) async {
        guard !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !server.accessToken.isEmpty else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        var payload: [String: Any] = [
            "ItemId": itemId,
            "MediaSourceId": mediaSourceId,
            "PlaySessionId": playSessionId,
            "PositionTicks": ticks,
            "IsPaused": isPaused,
            "PlayMethod": "DirectPlay",
            "CanSeek": true
        ]
        if path.hasSuffix("/Progress") {
            payload["EventName"] = isPaused ? "pause" : "timeupdate"
        }
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = try? makeRequest(
                baseURL: server.activeBaseURL,
                path: path,
                method: "POST",
                token: server.accessToken,
                userId: server.userId,
                serverType: server.type,
                bodyData: body,
                timeout: 8
              ) else { return }
        if let (_, resp) = try? await APIRequestGate.shared.withPermit(priority: .playback, operation: {
            try await self.apiSession.data(for: req)
        }), let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            DonbyLogger.shared.log("Emby 播放回传失败 HTTP \(http.statusCode) @ \(path)", level: .warning, subsystem: "Network")
        }
    }

    public func setFavorite(server: EmbyServerConfig, itemId: String, isFavorite: Bool) async throws {
        try await setUserItemState(server: server, pathSegment: "FavoriteItems", itemId: itemId, enabled: isFavorite)
    }

    public func setPlayed(server: EmbyServerConfig, itemId: String, played: Bool) async throws {
        try await setUserItemState(server: server, pathSegment: "PlayedItems", itemId: itemId, enabled: played)
    }

    private func setUserItemState(server: EmbyServerConfig, pathSegment: String, itemId: String, enabled: Bool) async throws {
        guard !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let req = try makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Users/\(server.userId)/\(pathSegment)/\(itemId)",
            method: enabled ? "POST" : "DELETE",
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type
        )
        let (_, response) = try await apiSession.data(for: req)
        try validateResponse(response)
    }
}
