import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyNetwork
#if canImport(DonbyUHDModule) && !DONBY_PURE_BUILD
@testable import DonbyUHDModule
#endif

@Suite("UHD & Artwork Integration Tests", .serialized)
struct UHDAndArtworkIntegrationTests {
    #if canImport(DonbyUHDModule) && !DONBY_PURE_BUILD
    @Test func uhdSpeedTestMetricsEngineWarmupAndRollingPeakAndShortFallback() {
        // 1. Steady 100 Mbps stream (12.5 MB/s) after warmup >= 300ms & > 1 MiB
        var engine = UHDSpeedTestMetricsEngine(startTimeSec: 10.0)
        let bytesPerStep: Int64 = 1_250_000 // 1.25 MB every 0.1s = 100 Mbps
        for step in 1...20 {
            let t = 10.0 + Double(step) * 0.10
            engine.ingest(chunkBytes: bytesPerStep, at: t)
        }
        let snap = engine.finalize(at: 12.0)
        #expect(snap.totalBytes == 25_000_000)
        #expect(snap.elapsedMs == 2000)
        #expect(snap.sampleCount >= 10)
        #expect(abs(snap.averageMbps - 100.0) < 5.0)
        #expect(snap.peakMbps >= snap.averageMbps)
        #expect(snap.peakMbps <= 5000.0)

        // 2. Short test fallback (finishes before warmup completes -> uses total bytes / max(250ms, elapsed) with 1 sample)
        var shortEngine = UHDSpeedTestMetricsEngine(startTimeSec: 5.0)
        shortEngine.ingest(chunkBytes: 500_000, at: 5.10)
        let shortSnap = shortEngine.finalize(at: 5.10)
        #expect(shortSnap.sampleCount == 1)
        #expect(shortSnap.totalBytes == 500_000)
        // 500_000 * 8 / 0.25 / 1_000_000 = 16.0 Mbps
        #expect(abs(shortSnap.averageMbps - 16.0) < 0.01)
    }

    @Test func uhdParsersAndRatingAndWatchPartyExtrapolation() throws {
        // Login code normalizer preserves leading zeros and strips grouping spaces
        #expect(UHDLoginCodeNormalizer.normalize("0428 1753") == "04281753")
        #expect(UHDLoginCodeNormalizer.normalize("0428-1753") == "04281753")
        #expect(UHDLoginCodeNormalizer.normalize("1234567") == nil)
        #expect(UHDLoginCodeNormalizer.formattedDisplay("04281753") == "0428 1753")

        // Watch Party invite extractor (raw code & shared URL)
        #expect(UHDWatchPartyInviteParser.extractInviteCode(from: "0428 1736") == "04281736")
        #expect(UHDWatchPartyInviteParser.extractInviteCode(from: "https://media.example.com/stream/play?invite=04281736") == "04281736")
        #expect(UHDWatchPartyInviteParser.extractInviteCode(from: "not-an-invite") == nil)

        // TMDB search query parser
        let p1 = UHDTmdbSearchQueryParser.parse("tmdb:1399")
        #expect(p1?.tmdbId == 1399 && p1?.mediaType == nil)
        let p2 = UHDTmdbSearchQueryParser.parse("tmdb:tv:1399")
        #expect(p2?.tmdbId == 1399 && p2?.mediaType == "tv")
        let p3 = UHDTmdbSearchQueryParser.parse("https://www.themoviedb.org/movie/603")
        #expect(p3?.tmdbId == 603 && p3?.mediaType == "movie")
        #expect(UHDTmdbSearchQueryParser.parse("tmdb:2147483648") == nil)
        #expect(UHDTmdbSearchQueryParser.parse("权力的游戏") == nil)

        // Rating 10x integer normalization (1..100 -> 0.1..10.0; fractional decimals pass through)
        #expect(UHDRatingNormalizer.normalize(85) == 8.5)
        #expect(UHDRatingNormalizer.normalize(10) == 1.0)
        #expect(UHDRatingNormalizer.normalize(8) == 0.8)
        #expect(UHDRatingNormalizer.normalize(0) == nil)
        #expect(UHDRatingNormalizer.normalize(7.8) == 7.8)

        // Watch Party extrapolated position (playing vs paused)
        let playingSnap = UHDWatchPartyRoomSnapshot(
            id: "room-1",
            invite: "04281736",
            hostId: "u1",
            maxMembers: 4,
            locked: false,
            members: [],
            media: UHDWatchPartyMedia(itemType: "movie", itemId: "m1", assetId: "a1"),
            phase: "playing",
            positionMs: 120_000,
            serverMs: 1_000_000,
            rate: 1.5,
            intent: true,
            control: "play",
            epoch: 1,
            term: 1,
            revision: 2
        )
        // +4 seconds elapsed * 1.5x = +6s -> 126.0s
        #expect(abs(playingSnap.extrapolatedPositionSeconds(estimatedServerNowMs: 1_004_000) - 126.0) < 0.001)

        let pausedSnap = UHDWatchPartyRoomSnapshot(
            id: "room-1",
            invite: "04281736",
            hostId: "u1",
            maxMembers: 4,
            locked: false,
            members: [],
            media: UHDWatchPartyMedia(itemType: "movie", itemId: "m1", assetId: "a1"),
            phase: "paused",
            positionMs: 120_000,
            serverMs: 1_000_000,
            rate: 1.5,
            intent: false,
            control: "pause",
            epoch: 1,
            term: 1,
            revision: 3
        )
        // Paused never extrapolates forward
        #expect(abs(pausedSnap.extrapolatedPositionSeconds(estimatedServerNowMs: 1_010_000) - 120.0) < 0.001)
    }

    @Test func uhdModuleEndpointsDynamicConfigFallbackAndChinaOptimizedSelection() {
        // Empty/nil customBaseURL must resolve to obfuscated built-in HTTPS bootstrap endpoints
        let builtInNil = UHDModuleEndpoints.candidateBaseURLs(customBaseURL: nil)
        let builtInBlank = UHDModuleEndpoints.candidateBaseURLs(customBaseURL: "   ")
        #expect(builtInNil.count == 2)
        #expect(builtInNil == builtInBlank)
        #expect(builtInNil.allSatisfy { $0.hasPrefix("https://") && UHDModuleEndpoints.isBuiltInEndpoint($0) })
        #expect(!UHDModuleEndpoints.isBuiltInEndpoint("https://custom.example.test"))

        let custom = UHDModuleEndpoints.candidateBaseURLs(customBaseURL: "custom.example.test/")
        #expect(custom == ["https://custom.example.test"])

        let explicitPort = UHDModuleEndpoints.candidateBaseURLs(customBaseURL: "https://api.example.test:8443/")
        #expect(explicitPort == ["https://api.example.test:8443"])

        // Fallback policy: password/token fall back on 403/404/401/5xx/network; loginCode only falls back on 404 or pre-connect DNS/TLS errors
        #expect(UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: EmbyClientError.httpStatus(403, "no plan"), authKind: .password))
        #expect(UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: EmbyClientError.unauthorized, authKind: .password))
        #expect(UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: URLError(.timedOut), authKind: .password))
        #expect(!UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: CancellationError(), authKind: .password))
        #expect(!UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: EmbyClientError.unauthorized, authKind: .loginCode))
        #expect(!UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: EmbyClientError.httpStatus(403, "no plan"), authKind: .loginCode))
        #expect(!UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: EmbyClientError.httpStatus(409, "device limit"), authKind: .loginCode))
        #expect(!UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: EmbyClientError.httpStatus(500, "server error"), authKind: .loginCode))
        #expect(!UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: URLError(.timedOut), authKind: .loginCode))
        #expect(UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: EmbyClientError.httpStatus(404, "not found"), authKind: .loginCode))
        #expect(UHDModuleEndpoints.shouldFallbackToStandardEndpoint(after: URLError(.cannotFindHost), authKind: .loginCode))

        // Persisted library mode lookup for extension-isolated search
        let testServerId = UUID()
        let modeKey = UHDLibraryMode.defaultsKey(for: testServerId)
        defer { UserDefaults.standard.removeObject(forKey: modeKey) }
        #expect(UHDLibraryMode.persistedMode(for: testServerId) == .normal)
        UserDefaults.standard.set(UHDLibraryMode.anime.rawValue, forKey: modeKey)
        #expect(UHDLibraryMode.persistedMode(for: testServerId) == .anime)

        // China-optimized playback line auto-selection from dynamically fetched lines
        let globalLine = ServerLineInfo(name: "Global Proxy", url: "https://global.example.test", domainId: "d1", isAutoSynced: true)
        let chinaLine = ServerLineInfo(name: "中国大陆优化直连", url: "https://cn.example.test", domainId: "d2", isAutoSynced: true)
        let pickedForSmart = UHDModuleEndpoints.pickPreferredDefaultLine(
            from: [globalLine, chinaLine],
            loggedInBaseURL: "https://smart.example.test"
        )
        #expect(pickedForSmart?.id == chinaLine.id)

        // Standard account without China-optimized line falls back to first line
        let standardLine2 = ServerLineInfo(name: "Backup Proxy", url: "https://vod1.example.test", domainId: "d3", isAutoSynced: true)
        let pickedForStandard = UHDModuleEndpoints.pickPreferredDefaultLine(
            from: [globalLine, standardLine2],
            loggedInBaseURL: "https://api.example.test"
        )
        #expect(pickedForStandard?.id == globalLine.id)

        // Dynamic proxy routing rules built from live server lines + resolved media host
        let ruleServer = EmbyServerConfig(
            name: "UHDNow",
            type: .uhdNative,
            host: "entry.example.test",
            username: "tester",
            backupLines: [globalLine, chinaLine]
        )
        let rules = UHDProxyRoutingRules.generateRulesText(server: ruleServer, resolvedHosts: ["media-cn.example.test"])
        #expect(rules.contains("DOMAIN,global.example.test,PROXY"))
        #expect(rules.contains("DOMAIN,cn.example.test,DIRECT"))
        #expect(rules.contains("DOMAIN,entry.example.test,PROXY"))
        #expect(rules.contains("DOMAIN,media-cn.example.test,DIRECT"))

        let emptyServer = EmbyServerConfig(name: "UHDNow", type: .uhdNative, host: "", username: "")
        let emptyRules = UHDProxyRoutingRules.generateRulesText(server: emptyServer)
        #expect(emptyRules.contains("example.com"))
    }

    @Test func uhdModuleInstallUninstallRegistryIsolation() {
        DonbyUHDModule.uninstall()
        #expect(!DonbyUHDModule.isInstalled)
        #expect(DonbyMediaServiceRegistry.shared.provider(for: .uhdNative) == nil)

        DonbyUHDModule.install()
        #expect(DonbyUHDModule.isInstalled)
        #expect(DonbyMediaServiceRegistry.shared.provider(for: .uhdNative) != nil)

        DonbyUHDModule.uninstall()
        #expect(!DonbyUHDModule.isInstalled)
    }

    @Test func uhdDisplayNormalizerStripsVerboseLineDescriptionsAndNormalizesExitCopy() {
        let cnLine = ServerLineInfo(
            name: "CN CDN",
            url: "https://cn.example.test/"
        )
        #expect(cnLine.cleanDisplayName == "中国大陆 CDN")
        #expect(cnLine.cleanDisplayHost == "cn.example.test")

        let cfProLine = ServerLineInfo(
            name: "国际方向 · CloudFlare Pro CDN 提供的优质海外线路",
            url: "https://global.example.test"
        )
        #expect(cfProLine.cleanDisplayName == "Cloudflare Pro CDN")
        #expect(cfProLine.cleanDisplayHost == "global.example.test")

        let cfBackupLine = ServerLineInfo(name: "Cloudflare CDN", url: "https://backup.example.test")
        #expect(cfBackupLine.cleanDisplayName == "Cloudflare CDN")
        #expect(cfBackupLine.cleanDisplayHost == "backup.example.test")

        let genericLine = ServerLineInfo(name: "香港节点 · 极速专线", url: "https://emby.example.com")
        #expect(genericLine.cleanDisplayName == "香港节点")

        #expect(UHDDisplayNormalizer.formatCDNLineName(rawName: "国际方向", description: "CloudFlare Pro CDN", url: "https://global.example.test") == "Cloudflare Pro CDN")
        #expect(UHDDisplayNormalizer.formatCDNLineName(rawName: "国际方向-备用", description: "Cloudflare CDN", url: "https://backup.example.test") == "Cloudflare CDN")
        #expect(UHDDisplayNormalizer.formatCDNLineName(rawName: "中国大陆优化", description: "三网优化 CDN", url: "https://cn.example.test") == "中国大陆 CDN")

        #expect(UHDDisplayNormalizer.formatPlanName("China 优化版") == "中国优化版")
        #expect(UHDDisplayNormalizer.formatExitBadge(location: "陕西省", isp: "cmcc") == "陕西 · 中国移动")
        #expect(UHDDisplayNormalizer.formatExitBadge(location: "GB / 欧洲", isp: "") == "英国")
        #expect(UHDDisplayNormalizer.formatExitBadge(location: "广东省", isp: "ctcc") == "广东 · 中国电信")
    }
    #endif

    @Test func embyClientDualModeEpisodeArtworkAndUHDTokenIsolation() {
        let bareEpisodeULID = "0189ABCD1234567890ABCDEF12" // 26 chars starting with "01"
        let bareSeriesULID = "0189ABCD1234567890ABCDEF99"
        let uhdServer = EmbyServerConfig(
            name: "UHD Test",
            type: .uhdNative,
            host: "uhd.example.com",
            username: "tester",
            accessToken: "jwt-uhd-secret"
        )

        #if canImport(DonbyUHDModule) && !DONBY_PURE_BUILD
        let wasInstalled = DonbyUHDModule.isInstalled
        defer {
            if wasInstalled {
                DonbyUHDModule.install()
            } else {
                DonbyUHDModule.uninstall()
            }
        }

        DonbyUHDModule.install()
        // When UHD extension is active, itemId-based /emby/Items/... URLs must return nil (prevents 401/404 storms and token leak)
        #expect(EmbyClient.shared.imageURL(server: uhdServer, itemId: bareEpisodeULID, kind: .primary, maxWidth: 560) == nil)
        #expect(EmbyClient.shared.imageURL(server: uhdServer, itemId: bareEpisodeULID, kind: .thumb, maxWidth: 560) == nil)
        #expect(EmbyClient.shared.imageURL(server: uhdServer, itemId: bareSeriesULID, kind: .logo, maxWidth: 800) == nil)

        // Episode with only thumb_url must resolve across .thumb, .primary, and .backdrop
        let epThumbOnly = EmbyItem(
            id: bareEpisodeULID,
            name: "Episode 1",
            type: "Episode",
            seriesId: bareSeriesULID,
            uhdThumbURL: "https://uhd.example.com/img/ep1-thumb.jpg",
            uhdMediaType: "episode"
        )
        #expect(EmbyClient.shared.imageURL(server: uhdServer, item: epThumbOnly, kind: .thumb)?.absoluteString == "https://uhd.example.com/img/ep1-thumb.jpg")
        #expect(EmbyClient.shared.imageURL(server: uhdServer, item: epThumbOnly, kind: .primary)?.absoluteString == "https://uhd.example.com/img/ep1-thumb.jpg")
        #expect(EmbyClient.shared.imageURL(server: uhdServer, item: epThumbOnly, kind: .backdrop)?.absoluteString == "https://uhd.example.com/img/ep1-thumb.jpg")

        // Unscraped episode missing thumb_url inherits season poster, series fanart, and logo cleanly
        let epUnscraped = EmbyItem(
            id: "0189ABCD1234567890ABCDEF13",
            name: "Episode 2",
            type: "Episode",
            seriesId: bareSeriesULID,
            uhdMediaType: "episode"
        ).withInheritedArtworkFallback(
            posterURL: "https://uhd.example.com/img/season1.jpg",
            backdropURL: "https://uhd.example.com/img/series-fanart.jpg",
            logoURL: "https://uhd.example.com/img/series-logo.png"
        )
        #expect(EmbyClient.shared.imageURL(server: uhdServer, item: epUnscraped, kind: .thumb)?.absoluteString == "https://uhd.example.com/img/series-fanart.jpg")
        #expect(EmbyClient.shared.imageURL(server: uhdServer, item: epUnscraped, kind: .primary)?.absoluteString == "https://uhd.example.com/img/season1.jpg")
        #expect(EmbyClient.shared.imageURL(server: uhdServer, item: epUnscraped, kind: .backdrop)?.absoluteString == "https://uhd.example.com/img/series-fanart.jpg")
        #expect(EmbyClient.shared.imageURL(server: uhdServer, item: epUnscraped, kind: .logo)?.absoluteString == "https://uhd.example.com/img/series-logo.png")

        DonbyUHDModule.uninstall()
        #endif

        // Standard Emby fallback (both when UHD module is uninstalled and in DONBY_PURE=1 builds)
        let embyFallbackURL = EmbyClient.shared.imageURL(server: uhdServer, itemId: bareEpisodeULID, kind: .primary, maxWidth: 560)?.absoluteString
        #expect(embyFallbackURL?.contains("/emby/Items/\(bareEpisodeULID)/Images/Primary") == true)

        let epEmbyFallback = EmbyItem(
            id: bareEpisodeULID,
            name: "Episode 1",
            type: "Episode",
            seriesId: "s\(bareSeriesULID)",
            imageTags: ["Primary": "tag123"]
        )
        let epThumbFallbackURL = EmbyClient.shared.imageURL(server: uhdServer, item: epEmbyFallback, kind: .thumb, maxWidth: 560)?.absoluteString
        #expect(epThumbFallbackURL?.contains("/emby/Items/e\(bareEpisodeULID)/Images/Primary") == true)
    }

    #if canImport(DonbyUHDModule) && !DONBY_PURE_BUILD
    @Test func uhdBrowserAuthURLBuilderCallbackParserAndDefaultOffPolicy() throws {
        let state = UHDBrowserAuth.generateState()
        #expect(state.count == 32)
        #expect(state != UHDBrowserAuth.generateState())

        // Empty/missing webBase resolves to built-in obfuscated web auth base; empty explicit arg to buildAuthorizeURL stays nil
        let defaultWeb = UHDBrowserAuth.resolveWebBaseURL(customBaseURL: nil)
        #expect(defaultWeb == UHDModuleEndpoints.defaultWebBaseURL)
        #expect(UHDBrowserAuth.resolveWebBaseURL(customBaseURL: "   ") == defaultWeb)
        #expect(defaultWeb?.hasPrefix("https://") == true)
        #expect(UHDModuleEndpoints.isBuiltInEndpoint(defaultWeb))
        #expect(UHDBrowserAuth.buildAuthorizeURL(webBase: "", state: state) == nil)
        let defaultAuthURL = try #require(defaultWeb.flatMap { UHDBrowserAuth.buildAuthorizeURL(webBase: $0, state: state) })
        #expect(URLComponents(url: defaultAuthURL, resolvingAgainstBaseURL: false)?.path == "/authorize")

        let authURL = UHDBrowserAuth.buildAuthorizeURL(
            webBase: "https://portal.example.test",
            callbackURL: "uhdnow://donby/auth",
            state: state,
            clientName: "Donby"
        )
        let comps = try #require(authURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        #expect(comps.host == "portal.example.test")
        #expect(comps.path == "/authorize")
        #expect(comps.queryItems?.first(where: { $0.name == "callback" })?.value == "uhdnow://donby/auth")
        #expect(comps.queryItems?.first(where: { $0.name == "state" })?.value == state)
        #expect(comps.queryItems?.first(where: { $0.name == "client" })?.value == "Donby")

        let pending = UHDBrowserAuthPendingRequest(state: state, callbackURL: "uhdnow://donby/auth", customEndpoint: "https://api.example.test")
        let successURL = try #require(URL(string: "uhdnow://donby/auth?code=04281753&state=\(state)"))
        #expect(UHDBrowserAuth.parseCallbackURL(successURL, pending: pending) == .code("04281753"))

        let deniedURL = try #require(URL(string: "uhdnow://donby/auth?error=access_denied&state=\(state)"))
        #expect(UHDBrowserAuth.parseCallbackURL(deniedURL, pending: pending) == .accessDenied)

        let wrongStateURL = try #require(URL(string: "uhdnow://donby/auth?code=04281753&state=wrongstate"))
        #expect(UHDBrowserAuth.parseCallbackURL(wrongStateURL, pending: pending) == .ignored)

        let dupStateURL = try #require(URL(string: "uhdnow://donby/auth?code=04281753&state=\(state)&state=\(state)"))
        #expect(UHDBrowserAuth.parseCallbackURL(dupStateURL, pending: pending) == .ignored)

        let badCodeURL = try #require(URL(string: "uhdnow://donby/auth?code=1234567&state=\(state)"))
        #expect(UHDBrowserAuth.parseCallbackURL(badCodeURL, pending: pending) == .ignored)

        let wrongHostURL = try #require(URL(string: "uhdnow://other/auth?code=04281753&state=\(state)"))
        #expect(UHDBrowserAuth.parseCallbackURL(wrongHostURL, pending: pending) == .ignored)

        // Default-off policy on fresh install vs existing saved UHDNow server vs explicit toggle
        let suiteName = "com.donby.test.uhd.policy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(UHDModuleActivationPolicy.savedServersKey == "donby.servers.v2")
        #expect(UHDModuleActivationPolicy.resolveInitialEnabled(defaults: defaults) == false)

        let savedEmby = [EmbyServerConfig(name: "Emby", type: .emby, host: "emby.example.test", port: 443, isHttps: true, username: "demo", iconURL: "emby")]
        defaults.set(try JSONEncoder().encode(savedEmby), forKey: "donby.servers.v2")
        #expect(UHDModuleActivationPolicy.resolveInitialEnabled(defaults: defaults) == false)

        let savedUHD = [EmbyServerConfig(name: "UHDNow", type: .uhdNative, host: "api.example.test", port: 443, isHttps: true, username: "demo")]
        defaults.set(try JSONEncoder().encode(savedUHD), forKey: "donby.servers.v2")
        #expect(UHDModuleActivationPolicy.resolveInitialEnabled(defaults: defaults) == true)

        defaults.set(false, forKey: UHDModuleActivationPolicy.enabledKey)
        #expect(UHDModuleActivationPolicy.resolveInitialEnabled(defaults: defaults) == false)
    }
    #endif

    @Test func extensionProvisionalClickEnableAndAbandonRevertStateMachine() {
        // 1. Fresh install (disabled) -> click UHDNow -> switch back to Emby -> disabled
        var s1 = DonbyExtensionProvisionalState(wasEnabledOnOpen: false)
        #expect(s1.handleSelection(isExtensionType: true, isExtensionAvailable: true, currentlyEnabled: false) == true)
        #expect(s1.hasProvisionallyEnabled == true)
        #expect(s1.handleSelection(isExtensionType: false, isExtensionAvailable: true, currentlyEnabled: true) == false)
        #expect(s1.hasProvisionallyEnabled == false)
        #expect(s1.revertIfAbandoned() == nil)

        // 2. Fresh install (disabled) -> click UHDNow -> cancel/dismiss -> disabled
        var s2 = DonbyExtensionProvisionalState(wasEnabledOnOpen: false)
        #expect(s2.handleSelection(isExtensionType: true, isExtensionAvailable: true, currentlyEnabled: false) == true)
        #expect(s2.revertIfAbandoned() == false)
        #expect(s2.revertIfAbandoned() == nil)

        // 3. Fresh install (disabled) -> click UHDNow -> commit add -> stays enabled
        var s3 = DonbyExtensionProvisionalState(wasEnabledOnOpen: false)
        #expect(s3.handleSelection(isExtensionType: true, isExtensionAvailable: true, currentlyEnabled: false) == true)
        s3.markCommitted()
        #expect(s3.revertIfAbandoned() == nil)

        // 4. Already enabled before open -> cancel/dismiss -> stays enabled
        var s4 = DonbyExtensionProvisionalState(wasEnabledOnOpen: true)
        #expect(s4.handleSelection(isExtensionType: true, isExtensionAvailable: true, currentlyEnabled: true) == nil)
        #expect(s4.revertIfAbandoned() == nil)
    }

    @Test func uhdSameAccountMatchingAndDeduplicationPreservesServerIdAndPreferences() {
        let existingId = UUID()
        let manualLine = ServerLineInfo(name: "自建线路", url: "https://custom.example.test", isAutoSynced: false)
        let autoLine = ServerLineInfo(name: "中国优化", url: "https://cn.example.test", domainId: "dom-cn", isAutoSynced: true)
        let existing = EmbyServerConfig(
            id: existingId,
            name: "我的 UHD 主力",
            note: "个人订阅",
            type: .uhdNative,
            host: "entry.example.test",
            port: 443,
            isHttps: true,
            username: "Alice",
            userId: "01JUSERULID000000000000001",
            iconURL: "uhd",
            isDefaultHome: true,
            selectedLineId: autoLine.id,
            backupLines: [manualLine, autoLine]
        )

        // 1. Browser auth login with same userId (even with empty username) matches existing server
        let browserCandidate = EmbyServerConfig(
            name: "UHDNow",
            type: .uhdNative,
            host: "entry.example.test",
            port: 443,
            isHttps: true,
            username: "",
            accessToken: "new-token",
            userId: "01JUSERULID000000000000001",
            iconURL: "uhd"
        )
        #expect(EmbyServerConfig.matchingUHDAccountIndex(for: browserCandidate, in: [existing]) == 0)
        let newAutoLine = ServerLineInfo(name: "中国优化", url: "https://cn.example.test", domainId: "dom-cn", isAutoSynced: true)
        var browserWithLines = browserCandidate
        browserWithLines.backupLines = [newAutoLine]
        let merged = browserWithLines.mergedWithExistingUHDAccount(existing)
        #expect(merged.id == existingId)
        #expect(merged.name == "我的 UHD 主力")
        #expect(merged.note == "个人订阅")
        #expect(merged.isDefaultHome == true)
        #expect(merged.username == "Alice")
        #expect(merged.selectedLineId == newAutoLine.id)
        #expect(merged.backupLines.contains(where: { $0.url == manualLine.url }))

        // 2. Fallback username case-insensitive match when userId is unavailable
        let usernameOnlyCandidate = EmbyServerConfig(
            name: "UHDNow",
            type: .uhdNative,
            host: "alt.example.test",
            port: 443,
            isHttps: true,
            username: "alice",
            userId: ""
        )
        #expect(EmbyServerConfig.matchingUHDAccountIndex(for: usernameOnlyCandidate, in: [existing]) == 0)

        // 3. Different account does not match
        let otherAccount = EmbyServerConfig(
            name: "UHDNow",
            type: .uhdNative,
            host: "entry.example.test",
            port: 443,
            isHttps: true,
            username: "bob",
            userId: "01JUSERULID000000000000002"
        )
        #expect(EmbyServerConfig.matchingUHDAccountIndex(for: otherAccount, in: [existing]) == nil)
        #expect(otherAccount.canonicalServerTag == otherAccount.id.uuidString)
    }

    #if canImport(DonbyUHDModule) && !DONBY_PURE_BUILD
    @Test func uhdSpeedTestScopeDistinguishesHKMOTWFromChinaMainland() {
        let hkWithCN = UHDSpeedTestNetworkInfo(
            ip: "203.0.113.10",
            country: "CN",
            isp: "PCCW",
            displayLocation: "中国香港",
            scope: "hk",
            ispName: "PCCW Global"
        )
        #expect(hkWithCN.isChinaMainlandExit == false)

        let moWithCN = UHDSpeedTestNetworkInfo(country: "CN", displayLocation: "中国澳门", scope: "mo")
        #expect(moWithCN.isChinaMainlandExit == false)

        let twWithCN = UHDSpeedTestNetworkInfo(country: "CN", displayLocation: "中国台湾", scope: "tw")
        #expect(twWithCN.isChinaMainlandExit == false)

        let mainland = UHDSpeedTestNetworkInfo(country: "CN", displayLocation: "中国上海", scope: "mainland")
        #expect(mainland.isChinaMainlandExit == true)

        let legacyNoScopeCN = UHDSpeedTestNetworkInfo(country: "CN", displayLocation: "中国北京", scope: nil)
        #expect(legacyNoScopeCN.isChinaMainlandExit == true)

        let overseas = UHDSpeedTestNetworkInfo(country: "US", displayLocation: "美国洛杉矶", scope: "overseas")
        #expect(overseas.isChinaMainlandExit == false)
    }

    @Test func uhdGenreSlugsAndTeamCollectionCoverAndAudioTrackProfileMapping() throws {
        let genreFromSlugs = UHDGenreInfo(id: "18", name: "剧情", slugs: ["drama", "juqing"])
        #expect(genreFromSlugs.slug == "drama")
        #expect(genreFromSlugs.slugs == ["drama", "juqing"])

        let genreLegacy = UHDGenreInfo(id: "16", name: "动画", slug: "animation")
        #expect(genreLegacy.slug == "animation")
        #expect(genreLegacy.slugs == ["animation"])

        let cover = UHDTeamCollectionCover(
            id: "01JCOLLECTION0000000000001",
            name: "全库追新",
            hasCustomCover: true,
            posterURL: "/img/team/covers/01JCOLLECTION0000000000001.webp"
        )
        let encoded = try JSONEncoder().encode(cover)
        let decoded = try JSONDecoder().decode(UHDTeamCollectionCover.self, from: encoded)
        #expect(decoded == cover)

        let videoJSON = """
        {
          "asset_id": "01JASSET000000000000000001",
          "media_id": "01JMEDIA000000000000000001",
          "name": "Movie.2160p.REMUX.mkv",
          "display_name": "4K Remux",
          "container": "mkv",
          "duration": 7200,
          "file_size": 50000000000,
          "bit_rate": 60000000,
          "width": 3840,
          "height": 2160,
          "resolution": 2160,
          "encoding": "hevc",
          "video_range": "HDR",
          "audio_tracks": [
            {
              "index": 1,
              "language": "eng",
              "title": "English DTS-HD MA 7.1",
              "codec_name": "dts",
              "profile": "DTS-HD MA",
              "bit_rate": 4500000,
              "bit_depth": 24,
              "channels": 8,
              "channel_layout": "7.1",
              "sample_rate": "48000",
              "is_default": true
            }
          ],
          "subtitle_tracks": [],
          "play_url": "/play/video/01JASSET000000000000000001",
          "download_url": "/download/video/01JASSET000000000000000001"
        }
        """.data(using: .utf8)!
        let videoDTO = try JSONDecoder().decode(UHDVideoAssetDTO.self, from: videoJSON)
        let source = UHDStreamClient.shared.mapVideoAsset(videoDTO, resolvedBase: "https://media.example.test")
        let audio = source.mediaStreams?.first(where: { $0.type == "Audio" })
        #expect(audio?.codec == "dts")
        #expect(audio?.profile == "DTS-HD MA")
        #expect(audio?.bitDepth == 24)
        #expect(audio?.channels == 8)
    }
    #endif
}
