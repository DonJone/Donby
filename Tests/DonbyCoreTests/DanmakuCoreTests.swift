import Foundation
import Testing
@testable import DonbyCore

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

    @Test("Clamps out-of-range DanmakuStyleSettings on decode")
    func styleSettingsDecodeClamping() throws {
        let json = """
        {"fontFamily":"pingfang","fontWeight":"medium","fontSize":99,"opacity":0.01,"speed":5.0,"strokeStrength":9.0,"maxConcurrent":999}
        """
        let decoded = try JSONDecoder().decode(DanmakuStyleSettings.self, from: Data(json.utf8))
        #expect(decoded.fontFamily == .pingFang)
        #expect(decoded.fontSize == 36)
        #expect(decoded.opacity == 0.2)
        #expect(decoded.speed == 1.8)
        #expect(decoded.strokeStrength == 2.0)
        #expect(decoded.maxConcurrent == 80)
    }
}
