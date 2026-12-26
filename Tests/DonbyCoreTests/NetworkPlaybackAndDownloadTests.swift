import Foundation
import Darwin
import Testing
@testable import DonbyCore
@testable import DonbyNetwork

struct NetworkPlaybackAndDownloadTests {
    @Test func turboSessionHubIsolatesAPIFromMultiLanePoolAndSupportsCrossLaneRescue() {
        let hub = TurboStreamingSessionHub.shared
        let apiId = ObjectIdentifier(DonbyNetworkSession.sharedURLSession)
        var laneIds: Set<ObjectIdentifier> = []
        for idx in 0..<TurboStreamingSessionHub.streamLaneCount {
            let sid = hub.laneSessionIdentifier(for: idx)
            #expect(sid != nil)
            if let sid {
                #expect(sid != apiId)
                laneIds.insert(sid)
            }
        }
        #expect(laneIds.count == TurboStreamingSessionHub.streamLaneCount)

        // Verify cross-lane rescue excludes the stalled lane cleanly
        let key = "test_multilane_\(UUID().uuidString)"
        let store = DonbyTurboCacheEngine.shared.store(for: key, persistDisk: false)
        let dummyURL = URL(string: "http://127.0.0.1:1/media.mkv")!
        let handle = TurboStreamByteHandle(
            assetKey: key,
            streamURL: dummyURL,
            headers: [:],
            store: store,
            knownTotalSize: 64 * 1024 * 1024,
            connectionBudget: 4
        )
        defer {
            handle.close()
            DonbyTurboCacheEngine.shared.removeAsset(assetKey: key, forceIncludePinned: true)
        }

        let req = TurboStreamingSessionHub.makeRangeRequest(
            url: dummyURL,
            originHost: dummyURL.host,
            headers: [:],
            startByte: 0,
            endByte: 1023,
            timeout: 2
        )
        let ctx1 = StreamingChunkContext(
            attemptId: 9001,
            chunkIndex: 10,
            chunkSize: 1024,
            startByte: 0,
            isUrgent: true,
            isRescue: false,
            requestOriginURL: dummyURL,
            usedRedirectedURL: false,
            owner: handle
        )
        let (task1, lane1) = hub.startTask(request: req, context: ctx1, priority: 1.0)
        let ctx2 = StreamingChunkContext(
            attemptId: 9002,
            chunkIndex: 10,
            chunkSize: 1024,
            startByte: 0,
            isUrgent: true,
            isRescue: true,
            requestOriginURL: dummyURL,
            usedRedirectedURL: false,
            owner: handle
        )
        let (task2, lane2) = hub.startTask(request: req, context: ctx2, priority: 1.0, excludeLane: lane1)
        hub.cancelTask(task1, intentional: true)
        hub.cancelTask(task2, intentional: true)
        #expect(lane2 != lane1)

        // Verify repeated stall on one lane recycles ONLY that lane
        let otherLane = (lane1 + 1) % TurboStreamingSessionHub.streamLaneCount
        let genBefore = hub.laneGeneration(for: lane1)
        let otherGenBefore = hub.laneGeneration(for: otherLane)
        hub.reportLaneHealthy(laneIndex: lane1)
        hub.reportLaneStall(laneIndex: lane1)
        #expect(hub.laneGeneration(for: lane1) == genBefore)
        hub.reportLaneStall(laneIndex: lane1)
        #expect(hub.laneGeneration(for: lane1) == genBefore + 1)
        #expect(hub.laneGeneration(for: otherLane) == otherGenBefore)
    }

    @Test func turboHandleLargeFileTailWindowAndParallelResumeAnchorPrefetch() {
        #expect(TurboStreamByteHandle.tailProbeChunkCount(for: 2 * 1024 * 1024 * 1024) == 2)
        #expect(TurboStreamByteHandle.tailProbeChunkCount(for: 8 * 1024 * 1024 * 1024) == 4)

        let eightGiB: Int64 = 8 * 1024 * 1024 * 1024
        let directURL = URL(string: "http://127.0.0.1:1/cdn/movie_4k_remux.mkv")!

        // Budget 4 with resume at 50%: should trigger Chunk 0 + 2 MiB EOF tail + speculative resume anchor
        let keyFast = "test_resume_anchor_fast_\(UUID().uuidString)"
        let storeFast = DonbyTurboCacheEngine.shared.store(for: keyFast, persistDisk: false)
        let handleFast = TurboStreamByteHandle(
            assetKey: keyFast,
            streamURL: directURL,
            headers: [:],
            store: storeFast,
            knownTotalSize: eightGiB,
            connectionBudget: 4,
            initialStartSeconds: 1800,
            knownDurationSeconds: 3600
        )
        defer {
            handleFast.close()
            DonbyTurboCacheEngine.shared.removeAsset(assetKey: keyFast, forceIncludePinned: true)
        }

        handleFast.condition.lock()
        let triggeredHeadRunway = handleFast.didTriggerOpenHeadRunwayPrefetch
        let triggeredTail = handleFast.didTriggerProbeTailPrefetch
        let triggeredResume = handleFast.didTriggerResumeAnchorPrefetch
        let tailStartExpected = eightGiB - 524_288
        let hasTailInFlight = handleFast.directInFlightStarts[tailStartExpected] != nil
        let hasHeadRunwayInFlight = handleFast.inFlightChunks.contains(2)
        let estChunk = Int((eightGiB / 2) / Int64(storeFast.currentMeta().chunkSize))
        let hasResumeAnchorInFlight = handleFast.inFlightChunks.contains(estChunk - 1)
        handleFast.condition.unlock()

        #expect(triggeredHeadRunway)
        #expect(hasHeadRunwayInFlight)
        #expect(triggeredTail)
        #expect(hasTailInFlight)
        #expect(triggeredResume)
        #expect(hasResumeAnchorInFlight)

        // Budget 1 (single-stream server limit): MUST NOT fire parallel tail or resume anchor during open
        let keySingle = "test_resume_anchor_single_\(UUID().uuidString)"
        let storeSingle = DonbyTurboCacheEngine.shared.store(for: keySingle, persistDisk: false)
        let handleSingle = TurboStreamByteHandle(
            assetKey: keySingle,
            streamURL: directURL,
            headers: [:],
            store: storeSingle,
            knownTotalSize: eightGiB,
            connectionBudget: 1,
            initialStartSeconds: 1800,
            knownDurationSeconds: 3600
        )
        defer {
            handleSingle.close()
            DonbyTurboCacheEngine.shared.removeAsset(assetKey: keySingle, forceIncludePinned: true)
        }

        handleSingle.condition.lock()
        let singleTail = handleSingle.didTriggerProbeTailPrefetch
        let singleResume = handleSingle.didTriggerResumeAnchorPrefetch
        handleSingle.condition.unlock()

        #expect(!singleTail)
        #expect(!singleResume)
    }

    @Test func turboHandleRescueWinnerCancelsCrawlingOriginalAttemptAndReleasesTrailingChunks() {
        let key = "test_rescue_cancel_\(UUID().uuidString)"
        let store = DonbyTurboCacheEngine.shared.store(for: key, persistDisk: false)
        let chunkSize = store.currentMeta().chunkSize
        let totalSize = Int64(chunkSize * 20)
        store.setTotalSize(totalSize, sourceURL: "http://127.0.0.1:1/video.mkv")
        let handle = TurboStreamByteHandle(
            assetKey: key,
            streamURL: URL(string: "http://127.0.0.1:1/video.mkv")!,
            headers: [:],
            store: store,
            knownTotalSize: totalSize,
            connectionBudget: 4
        )
        defer {
            handle.close()
            DonbyTurboCacheEngine.shared.removeAsset(assetKey: key, forceIncludePinned: true)
        }

        let now = ProcessInfo.processInfo.systemUptime
        let slowPrimaryId: UInt64 = 5001
        let fastRescueId: UInt64 = 5002

        handle.condition.lock()
        handle.activeAttempts[slowPrimaryId] = TurboStreamByteHandle.ActiveAttemptRecord(
            attemptId: slowPrimaryId,
            startChunkIndex: 5,
            currentChunkIndex: 5,
            endChunkExclusive: 9,
            initialByteSkip: 0,
            isUrgent: true,
            isRescue: false,
            laneIndex: 0,
            task: nil,
            lastByteTimestamp: now, // Even if still trickling bytes (not completely idle!)
            chunkStartTimestamp: now - 3.0
        )
        handle.attemptBuffers[slowPrimaryId] = Data(repeating: 0x11, count: 4096)
        for idx in 5..<9 { handle.inFlightChunks.insert(idx) }

        handle.activeAttempts[fastRescueId] = TurboStreamByteHandle.ActiveAttemptRecord(
            attemptId: fastRescueId,
            startChunkIndex: 5,
            currentChunkIndex: 5,
            endChunkExclusive: 7,
            initialByteSkip: 0,
            isUrgent: true,
            isRescue: true,
            laneIndex: 1,
            task: nil,
            lastByteTimestamp: now,
            chunkStartTimestamp: now
        )
        handle.attemptBuffers[fastRescueId] = Data()
        handle.rescueChunks.insert(5)
        handle.condition.unlock()

        // Rescue delivers full chunk 5 first -> must immediately cancel slowPrimaryId and release chunks 7..8!
        handle.appendChunkPartialData(attemptId: fastRescueId, index: 5, delta: Data(repeating: 0xAA, count: chunkSize))

        handle.condition.lock()
        let slowStillActive = handle.activeAttempts[slowPrimaryId] != nil
        let chunk7StillLocked = handle.inFlightChunks.contains(7)
        let chunk8StillLocked = handle.inFlightChunks.contains(8)
        let chunk6StillOwnedByRescue = handle.inFlightChunks.contains(6)
        handle.condition.unlock()

        #expect(store.hasChunk(5))
        #expect(!slowStillActive)
        #expect(!chunk7StillLocked)
        #expect(!chunk8StillLocked)
        #expect(chunk6StillOwnedByRescue)
    }

    @Test @MainActor func downloadManagerDefaultsToSingleTaskAndSupportsNestedPlaybackYield() {
        let mgr = DonbyDownloadManager.shared
        #expect(mgr.maxConcurrentDownloads == 1)
        #expect(!mgr.isYieldingForPlayback)

        let t1 = mgr.beginPlaybackNetworkPriority(activeAssetKey: "asset_a")
        #expect(mgr.isYieldingForPlayback)
        let t2 = mgr.beginPlaybackNetworkPriority(activeAssetKey: "asset_b")
        #expect(mgr.isYieldingForPlayback)

        mgr.endPlaybackNetworkPriority(token: t1)
        #expect(mgr.isYieldingForPlayback)
        mgr.endPlaybackNetworkPriority(token: t2)
        #expect(!mgr.isYieldingForPlayback)
    }

    @Test func downloadRangeDelegateStripsAuthOnCrossHostRedirectAndSignalsEarly() async throws {
        // Minimal single-process loopback server:
        //   GET /origin (on 127.0.0.1) -> 302 Location: http://localhost:<port>/cdn
        //   GET /cdn (on localhost)    -> verifies Authorization was stripped & returns 206 payload
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var opt: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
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
        let payload = Data((0..<4096).map { UInt8($0 & 0xFF) })

        final class AuthCapture: @unchecked Sendable {
            private let lock = NSLock()
            var cdnSawAuth = false
            var earlyRedirectURL: URL? = nil
            func setCDNSawAuth(_ v: Bool) { lock.lock(); cdnSawAuth = v; lock.unlock() }
            func setEarlyRedirect(_ u: URL) { lock.lock(); earlyRedirectURL = u; lock.unlock() }
            func snapshot() -> (Bool, URL?) { lock.lock(); defer { lock.unlock() }; return (cdnSawAuth, earlyRedirectURL) }
        }
        let capture = AuthCapture()

        let serverTask = Task.detached {
            for _ in 0..<2 {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 { break }
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.recv(clientFD, &buf, buf.count, 0)
                let reqStr = n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self) : ""
                let responseData: Data
                if reqStr.contains("GET /origin ") {
                    let hdr = "HTTP/1.1 302 Found\r\nLocation: http://localhost:\(port)/cdn\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    responseData = Data(hdr.utf8)
                } else {
                    if reqStr.lowercased().contains("authorization:") {
                        capture.setCDNSawAuth(true)
                    }
                    let hdr = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/x-matroska\r\nContent-Range: bytes 0-\(payload.count - 1)/\(payload.count)\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
                    var combined = Data(hdr.utf8)
                    combined.append(payload)
                    responseData = combined
                }
                responseData.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        var sent = 0
                        while sent < responseData.count {
                            let w = Darwin.send(clientFD, base.advanced(by: sent), responseData.count - sent, 0)
                            if w <= 0 { break }
                            sent += w
                        }
                    }
                }
                Darwin.close(clientFD)
            }
        }
        defer { serverTask.cancel() }

        let delegate = DownloadRangeStreamDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        let opQ = OperationQueue()
        opQ.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: opQ)
        defer { session.invalidateAndCancel() }

        let req = TurboStreamingSessionHub.makeRangeRequest(
            url: URL(string: "http://127.0.0.1:\(port)/origin")!,
            originHost: "127.0.0.1",
            headers: ["Authorization": "Bearer secret-token"],
            startByte: 0,
            endByte: Int64(payload.count - 1),
            timeout: 5
        )
        let (http, stream, _) = try await delegate.openStream(
            session: session,
            request: req,
            allowStatus200: false,
            onRedirectResolved: { url in
                capture.setEarlyRedirect(url)
            }
        )
        var received = Data()
        for try await chunk in stream {
            received.append(chunk)
        }

        let snap = capture.snapshot()
        #expect(http.statusCode == 206)
        #expect(received == payload)
        #expect(snap.1?.path == "/cdn")
        #expect(!snap.0)
    }

    @Test func multiPlatformRatingServiceCacheSizePruneAndClear() async throws {
        let ratingService = MultiPlatformRatingService.shared
        await ratingService.clearCache()
        defer { Task { await ratingService.clearCache() } }

        let cacheURL = DonbyStoragePaths.cachesDirectoryURL.appendingPathComponent("multi_platform_ratings_v2.json")
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let now = Date()
        var entries: [String: MultiPlatformRatings] = [:]
        for idx in 0..<8 {
            let entry = MultiPlatformRatings(
                tmdb: 7.5 + Double(idx) * 0.1,
                imdb: 8.0,
                imdbId: "tt000000\(idx)",
                fetchedAt: now.addingTimeInterval(-Double(idx * 60))
            )
            entries["movie_\(idx)"] = entry
        }
        let encoded = try JSONEncoder().encode(entries)
        try encoded.write(to: cacheURL, options: .atomic)

        let initialSize = await ratingService.diskCacheSizeBytes()
        #expect(initialSize == Int64(encoded.count))
        #expect(initialSize > 100)

        let halfBudget = initialSize / 2
        await ratingService.pruneIfNeeded(maxBytes: halfBudget)
        let prunedSize = await ratingService.diskCacheSizeBytes()
        #expect(prunedSize <= halfBudget)
        #expect(prunedSize > 0)

        await ratingService.clearCache()
        let clearedSize = await ratingService.diskCacheSizeBytes()
        #expect(clearedSize == 0)
    }

    @Test func imdbOfficialRatingsStoreCacheSizeAndClear() async throws {
        let store = IMDbOfficialRatingsStore.shared
        await store.clearCache()
        defer { Task { await store.clearCache() } }

        let datasetURL = DonbyStoragePaths.cachesDirectoryURL.appendingPathComponent("imdb_official_ratings.tsv.gz")
        try FileManager.default.createDirectory(at: datasetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let payload = Data(repeating: 0x42, count: 4096)
        try payload.write(to: datasetURL, options: .atomic)

        let measured = await store.diskCacheSizeBytes()
        #expect(measured == Int64(payload.count))

        await store.clearCache()
        let afterClear = await store.diskCacheSizeBytes()
        #expect(afterClear == 0)
    }

    @Test func standardEmbyModelsDecodeNumericStudioIdsMissingPersonIdsAndNullProviderIds() throws {
        let json = """
        {
          "Items": [
            {
              "Id": "327378",
              "Name": "Standard Emby 4.10 Movie",
              "ServerId": "srv-guid-01",
              "Type": "Movie",
              "Studios": [
                {"Name": "Netflix Animation Studios", "Id": 311053},
                {"Name": "String Studio", "Id": "42"},
                {"Name": "No Id Studio"}
              ],
              "People": [
                {"Name": "Director Without Id", "Type": "Director"},
                {"Name": "Numeric Id Actor", "Id": 9988, "Role": "Lead"}
              ],
              "ProviderIds": {
                "Tmdb": 123456,
                "Imdb": "tt1234567",
                "Tvdb": null
              },
              "ImageTags": {
                "Primary": "tag123",
                "Logo": null
              },
              "MediaSources": [
                {
                  "Id": 7771,
                  "Container": "mov,mp4,m4a,3gp,3g2,mj2",
                  "RequiredHttpHeaders": {
                    "X-Custom": "ok",
                    "Empty": null
                  }
                }
              ]
            }
          ],
          "TotalRecordCount": 1
        }
        """
        let decoded = try JSONDecoder().decode(EmbyItemsResponse.self, from: Data(json.utf8))
        #expect(decoded.items.count == 1)
        let item = try #require(decoded.items.first)
        #expect(item.studios?.map(\.id) == ["311053", "42", nil])
        #expect(item.people?.count == 2)
        #expect(item.people?[0].id == "Director Without Id")
        #expect(item.people?[1].id == "9988")
        #expect(item.providerIds?["Tmdb"] == "123456")
        #expect(item.providerIds?["Imdb"] == "tt1234567")
        #expect(item.providerIds?["Tvdb"] == nil)
        #expect(item.imageTags?["Primary"] == "tag123")
        #expect(item.mediaSources?.first?.id == "7771")
        #expect(item.mediaSources?.first?.requiredHttpHeaders?["X-Custom"] == "ok")
    }

    @Test func standardEmbyServerURLNormalizationAndClipboardPortPreservation() throws {
        let embeddedPort = EmbyServerConfig(
            name: "Custom Port",
            type: .emby,
            host: "emby.example.com:8443",
            port: 8443,
            isHttps: true,
            username: "user"
        )
        #expect(embeddedPort.mainLineURL == "https://emby.example.com:8443")

        let embeddedSchemeAndPort = EmbyServerConfig(
            name: "Full URL Host",
            type: .emby,
            host: "https://emby.example.com:8443/sub",
            port: 8096,
            isHttps: false,
            username: "user"
        )
        #expect(embeddedSchemeAndPort.mainLineURL == "https://emby.example.com:8443/sub")

        let clipboard = """
        服务器地址: https://emby.example.com
        端口: 8443
        用户名: alice
        密码: secret
        """
        let parsed = try #require(ServerTextParser.parseClipboardText(clipboard))
        #expect(parsed.host == "emby.example.com")
        #expect(parsed.port == 8443)
        #expect(parsed.isHttps == true)

        var srv = EmbyServerConfig(name: "UHDNow", type: .emby, host: "", username: "", iconURL: "uhd")
        srv.apply(parsed: parsed)
        #expect(srv.iconURL == "emby")
        #expect(srv.usesUHDLogo == false)
    }

    @Test func jellyfinImageURLOmitsEmbyPrefixAndStandardEmbyIncludesPrefix() throws {
        let embyServer = EmbyServerConfig(
            name: "Standard Emby",
            type: .emby,
            host: "emby.example.com",
            port: 8443,
            isHttps: true,
            username: "alice",
            accessToken: "tok123",
            iconURL: "emby"
        )
        let jellyfinServer = EmbyServerConfig(
            name: "Standard Jellyfin",
            type: .jellyfin,
            host: "jf.example.com",
            port: 8096,
            isHttps: false,
            username: "alice",
            accessToken: "tok123",
            iconURL: "jellyfin"
        )
        let embyURL = try #require(EmbyClient.shared.imageURL(server: embyServer, itemId: "100", kind: .primary))
        let jfURL = try #require(EmbyClient.shared.imageURL(server: jellyfinServer, itemId: "100", kind: .primary))
        #expect(embyURL.path == "/emby/Items/100/Images/Primary")
        #expect(jfURL.path == "/Items/100/Images/Primary")
        #expect(!EmbyClient.shared.standardUserAgent.contains("UHDNow"))
    }

    @Test func serverDisplayTitlesPreferUsernameInSidebarAndResolveServerNames() {
        let withUser = EmbyServerConfig(name: "OkEmby", type: .emby, host: "emby.example.com", username: "alice")
        #expect(withUser.cardDisplayTitle == "OkEmby")
        #expect(withUser.sidebarDisplayTitle == "alice")

        let withoutUser = EmbyServerConfig(name: "UHDNow", type: .uhdNative, host: "api.example.test", username: "  ")
        #expect(withoutUser.cardDisplayTitle == "UHDNow")
        #expect(withoutUser.sidebarDisplayTitle == "UHDNow")

        let blankNameAndUser = EmbyServerConfig(name: " ", type: .emby, host: "media.example.com", username: "")
        #expect(blankNameAndUser.cardDisplayTitle == "media.example.com")
        #expect(blankNameAndUser.sidebarDisplayTitle == "media.example.com")

        #expect(EmbyServerConfig.resolvedDisplayName(customName: "我的影音", remoteServerName: "OkEmby", host: "emby.example.com", type: .emby) == "我的影音")
        #expect(EmbyServerConfig.resolvedDisplayName(customName: " ", remoteServerName: "OkEmby", host: "emby.example.com", type: .emby) == "OkEmby")
        #expect(EmbyServerConfig.resolvedDisplayName(customName: "", remoteServerName: nil, host: "emby.example.com", type: .emby) == "emby.example.com")
        #expect(EmbyServerConfig.resolvedDisplayName(customName: "UHDNow", remoteServerName: "OkEmby", host: "emby.example.com", type: .emby) == "OkEmby")
        #expect(EmbyServerConfig.resolvedDisplayName(customName: "", remoteServerName: nil, host: "api.example.test", type: .uhdNative) == "UHDNow")
        #expect(EmbyServerConfig.resolvedDisplayName(customName: "主号", remoteServerName: nil, host: "api.example.test", type: .uhdNative) == "主号")
    }

    @Test func zeroKeyMultiPlatformRatingPipelineEnrichesAllSourcesOffline() async throws {
        final class RatingMockProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                do {
                    guard let handler = Self.handler else { throw URLError(.badURL) }
                    let (resp, data) = try handler(request)
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RatingMockProtocol.self]
        let mockSession = URLSession(configuration: cfg)

        let isolatedCacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mp_ratings_mock_\(UUID().uuidString).json")
        let service = MultiPlatformRatingService(
            session: mockSession,
            traktClientIdProvider: { "mock_trakt_client_id" },
            tmdbAPIKeyProvider: { TMDBPublicConfig.defaultAPIKey },
            cacheFileURL: isolatedCacheURL
        )
        await service.clearCache()
        defer { try? FileManager.default.removeItem(at: isolatedCacheURL) }

        RatingMockProtocol.handler = { req in
            let url = try #require(req.url)
            let host = url.host ?? ""
            let path = url.path

            func okJSON(_ str: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(str.utf8))
            }
            func okHTML(_ str: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!, Data(str.utf8))
            }

            if host == "api.themoviedb.org" && path == "/3/find/tt0816692" {
                return okJSON(#"{"movie_results":[{"id":157336}],"tv_results":[]}"#)
            }
            if host == "api.themoviedb.org" && path == "/3/movie/157336" {
                return okJSON(#"{"vote_average":8.49,"vote_count":42184,"production_countries":[{"name":"United States"}],"external_ids":{"imdb_id":"tt0816692","wikidata_id":"Q13417189"}}"#)
            }
            if host == "v3-cinemeta.strem.io" {
                return okJSON(#"{"meta":{"imdbRating":"8.7","awards":"Won 1 Oscar. 45 wins total","country":"United States, United Kingdom"}}"#)
            }
            if host == "www.wikidata.org" {
                return okJSON(#"{"entities":{"Q13417189":{"claims":{"P1258":[{"mainsnak":{"datavalue":{"value":"m/interstellar_2014"}}}],"P1712":[{"mainsnak":{"datavalue":{"value":"movie/interstellar"}}}],"P6127":[{"mainsnak":{"datavalue":{"value":"interstellar"}}}],"P4529":[{"mainsnak":{"datavalue":{"value":"1889243"}}}],"P444":[{"mainsnak":{"datavalue":{"value":"3.5/4"}},"qualifiers":{"P447":[{"datavalue":{"value":{"id":"Q30588211"}}}]}}]}}}}"#)
            }
            if host == "www.rottentomatoes.com" {
                return okHTML(#"<script>"criticsScore":{"scorePercent":"73%"},"audienceScore":{"scorePercent":"87%"}</script>"#)
            }
            if host == "www.metacritic.com" {
                return okHTML(#"<script type="application/ld+json">{"aggregateRating":{"ratingValue":74}}</script>"#)
            }
            if host == "letterboxd.com" {
                return okHTML(#"<script type="application/ld+json">/* <![CDATA[ */{"aggregateRating":{"ratingValue":4.46}}/* ]]> */</script>"#)
            }
            if host == "movie.douban.com" {
                return okJSON(#"{"r":0,"subject":{"rate":"9.4","region":"美国"}}"#)
            }
            if host == "api.trakt.tv" {
                #expect(req.value(forHTTPHeaderField: "trakt-api-key") == "mock_trakt_client_id")
                return okJSON(#"{"rating":8.64,"votes":62100}"#)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        // Item only has IMDb ID initially (TMDB /find + public key bridges TMDB + Wikidata + all other sources!)
        let item = EmbyItem(
            id: "emby_interstellar",
            name: "星际穿越",
            type: "Movie",
            providerIds: ["Imdb": "tt0816692"]
        )

        let enriched = try #require(await service.enrichRating(for: item))
        #expect(enriched.tmdb == 8.49)
        #expect(enriched.tmdbVotes == 42184)
        #expect(enriched.imdb == 8.7)
        #expect(enriched.rottenTomatoesCritics == 73)
        #expect(enriched.rottenTomatoesAudience == 87)
        #expect(enriched.metacritic == 74)
        #expect(enriched.letterboxd == 4.46)
        #expect(enriched.rogerEbert == 3.5)
        #expect(enriched.douban == 9.4)
        #expect(enriched.trakt == 86)
        #expect(enriched.traktVotes == 62100)
        #expect(enriched.awardsSummary == "Won 1 Oscar. 45 wins total")
        #expect(enriched.wikidataId == "Q13417189")
        #expect(enriched.sourcesVersion == MultiPlatformRatings.currentSourcesVersion)
    }

    @Test("PersistenceGenerationGate skips stale out-of-order writes and preserves latest snapshot")
    func persistenceGenerationGateSkipsStaleWrites() {
        let gate = PersistenceGenerationGate()
        var committed = "initial"

        let g1 = gate.nextGeneration()
        let g2 = gate.nextGeneration()
        #expect(g2 > g1)
        #expect(gate.currentGeneration == g2)

        // Newer sync flush commits first.
        let didCommitG2 = gate.commitIfLatest(g2) {
            committed = "snapshot-2"
        }
        #expect(didCommitG2)
        #expect(committed == "snapshot-2")

        // Delayed background task with older generation g1 must be skipped.
        let didCommitG1 = gate.commitIfLatest(g1) {
            committed = "snapshot-1"
        }
        #expect(!didCommitG1)
        #expect(committed == "snapshot-2")
    }

    @Test("PersistenceGenerationGate concurrent stress never rolls back committed generation")
    func persistenceGenerationGateConcurrentStressNeverRollsBack() async {
        let gate = PersistenceGenerationGate()
        let lock = NSLock()
        var highestCommitted: UInt64 = 0
        var lastCommitted: UInt64 = 0
        var rollbackCount = 0

        let iterations = 400
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<iterations {
                let gen = gate.nextGeneration()
                group.addTask {
                    // Simulate variable background encoding delay so commits arrive out of order.
                    if i.isMultiple(of: 2) {
                        try? await Task.sleep(nanoseconds: UInt64((i % 7) * 50_000))
                    }
                    gate.commitIfLatest(gen) {
                        lock.lock()
                        if gen < lastCommitted {
                            rollbackCount += 1
                        }
                        lastCommitted = gen
                        if gen > highestCommitted {
                            highestCommitted = gen
                        }
                        lock.unlock()
                    }
                }
            }
        }

        let finalGen = gate.nextGeneration()
        let didCommitFinal = gate.commitIfLatest(finalGen) {
            lock.lock()
            if finalGen < lastCommitted {
                rollbackCount += 1
            }
            lastCommitted = finalGen
            if finalGen > highestCommitted {
                highestCommitted = finalGen
            }
            lock.unlock()
        }

        #expect(didCommitFinal)
        #expect(rollbackCount == 0)
        #expect(lastCommitted == finalGen)
        #expect(highestCommitted == finalGen)
    }

    @Test func chunkStoreFallsBackGracefullyWhenDiskPathIsUnwritable() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-unwritable-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let blockerFile = tmpDir.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockerFile)

        // rootDirectory points to a regular file so persistent disk open fails; must not fatalError.
        let store = TieredAssetChunkStore(
            assetKey: "disk_fallback",
            rootDirectory: blockerFile,
            chunkSize: 65_536,
            maxMemoryBytes: 32 * 1024 * 1024,
            persistDisk: true
        )
        #expect(!store.isStorageUnavailable)
        let payload = Data(repeating: 0xAB, count: 65_536)
        store.setTotalSize(Int64(payload.count), sourceURL: "https://example.invalid/video.mkv")
        store.storeChunk(index: 0, data: payload, cacheInMemory: true)
        #expect(store.readChunk(index: 0) == payload)
        store.flushMeta()
        store.closeFileHandles()
    }
}
