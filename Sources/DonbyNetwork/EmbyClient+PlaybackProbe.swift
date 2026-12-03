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
            transportErrorSummary: String? = nil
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
        }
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
        probe: (URL, [String: String]) async -> PlaybackProbeResult
    ) async -> PromotedFallbackRoute? {
        guard (500...599).contains(primaryStatusCode), !fallbackCandidates.isEmpty else {
            return nil
        }
        DonbyLogger.shared.log(
            "Emby 主线路探测返回 HTTP \(primaryStatusCode)，开始探测回退候选线路 (candidates=\(fallbackCandidates.count))",
            level: .warning,
            subsystem: "Network"
        )
        for (idx, candidate) in fallbackCandidates.enumerated() {
            let candidateHeaders = ResolvedPlaybackResource.sanitizedHeaders(
                headers,
                forTargetURL: candidate.url,
                originURL: primaryURL
            )
            let candProbe = await probe(candidate.url, candidateHeaders)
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
            let reason = candProbe.transportErrorSummary ?? "HTTP \(candProbe.statusCode)"
            DonbyLogger.shared.log(
                "Emby 回退候选探测不可用，跳过: route=\(PlaybackDiagnosticsRedactor.redact(candidate.routeNote)), reason=\(reason)",
                level: .warning,
                subsystem: "Network"
            )
        }
        return nil
    }

    internal func probe302Redirect(url: URL, headers: [String: String]) async -> PlaybackProbeResult {
        func makeProbeRequest(target: URL, method: String, rangeHeader: String? = nil) -> URLRequest {
            var req = URLRequest(url: target)
            req.httpMethod = method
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
                        crossHost: everCrossHost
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
                crossHost: everCrossHost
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
