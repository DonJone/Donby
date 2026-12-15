import Foundation

// MARK: - Danmaku Content Platform

/// Video platform a danmaku match originated from (danmu_api source and platform token namespaces).
public enum DanmakuPlatform: String, Codable, CaseIterable, Identifiable, Sendable {
    case bilibili, tencent, iqiyi, youku, mango, migu, bahamut, renren, hanjutv, dandanplay, other

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .bilibili: return L10n.t("danmaku.platform.bilibili", "哔哩哔哩")
        case .tencent: return L10n.t("danmaku.platform.tencent", "腾讯视频")
        case .iqiyi: return L10n.t("danmaku.platform.iqiyi", "爱奇艺")
        case .youku: return L10n.t("danmaku.platform.youku", "优酷")
        case .mango: return L10n.t("danmaku.platform.mango", "芒果TV")
        case .migu: return L10n.t("danmaku.platform.migu", "咪咕视频")
        case .bahamut: return L10n.t("danmaku.platform.bahamut", "巴哈姆特")
        case .renren: return L10n.t("danmaku.platform.renren", "人人视频")
        case .hanjutv: return L10n.t("danmaku.platform.hanjutv", "韩剧TV")
        case .dandanplay: return L10n.t("danmaku.platform.dandanplay", "弹弹play")
        case .other: return L10n.t("danmaku.platform.other", "其他")
        }
    }

    /// Trim + lowercase + alias lookup; tokens outside the alias table map to `.other`.
    public init(token: String) {
        self = Self.known(token) ?? .other
    }

    /// Trim + lowercase + alias lookup; returns nil for tokens outside the alias table (never `.other`).
    public static func known(_ token: String) -> DanmakuPlatform? {
        aliasTable[normalizedToken(token)]
    }

    /// Recognized upstream tokens that rank as `.other`. Used only to tell a platform bracket
    /// such as `【5dm】` apart from a content bracket such as `【电视剧】`.
    public static let otherTokens: Set<String> = [
        "sohu", "leshi", "xigua", "maiduidui", "aiyifan", "hongguo", "animeko", "lanerc",
        "5dm", "custom", "local", "360", "vod", "tmdb", "douban"
    ]

    static func isRecognized(_ token: String) -> Bool {
        known(token) != nil || otherTokens.contains(normalizedToken(token))
    }

    static func normalizedToken(_ token: String) -> String {
        token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Splits a merged group (`a&b`, `a＆b`) into trimmed, non-empty parts.
    static func groupParts(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "&" || $0 == "＆" }).map { $0.dmTrimmed }.filter { !$0.isEmpty }
    }

    /// First part with a named platform wins; a non-empty group with no named part is `.other`.
    static func resolveGroup(_ raw: String) -> DanmakuPlatform? {
        let parts = groupParts(raw)
        guard !parts.isEmpty else { return nil }
        return parts.lazy.compactMap { known($0) }.first ?? .other
    }

    private static let aliasTable: [String: DanmakuPlatform] = {
        let groups: [(DanmakuPlatform, [String])] = [
            (.bilibili, ["bilibili", "bilibili1", "bili", "b站", "哔哩哔哩"]),
            (.tencent, ["tencent", "qq", "v.qq", "腾讯", "腾讯视频"]),
            (.iqiyi, ["iqiyi", "qiyi", "爱奇艺"]),
            (.youku, ["youku", "优酷"]),
            (.mango, ["mango", "imgo", "mgtv", "芒果", "芒果tv"]),
            (.migu, ["migu", "咪咕", "咪咕视频"]),
            (.bahamut, ["bahamut", "巴哈姆特", "动画疯"]),
            (.renren, ["renren", "人人", "人人视频"]),
            (.hanjutv, ["hanjutv", "hanju", "韩剧", "韩剧tv"]),
            (.dandanplay, ["dandanplay", "dandan", "弹弹play", "弹弹"])
        ]
        var table: [String: DanmakuPlatform] = [:]
        for (platform, aliases) in groups {
            for alias in aliases { table[alias] = platform }
        }
        return table
    }()
}

// MARK: - Priority Mode & Settings

public enum DanmakuSourcePriorityMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case sourceFirst, platformFirst

    public var id: String { rawValue }

    public var displayName: String {
        self == .sourceFirst ? L10n.t("danmaku.priority.sourceFirst.title", "按来源顺序") : L10n.t("danmaku.priority.platformFirst.title", "按平台优先")
    }

    public var hint: String {
        self == .sourceFirst
            ? L10n.t("danmaku.priority.sourceFirst.detail", "按弹幕源列表顺序依次尝试，同一来源内再按匹配度与平台排序")
            : L10n.t("danmaku.priority.platformFirst.detail", "优先选择排名靠前的平台，平台相同时再比较匹配度")
    }
}

public struct DanmakuPlatformPriority: Codable, Sendable, Hashable, Identifiable {
    public var platform: DanmakuPlatform
    public var isEnabled: Bool

    public var id: String { platform.rawValue }

    public init(platform: DanmakuPlatform, isEnabled: Bool = true) {
        self.platform = platform
        self.isEnabled = isEnabled
    }
}

public struct DanmakuPrioritySettings: Codable, Sendable, Equatable {
    public var mode: DanmakuSourcePriorityMode
    public var platforms: [DanmakuPlatformPriority]

    public static let `default` = DanmakuPrioritySettings()

    public init(
        mode: DanmakuSourcePriorityMode = .sourceFirst,
        platforms: [DanmakuPlatformPriority] = DanmakuPlatform.allCases.map { DanmakuPlatformPriority(platform: $0) }
    ) {
        self.mode = mode
        self.platforms = Self.normalized(platforms)
    }

    public var isDefault: Bool { self == .default }

    public var enabledPlatforms: [DanmakuPlatform] {
        platforms.filter(\.isEnabled).map(\.platform)
    }

    /// Zero-based rank among enabled platforms; nil when the platform is disabled.
    public func rank(of platform: DanmakuPlatform) -> Int? {
        enabledPlatforms.firstIndex(of: platform)
    }

    public func isEnabled(_ platform: DanmakuPlatform) -> Bool {
        platforms.first(where: { $0.platform == platform })?.isEnabled ?? false
    }

    public func withMode(_ mode: DanmakuSourcePriorityMode) -> DanmakuPrioritySettings {
        var copy = self
        copy.mode = mode
        return copy
    }

    /// Moves a platform one slot up (`direction < 0`) or down (`direction > 0`). No-op at the ends.
    public func moving(_ platform: DanmakuPlatform, direction: Int) -> DanmakuPrioritySettings {
        guard direction != 0,
              let index = platforms.firstIndex(where: { $0.platform == platform }) else { return self }
        let target = index + (direction < 0 ? -1 : 1)
        guard platforms.indices.contains(target) else { return self }
        var copy = self
        copy.platforms.swapAt(index, target)
        return copy
    }

    /// Toggles a platform. Refuses to disable the last enabled platform.
    public func settingEnabled(_ platform: DanmakuPlatform, _ enabled: Bool) -> DanmakuPrioritySettings {
        guard let index = platforms.firstIndex(where: { $0.platform == platform }) else { return self }
        if !enabled, platforms[index].isEnabled, enabledPlatforms.count <= 1 { return self }
        var copy = self
        copy.platforms[index].isEnabled = enabled
        return copy
    }

    /// 16-char hex FNV-1a over `mode` U+001F `platform:0|1,...` in rank order.
    public var fingerprint: String {
        let body = platforms.map { "\($0.platform.rawValue):\($0.isEnabled ? 1 : 0)" }.joined(separator: ",")
        return DanmakuPriorityPolicy.fnv1a64Hex(mode.rawValue + "\u{1F}" + body)
    }

    private enum CodingKeys: String, CodingKey { case mode, platforms }

    /// Tolerant decode: unknown mode falls back to `.sourceFirst`; ids are tried as rawValue, then as
    /// `known(_:)`; unknown ids and duplicates are dropped; missing cases are appended as enabled;
    /// an all-disabled list re-enables everything.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawMode = try? c.decodeIfPresent(String.self, forKey: .mode)
        self.mode = rawMode.flatMap { DanmakuSourcePriorityMode(rawValue: $0) } ?? .sourceFirst
        let entries = try? c.decodeIfPresent([LossyPlatformEntry].self, forKey: .platforms)
        self.platforms = Self.normalized((entries ?? []).compactMap(\.value))
    }

    static func normalized(_ entries: [DanmakuPlatformPriority]) -> [DanmakuPlatformPriority] {
        var seen = Set<DanmakuPlatform>()
        var result = entries.filter { seen.insert($0.platform).inserted }
        for platform in DanmakuPlatform.allCases where !seen.contains(platform) {
            result.append(DanmakuPlatformPriority(platform: platform))
        }
        if !result.contains(where: \.isEnabled) {
            for index in result.indices { result[index].isEnabled = true }
        }
        return result
    }
}

/// Accepts a raw platform string or a `{platform, isEnabled}` object; never throws.
private struct LossyPlatformEntry: Decodable {
    let value: DanmakuPlatformPriority?

    private enum Keys: String, CodingKey { case platform, isEnabled }

    init(from decoder: Decoder) throws {
        func resolve(_ raw: String) -> DanmakuPlatform? {
            DanmakuPlatform(rawValue: raw) ?? DanmakuPlatform.known(raw)
        }
        if let single = try? decoder.singleValueContainer(), let raw = try? single.decode(String.self) {
            value = resolve(raw).map { DanmakuPlatformPriority(platform: $0) }
        } else if let keyed = try? decoder.container(keyedBy: Keys.self),
                  let raw = try? keyed.decode(String.self, forKey: .platform),
                  let platform = resolve(raw) {
            let enabled = (try? keyed.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? nil
            value = DanmakuPlatformPriority(platform: platform, isEnabled: enabled ?? true)
        } else {
            value = nil
        }
    }
}

// MARK: - Title Platform Tag Extraction

public struct DanmakuSourceTag: Equatable, Sendable {
    public let platform: DanmakuPlatform?
    public let cleanTitle: String

    public init(platform: DanmakuPlatform?, cleanTitle: String) {
        self.platform = platform
        self.cleanTitle = cleanTitle
    }
}

public enum DanmakuSourceTagExtractor {
    /// First match wins: (1) trailing `from <group>` (anime form, type/year/from stripped from cleanTitle),
    /// (2) leading then (3) trailing `【x】` / `[x]` whose every part is a recognized token,
    /// (4) `explicitSource`. No tag and no explicit source gives a nil platform.
    public static func extract(_ title: String, explicitSource: String? = nil) -> DanmakuSourceTag {
        let trimmed = title.dmTrimmed
        if let anime = animeForm(trimmed) {
            return DanmakuSourceTag(
                platform: DanmakuPlatform.resolveGroup(anime.token) ?? .other,
                cleanTitle: anime.clean.isEmpty ? trimmed : anime.clean
            )
        }
        if let tag = bracketTag(trimmed) { return tag }
        return DanmakuSourceTag(platform: explicitSource.flatMap(DanmakuPlatform.resolveGroup), cleanTitle: trimmed)
    }

    /// Episode-level bracket tag first, then the anime-level result (with `explicitSource`), then nil.
    public static func resolvePlatform(
        episodeTitle: String?,
        animeTitle: String?,
        explicitSource: String?
    ) -> DanmakuPlatform? {
        if let episodeTitle, let platform = bracketTag(episodeTitle.dmTrimmed)?.platform {
            return platform
        }
        return extract(animeTitle ?? "", explicitSource: explicitSource).platform
    }

    private static func animeForm(_ s: String) -> (clean: String, token: String)? {
        if let g = firstMatch(#"^(.*?)\((?:\d{4}|N/A)\)【[^】]*】\s*from\s+(\S+)\s*$"#, in: s) {
            return (g[1].dmTrimmed, g[2])
        }
        guard let g = firstMatch(#"^(.*?)(?:^|\s|(?<=[】\])）]))from\s+(\S+)\s*$"#, in: s),
              case let parts = DanmakuPlatform.groupParts(g[2]), !parts.isEmpty,
              parts.allSatisfy(DanmakuPlatform.isRecognized) else { return nil }
        var clean = g[1].dmTrimmed
        if let t = firstMatch(#"^(.*?)【[^】]*】$"#, in: clean) { clean = t[1].dmTrimmed }
        if let t = firstMatch(#"^(.*?)[(（][^()（）]*[)）]$"#, in: clean) { clean = t[1].dmTrimmed }
        return (clean, g[2])
    }

    private static func bracketTag(_ s: String) -> DanmakuSourceTag? {
        let forms: [(pattern: String, token: Int, rest: Int)] = [
            (#"^[【\[]([^】\]]+)[】\]]\s*(.*)$"#, 1, 2),
            (#"^(.*?)\s*[【\[]([^】\]]+)[】\]]$"#, 2, 1)
        ]
        for form in forms {
            guard let g = firstMatch(form.pattern, in: s) else { continue }
            let parts = DanmakuPlatform.groupParts(g[form.token])
            guard !parts.isEmpty, parts.allSatisfy(DanmakuPlatform.isRecognized) else { continue }
            let rest = g[form.rest].dmTrimmed
            return DanmakuSourceTag(
                platform: DanmakuPlatform.resolveGroup(g[form.token]),
                cleanTitle: rest.isEmpty ? s : rest
            )
        }
        return nil
    }

    private static func firstMatch(_ pattern: String, in s: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: s).map { String(s[$0]) } ?? ""
        }
    }
}

// MARK: - Priority Policy (pure, no global state)

public enum DanmakuPriorityPolicy {
    public static let maxCommentAttempts = 6
    public static let totalBudgetSeconds: Double = 30

    /// Keeps enabled sources with a valid base URL, preserving order and dropping duplicates
    /// by `id` and by (normalized base URL, auth token).
    public static func resolveSources(_ sources: [DanmakuSourceConfig]) -> [DanmakuSourceConfig] {
        var seenIds = Set<String>()
        var seenEndpoints = Set<String>()
        return sources.filter { source in
            guard source.isEnabled, let url = source.normalizedBaseURL else { return false }
            guard seenIds.insert(source.id).inserted else { return false }
            return seenEndpoints.insert(url + "\u{1F}" + source.authToken).inserted
        }
    }

    /// Stable ranking; tagged candidates on disabled platforms are removed, untagged (nil) ones are
    /// always kept at `.other`'s slot (even when `.other` is disabled).
    /// `platformFirst`: platform rank, quality desc, original order. `sourceFirst`: quality desc,
    /// platform rank (only when settings are not `.default`, for parity), original order.
    public static func rankCandidates<C>(
        _ items: [C],
        platform: (C) -> DanmakuPlatform?,
        quality: (C) -> Int,
        settings: DanmakuPrioritySettings
    ) -> [C] {
        typealias Scored = (item: C, rank: Int, quality: Int, index: Int)
        var scored: [Scored] = []
        let slot = Dictionary(uniqueKeysWithValues: settings.platforms.enumerated().map { ($1.platform, $0) })
        for (index, item) in items.enumerated() {
            let tagged = platform(item)
            if let tagged, !settings.isEnabled(tagged) { continue }
            let rank = slot[tagged ?? .other] ?? settings.platforms.count
            scored.append((item: item, rank: rank, quality: quality(item), index: index))
        }
        let platformFirst = settings.mode == .platformFirst
        let usePlatformTiebreak = platformFirst || !settings.isDefault
        scored.sort { a, b in
            if platformFirst, a.rank != b.rank { return a.rank < b.rank }
            if a.quality != b.quality { return a.quality > b.quality }
            if usePlatformTiebreak, a.rank != b.rank { return a.rank < b.rank }
            return a.index < b.index
        }
        return scored.map(\.item)
    }

    /// 16-char hex FNV-1a: per source `id` U+001F `0|1` U+001F `normalizedBaseURL`, records joined by
    /// U+001E in the given order. Reload keys never carry raw URLs or tokens.
    public static func sourcesFingerprint(_ sources: [DanmakuSourceConfig]) -> String {
        fnv1a64Hex(sources.map {
            "\($0.id)\u{1F}\($0.isEnabled ? 1 : 0)\u{1F}\($0.normalizedBaseURL ?? "")"
        }.joined(separator: "\u{1E}"))
    }

    static func fnv1a64Hex(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }
}

fileprivate extension StringProtocol {
    var dmTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
