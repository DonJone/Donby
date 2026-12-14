import Foundation
import DonbyCore

extension EmbyClient {
    public struct PlaybackProbeResult: Sendable, Equatable {
        public let finalURL: URL
        public let redirectedURL: URL?
        public let statusCode: Int
        public let contentType: String?
        public let errorBodySnippet: String?
        public let hopCount: Int
        public let fromScheme: String
        public let toScheme: String
        public let crossHost: Bool
        public let transportErrorSummary: String?
        public let retryAfterSeconds: Double?

        public var isRateLimited: Bool {
            statusCode == 429 || (statusCode == 503 && retryAfterSeconds != nil)
        }

        public var isServerError5xx: Bool {
            (500...599).contains(statusCode)
        }

        public var isReachableSuccess: Bool {
            (200...399).contains(statusCode)
        }

        public init(
            finalURL: URL,
            redirectedURL: URL?,
            statusCode: Int,
            contentType: String? = nil,
            errorBodySnippet: String? = nil,
            hopCount: Int = 0,
            fromScheme: String = "",
            toScheme: String = "",
            crossHost: Bool = false,
            transportErrorSummary: String? = nil,
            retryAfterSeconds: Double? = nil
        ) {
            self.finalURL = finalURL
            self.redirectedURL = redirectedURL
            self.statusCode = statusCode
            self.contentType = contentType
            self.errorBodySnippet = errorBodySnippet
            self.hopCount = hopCount
            self.fromScheme = fromScheme
            self.toScheme = toScheme
            self.crossHost = crossHost
            self.transportErrorSummary = transportErrorSummary
            self.retryAfterSeconds = retryAfterSeconds
        }
    }

    /// Upper bound for a single HEAD probe so a slow origin never stalls click-to-play.
    static let headProbeTimeout: TimeInterval = 1.5
    static let maxParallelFallbackProbes = 2

    static func parseRetryAfter(_ http: HTTPURLResponse) -> Double? {
        guard let raw = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
              let secs = Double(raw), secs >= 0 else { return nil }
        return secs
    }

    public struct PromotedFallbackRoute: Sendable, Equatable {
        public let streamURL: URL
        public let originStreamURL: URL
        public let headers: [String: String]
        public let routeNote: String
        public let isDirectStream: Bool
        public let remainingFallbacks: [PlaybackStreamCandidate]
        public let promotedFromStatusCode: Int
    }

    internal static func promoteFallbackCandidateOn5xx(
        primaryURL: URL,
        primaryStatusCode: Int,
        fallbackCandidates: [PlaybackStreamCandidate],
        headers: [String: String],
        maxParallelProbes: Int = EmbyClient.maxParallelFallbackProbes,
        probe: @escaping @Sendable (URL, [String: String]) async -> PlaybackProbeResult
    ) async -> PromotedFallbackRoute? {
        guard (500...599).contains(primaryStatusCode), !fallbackCandidates.isEmpty else {
            return nil
        }
        DonbyLogger.shared.log(
            "Emby 主线路探测返回 HTTP \(primaryStatusCode)，开始探测回退候选线路 (candidates=\(fallbackCandidates.count))",
            level: .warning,
            subsystem: "Network"
        )
        // Probe up to `maxParallelProbes` candidates concurrently; the first 2xx/3xx wins and the loser is
        // cancelled. Hosts answering 429 (or 503 + Retry-After) are not probed again this round.
        var throttledHosts = Set<String>()
        var cursor = 0
        while cursor < fallbackCandidates.count {
            var batch: [(idx: Int, headers: [String: String])] = []
            while cursor < fallbackCandidates.count && batch.count < max(1, maxParallelProbes) {
                let idx = cursor
                cursor += 1
                let cand = fallbackCandidates[idx]
                if let h = cand.url.host?.lowercased(), throttledHosts.contains(h) {
                    DonbyLogger.shared.log(
                        "Emby 回退候选所在主机限流中，跳过: route=\(PlaybackDiagnosticsRedactor.redact(cand.routeNote))",
                        level: .warning,
                        subsystem: "Network"
                    )
                    continue
                }
                let candHeaders = ResolvedPlaybackResource.sanitizedHeaders(headers, forTargetURL: cand.url, originURL: primaryURL)
                batch.append((idx, candHeaders))
            }
            if batch.isEmpty { break }
            let jobs = batch.map { (idx: $0.idx, url: fallbackCandidates[$0.idx].url, headers: $0.headers) }
            let outcome = await withTaskGroup(of: (Int, PlaybackProbeResult).self) { group -> (winner: (Int, PlaybackProbeResult)?, failures: [(Int, PlaybackProbeResult)]) in
                for job in jobs {
                    group.addTask { (job.idx, await probe(job.url, job.headers)) }
                }
                var failures: [(Int, PlaybackProbeResult)] = []
                for await (idx, res) in group {
                    if res.isReachableSuccess {
                        group.cancelAll()
                        return ((idx, res), failures)
                    }
                    failures.append((idx, res))
                }
                return (nil, failures)
            }
            for (fIdx, fRes) in outcome.failures.sorted(by: { $0.0 < $1.0 }) {
                let fCand = fallbackCandidates[fIdx]
                if fRes.isRateLimited, let h = fCand.url.host?.lowercased() {
                    throttledHosts.insert(h)
                }
                var reason = fRes.transportErrorSummary ?? "HTTP \(fRes.statusCode)"
                if let ra = fRes.retryAfterSeconds { reason += ", retryAfter=\(ra)s" }
                DonbyLogger.shared.log(
                    "Emby 回退候选探测不可用，跳过: route=\(PlaybackDiagnosticsRedactor.redact(fCand.routeNote)), reason=\(reason)",
                    level: .warning,
                    subsystem: "Network"
                )
            }
            guard let (idx, candProbe) = outcome.winner else { continue }
            let candidate = fallbackCandidates[idx]
            let candidateHeaders = batch.first(where: { $0.idx == idx })?.headers ?? headers
            if candProbe.isReachableSuccess {
                let targetURL = candProbe.redirectedURL ?? candidate.url
                var promotedNote = candidate.routeNote
                if candProbe.redirectedURL != nil {
                    promotedNote += " · 302直连"
                }
                promotedNote += " (主线路HTTP \(primaryStatusCode)预切换)"
                let remaining = fallbackCandidates.enumerated().compactMap { (i, c) -> PlaybackStreamCandidate? in
                    guard i != idx else { return nil }
                    if c.url.absoluteString == targetURL.absoluteString || c.url.absoluteString == candidate.url.absoluteString {
                        return nil
                    }
                    return c
                }
                DonbyLogger.shared.log(
                    "Emby 回退候选探测成功，预提升主线路: route=\(PlaybackDiagnosticsRedactor.redact(promotedNote)), status=\(candProbe.statusCode), hops=\(candProbe.hopCount), scheme=\(candProbe.fromScheme)->\(candProbe.toScheme), crossHost=\(candProbe.crossHost)",
                    level: .info,
                    subsystem: "Network"
                )
                return PromotedFallbackRoute(
                    streamURL: targetURL,
                    originStreamURL: candidate.url,
                    headers: candidateHeaders,
                    routeNote: promotedNote,
                    isDirectStream: candidate.isDirectStream,
                    remainingFallbacks: remaining,
                    promotedFromStatusCode: primaryStatusCode
                )
            }
        }
        return nil
    }

    internal func probe302Redirect(url: URL, headers: [String: String]) async -> PlaybackProbeResult {
        func makeProbeRequest(target: URL, method: String, rangeHeader: String? = nil) -> URLRequest {
            var req = URLRequest(url: target)
            req.httpMethod = method
            if method == "HEAD" { req.timeoutInterval = EmbyClient.headProbeTimeout }
            if let rangeHeader { req.setValue(rangeHeader, forHTTPHeaderField: "Range") }
            let sanitized = ResolvedPlaybackResource.sanitizedHeaders(headers, forTargetURL: target, originURL: url)
            for (k, v) in sanitized {
                req.setValue(v, forHTTPHeaderField: k)
            }
            if req.value(forHTTPHeaderField: "User-Agent") == nil {
                req.setValue(standardUserAgent, forHTTPHeaderField: "User-Agent")
            }
            return req
        }
        func redirectTarget(from http: HTTPURLResponse, relativeTo base: URL) -> URL? {
            guard (300...399).contains(http.statusCode),
                  let loc = http.value(forHTTPHeaderField: "Location") else { return nil }
            return URL(string: loc, relativeTo: base)?.absoluteURL
        }
        func readBoundedErrorBody(from stream: URLSession.AsyncBytes, maxBytes: Int = 512) async -> Data {
            var buf = Data()
            buf.reserveCapacity(maxBytes)
            do {
                for try await byte in stream {
                    buf.append(byte)
                    if buf.count >= maxBytes {
                        break
                    }
                }
            } catch {
                // Best-effort diagnostic body read; ignore cancellation/truncation errors.
            }
            return buf
        }

        let initialScheme = url.scheme?.lowercased() ?? ""
        let initialHost = url.host?.lowercased()
        var currentURL = url
        var hop = 0
        var lastFromScheme = initialScheme
        var lastToScheme = initialScheme
        var everCrossHost = false

        while hop < 3 {
            let headData: Data
            let headResp: URLResponse
            do {
                (headData, headResp) = try await noRedirectSession.data(for: makeProbeRequest(target: currentURL, method: "HEAD"))
            } catch {
                let nsErr = error as NSError
                let safeDesc = TurboStreamingSessionHub.sanitizeDiagnosticText(nsErr.localizedDescription) ?? "unknown"
                let summary = "\(nsErr.domain)(\(nsErr.code)): \(safeDesc)"
                DonbyLogger.shared.log(
                    "Emby 302 探测传输失败 (method=HEAD, hop=\(hop), err=\(summary), url=\(PlaybackDiagnosticsRedactor.redact(currentURL.absoluteString)))",
                    level: .warning,
                    subsystem: "Network"
                )
                return PlaybackProbeResult(
                    finalURL: currentURL,
                    redirectedURL: hop > 0 ? currentURL : nil,
                    statusCode: -1,
                    hopCount: hop,
                    fromScheme: lastFromScheme,
                    toScheme: currentURL.scheme?.lowercased() ?? lastToScheme,
                    crossHost: everCrossHost,
                    transportErrorSummary: summary
                )
            }
            guard let http = headResp as? HTTPURLResponse else {
                break
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased()
            if let nextURL = redirectTarget(from: http, relativeTo: currentURL) {
                let hopFrom = currentURL.scheme?.lowercased() ?? ""
                let hopTo = nextURL.scheme?.lowercased() ?? ""
                let hopCrossHost = (currentURL.host?.lowercased() != nextURL.host?.lowercased())
                if initialHost != nextURL.host?.lowercased() {
                    everCrossHost = true
                }
                lastFromScheme = hopFrom
                lastToScheme = hopTo
                hop += 1
                DonbyLogger.shared.log(
                    "Emby 302 探测重定向 (method=HEAD, hop=\(hop), status=\(http.statusCode), \(hopFrom)->\(hopTo), crossHost=\(hopCrossHost), url=\(PlaybackDiagnosticsRedactor.redact(nextURL.absoluteString)))",
                    level: .info,
                    subsystem: "Network"
                )
                currentURL = nextURL
                continue
            }
            if [400, 403, 405, 501].contains(http.statusCode) {
                do {
                    let (byteStream, getResp) = try await noRedirectSession.bytes(
                        for: makeProbeRequest(target: currentURL, method: "GET", rangeHeader: "bytes=0-0")
                    )
                    guard let getHttp = getResp as? HTTPURLResponse else {
                        byteStream.task.cancel()
                        break
                    }
                    let getCT = getHttp.value(forHTTPHeaderField: "Content-Type")?.lowercased()
                    if let nextURL = redirectTarget(from: getHttp, relativeTo: currentURL) {
                        byteStream.task.cancel()
                        let hopFrom = currentURL.scheme?.lowercased() ?? ""
                        let hopTo = nextURL.scheme?.lowercased() ?? ""
                        let hopCrossHost = (currentURL.host?.lowercased() != nextURL.host?.lowercased())
                        if initialHost != nextURL.host?.lowercased() {
                            everCrossHost = true
                        }
                        lastFromScheme = hopFrom
                        lastToScheme = hopTo
                        hop += 1
                        DonbyLogger.shared.log(
                            "Emby 302 探测重定向 (method=GET, hop=\(hop), status=\(getHttp.statusCode), \(hopFrom)->\(hopTo), crossHost=\(hopCrossHost), url=\(PlaybackDiagnosticsRedactor.redact(nextURL.absoluteString)))",
                            level: .info,
                            subsystem: "Network"
                        )
                        currentURL = nextURL
                        continue
                    }
                    var snippet: String? = nil
                    if getHttp.statusCode >= 400 {
                        let bodyData = await readBoundedErrorBody(from: byteStream)
                        snippet = TurboStreamingSessionHub.sanitizeErrorBodySnippet(bodyData)
                        let bodySuffix = snippet.map { ", body=\"\($0)\"" } ?? ""
                        let ctSuffix = getCT.map { ", contentType=\($0)" } ?? ""
                        DonbyLogger.shared.log(
                            "Emby 302 探测返回错误 HTTP \(getHttp.statusCode) (method=GET, hop=\(hop), scheme=\(currentURL.scheme?.lowercased() ?? "")\(ctSuffix)\(bodySuffix), url=\(PlaybackDiagnosticsRedactor.redact(currentURL.absoluteString)))",
                            level: .warning,
                            subsystem: "Network"
                        )
                    }
                    byteStream.task.cancel()
                    return PlaybackProbeResult(
                        finalURL: currentURL,
                        redirectedURL: hop > 0 ? currentURL : nil,
                        statusCode: getHttp.statusCode,
                        contentType: getCT,
                        errorBodySnippet: snippet,
                        hopCount: hop,
                        fromScheme: initialScheme,
                        toScheme: currentURL.scheme?.lowercased() ?? lastToScheme,
                        crossHost: everCrossHost, retryAfterSeconds: EmbyClient.parseRetryAfter(getHttp)
                    )
                } catch {
                    let nsErr = error as NSError
                    let safeDesc = TurboStreamingSessionHub.sanitizeDiagnosticText(nsErr.localizedDescription) ?? "unknown"
                    let summary = "\(nsErr.domain)(\(nsErr.code)): \(safeDesc)"
                    DonbyLogger.shared.log(
                        "Emby 302 GET 回退探测失败 (hop=\(hop), err=\(summary), url=\(PlaybackDiagnosticsRedactor.redact(currentURL.absoluteString)))",
                        level: .warning,
                        subsystem: "Network"
                    )
                    return PlaybackProbeResult(
                        finalURL: currentURL,
                        redirectedURL: hop > 0 ? currentURL : nil,
                        statusCode: -1,
                        hopCount: hop,
                        fromScheme: initialScheme,
                        toScheme: currentURL.scheme?.lowercased() ?? lastToScheme,
                        crossHost: everCrossHost,
                        transportErrorSummary: summary
                    )
                }
            }
            let snippet = http.statusCode >= 400 ? TurboStreamingSessionHub.sanitizeErrorBodySnippet(headData) : nil
            if http.statusCode >= 400 {
                let bodySuffix = snippet.map { ", body=\"\($0)\"" } ?? ""
                let ctSuffix = contentType.map { ", contentType=\($0)" } ?? ""
                DonbyLogger.shared.log(
                    "Emby 302 探测返回错误 HTTP \(http.statusCode) (method=HEAD, hop=\(hop), scheme=\(currentURL.scheme?.lowercased() ?? "")\(ctSuffix)\(bodySuffix), url=\(PlaybackDiagnosticsRedactor.redact(currentURL.absoluteString)))",
                    level: .warning,
                    subsystem: "Network"
                )
            }
            return PlaybackProbeResult(
                finalURL: currentURL,
                redirectedURL: hop > 0 ? currentURL : nil,
                statusCode: http.statusCode,
                contentType: contentType,
                errorBodySnippet: snippet,
                hopCount: hop,
                fromScheme: initialScheme,
                toScheme: currentURL.scheme?.lowercased() ?? lastToScheme,
                crossHost: everCrossHost, retryAfterSeconds: EmbyClient.parseRetryAfter(http)
            )
        }

        return PlaybackProbeResult(
            finalURL: currentURL,
            redirectedURL: hop > 0 ? currentURL : nil,
            statusCode: hop > 0 ? 302 : 200,
            hopCount: hop,
            fromScheme: initialScheme,
            toScheme: currentURL.scheme?.lowercased() ?? lastToScheme,
            crossHost: everCrossHost
        )
    }
}
