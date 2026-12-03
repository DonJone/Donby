import Foundation
import Darwin
import Testing
import DonbyKernelC
@testable import DonbyCore
@testable import DonbyNetwork

struct EmbyPlaybackRouteFallbackTests {
    private func makeEmbyServer(strmUsePath: Bool = false, type: ServerType = .emby) -> EmbyServerConfig {
        EmbyServerConfig(
            name: "MainEmby",
            type: type,
            host: "emby.example.com",
            port: 8096,
            isHttps: false,
            username: "alice",
            accessToken: "secret-emby-token",
            strmUsePath: strmUsePath
        )
    }

    @Test func reachableHTTPStreamPathFiltersLoopbackAndSingleLabelDockerHosts() {
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath(""))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("/mnt/media/movie.mp4"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("ftp://cdn.example.com/movie.mp4"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("http://localhost:5244/d/movie.mp4"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("http://sub.localhost:5244/d/movie.mp4"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("http://127.0.0.1:5244/d/movie.mp4"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("http://127.0.1.5:8080/a.mkv"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("http://0.0.0.0:8080/a.mkv"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("http://[::1]:5244/d/movie.mp4"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("http://alist:5244/d/movie.mp4"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("http://openlist/d/movie.mp4"))
        #expect(!EmbyClient.isLikelyReachableHTTPStreamPath("http://cd2.:19798/static/a.mp4"))

        #expect(EmbyClient.isLikelyReachableHTTPStreamPath("https://cdn.example.com/movie.mp4?sign=1"))
        #expect(EmbyClient.isLikelyReachableHTTPStreamPath("http://192.168.1.20:5244/d/movie.mp4"))
        #expect(EmbyClient.isLikelyReachableHTTPStreamPath("http://10.0.0.8/media/video.mkv"))
        #expect(EmbyClient.isLikelyReachableHTTPStreamPath("http://[2001:db8::1]:8080/video.mp4"))
    }

    @Test func planPlaybackRoutesOrdersFallbacksForStrmMediaSourceAndPreservesDirectStream() throws {
        let server = makeEmbyServer(strmUsePath: false)
        let source = MediaSourceInfo(
            id: "mediasource_1886",
            path: "https://cdn.example.com/strm/movie.mp4?sig=abc",
            sourceProtocol: "Http",
            container: "mp4",
            supportsDirectPlay: true,
            supportsDirectStream: true,
            supportsTranscoding: true,
            isRemote: true,
            directStreamUrl: "/videos/1886/original.mp4?DeviceId=dev1&MediaSourceId=mediasource_1886&PlaySessionId=sess1",
            transcodingUrl: "/videos/1886/main.m3u8?DeviceId=dev1&MediaSourceId=mediasource_1886&PlaySessionId=sess1"
        )

        let plan = try #require(EmbyClient.planPlaybackRoutes(
            server: server,
            itemId: "1886",
            itemContainer: "mp4",
            selectedSource: source,
            playSessionId: "sess1",
            deviceId: "dev1",
            isUHDNativeActive: false
        ))

        // Primary preserves DirectStream (for 302 proxies like emby2Alist)
        #expect(plan.primaryURL.absoluteString.contains("http://emby.example.com:8096/emby/videos/1886/original.mp4"))
        #expect(plan.isDirectStream == true)

        // Fallback order: 1) STRM reachable HTTP path, 2) DirectPlay stream.{ext}?Static=true, 3) Unprefixed DirectStream, 4) Transcoding
        #expect(plan.fallbackCandidates.count == 4)
        #expect(plan.fallbackCandidates[0].url.absoluteString == "https://cdn.example.com/strm/movie.mp4?sig=abc")
        #expect(plan.fallbackCandidates[0].routeNote == "STRM 原始直链回退")
        #expect(plan.fallbackCandidates[0].isDirectStream == true)

        #expect(plan.fallbackCandidates[1].url.absoluteString.contains("/emby/Videos/1886/stream.mp4?Static=true"))
        #expect(plan.fallbackCandidates[1].routeNote == "DirectPlay Stream 回退")

        #expect(plan.fallbackCandidates[2].url.absoluteString.hasPrefix("http://emby.example.com:8096/videos/1886/original.mp4?"))
        #expect(!plan.fallbackCandidates[2].url.absoluteString.contains("/emby/videos/"))
        #expect(plan.fallbackCandidates[2].url.absoluteString.contains("api_key=secret-emby-token"))
        #expect(plan.fallbackCandidates[2].routeNote == "DirectStream 原始路径回退")

        #expect(plan.fallbackCandidates[3].url.absoluteString.contains("/emby/videos/1886/main.m3u8"))
        #expect(plan.fallbackCandidates[3].isDirectStream == false)
    }

    @Test func planPlaybackRoutesPrioritizesStrmUsePathAndSupportsDirectStreamFalse() throws {
        // 1. strmUsePath = true takes highest priority
        let strmServer = makeEmbyServer(strmUsePath: true)
        let source = MediaSourceInfo(
            id: "mediasource_1886",
            path: "https://cdn.example.com/direct.mp4",
            sourceProtocol: "Http",
            container: "mp4",
            supportsDirectPlay: true,
            supportsDirectStream: true,
            isRemote: true,
            directStreamUrl: "/videos/1886/original.mp4?DeviceId=dev1"
        )
        let strmPlan = try #require(EmbyClient.planPlaybackRoutes(
            server: strmServer,
            itemId: "1886",
            itemContainer: "mp4",
            selectedSource: source,
            playSessionId: "sess1",
            deviceId: "dev1"
        ))
        #expect(strmPlan.primaryURL.absoluteString == "https://cdn.example.com/direct.mp4")
        #expect(strmPlan.routeNote == "STRM 原始直链")
        #expect(!strmPlan.fallbackCandidates.contains { $0.url.absoluteString == strmPlan.primaryURL.absoluteString })
        #expect(strmPlan.fallbackCandidates.contains { $0.url.absoluteString.contains("/emby/Videos/1886/stream.mp4?Static=true") })
        #expect(strmPlan.fallbackCandidates.contains { $0.url.absoluteString.contains("/emby/videos/1886/original.mp4") })

        // 2. SupportsDirectStream == false with HTTP STRM prefers reachable path directly
        let defaultServer = makeEmbyServer(strmUsePath: false)
        let noDirectStreamRemote = MediaSourceInfo(
            id: "mediasource_2000",
            path: "https://cdn.example.com/strm2000.mkv",
            sourceProtocol: "Http",
            container: "mkv",
            supportsDirectPlay: true,
            supportsDirectStream: false,
            isRemote: true,
            directStreamUrl: "/videos/2000/original.mkv?DeviceId=dev1"
        )
        let planRemote = try #require(EmbyClient.planPlaybackRoutes(
            server: defaultServer,
            itemId: "2000",
            itemContainer: "mkv",
            selectedSource: noDirectStreamRemote,
            playSessionId: "sess2",
            deviceId: "dev1"
        ))
        #expect(planRemote.primaryURL.absoluteString == "https://cdn.example.com/strm2000.mkv")
        #expect(planRemote.routeNote == "STRM 原始直链")

        // 3. SupportsDirectStream == false with unreachable Docker container path falls back to DirectPlay stream
        let noDirectStreamDocker = MediaSourceInfo(
            id: "mediasource_2001",
            path: "http://alist:5244/d/movie.mkv",
            sourceProtocol: "Http",
            container: "mkv",
            supportsDirectPlay: true,
            supportsDirectStream: false,
            isRemote: true,
            directStreamUrl: "/videos/2001/original.mkv?DeviceId=dev1"
        )
        let planDocker = try #require(EmbyClient.planPlaybackRoutes(
            server: defaultServer,
            itemId: "2001",
            itemContainer: "mkv",
            selectedSource: noDirectStreamDocker,
            playSessionId: "sess3",
            deviceId: "dev1"
        ))
        #expect(planDocker.primaryURL.absoluteString.contains("/emby/Videos/2001/stream.mkv?Static=true"))
        #expect(!planDocker.fallbackCandidates.contains { $0.url.host == "alist" })

        // 4. Active UHD native extension skips standard Emby fallbacks
        let uhdPlan = try #require(EmbyClient.planPlaybackRoutes(
            server: defaultServer,
            itemId: "2002",
            itemContainer: "mkv",
            selectedSource: source,
            playSessionId: "sess4",
            deviceId: "dev1",
            isUHDNativeActive: true
        ))
        #expect(uhdPlan.fallbackCandidates.isEmpty)
    }

    @Test func sanitizedHeadersAndDiagnosticSummaryProtectSecrets() throws {
        let origin = try #require(URL(string: "http://emby.example.com:8096/emby/videos/1886/original.mp4"))
        let sameHost = try #require(URL(string: "https://EMBY.EXAMPLE.COM:8443/emby/Videos/1886/stream.mp4"))
        let crossHost = try #require(URL(string: "https://cdn.thirdparty.net/video.mp4"))
        let headers = [
            "User-Agent": "Donby/2.1 (macOS)",
            "Referer": "https://ref.example.com",
            "Authorization": "MediaBrowser Token=\"tok\"",
            "X-Emby-Authorization": "MediaBrowser Token=\"tok\"",
            "x-emby-token": "secret-tok"
        ]

        let kept = ResolvedPlaybackResource.sanitizedHeaders(headers, forTargetURL: sameHost, originURL: origin)
        #expect(kept.count == 5)
        #expect(kept["Authorization"] != nil)
        #expect(kept["x-emby-token"] == "secret-tok")

        let stripped = ResolvedPlaybackResource.sanitizedHeaders(headers, forTargetURL: crossHost, originURL: origin)
        #expect(stripped["User-Agent"] == "Donby/2.1 (macOS)")
        #expect(stripped["Referer"] == "https://ref.example.com")
        #expect(stripped["Authorization"] == nil)
        #expect(stripped["X-Emby-Authorization"] == nil)
        #expect(stripped["x-emby-token"] == nil)

        let source = MediaSourceInfo(
            id: "mediasource_1886",
            path: "https://secret-cdn.internal.net/private/movie.mp4?api_key=supersecret",
            sourceProtocol: "Http",
            supportsDirectPlay: true,
            supportsDirectStream: false,
            isRemote: true
        )
        let res = ResolvedPlaybackResource(
            streamURL: origin,
            originStreamURL: origin,
            headers: headers,
            playSessionId: "sess1",
            mediaSource: source,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: "DirectStream (主线)",
            fallbackCandidates: [PlaybackStreamCandidate(url: crossHost, routeNote: "STRM 原始直链回退")]
        )
        let summary = res.diagnosticSummary
        #expect(summary.contains("proto=Http"))
        #expect(summary.contains("remote=true"))
        #expect(summary.contains("directPlay=true"))
        #expect(summary.contains("directStream=false"))
        #expect(summary.contains("httpPath=true"))
        #expect(summary.contains("fallbacks=1"))
        #expect(!summary.contains("secret-cdn"))
        #expect(!summary.contains("supersecret"))
        #expect(!summary.contains("emby.example.com"))
    }

    @Test func sanitizeErrorBodySnippetCollapsesRedactsAndBoundsLength() throws {
        #expect(TurboStreamingSessionHub.sanitizeErrorBodySnippet(Data()) == nil)
        #expect(TurboStreamingSessionHub.sanitizeErrorBodySnippet(Data(" \r\n\t ".utf8)) == nil)

        let raw = """
        System.Net.Http.HttpRequestException:
          Failed to open "https://secret.cdn.example.com/private/movie.mp4?api_key=mysecret&sign=xyz123"
          with token=abc999 and api_key=def888
        """
        let snippet = try #require(TurboStreamingSessionHub.sanitizeErrorBodySnippet(Data(raw.utf8)))
        #expect(!snippet.contains("\n"))
        #expect(!snippet.contains("\r"))
        #expect(!snippet.contains("\""))
        #expect(!snippet.contains("secret.cdn.example.com"))
        #expect(!snippet.contains("mysecret"))
        #expect(!snippet.contains("xyz123"))
        #expect(!snippet.contains("abc999"))
        #expect(!snippet.contains("def888"))
        #expect(snippet.contains("https://<HOST>"))
        #expect(snippet.contains("token=<REDACTED>"))
        #expect(snippet.contains("api_key=<REDACTED>"))

        let longBody = Data(String(repeating: "A", count: 400).utf8)
        let bounded = try #require(TurboStreamingSessionHub.sanitizeErrorBodySnippet(longBody, maxLength: 200))
        #expect(bounded.count == 200)
        #expect(bounded.hasSuffix("..."))
    }

    @Test func turboHandleCapsChunk0Http500RetriesAtTwoWhenFallbackRoutesExist() throws {
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(listenFD, 8) == 0)

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &addrLen)
            }
        }
        let port = UInt16(bigEndian: boundAddr.sin_port)

        final class RequestCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let counter = RequestCounter()
        let errorBody = Data("Internal Error opening https://secret.example.com/a.mp4?api_key=tok123".utf8)
        let responseBytes: Data = {
            let hdr = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\nContent-Length: \(errorBody.count)\r\nConnection: close\r\n\r\n"
            var d = Data(hdr.utf8)
            d.append(errorBody)
            return d
        }()

        let serverTask = Task.detached {
            for _ in 0..<4 {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 { break }
                counter.increment()
                var buf = [UInt8](repeating: 0, count: 2048)
                _ = Darwin.recv(clientFD, &buf, buf.count, 0)
                responseBytes.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = Darwin.send(clientFD, base, responseBytes.count, 0)
                    }
                }
                Darwin.close(clientFD)
            }
        }
        defer { serverTask.cancel() }

        let key = "test_http500_fastfail_\(UUID().uuidString)"
        let store = DonbyTurboCacheEngine.shared.store(for: key, persistDisk: false)
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/emby/videos/1886/original.mp4"))
        let startUptime = ProcessInfo.processInfo.systemUptime
        let handle = TurboStreamByteHandle(
            assetKey: key,
            streamURL: url,
            headers: [:],
            store: store,
            knownTotalSize: nil,
            connectionBudget: 2,
            hasFallbackRoutes: true
        )
        defer {
            handle.close()
            DonbyTurboCacheEngine.shared.removeAsset(assetKey: key, forceIncludePinned: true)
        }

        var readBuf = [UInt8](repeating: 0, count: 4096)
        let n = readBuf.withUnsafeMutableBufferPointer { ptr in
            handle.read(into: ptr.baseAddress!, count: ptr.count)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - startUptime

        #expect(n == -1)
        #expect(handle.lastChunk0FailureStatusCode == 500)
        #expect(handle.lastChunk0ErrorSummary?.contains("HTTP 500") == true)
        #expect(handle.lastChunk0ErrorSummary?.contains("contentType=text/plain") == true)
        #expect(handle.lastChunk0ErrorSummary?.contains("tok123") == false)
        #expect(counter.get() == 2)
        #expect(elapsed < 2.0)
        #expect(!store.hasChunk(0))
    }

    @Test func redactorStrips115AndSignedCdnQueryParamsWithoutManglingLogMetrics() {
        let raw = "URL=http://emby.secret.net:8096/115/url/video.mp4?pickcode=abc123def&userid=987654&User_Id=555&sign=deadbeef&Signature=sig99&auth_key=ak77&expires=1799999999&X-Amz-Signature=amz1&X-Amz-Credential=cred2&X-Amz-Security-Token=st3&k=keyval&t=1700000&path=ok elapsed=12ms t=15ms"
        let redacted = PlaybackDiagnosticsRedactor.redact(raw)

        #expect(!redacted.contains("emby.secret.net"))
        #expect(!redacted.contains("abc123def"))
        #expect(!redacted.contains("987654"))
        #expect(!redacted.contains("555"))
        #expect(!redacted.contains("deadbeef"))
        #expect(!redacted.contains("sig99"))
        #expect(!redacted.contains("ak77"))
        #expect(!redacted.contains("1799999999"))
        #expect(!redacted.contains("amz1"))
        #expect(!redacted.contains("cred2"))
        #expect(!redacted.contains("st3"))
        #expect(!redacted.contains("keyval"))
        #expect(!redacted.contains("1700000"))
        #expect(redacted.contains("pickcode=<REDACTED>"))
        #expect(redacted.contains("userid=<REDACTED>"))
        #expect(redacted.contains("X-Amz-Signature=<REDACTED>"))
        #expect(redacted.contains("k=<REDACTED>"))
        #expect(redacted.contains("t=<REDACTED>"))
        #expect(redacted.contains("path=ok"))
        // Non-URL metric `t=15ms` remains untouched
        #expect(redacted.contains("t=15ms"))
    }

    @Test func diagnosticSummaryIncludesFlagsAndRedactedFallbackRoutes() throws {
        let origin = try #require(URL(string: "http://emby.example.com:8096/emby/videos/2293/original.mp4"))
        let fb1 = try #require(URL(string: "http://cdn.example.com/115/url/video.mp4?pickcode=secret"))
        let fb2 = try #require(URL(string: "http://emby.example.com:8096/emby/Videos/2293/stream.mp4?Static=true"))
        let source = MediaSourceInfo(
            id: "mediasource_2293",
            path: fb1.absoluteString,
            sourceProtocol: "Http",
            supportsDirectPlay: true,
            supportsDirectStream: true,
            isRemote: true
        )
        let res = ResolvedPlaybackResource(
            streamURL: origin,
            originStreamURL: origin,
            headers: ["User-Agent": "Donby/2.1 (macOS)"],
            playSessionId: "sess2293",
            mediaSource: source,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: "DirectStream (主线路)",
            fallbackCandidates: [
                PlaybackStreamCandidate(url: fb1, routeNote: "STRM 原始直链回退"),
                PlaybackStreamCandidate(url: fb2, routeNote: "DirectPlay Stream 回退")
            ],
            strmUsePath: false,
            cache302Enabled: true,
            defer302Probe: false
        )
        let summary = res.diagnosticSummary
        #expect(summary.contains("strmUsePath=false"))
        #expect(summary.contains("cache302=true"))
        #expect(summary.contains("defer302=false"))
        #expect(summary.contains("fallbacks=2"))
        #expect(summary.contains("fallbackRoutes=[STRM 原始直链回退, DirectPlay Stream 回退]"))
        #expect(!summary.contains("secret"))
        #expect(!summary.contains("cdn.example.com"))
    }

    @Test func promoteFallbackCandidateOn5xxPromotesFirstReachableCandidateWith302Target() async throws {
        let primary = try #require(URL(string: "http://emby.example.com:8096/emby/videos/2293/original.mp4"))
        let brokenFallback = try #require(URL(string: "http://emby.example.com:8096/emby/Videos/2293/stream.mp4?Static=true"))
        let strmFallback = try #require(URL(string: "http://emby.example.com:8096/115/url/video.mp4?pickcode=abc"))
        let cdnTarget = try #require(URL(string: "https://cdn115.example.net/media/2293.mp4?k=tok"))
        let thirdFallback = try #require(URL(string: "http://emby.example.com:8096/videos/2293/original.mp4"))

        let headers = [
            "User-Agent": "Donby/2.1.20 (macOS)",
            "Authorization": "MediaBrowser Token=\"tok\"",
            "X-Emby-Token": "tok"
        ]
        let candidates = [
            PlaybackStreamCandidate(url: brokenFallback, routeNote: "DirectPlay Stream 回退"),
            PlaybackStreamCandidate(url: strmFallback, routeNote: "STRM 原始直链回退"),
            PlaybackStreamCandidate(url: thirdFallback, routeNote: "DirectStream 原始路径回退")
        ]

        let promoted = await EmbyClient.promoteFallbackCandidateOn5xx(
            primaryURL: primary,
            primaryStatusCode: 500,
            fallbackCandidates: candidates,
            headers: headers,
            probe: { url, _ in
                if url == brokenFallback {
                    return EmbyClient.PlaybackProbeResult(finalURL: url, redirectedURL: nil, statusCode: 502)
                }
                if url == strmFallback {
                    return EmbyClient.PlaybackProbeResult(
                        finalURL: cdnTarget,
                        redirectedURL: cdnTarget,
                        statusCode: 200,
                        hopCount: 1,
                        fromScheme: "http",
                        toScheme: "https",
                        crossHost: true
                    )
                }
                return EmbyClient.PlaybackProbeResult(finalURL: url, redirectedURL: nil, statusCode: 500)
            }
        )

        let result = try #require(promoted)
        #expect(result.streamURL == cdnTarget)
        #expect(result.originStreamURL == strmFallback)
        #expect(result.routeNote.contains("STRM 原始直链回退"))
        #expect(result.routeNote.contains("302直连"))
        #expect(result.routeNote.contains("HTTP 500"))
        #expect(result.headers["User-Agent"] == "Donby/2.1.20 (macOS)")
        #expect(result.remainingFallbacks.count == 2)
        #expect(!result.remainingFallbacks.contains { $0.url == strmFallback })
    }

    @Test func chunk0FailureDetailAndRedirectFormatterCover4xxAndTransportErrors() throws {
        let redirectLog = TurboStreamingSessionHub.formatChunk0RedirectLog(
            hop: 1,
            status: 302,
            fromScheme: "http",
            toScheme: "https",
            crossHost: true,
            authStripped: true,
            userAgent: "Donby/2.1.20 (macOS)"
        )
        #expect(redirectLog.contains("hop=1"))
        #expect(redirectLog.contains("status=302"))
        #expect(redirectLog.contains("http->https"))
        #expect(redirectLog.contains("crossHost=true"))
        #expect(redirectLog.contains("authStripped=true"))
        #expect(redirectLog.contains("ua=Donby/2.1.20 (macOS)"))

        let body403 = Data("{\"error\":\"forbidden for https://cdn.secret.net/a.mp4?pickcode=p999&userid=u888\"}".utf8)
        let http403 = TurboStreamingSessionHub.makeChunk0FailureDetail(
            statusCode: 403,
            rejectedByStatus: true,
            contentType: "application/json",
            finalScheme: "https",
            errorBodyData: body403,
            error: nil
        )
        #expect(http403.conciseSummary.contains("HTTP 403"))
        #expect(http403.conciseSummary.contains("scheme=https"))
        #expect(http403.conciseSummary.contains("contentType=application/json"))
        #expect(!http403.conciseSummary.contains("cdn.secret.net"))
        #expect(!http403.conciseSummary.contains("p999"))
        #expect(!http403.conciseSummary.contains("u888"))

        let tlsErr = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorServerCertificateUntrusted,
            userInfo: [NSLocalizedDescriptionKey: "The certificate for https://cdn.secret.net/v.mp4?token=abc is invalid."]
        )
        let transportDetail = TurboStreamingSessionHub.makeChunk0FailureDetail(
            statusCode: -1,
            rejectedByStatus: false,
            contentType: "",
            finalScheme: "https",
            errorBodyData: Data(),
            error: tlsErr
        )
        #expect(transportDetail.conciseSummary.contains("NSURLErrorDomain(-1202)"))
        #expect(transportDetail.conciseSummary.contains("scheme=https"))
        #expect(!transportDetail.conciseSummary.contains("cdn.secret.net"))
        #expect(!transportDetail.conciseSummary.contains("token=abc"))
        #expect(transportDetail.logSuffix.contains("urlErrorDomain=NSURLErrorDomain"))
        #expect(transportDetail.logSuffix.contains("urlErrorCode=-1202"))
    }

    @Test func kernelInitTlsCaAndCopyLastOpenErrorReportHttp5xxOnLoopback() throws {
        #expect(dk_net_init_tls_ca() == true)

        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(listenFD, 8) == 0)
        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &addrLen)
            }
        }
        let port = UInt16(bigEndian: boundAddr.sin_port)

        let response = Data("HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nerror".utf8)
        let serverTask = Task.detached {
            for _ in 0..<4 {
                let fd = Darwin.accept(listenFD, nil, nil)
                if fd < 0 { break }
                var buf = [UInt8](repeating: 0, count: 2048)
                _ = Darwin.recv(fd, &buf, buf.count, 0)
                response.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = Darwin.send(fd, base, response.count, 0)
                    }
                }
                Darwin.close(fd)
            }
        }
        defer { serverTask.cancel() }

        let player = try #require(dk_player_create())
        defer { dk_player_destroy(player) }

        let urlStr = "http://127.0.0.1:\(port)/emby/videos/2293/original.mp4"
        let headersStr = "User-Agent: DonbyTest/2.1\r\n"
        let rc = urlStr.withCString { uPtr in
            headersStr.withCString { hPtr in
                dk_player_open_with_tracks(player, uPtr, hPtr, 0.0, true, -1, -1)
            }
        }
        #expect(rc == -1)

        var errBuf = [CChar](repeating: 0, count: 512)
        let written = errBuf.withUnsafeMutableBufferPointer { buf in
            dk_player_copy_last_open_error(player, buf.baseAddress, Int32(buf.count))
        }
        #expect(written > 0)
        let errText = String(cString: errBuf)
        #expect(errText.hasPrefix("http_5xx:"))
    }
}
