import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyNetwork

private final class StubBuiltInDanmakuProvider: DonbyDanmakuBuiltInSourceProvider, Sendable {
    let providerId: String
    let targetServerId: String

    init(providerId: String, targetServerId: String) {
        self.providerId = providerId
        self.targetServerId = targetServerId
    }

    func builtInDanmakuSource(for server: EmbyServerConfig) -> DanmakuSourceConfig? {
        guard server.serverId == targetServerId else { return nil }
        return DanmakuSourceConfig(
            id: "builtin-\(targetServerId)",
            name: "Built-In Managed",
            baseURL: "https://managed.example.com/api/v1/danmu/secret123456",
            isEnabled: true,
            scope: .server(serverId: targetServerId),
            isBuiltIn: true
        )
    }
}

/// Fake provider whose source id equals its providerId, used to assert deterministic built-in order.
private final class OrderedStubDanmakuProvider: DonbyDanmakuBuiltInSourceProvider, Sendable {
    let providerId: String
    let targetServerId: String

    init(providerId: String, targetServerId: String) {
        self.providerId = providerId
        self.targetServerId = targetServerId
    }

    func builtInDanmakuSource(for server: EmbyServerConfig) -> DanmakuSourceConfig? {
        guard server.serverId == targetServerId else { return nil }
        return DanmakuSourceConfig(
            id: providerId,
            name: providerId,
            baseURL: "https://managed.example.com/api/v1/danmu/\(providerId)",
            scope: .server(serverId: targetServerId),
            isBuiltIn: true
        )
    }
}

private struct RankCandidate: Equatable {
    let name: String
    let platform: DanmakuPlatform?
    let quality: Int
}

@Suite("Danmaku Core Tests")
struct DanmakuCoreTests {
    @Test("Normalizes DandanPlay v2 base URLs across common input styles")
    func endpointNormalization() {
        #expect(DanmakuEndpointNormalizer.normalizeBaseURL("danmu.example.com") == "https://danmu.example.com")
        #expect(DanmakuEndpointNormalizer.normalizeBaseURL("https://danmu.example.com/") == "https://danmu.example.com")
        #expect(DanmakuEndpointNormalizer.normalizeBaseURL("https://danmu.example.com/my_token/api/v2/") == "https://danmu.example.com/my_token")
        #expect(DanmakuEndpointNormalizer.normalizeBaseURL("http://127.0.0.1:9321/api/v2") == "http://127.0.0.1:9321")
        #expect(DanmakuEndpointNormalizer.normalizeBaseURL("   ") == nil)

        let url = DanmakuEndpointNormalizer.endpointURL(
            baseURL: "https://danmu.example.com/token12345/api/v2",
            v2Path: "search/anime",
            queryItems: [URLQueryItem(name: "keyword", value: "test")]
        )
        #expect(url?.absoluteString == "https://danmu.example.com/token12345/api/v2/search/anime?keyword=test")
    }

    @Test("Masks long token path segments for privacy display")
    func maskedDisplayURL() {
        let masked = DanmakuEndpointNormalizer.maskedDisplayURL("https://danmu.example.com/api/v1/danmu/abcdef123456/api/v2")
        #expect(masked == "https://danmu.example.com/api/v1/danmu/••••••")

        let rootOnly = DanmakuEndpointNormalizer.maskedDisplayURL("https://danmu.example.com/")
        #expect(rootOnly == "https://danmu.example.com")
    }

    @Test("Parses DandanPlay v2 comments and local Bilibili XML with sorting and entity decoding")
    func parsesCommentsAndXML() {
        let dd = DanmakuCommentParser.parseDandanPlayComment(
            cid: 42,
            p: "12.5,5,16711680,user1",
            m: "  Top Red Comment  ",
            fallbackIndex: 0
        )
        #expect(dd?.id == "42")
        #expect(dd?.timeSeconds == 12.5)
        #expect(dd?.mode == 5)
        #expect(dd?.isTop == true)
        #expect(dd?.colorRGB == 0xFF0000)
        #expect(dd?.text == "Top Red Comment")

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <i>
          <d p="25.2,4,25,65280,0,0,abc,1">Second &amp; &lt;Bottom&gt;</d>
          <d p="3.0,1,25,16777215,0,0,def,2">First Scroll</d>
        </i>
        """
        let parsed = DanmakuCommentParser.parseBilibiliXML(Data(xml.utf8))
        #expect(parsed.count == 2)
        #expect(parsed[0].text == "First Scroll")
        #expect(parsed[0].timeSeconds == 3.0)
        #expect(parsed[0].colorRGB == 0xFFFFFF)
        #expect(parsed[1].text == "Second & <Bottom>")
        #expect(parsed[1].isBottom == true)
        #expect(parsed[1].colorRGB == 0x00FF00)
    }

    @Test("Resolves effective sources in priority order: server-scoped > built-in > global")
    func effectiveSourcePriority() {
        let providerId = "test-builtin-provider-\(UUID().uuidString)"
        let server = EmbyServerConfig(
            name: "Demo Server",
            host: "emby.example.com",
            port: 443,
            isHttps: true,
            username: "tester",
            accessToken: "tok",
            userId: "u1",
            serverId: "srv-alpha"
        )
        let provider = StubBuiltInDanmakuProvider(providerId: providerId, targetServerId: "srv-alpha")
        DonbyDanmakuSourceRegistry.shared.register(provider)
        defer { DonbyDanmakuSourceRegistry.shared.unregister(providerId: providerId) }

        let custom: [DanmakuSourceConfig] = [
            DanmakuSourceConfig(id: "g1", name: "Global 1", baseURL: "https://g1.example.com", isEnabled: true, scope: .global),
            DanmakuSourceConfig(id: "g2", name: "Disabled", baseURL: "https://g2.example.com", isEnabled: false, scope: .global),
            DanmakuSourceConfig(id: "s1", name: "Server Alpha", baseURL: "https://s1.example.com", isEnabled: true, scope: .server(serverId: "srv-alpha")),
            DanmakuSourceConfig(id: "s2", name: "Other Server", baseURL: "https://s2.example.com", isEnabled: true, scope: .server(serverId: "srv-beta"))
        ]

        let resolved = DonbyDanmakuSourceRegistry.shared.effectiveSources(for: server, customSources: custom)
        #expect(resolved.map(\.id) == ["s1", "builtin-srv-alpha", "g1"])
    }

    @Test("Clamps out-of-range DanmakuStyleSettings on decode and computes slow scroll durations")
    func styleSettingsDecodeClamping() throws {
        let json = """
        {"fontFamily":"pingfang","fontWeight":"medium","fontSize":99,"opacity":0.01,"speed":5.0,"strokeStrength":9.0,"maxConcurrent":999}
        """
        let decoded = try JSONDecoder().decode(DanmakuStyleSettings.self, from: Data(json.utf8))
        #expect(decoded.fontFamily == .pingFang)
        #expect(decoded.fontSize == 36)
        #expect(decoded.opacity == 0.2)
        #expect(decoded.speed == DanmakuStyleSettings.maxSpeed)
        #expect(decoded.strokeStrength == 2.0)
        #expect(decoded.maxConcurrent == 80)

        let slowJSON = """
        {"speed":0.05}
        """
        let decodedSlow = try JSONDecoder().decode(DanmakuStyleSettings.self, from: Data(slowJSON.utf8))
        #expect(decodedSlow.speed == DanmakuStyleSettings.minSpeed)
        #expect(abs(decodedSlow.scrollDuration - 47.0) < 0.001)

        let normal = DanmakuStyleSettings(speed: 1.0)
        #expect(abs(normal.scrollDuration - 9.4) < 0.001)
    }
}

// MARK: - Priority Policy

extension DanmakuCoreTests {
    private func rank(_ items: [RankCandidate], _ settings: DanmakuPrioritySettings) -> [String] {
        DanmakuPriorityPolicy.rankCandidates(items, platform: \.platform, quality: \.quality, settings: settings).map(\.name)
    }

    @Test("Platform cases keep the default order and aliases normalize case-insensitively")
    func platformAliases() {
        #expect(DanmakuPlatform.allCases.map(\.rawValue) == [
            "bilibili", "tencent", "iqiyi", "youku", "mango", "migu",
            "bahamut", "renren", "hanjutv", "dandanplay", "other"
        ])
        let table: [(String, DanmakuPlatform)] = [
            ("bilibili", .bilibili), ("bilibili1", .bilibili), ("bili", .bilibili), ("B站", .bilibili), ("哔哩哔哩", .bilibili),
            ("tencent", .tencent), (" QQ ", .tencent), ("v.qq", .tencent), ("腾讯", .tencent), ("腾讯视频", .tencent),
            ("iqiyi", .iqiyi), ("qiyi", .iqiyi), ("爱奇艺", .iqiyi), ("youku", .youku), ("优酷", .youku),
            ("mango", .mango), ("imgo", .mango), ("MGTV", .mango), ("芒果", .mango), ("芒果TV", .mango),
            ("migu", .migu), ("咪咕", .migu), ("咪咕视频", .migu),
            ("bahamut", .bahamut), ("巴哈姆特", .bahamut), ("动画疯", .bahamut),
            ("renren", .renren), ("人人", .renren), ("人人视频", .renren),
            ("hanjutv", .hanjutv), ("hanju", .hanjutv), ("韩剧", .hanjutv), ("韩剧TV", .hanjutv),
            ("dandanplay", .dandanplay), ("dandan", .dandanplay), ("弹弹play", .dandanplay), ("弹弹", .dandanplay)
        ]
        for (token, expected) in table {
            #expect(DanmakuPlatform.known(token) == expected, "token \(token)")
            #expect(DanmakuPlatform(token: token) == expected, "token \(token)")
        }
        #expect(DanmakuPlatform.known("sohu") == nil)
        #expect(DanmakuPlatform.known("unknown-xyz") == nil)
        #expect(DanmakuPlatform(token: "unknown-xyz") == .other)
        #expect(DanmakuPlatform.bilibili.displayName == "哔哩哔哩")
        #expect(DanmakuPlatform.other.displayName == "其他")
    }

    @Test("Extracts platform tags from danmu_api anime and episode titles")
    func sourceTagExtraction() {
        let rows: [(title: String, explicit: String?, platform: DanmakuPlatform?, clean: String?)] = [
            ("Title(N/A)【电影】from imgo", nil, .mango, "Title"),
            ("我的剧(2024)【电视剧】from tencent", nil, .tencent, "我的剧"),
            ("Show(2023)【电视剧】from 360", nil, .other, "Show"),
            ("Show(2023)【电视剧】from sohu&bilibili", nil, .bilibili, "Show"),
            ("Show(2023)【动漫】from qq＆bilibili1", nil, .tencent, "Show"),
            ("Show(2023)【电视剧】from foo&bar", nil, .other, "Show"),
            ("【qiyi】 第1集", nil, .iqiyi, "第1集"),
            ("[QQ]", nil, .tencent, nil),
            ("第2集【bilibili1】", nil, .bilibili, "第2集"),
            ("【sohu】 第3集", nil, .other, "第3集"),
            ("【5dm】第4集", nil, .other, "第4集"),
            ("【电视剧】", nil, nil, "【电视剧】"),
            ("【日漫】 第3集", nil, nil, "【日漫】 第3集"),
            ("第1集", nil, nil, "第1集"),
            ("第1集", "bilibili1", .bilibili, "第1集"),
            ("【qq】 第1集", "bilibili", .tencent, "第1集"),
            ("Plain Title", "unknown-vod", .other, "Plain Title"),
            ("Letter from Home", nil, nil, "Letter from Home"),
            ("Letter from Home", "bilibili", .bilibili, "Letter from Home"),
            ("Show from qq", nil, .tencent, "Show"),
            ("Show from sohu", nil, .other, "Show"),
            ("Show(2024)【电视剧】from myvod", nil, .other, "Show")
        ]
        for row in rows {
            let tag = DanmakuSourceTagExtractor.extract(row.title, explicitSource: row.explicit)
            #expect(tag.platform == row.platform, "title \(row.title)")
            if let clean = row.clean {
                #expect(tag.cleanTitle == clean, "title \(row.title)")
            }
        }
    }

    @Test("resolvePlatform prefers the episode tag, then anime or explicit source, then nil")
    func resolvePlatformPrecedence() {
        let anime = "Show(2024)【电视剧】from bilibili"
        #expect(DanmakuSourceTagExtractor.resolvePlatform(episodeTitle: "【qq】 第1集", animeTitle: anime, explicitSource: nil) == .tencent)
        #expect(DanmakuSourceTagExtractor.resolvePlatform(episodeTitle: "第1集", animeTitle: anime, explicitSource: nil) == .bilibili)
        #expect(DanmakuSourceTagExtractor.resolvePlatform(episodeTitle: nil, animeTitle: "Plain", explicitSource: "imgo") == .mango)
        #expect(DanmakuSourceTagExtractor.resolvePlatform(episodeTitle: "第1集", animeTitle: "Plain", explicitSource: nil) == nil)
        #expect(DanmakuSourceTagExtractor.resolvePlatform(episodeTitle: nil, animeTitle: nil, explicitSource: nil) == nil)
    }

    @Test("Priority settings decode tolerantly and canonicalize")
    func prioritySettingsDecode() throws {
        let decoder = JSONDecoder()
        let empty = try decoder.decode(DanmakuPrioritySettings.self, from: Data("{}".utf8))
        #expect(empty == .default)
        #expect(empty.isDefault)
        #expect(DanmakuPrioritySettings.default.mode == .sourceFirst)
        #expect(DanmakuPrioritySettings.default.isEnabled(.bilibili) == true)
        #expect(DanmakuPrioritySettings.default.platforms.map(\.platform) == DanmakuPlatform.allCases)
        let defaultAllEnabled = DanmakuPrioritySettings.default.platforms.allSatisfy { $0.isEnabled }
        #expect(defaultAllEnabled)

        let messy = """
        {"mode":"weird","platforms":[{"platform":"qq","isEnabled":false},"bilibili1",{"platform":"nope"},{"platform":"tencent","isEnabled":true},42]}
        """
        let decoded = try decoder.decode(DanmakuPrioritySettings.self, from: Data(messy.utf8))
        #expect(decoded.mode == .sourceFirst)
        #expect(decoded.platforms.map(\.platform) == [
            .tencent, .bilibili, .iqiyi, .youku, .mango, .migu, .bahamut, .renren, .hanjutv, .dandanplay, .other
        ])
        #expect(decoded.isEnabled(.tencent) == false)
        #expect(decoded.rank(of: .tencent) == nil)
        #expect(decoded.rank(of: .bilibili) == 0)

        let duplicated = try decoder.decode(DanmakuPrioritySettings.self, from: Data(#"{"platforms":["bilibili","bilibili1"]}"#.utf8))
        #expect(duplicated.isDefault)

        let allOff = DanmakuPlatform.allCases.map { #"{"platform":"\#($0.rawValue)","isEnabled":false}"# }.joined(separator: ",")
        let reEnabled = try decoder.decode(DanmakuPrioritySettings.self, from: Data(#"{"mode":"platformFirst","platforms":[\#(allOff)]}"#.utf8))
        #expect(reEnabled.mode == .platformFirst)
        let reEnabledAll = reEnabled.platforms.allSatisfy { $0.isEnabled }
        #expect(reEnabledAll)

        let custom = DanmakuPrioritySettings.default.withMode(.platformFirst).moving(.mango, direction: -1).settingEnabled(.other, false)
        let roundTrip = try decoder.decode(DanmakuPrioritySettings.self, from: JSONEncoder().encode(custom))
        #expect(roundTrip == custom)
        #expect(!roundTrip.isDefault)
    }

    @Test("Moving is a no-op at the ends and the last enabled platform cannot be disabled")
    func prioritySettingsMutations() {
        let base = DanmakuPrioritySettings.default
        #expect(base.moving(.bilibili, direction: -1) == base)
        #expect(base.moving(.other, direction: 1) == base)
        #expect(base.moving(.tencent, direction: 0) == base)
        #expect(base.moving(.tencent, direction: -1).platforms.first?.platform == .tencent)

        var settings = base
        for platform in DanmakuPlatform.allCases where platform != .bilibili {
            settings = settings.settingEnabled(platform, false)
        }
        #expect(settings.enabledPlatforms == [.bilibili])
        #expect(settings.settingEnabled(.bilibili, false) == settings)
        #expect(settings.settingEnabled(.tencent, true).enabledPlatforms == [.bilibili, .tencent])
    }

    @Test("rankCandidates keeps default parity and applies platform order only when configured")
    func rankCandidatesOrdering() {
        let tencent = RankCandidate(name: "t", platform: .tencent, quality: 5)
        let bilibili = RankCandidate(name: "b", platform: .bilibili, quality: 5)
        let custom = DanmakuPrioritySettings.default.moving(.other, direction: -1)
        #expect(rank([tencent, bilibili], .default) == ["t", "b"])
        #expect(rank([tencent, bilibili], custom) == ["b", "t"])

        let strongTencent = RankCandidate(name: "T", platform: .tencent, quality: 9)
        let weakBilibili = RankCandidate(name: "B", platform: .bilibili, quality: 3)
        #expect(rank([weakBilibili, strongTencent], custom) == ["T", "B"])
        #expect(rank([strongTencent, weakBilibili], .default.withMode(.platformFirst)) == ["B", "T"])

        let untagged = RankCandidate(name: "n", platform: nil, quality: 9)
        let dandan = RankCandidate(name: "d", platform: .dandanplay, quality: 1)
        #expect(rank([untagged, dandan], .default.withMode(.platformFirst)) == ["d", "n"])
        let otherOff = DanmakuPrioritySettings.default.settingEnabled(.other, false)
        #expect(rank([untagged, dandan], otherOff) == ["n", "d"])
        let nilTie = RankCandidate(name: "u", platform: nil, quality: 5)
        let explicitOther = RankCandidate(name: "o", platform: .other, quality: 5)
        let biliTie = RankCandidate(name: "b", platform: .bilibili, quality: 5)
        #expect(rank([nilTie, explicitOther, biliTie], otherOff) == ["b", "u"])
        #expect(rank([nilTie, explicitOther, biliTie], otherOff.withMode(.platformFirst)) == ["b", "u"])
        #expect(rank([tencent, bilibili], .default.settingEnabled(.tencent, false)) == ["b"])

        let first = RankCandidate(name: "1", platform: .youku, quality: 4)
        let second = RankCandidate(name: "2", platform: .youku, quality: 4)
        #expect(rank([first, second], custom.withMode(.platformFirst)) == ["1", "2"])
    }

    @Test("resolveSources drops disabled, invalid and duplicate sources in order")
    func resolveSourcesDedup() {
        let sources = [
            DanmakuSourceConfig(id: "a", name: "A", baseURL: "https://a.example", authToken: "t1"),
            DanmakuSourceConfig(id: "b", name: "B", baseURL: "https://b.example", isEnabled: false),
            DanmakuSourceConfig(id: "c", name: "C", baseURL: "   "),
            DanmakuSourceConfig(id: "a", name: "A again", baseURL: "https://other.example"),
            DanmakuSourceConfig(id: "e", name: "Same endpoint", baseURL: "https://a.example/", authToken: "t1"),
            DanmakuSourceConfig(id: "f", name: "Other token", baseURL: "https://a.example", authToken: "t2")
        ]
        #expect(DanmakuPriorityPolicy.resolveSources(sources).map(\.id) == ["a", "f"])
    }

    @Test("Built-in providers resolve in providerId order regardless of registration order")
    func builtInOrderIsDeterministic() {
        let token = UUID().uuidString
        let serverId = "srv-order-\(token)"
        let first = "qa-order-a-\(token)"
        let last = "qa-order-z-\(token)"
        let server = EmbyServerConfig(
            name: "Order Server", host: "emby.example.com", port: 443, isHttps: true,
            username: "tester", accessToken: "tok", userId: "u1", serverId: serverId
        )
        let registry = DonbyDanmakuSourceRegistry.shared
        registry.register(OrderedStubDanmakuProvider(providerId: last, targetServerId: serverId))
        registry.register(OrderedStubDanmakuProvider(providerId: first, targetServerId: serverId))
        defer {
            registry.unregister(providerId: first)
            registry.unregister(providerId: last)
        }
        #expect(registry.builtInSources(for: server).map(\.id) == [first, last])
        let effective = registry.effectiveSources(for: server, customSources: [])
        #expect(DanmakuPriorityPolicy.resolveSources(effective).map(\.id) == [first, last])
    }

    @Test("Fingerprints match pinned FNV-1a vectors and never carry tokens")
    func fingerprintVectors() {
        let a = DanmakuSourceConfig(id: "a", name: "A", baseURL: "https://x.example")
        let b = DanmakuSourceConfig(id: "b", name: "B", baseURL: "https://y.example", isEnabled: false)
        var aOff = a
        aOff.isEnabled = false
        #expect(DanmakuPriorityPolicy.sourcesFingerprint([]) == "cbf29ce484222325")
        #expect(DanmakuPriorityPolicy.sourcesFingerprint([a]) == "f8689c8f7ad723fa")
        #expect(DanmakuPriorityPolicy.sourcesFingerprint([a, b]) == "b1d0609365824170")
        #expect(DanmakuPriorityPolicy.sourcesFingerprint([b, a]) == "8950761503f8dce8")
        #expect(DanmakuPriorityPolicy.sourcesFingerprint([aOff]) == "f1d05f1d350c0369")
        #expect(DanmakuPrioritySettings.default.fingerprint == "49e9340fad541c59")
        #expect(DanmakuPrioritySettings.default.withMode(.platformFirst).fingerprint == "fa49b4ff1eb5d7b7")
        #expect(DanmakuPrioritySettings.default.moving(.tencent, direction: -1).fingerprint != DanmakuPrioritySettings.default.fingerprint)

        var withToken = a
        withToken.authToken = "SECRETTOKEN1234"
        #expect(DanmakuPriorityPolicy.sourcesFingerprint([withToken]) == DanmakuPriorityPolicy.sourcesFingerprint([a]))

        let builtIn = DanmakuSourceConfig(
            id: "bi", name: "BI", baseURL: "https://managed.example.com/api/v1/danmu/secret123456", isBuiltIn: true
        )
        var rotated = builtIn
        rotated.baseURL = "https://managed.example.com/api/v1/danmu/secret999999"
        let fingerprint = DanmakuPriorityPolicy.sourcesFingerprint([builtIn])
        #expect(fingerprint.count == 16)
        #expect(fingerprint.allSatisfy { "0123456789abcdef".contains($0) })
        #expect(!fingerprint.contains("secret"))
        #expect(fingerprint != DanmakuPriorityPolicy.sourcesFingerprint([rotated]))
    }

    @Test("Legacy v1 source JSON without new fields decodes unchanged")
    func legacySourceDecode() throws {
        let full = #"{"id":"x","name":"N","baseURL":"https://x.example","authToken":"t","authHeaderName":"","isEnabled":false,"scope":{"global":{}},"isBuiltIn":false}"#
        let minimal = #"{"id":"y","baseURL":"https://y.example","scope":{"server":{"serverId":"srv-1"}}}"#
        let decoded = try JSONDecoder().decode([DanmakuSourceConfig].self, from: Data("[\(full),\(minimal)]".utf8))
        #expect(decoded.map(\.id) == ["x", "y"])
        #expect(decoded[0].name == "N")
        #expect(decoded[0].authToken == "t")
        #expect(decoded[0].isEnabled == false)
        #expect(decoded[0].scope.isGlobal)
        #expect(decoded[1].isEnabled)
        #expect(decoded[1].scope.matches(serverId: "srv-1"))
        #expect(decoded[1].isBuiltIn == false)
    }

    @Test("Season-aware bangumi cache key and empty-comment cache guard")
    func networkCacheKeyAndEmptyGuard() {
        let nilSeason = DanmakuClient.bangumiCacheKey(sourceId: "src", keyword: "Show", season: nil)
        let season0 = DanmakuClient.bangumiCacheKey(sourceId: "src", keyword: "Show", season: 0)
        let season2 = DanmakuClient.bangumiCacheKey(sourceId: "src", keyword: "Show", season: 2)
        #expect(nilSeason == "src|show|S-")
        #expect(season0 == "src|show|S0")
        #expect(season2 == "src|show|S2")
        #expect(Set([nilSeason, season0, season2]).count == 3)

        #expect(DanmakuClient.shouldCacheComments([]) == false)
        let one = DanmakuComment(id: "1", timeSeconds: 1.0, mode: 1, colorRGB: 0xFFFFFF, text: "hi")
        #expect(DanmakuClient.shouldCacheComments([one]) == true)
    }

    @Test("AutoLoader episode picker, title episode number, and season quality score")
    func autoLoaderMatchingHelpers() {
        #expect(DanmakuClient.titleEpisodeNumber("【qq】 第3集") == 3)
        #expect(DanmakuClient.titleEpisodeNumber("EP12 终章") == 12)
        #expect(DanmakuClient.titleEpisodeNumber(" 7 ") == 7)
        #expect(DanmakuClient.titleEpisodeNumber("预告片") == nil)

        let movie = EmbyItem(id: "m1", name: "Movie", type: "Movie")
        let ep3 = EmbyItem(id: "e3", name: "Ep 3", type: "Episode", seriesName: "Show", indexNumber: 3, parentIndexNumber: 2)
        let ep9 = EmbyItem(id: "e9", name: "Ep 9", type: "Episode", seriesName: "Show", indexNumber: 9, parentIndexNumber: 2)
        let list = [
            DanmakuBangumiEpisode(option: DanmakuEpisodeOption(episodeId: 101, episodeTitle: "【qq】 第1集", platform: .tencent), number: 1),
            DanmakuBangumiEpisode(option: DanmakuEpisodeOption(episodeId: 103, episodeTitle: "【qq】 第3集", platform: .tencent), number: 3),
        ]
        #expect(DanmakuClient.pickEpisode(from: list, for: movie)?.episodeId == 101)
        #expect(DanmakuClient.pickEpisode(from: list, for: ep3)?.episodeId == 103)
        #expect(DanmakuClient.pickEpisode(from: list, for: ep9) == nil)

        let s1 = DanmakuAnimeMatch(animeId: 1, animeTitle: "Show")
        let s2 = DanmakuAnimeMatch(animeId: 2, animeTitle: "Show 第2季")
        #expect(DanmakuClient.animeQuality(s1, for: ep3) == 0)
        #expect(DanmakuClient.animeQuality(s2, for: ep3) == 1)
    }

    @Test("DanmakuSessionCache enforces LRU caps for bangumi and manual bindings")
    func danmakuSessionCacheBoundedEviction() async {
        let cache = DanmakuSessionCache()
        let ep = DanmakuBangumiEpisode(
            option: DanmakuEpisodeOption(episodeId: 1, episodeTitle: "EP1", platform: .bilibili),
            number: 1
        )
        for i in 0..<(DanmakuSessionCache.maxBangumiEntries + 2) {
            await cache.storeBangumi(
                sourceId: "src",
                keyword: "show-\(i)",
                season: 1,
                value: .init(animeTitle: "Show \(i)", platform: .bilibili, episodes: [ep], priorityFingerprint: "fp")
            )
            if i == 0 {
                // Touch entry 0 after adding entry 1 later.
                _ = await cache.cachedBangumi(sourceId: "src", keyword: "show-0", season: 1, priorityFingerprint: "fp")
            }
        }
        #expect(await cache.cachedBangumi(sourceId: "src", keyword: "show-0", season: 1, priorityFingerprint: "fp") == nil)
        #expect(await cache.cachedBangumi(sourceId: "src", keyword: "show-1", season: 1, priorityFingerprint: "fp") == nil)
        #expect(await cache.cachedBangumi(sourceId: "src", keyword: "show-2", season: 1, priorityFingerprint: "fp") != nil)

        for i in 0..<(DanmakuSessionCache.maxManualBindingEntries + 2) {
            await cache.storeManualBinding(
                seriesKey: "series-\(i)",
                sourceId: "src",
                animeTitle: "Series \(i)",
                episodes: [ep.option]
            )
        }
        #expect(await cache.manualBinding(for: "series-0") == nil)
        #expect(await cache.manualBinding(for: "series-1") == nil)
        #expect(await cache.manualBinding(for: "series-2") != nil)

        let sample = [DanmakuComment(id: "c1", timeSeconds: 1.0, mode: 1, colorRGB: 0xFFFFFF, text: "hi")]
        for i in 0..<(DanmakuSessionCache.maxCommentEntries + 2) {
            await cache.storeComments(sample, sourceId: "src", episodeId: i)
            if i == 2 {
                _ = await cache.cachedComments(sourceId: "src", episodeId: 0)
            }
        }
        #expect(await cache.cachedComments(sourceId: "src", episodeId: 1) == nil)
        #expect(await cache.cachedComments(sourceId: "src", episodeId: 2) == nil)
        #expect(await cache.cachedComments(sourceId: "src", episodeId: 0) != nil)
    }
}
