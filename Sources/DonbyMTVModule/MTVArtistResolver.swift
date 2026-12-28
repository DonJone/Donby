import Foundation
import DonbyCore

// MARK: - Modern Artist Entity Resolution, Sanitization & Alias Canonicalization

public enum MTVArtistResolver {
    /// Generic server, platform, and non-artist labels that must NEVER be accepted as an artist name.
    private static let blockedNormalizedNames: Set<String> = [
        "uhdnow", "uhd", "emby", "jellyfin", "plex", "navidrome", "opensubsonic", "subsonic",
        "webdav", "alist", "openlist", "local", "offline", "m3u", "strm", "iptv", "donby",
        "unknown", "unknownartist", "various", "variousartists", "va", "none", "null", "na",
        "applemusic", "applemusiclive", "applemusic现场", "mtv", "mtvunplugged", "unplugged",
        "netflix", "hbo", "disney", "nhk", "bbc", "bilibili", "youtube", "imax", "vevo",
        "live", "concert", "music", "musicvideo", "mv", "tour", "recital", "special", "documentary",
        "演唱会", "现场", "音乐", "音乐会", "巡演", "歌会", "未知", "未知艺人", "群星", "本地", "离线"
    ]

    /// Platform/broadcast prefixes stripped from the front of a title before extracting artist.
    private static let platformPrefixes: [String] = [
        "Apple Music 现场：", "Apple Music 现场:", "Apple Music Live:", "Apple Music Live：",
        "Apple Music Live - ", "Apple Music:", "Apple Music：",
        "MTV Unplugged:", "MTV Unplugged：", "MTV Unplugged - ",
        "Netflix:", "Netflix：", "HBO:", "HBO：", "Disney+:", "Disney+：",
        "NHK:", "NHK：", "BBC:", "BBC：", "IMAX:", "IMAX：", "VEVO:", "VEVO："
    ]

    /// Tour / concert suffix markers used to split "<Artist> <Tour/Concert Title>".
    private static let concertBoundaryPatterns: [String] = [
        #"\s+\d{1,3}\s*周年"#,
        #"\s+\d{4}\s*(?:世界)?巡回?演唱会"#,
        #"\s+(?:世界)?巡回?演唱会"#,
        #"\s+演唱会"#,
        #"\s+音乐会"#,
        #"\s+歌会"#,
        #"\s+现场"#,
        #"(?i)\s+(?:World\s+Tour|Live\s+in|Live\s+at|Live\s+from|In\s+Concert|Unplugged|Concert|Tour|MAYHEM|The\s+Eras\s+Tour|Knebworth)"#,
        #"(?i)\s+\d{1,3}(?:th|st|nd|rd)\s+Anniversary"#
    ]

    private static let compiledBoundaryRegexes: [NSRegularExpression] = concertBoundaryPatterns.compactMap {
        try? NSRegularExpression(pattern: $0, options: [])
    }

    private static let techTokenRegex = try? NSRegularExpression(
        pattern: #"(?i)^(4k|8k|uhd|hdr|hdr10\+?|dovi|dolby|1080p|2160p|720p|remux|bluray|blu-ray|bdmv|iso|flac|alac|dts|atmos|h\.?264|h\.?265|hevc|x264|x265|web-?dl|webrip|aac|mp3|wav|\d+x\d+|\d+)$"#,
        options: []
    )

    /// Built-in canonical artist alias table (normalized alias -> canonical display name).
    private static let builtInAliases: [String: String] = [
        "yorushika": "夜鹿 (Yorushika)",
        "ヨルシカ": "夜鹿 (Yorushika)",
        "夜鹿": "夜鹿 (Yorushika)",
        "arashi": "岚 (ARASHI)",
        "嵐": "岚 (ARASHI)",
        "岚": "岚 (ARASHI)",
        "ericclapton": "Eric Clapton",
        "埃里克克莱普顿": "Eric Clapton",
        "艾瑞克克莱普顿": "Eric Clapton",
        "radwimps": "RADWIMPS",
        "ladygaga": "Lady Gaga",
        "oasis": "Oasis",
        "绿洲": "Oasis",
        "绿洲乐队": "Oasis",
        "taylorswift": "Taylor Swift",
        "泰勒斯威夫特": "Taylor Swift",
        "coldplay": "Coldplay",
        "酷玩": "Coldplay",
        "酷玩乐队": "Coldplay",
        "jaychou": "周杰伦",
        "周杰伦": "周杰伦",
        "周杰倫": "周杰伦",
        "mayday": "五月天",
        "五月天": "五月天",
        "easonchan": "陈奕迅",
        "陈奕迅": "陈奕迅",
        "陳奕迅": "陈奕迅",
        "jjlin": "林俊杰",
        "林俊杰": "林俊杰",
        "林俊傑": "林俊杰",
        "hikaruutada": "宇多田光",
        "宇多田ヒカル": "宇多田光",
        "宇多田光": "宇多田光",
        "kenshiyonezu": "米津玄师",
        "米津玄師": "米津玄师",
        "米津玄师": "米津玄师",
        "ryuichisakamoto": "坂本龙一",
        "坂本龍一": "坂本龙一",
        "坂本龙一": "坂本龙一",
        "joehisaishi": "久石让",
        "久石譲": "久石让",
        "久石让": "久石让",
        "sheenaringo": "椎名林檎",
        "椎名林檎": "椎名林檎",
        "miyukinaikajima": "中岛美雪",
        "中島みゆき": "中岛美雪",
        "中岛美雪": "中岛美雪",
        "fujiikaze": "藤井风",
        "藤井風": "藤井风",
        "藤井风": "藤井风",
        "yoasobi": "YOASOBI",
        "ado": "Ado",
        "kinggnu": "King Gnu",
        "oneokrock": "ONE OK ROCK",
        "queen": "Queen",
        "皇后乐队": "Queen",
        "thebeatles": "The Beatles",
        "beatles": "The Beatles",
        "披头士": "The Beatles",
        "pinkfloyd": "Pink Floyd",
        "平克弗洛伊德": "Pink Floyd",
        "radiohead": "Radiohead",
        "电台司令": "Radiohead",
        "daftpunk": "Daft Punk",
        "adele": "Adele",
        "阿黛尔": "Adele",
        "beyonce": "Beyoncé",
        "碧昂丝": "Beyoncé",
        "billieeilish": "Billie Eilish",
        "比莉艾利什": "Billie Eilish",
        "edsheeran": "Ed Sheeran",
        "brunomars": "Bruno Mars",
        "theweeknd": "The Weeknd",
        "dualipa": "Dua Lipa",
        "kendricklamar": "Kendrick Lamar",
        "lanadelrey": "Lana Del Rey",
        "hanszimmer": "Hans Zimmer",
        "汉斯季默": "Hans Zimmer",
        "gem": "邓紫棋",
        "邓紫棋": "邓紫棋",
        "鄧紫棋": "邓紫棋",
        "fayewong": "王菲",
        "王菲": "王菲",
        "jackycheung": "张学友",
        "张学友": "张学友",
        "張學友": "张学友",
        "davidtao": "陶喆",
        "陶喆": "陶喆",
        "khalilfong": "方大同",
        "方大同": "方大同",
        "stefaniesun": "孙燕姿",
        "孙燕姿": "孙燕姿",
        "孫燕姿": "孙燕姿",
        "jolintsai": "蔡依林",
        "蔡依林": "蔡依林",
        "hebetien": "田馥甄",
        "田馥甄": "田馥甄",
        "yogalin": "林宥嘉",
        "林宥嘉": "林宥嘉",
        "wubai": "伍佰",
        "伍佰": "伍佰"
    ]

    /// Known multi-word artist names matched as prefixes inside titles like "Lady Gaga MAYHEM...".
    private static let knownArtistPrefixes: [String] = [
        "Lady Gaga", "Taylor Swift", "Eric Clapton", "Billie Eilish", "Ed Sheeran",
        "Bruno Mars", "The Weeknd", "Dua Lipa", "Kendrick Lamar", "Lana Del Rey",
        "Hans Zimmer", "Pink Floyd", "The Beatles", "Daft Punk", "King Gnu",
        "ONE OK ROCK", "BUMP OF CHICKEN", "Mr.Children", "X JAPAN", "Linkin Park",
        "Rolling Stones", "The Rolling Stones", "Red Hot Chili Peppers",
        "RADWIMPS", "YOASOBI", "Coldplay", "Radiohead", "Nirvana", "Oasis", "Queen", "Adele", "Beyoncé",
        "夜鹿", "ヨルシカ", "Yorushika", "周杰伦", "五月天", "陈奕迅", "林俊杰", "宇多田光",
        "米津玄师", "坂本龙一", "久石让", "椎名林檎", "中岛美雪", "藤井风", "邓紫棋", "王菲",
        "张学友", "陶喆", "方大同", "孙燕姿", "蔡依林", "田馥甄", "林宥嘉", "伍佰", "告五人"
    ]

    /// Cleans and validates a raw artist candidate; returns `nil` for server names, numbers, or noise.
    public static func sanitizeCandidate(
        _ raw: String?,
        blockedSourceNames: Set<String> = []
    ) -> String? {
        guard var candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !candidate.isEmpty else {
            return nil
        }

        let trimChars = CharacterSet(charactersIn: " \t\r\n•·‧∙●◦▪▫-–—_:：|｜/\\[]【】「」『』《》()（）\"'“”‘’,，")
        candidate = candidate.trimmingCharacters(in: trimChars)
        guard !candidate.isEmpty else { return nil }
        if candidate.count > 48 { return nil }

        let norm = MTVMediaItem.normalizeToken(candidate)
        guard !norm.isEmpty else { return nil }

        if let regex = techTokenRegex,
           regex.firstMatch(in: candidate, range: NSRange(candidate.startIndex..., in: candidate)) != nil {
            return nil
        }
        if norm.allSatisfy({ $0.isNumber }) {
            return nil
        }
        if candidate.count == 1 && candidate.unicodeScalars.allSatisfy({ $0.isASCII }) {
            return nil
        }

        if blockedNormalizedNames.contains(norm) {
            return nil
        }
        for blocked in blockedSourceNames {
            let bNorm = MTVMediaItem.normalizeToken(blocked)
            if !bNorm.isEmpty && bNorm == norm {
                return nil
            }
        }
        return candidate
    }

    public static func canonicalizeArtistName(
        _ raw: String,
        userAliases: [String: String] = [:]
    ) -> String {
        let norm = MTVMediaItem.normalizeToken(raw)
        if let custom = userAliases[norm], !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return custom.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let mapped = builtInAliases[norm] {
            return mapped
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts an artist from a concert/MV title (and optional originalTitle) without ever falling back to server names.
    public static func extractArtist(
        fromTitle rawTitle: String,
        originalTitle: String? = nil,
        blockedSourceNames: Set<String> = [],
        userAliases: [String: String] = [:]
    ) -> (artist: String?, cleanedTitle: String) {
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if let found = parseSingleTitle(trimmedTitle, blockedSourceNames: blockedSourceNames, userAliases: userAliases) {
            return found
        }
        if let originalTitle = originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !originalTitle.isEmpty,
           originalTitle != trimmedTitle,
           let origFound = parseSingleTitle(originalTitle, blockedSourceNames: blockedSourceNames, userAliases: userAliases) {
            return (origFound.artist, trimmedTitle)
        }
        return (nil, trimmedTitle)
    }

    private static func parseSingleTitle(
        _ rawTitle: String,
        blockedSourceNames: Set<String>,
        userAliases: [String: String]
    ) -> (artist: String, cleanedTitle: String)? {
        guard !rawTitle.isEmpty else { return nil }

        var working = rawTitle
        for prefix in platformPrefixes {
            if working.lowercased().hasPrefix(prefix.lowercased()) {
                working = String(working.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        let lowerWorking = working.lowercased()
        for known in knownArtistPrefixes {
            let lowerKnown = known.lowercased()
            if lowerWorking.hasPrefix(lowerKnown) {
                let afterIndex = working.index(working.startIndex, offsetBy: known.count)
                if afterIndex == working.endIndex {
                    return (canonicalizeArtistName(known, userAliases: userAliases), rawTitle)
                }
                let nextChar = working[afterIndex]
                let isBoundary = !nextChar.isLetter && !nextChar.isNumber
                if isBoundary || known.unicodeScalars.contains(where: { $0.value >= 0x4E00 }) {
                    return (canonicalizeArtistName(known, userAliases: userAliases), rawTitle)
                }
            }
        }

        for sep in [" - ", " – ", " — "] {
            if let range = working.range(of: sep) {
                let left = String(working[..<range.lowerBound])
                let right = String(working[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let validArtist = sanitizeCandidate(left, blockedSourceNames: blockedSourceNames), !right.isEmpty {
                    return (canonicalizeArtistName(validArtist, userAliases: userAliases), right)
                }
            }
        }

        for sep in ["：", ":"] {
            if let range = working.range(of: sep) {
                let left = String(working[..<range.lowerBound])
                let right = String(working[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let validArtist = sanitizeCandidate(left, blockedSourceNames: blockedSourceNames),
                   !right.isEmpty,
                   validArtist.count <= 32 {
                    return (canonicalizeArtistName(validArtist, userAliases: userAliases), rawTitle)
                }
            }
        }

        for regex in compiledBoundaryRegexes {
            let nsRange = NSRange(working.startIndex..., in: working)
            if let match = regex.firstMatch(in: working, range: nsRange),
               let swiftRange = Range(match.range, in: working) {
                let left = String(working[..<swiftRange.lowerBound])
                if let validArtist = sanitizeCandidate(left, blockedSourceNames: blockedSourceNames),
                   validArtist.count <= 32 {
                    return (canonicalizeArtistName(validArtist, userAliases: userAliases), rawTitle)
                }
            }
        }

        return nil
    }

    /// Applies the full modern resolution priority chain to an item:
    /// 1. User Manual Override -> 2. Disk Enrichment Cache -> 3. Verified Credits -> 4. Smart Title Parse -> 5. Unmatched (`""`).
    public static func resolveItem(
        _ item: MTVMediaItem,
        override: MTVItemMetadataOverride? = nil,
        cached: MTVEnrichedMetadata? = nil,
        cachedArtistAvatar: String? = nil,
        userAliases: [String: String] = [:]
    ) -> MTVMediaItem {
        let blocked: Set<String> = [item.sourceName, item.sourceKind.displayTitle]

        if let override {
            let resolvedArtist: String = {
                if let manualArtist = override.artist?.trimmingCharacters(in: .whitespacesAndNewlines), !manualArtist.isEmpty {
                    return canonicalizeArtistName(manualArtist, userAliases: userAliases)
                }
                return item.artist
            }()
            return item.withResolvedMetadata(
                title: override.title ?? item.title,
                artist: resolvedArtist,
                artistAvatarURL: cachedArtistAvatar ?? item.artistAvatarURL,
                artistConfidence: resolvedArtist.isEmpty ? .unmatched : .userManual,
                album: override.album ?? item.album,
                year: override.year ?? item.year,
                contentKind: override.contentKind ?? item.contentKind
            )
        }

        if let cached,
           let cachedArtist = sanitizeCandidate(cached.artist, blockedSourceNames: blocked) {
            let canonical = canonicalizeArtistName(cachedArtist, userAliases: userAliases)
            return item.withResolvedMetadata(
                originalTitle: cached.originalTitle ?? item.originalTitle,
                artist: canonical,
                artistAvatarURL: cached.artistAvatarURL ?? cachedArtistAvatar ?? item.artistAvatarURL,
                artistConfidence: cached.confidence,
                album: cached.album ?? item.album,
                year: cached.year ?? item.year
            )
        }

        if item.artistConfidence == .verifiedCredits || item.artistConfidence == .userManual,
           let valid = sanitizeCandidate(item.artist, blockedSourceNames: blocked) {
            let canonical = canonicalizeArtistName(valid, userAliases: userAliases)
            return item.withResolvedMetadata(
                artist: canonical,
                artistAvatarURL: cachedArtistAvatar ?? item.artistAvatarURL,
                artistConfidence: item.artistConfidence
            )
        }

        let parsed = extractArtist(
            fromTitle: item.title,
            originalTitle: item.originalTitle,
            blockedSourceNames: blocked,
            userAliases: userAliases
        )
        if let extracted = parsed.artist {
            return item.withResolvedMetadata(
                title: parsed.cleanedTitle,
                artist: extracted,
                artistAvatarURL: cachedArtistAvatar ?? item.artistAvatarURL,
                artistConfidence: .titleParsed
            )
        }

        if let existingValid = sanitizeCandidate(item.artist, blockedSourceNames: blocked) {
            let canonical = canonicalizeArtistName(existingValid, userAliases: userAliases)
            return item.withResolvedMetadata(
                artist: canonical,
                artistAvatarURL: cachedArtistAvatar ?? item.artistAvatarURL,
                artistConfidence: .titleParsed
            )
        }

        return item.withResolvedMetadata(
            artist: "",
            artistAvatarURL: nil,
            artistConfidence: .unmatched
        )
    }
}
