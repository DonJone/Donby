import CoreFoundation
import Foundation

// MARK: - Task A.1: External Subtitle Encoding Auto-Detection

public enum SubtitleTextEncodingKind: String, CaseIterable, Sendable {
    case utf8 = "UTF-8"
    case big5 = "Big5"
    case gb18030 = "GB18030"
    case utf16LE = "UTF-16LE"
    case utf16BE = "UTF-16BE"
    case utf8Lossy = "UTF-8(容错)"

    public var nsStringEncoding: String.Encoding {
        switch self {
        case .utf8, .utf8Lossy:
            return .utf8
        case .big5:
            let cfEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(2563))
            return String.Encoding(rawValue: cfEnc)
        case .gb18030:
            let cfEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(1586))
            return String.Encoding(rawValue: cfEnc)
        case .utf16LE:
            return .utf16LittleEndian
        case .utf16BE:
            return .utf16BigEndian
        }
    }
}

public struct SubtitleDecodedTextResult: Sendable {
    public let text: String
    public let encoding: SubtitleTextEncodingKind
    public let isASS: Bool

    public init(text: String, encoding: SubtitleTextEncodingKind, isASS: Bool) {
        self.text = text
        self.encoding = encoding
        self.isASS = isASS
    }
}

public enum SubtitleTextDecoder {
    private static let probeOrder: [SubtitleTextEncodingKind] = [
        .utf8,
        .big5,
        .gb18030,
        .utf16LE,
        .utf16BE
    ]

    private static let commonPunctuation: Set<Character> = Set(
        "，。！？；：“”‘’（）《》、…—,.!?;:\"'()-[]<>{}"
    )

    public static func decode(data: Data, fileExtension: String? = nil) -> SubtitleDecodedTextResult? {
        guard !data.isEmpty else { return nil }

        // 1. Priority BOM Detection
        if let bomDecoded = decodeBOM(data) {
            let isAss = detectIsASS(text: bomDecoded.text, fileExtension: fileExtension)
            return SubtitleDecodedTextResult(text: bomDecoded.text, encoding: bomDecoded.encoding, isASS: isAss)
        }

        // 2. Strict Probe Order: UTF-8 -> Big5 (2563) -> GB18030 (1586) -> UTF-16LE -> UTF-16BE
        var bestText: String?
        var bestEncoding: SubtitleTextEncodingKind = .utf8
        var bestScore: Double = -Double.infinity

        for kind in probeOrder {
            guard let candidate = String(data: data, encoding: kind.nsStringEncoding),
                  !candidate.isEmpty else {
                continue
            }
            let score = plausibility(of: candidate, encoding: kind)
            if kind == .utf8 && score >= 0.45 && !candidate.contains("\u{FFFD}") {
                let isAss = detectIsASS(text: candidate, fileExtension: fileExtension)
                return SubtitleDecodedTextResult(text: candidate, encoding: .utf8, isASS: isAss)
            }
            if score > bestScore {
                bestScore = score
                bestText = candidate
                bestEncoding = kind
            }
        }

        if let bestText {
            let isAss = detectIsASS(text: bestText, fileExtension: fileExtension)
            return SubtitleDecodedTextResult(text: bestText, encoding: bestEncoding, isASS: isAss)
        }

        // 3. Lossy UTF-8 fallback
        let fallback = String(decoding: data, as: UTF8.self)
        guard !fallback.isEmpty else { return nil }
        let isAss = detectIsASS(text: fallback, fileExtension: fileExtension)
        return SubtitleDecodedTextResult(text: fallback, encoding: .utf8Lossy, isASS: isAss)
    }

    private static func decodeBOM(_ data: Data) -> (text: String, encoding: SubtitleTextEncodingKind)? {
        if data.count >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
            let payload = data.dropFirst(3)
            if let str = String(data: payload, encoding: .utf8) {
                return (str, .utf8)
            }
        }
        if data.count >= 2 && data[0] == 0xFF && data[1] == 0xFE {
            let payload = data.dropFirst(2)
            if let str = String(data: payload, encoding: .utf16LittleEndian) {
                return (str, .utf16LE)
            }
        }
        if data.count >= 2 && data[0] == 0xFE && data[1] == 0xFF {
            let payload = data.dropFirst(2)
            if let str = String(data: payload, encoding: .utf16BigEndian) {
                return (str, .utf16BE)
            }
        }
        return nil
    }

    public static func plausibility(of text: String, encoding: SubtitleTextEncodingKind) -> Double {
        let sample = String(text.prefix(16384))
        guard !sample.isEmpty else { return -100.0 }

        var total = 0
        var cjkCount = 0
        var asciiPrintable = 0
        var punctCount = 0
        var badCount = 0
        var nullOrControlCount = 0

        for ch in sample {
            total += 1
            if ch == "\u{FFFD}" {
                badCount += 1
                continue
            }
            if commonPunctuation.contains(ch) {
                punctCount += 1
            }
            for scalar in ch.unicodeScalars {
                let v = scalar.value
                if v == 0 || (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) {
                    nullOrControlCount += 1
                } else if v >= 0x20 && v <= 0x7E {
                    asciiPrintable += 1
                } else if (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) {
                    cjkCount += 1
                } else if v >= 0xE000 && v <= 0xF8FF {
                    badCount += 1
                }
            }
        }

        guard total > 0 else { return -100.0 }
        let invTotal = 1.0 / Double(total)
        var score = Double(asciiPrintable + cjkCount * 2 + punctCount * 2) * invTotal
        score -= Double(badCount * 12 + nullOrControlCount * 20) * invTotal

        if sample.contains("-->") || sample.contains("Dialogue:") || sample.contains("[Script Info]") {
            score += 0.65
        }
        // Without explicit UTF-16 BOM, penalize raw UTF-16 slightly unless structure markers are present
        if (encoding == .utf16LE || encoding == .utf16BE) && !sample.contains("-->") && !sample.contains("Dialogue:") {
            score -= 0.85
        }
        return score
    }

    public static func detectIsASS(text: String, fileExtension: String?) -> Bool {
        if let ext = fileExtension?.lowercased(), (ext == "ass" || ext == "ssa") {
            return true
        }
        let head = String(text.prefix(4096))
        return head.contains("[Script Info]") || head.contains("[V4+ Styles]") || head.contains("Dialogue:")
    }
}

// MARK: - Task A.2: Subtitle Simplified / Traditional Real-time Transform

public enum SubtitleTextTransform: Int, CaseIterable, Codable, Identifiable, Sendable {
    case off = 0
    case simplified = 1
    case traditional = 2

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .off: return L10n.t("subtitle.convert.off.title", "原文字幕")
        case .simplified: return L10n.t("subtitle.convert.simplified.title", "繁转简 (简体)")
        case .traditional: return L10n.t("subtitle.convert.traditional.title", "简转繁 (繁体)")
        }
    }

    public var shortTitle: String {
        switch self {
        case .off: return L10n.t("subtitle.convert.off.short", "原文")
        case .simplified: return L10n.t("subtitle.convert.simplified.short", "转简")
        case .traditional: return L10n.t("subtitle.convert.traditional.short", "转繁")
        }
    }

    public var icuIdentifier: String? {
        switch self {
        case .off: return nil
        case .simplified: return "Hant-Hans"
        case .traditional: return "Hans-Hant"
        }
    }

    public func apply(toPlainText text: String) -> String {
        guard let transformId = icuIdentifier, !text.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, transformId as CFString, false)
        return mutable as String
    }

    /// Transforms subtitle payload while protecting `{...}` ASS tags and `\N`, `\n`, `\h` escapes.
    public func apply(toASSText payload: String) -> String {
        guard icuIdentifier != nil, !payload.isEmpty else { return payload }
        var result = String()
        result.reserveCapacity(payload.count)
        var buffer = String()

        func flushBuffer() {
            if !buffer.isEmpty {
                result.append(apply(toPlainText: buffer))
                buffer.removeAll(keepingCapacity: true)
            }
        }

        var idx = payload.startIndex
        while idx < payload.endIndex {
            let ch = payload[idx]
            if ch == "{" {
                if let closeIdx = payload[idx...].firstIndex(of: "}") {
                    flushBuffer()
                    result.append(contentsOf: payload[idx...closeIdx])
                    idx = payload.index(after: closeIdx)
                    continue
                }
            } else if ch == "\\" {
                let nextIdx = payload.index(after: idx)
                if nextIdx < payload.endIndex {
                    let nextCh = payload[nextIdx]
                    if nextCh == "N" || nextCh == "n" || nextCh == "h" {
                        flushBuffer()
                        result.append(ch)
                        result.append(nextCh)
                        idx = payload.index(after: nextIdx)
                        continue
                    }
                }
            }
            buffer.append(ch)
            idx = payload.index(after: idx)
        }
        flushBuffer()
        return result
    }
}

// MARK: - Task A.3 & A.4: Subtitle Style, Dual Subtitles, HDR Peak Nits & Anti-Occlusion

public enum SubtitleHDRPeakNits: Int, CaseIterable, Codable, Identifiable, Sendable {
    case nits203 = 203
    case nits250 = 250
    case nits400 = 400

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .nits203: return L10n.t("subtitle.hdrWhite.nits203", "203 nit (标准参考白)")
        case .nits250: return L10n.t("subtitle.hdrWhite.nits250", "250 nit (柔和增强)")
        case .nits400: return L10n.t("subtitle.hdrWhite.nits400", "400 nit (高亮 HDR)")
        }
    }

    public var shortTitle: String {
        "\(rawValue) nit"
    }
}

public struct SubtitleStyleConfiguration: Codable, Equatable, Sendable {
    public static let currentSchemaVersion: Int = 2

    public var schemaVersion: Int
    public var scale: Double
    public var borderWidth: Double
    public var verticalPositionPercent: Double
    public var primaryDelaySeconds: Double
    public var secondaryDelaySeconds: Double
    public var overrideASSStyle: Bool
    public var forcedOnly: Bool
    public var transform: SubtitleTextTransform
    public var hdrPeakNits: SubtitleHDRPeakNits
    public var antiOcclusionEnabled: Bool
    public var unifyPingFangFont: Bool
    public var enhanceSecondaryYellow: Bool
    public var secondaryScale: Double
    public var dualSubtitleGapPx: Double
    public var primaryOnTop: Bool
    public var dualLayoutMode: Int

    public init(
        schemaVersion: Int = SubtitleStyleConfiguration.currentSchemaVersion,
        scale: Double = 1.0,
        borderWidth: Double = 2.2,
        verticalPositionPercent: Double = 92.0,
        primaryDelaySeconds: Double = 0.0,
        secondaryDelaySeconds: Double = 0.0,
        overrideASSStyle: Bool = false,
        forcedOnly: Bool = false,
        transform: SubtitleTextTransform = .off,
        hdrPeakNits: SubtitleHDRPeakNits = .nits203,
        antiOcclusionEnabled: Bool = false,
        unifyPingFangFont: Bool = true,
        enhanceSecondaryYellow: Bool = true,
        secondaryScale: Double = 0.60,
        dualSubtitleGapPx: Double = 7.0,
        primaryOnTop: Bool = true,
        dualLayoutMode: Int = 0
    ) {
        self.schemaVersion = schemaVersion
        self.scale = scale
        self.borderWidth = borderWidth
        self.verticalPositionPercent = verticalPositionPercent
        self.primaryDelaySeconds = primaryDelaySeconds
        self.secondaryDelaySeconds = secondaryDelaySeconds
        self.overrideASSStyle = overrideASSStyle
        self.forcedOnly = forcedOnly
        self.transform = transform
        self.hdrPeakNits = hdrPeakNits
        self.antiOcclusionEnabled = antiOcclusionEnabled
        self.unifyPingFangFont = unifyPingFangFont
        self.enhanceSecondaryYellow = enhanceSecondaryYellow
        self.secondaryScale = secondaryScale
        self.dualSubtitleGapPx = dualSubtitleGapPx
        self.primaryOnTop = primaryOnTop
        self.dualLayoutMode = dualLayoutMode
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case scale, borderWidth, verticalPositionPercent, primaryDelaySeconds, secondaryDelaySeconds
        case overrideASSStyle, forcedOnly, transform, hdrPeakNits, antiOcclusionEnabled
        case unifyPingFangFont, enhanceSecondaryYellow
        case secondaryScale, dualSubtitleGapPx, primaryOnTop, dualLayoutMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSchema = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.schemaVersion = Self.currentSchemaVersion
        self.primaryDelaySeconds = try c.decodeIfPresent(Double.self, forKey: .primaryDelaySeconds) ?? 0.0
        self.secondaryDelaySeconds = try c.decodeIfPresent(Double.self, forKey: .secondaryDelaySeconds) ?? 0.0
        self.forcedOnly = try c.decodeIfPresent(Bool.self, forKey: .forcedOnly) ?? false
        self.transform = try c.decodeIfPresent(SubtitleTextTransform.self, forKey: .transform) ?? .off
        self.hdrPeakNits = try c.decodeIfPresent(SubtitleHDRPeakNits.self, forKey: .hdrPeakNits) ?? .nits203

        if decodedSchema < Self.currentSchemaVersion {
            // One-time migration from legacy pre-Pair-A v1 settings (which often had pos=100, border=3.5, antiOcclusion=true)
            // into the calibrated Pair-A cinema defaults so subtitles sit centered in black bars and stay rock-steady on pause.
            self.scale = 1.0
            self.borderWidth = 2.2
            self.verticalPositionPercent = 92.0
            self.overrideASSStyle = false
            self.antiOcclusionEnabled = false
            self.unifyPingFangFont = true
            self.enhanceSecondaryYellow = true
            self.secondaryScale = 0.60
            self.dualSubtitleGapPx = 7.0
            self.primaryOnTop = true
            self.dualLayoutMode = 0
        } else {
            self.scale = try c.decodeIfPresent(Double.self, forKey: .scale) ?? 1.0
            self.borderWidth = try c.decodeIfPresent(Double.self, forKey: .borderWidth) ?? 2.2
            self.verticalPositionPercent = try c.decodeIfPresent(Double.self, forKey: .verticalPositionPercent) ?? 92.0
            self.overrideASSStyle = try c.decodeIfPresent(Bool.self, forKey: .overrideASSStyle) ?? false
            self.antiOcclusionEnabled = try c.decodeIfPresent(Bool.self, forKey: .antiOcclusionEnabled) ?? false
            self.unifyPingFangFont = try c.decodeIfPresent(Bool.self, forKey: .unifyPingFangFont) ?? true
            self.enhanceSecondaryYellow = try c.decodeIfPresent(Bool.self, forKey: .enhanceSecondaryYellow) ?? true
            self.secondaryScale = try c.decodeIfPresent(Double.self, forKey: .secondaryScale) ?? 0.60
            self.dualSubtitleGapPx = try c.decodeIfPresent(Double.self, forKey: .dualSubtitleGapPx) ?? 7.0
            self.primaryOnTop = try c.decodeIfPresent(Bool.self, forKey: .primaryOnTop) ?? true
            self.dualLayoutMode = try c.decodeIfPresent(Int.self, forKey: .dualLayoutMode) ?? 0
        }
    }
}

// MARK: - Subtitle Track Memory & Cross-Episode Matching

public enum SubtitleLanguageBucket: String, Codable, Sendable {
    case simplifiedChinese, traditionalChinese, chineseGeneral
    case english, japanese, korean, french, german, spanish, russian, italian, portuguese, thai
    case arabic, hindi, danish, swedish, norwegian, finnish, other

    private static func asciiTokens(_ text: String) -> Set<String> {
        Set(text.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init))
    }

    public static func detect(language: String?, title: String?) -> SubtitleLanguageBucket {
        let lang = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let label = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let combined = "\(lang) \(label)"
        let langTokens = asciiTokens(lang)
        let combinedTokens = asciiTokens(combined)

        let zhSubstrings = ["中文", "中字", "双语", "雙語", "国语", "國語", "中英", "中/英", "中日", "中韩", "中韓", "粤语", "粵語", "普通话", "mandarin", "cantonese", "chinese"]
        let hasChineseContext = !combinedTokens.isDisjoint(with: ["chi", "zho", "zh", "cmn", "yue", "chinese"]) ||
            !langTokens.isDisjoint(with: ["cn"]) || zhSubstrings.contains(where: { combined.contains($0) })

        let simpSubstrings = ["zh-cn", "zh-hans", "zh-sg", "zh_cn", "zh_hans", "zh_sg", "简体", "简中", "简英", "简中/英", "简/英", "简中英", "简日", "简韩", "sc&en", "sc+en", "sc_en", "sc/en", "sc&jp", "sc+jp", "sc_jp", "sc/jp"]
        if !combinedTokens.isDisjoint(with: ["chs", "sc"]) ||
            (combinedTokens.contains("gb") && hasChineseContext) ||
            simpSubstrings.contains(where: { combined.contains($0) }) {
            return .simplifiedChinese
        }
        let tradSubstrings = ["zh-tw", "zh-hk", "zh-mo", "zh-hant", "zh_tw", "zh_hk", "zh_mo", "zh_hant", "繁體", "繁体", "繁中", "繁英", "繁/英", "繁中英", "繁日", "繁中/日", "繁韩", "繁韓", "tc&en", "tc+en", "tc_en", "tc/en", "tc&jp", "tc+jp", "tc_jp", "tc/jp"]
        if !combinedTokens.isDisjoint(with: ["cht", "tc", "big5"]) ||
            tradSubstrings.contains(where: { combined.contains($0) }) {
            return .traditionalChinese
        }
        if hasChineseContext { return .chineseGeneral }

        let foreignRules: [(SubtitleLanguageBucket, [String], [String], [String])] = [
            (.english, ["eng", "en", "english"], ["eng"], ["english", "英文", "英语"]),
            (.japanese, ["jpn", "ja", "jp", "japanese"], ["jpn"], ["japanese", "日文", "日语", "日語"]),
            (.korean, ["kor", "ko", "kr", "korean"], ["kor"], ["korean", "韩文", "韩语", "韓文", "韓語"]),
            (.french, ["fra", "fre", "fr", "french"], ["fra", "fre"], ["french", "法语", "法文"]),
            (.german, ["deu", "ger", "de", "german"], ["deu", "ger"], ["german", "德语", "德文"]),
            (.spanish, ["spa", "es", "spanish"], ["spa"], ["spanish", "西班牙语", "西语"]),
            (.russian, ["rus", "ru", "russian"], ["rus"], ["russian", "俄语", "俄文"]),
            (.italian, ["ita", "it", "italian"], ["ita"], ["italian", "意大利语"]),
            (.portuguese, ["por", "pt", "portuguese"], ["por"], ["portuguese", "葡萄牙语"]),
            (.thai, ["tha", "th", "thai"], ["tha"], ["thai", "泰语"]),
            (.arabic, ["ara", "ar", "arabic"], ["ara"], ["arabic", "阿拉伯语", "阿拉伯文"]),
            (.hindi, ["hin", "hi", "hindi"], ["hin"], ["hindi", "印地语", "印地文"]),
            (.danish, ["dan", "da", "danish"], ["dan"], ["danish", "丹麦语", "丹麦文"]),
            (.swedish, ["swe", "sv", "swedish"], ["swe"], ["swedish", "瑞典语", "瑞典文"]),
            (.norwegian, ["nor", "nob", "nno", "no", "norwegian"], ["nor", "nob", "nno"], ["norwegian", "挪威语", "挪威文"]),
            (.finnish, ["fin", "fi", "finnish"], ["fin"], ["finnish", "芬兰语", "芬兰文"])
        ]
        for (bucket, langs, iso3, labels) in foreignRules {
            if !langTokens.isDisjoint(with: langs) || !combinedTokens.isDisjoint(with: iso3) ||
                labels.contains(where: { combined.contains($0) }) { return bucket }
        }
        return .other
    }

    public var isChinese: Bool { self == .simplifiedChinese || self == .traditionalChinese || self == .chineseGeneral }
    public var isForeign: Bool { self != .other && !isChinese }
}

public struct SubtitleMediaOriginContext: Sendable, Equatable {
    public let isChineseOriginal: Bool
    public let preferredForeignBucket: SubtitleLanguageBucket?
    public let activeAudioLanguageCode: String?

    public init(isChineseOriginal: Bool = false, preferredForeignBucket: SubtitleLanguageBucket? = nil, activeAudioLanguageCode: String? = nil) {
        self.isChineseOriginal = isChineseOriginal; self.preferredForeignBucket = preferredForeignBucket; self.activeAudioLanguageCode = activeAudioLanguageCode
    }

    public static func detect(originalTitle: String?, audioLanguage: String?, audioTitle: String?) -> SubtitleMediaOriginContext {
        var cjk = 0, kana = 0, hangul = 0, latin = 0, cyrillic = 0, thai = 0, arabic = 0, devanagari = 0
        for scalar in (originalTitle ?? "").unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) { cjk += 1 }
            else if (0x3040...0x30FF).contains(v) { kana += 1 }
            else if (0xAC00...0xD7AF).contains(v) { hangul += 1 }
            else if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) { latin += 1 }
            else if (0x0400...0x04FF).contains(v) { cyrillic += 1 }
            else if (0x0E00...0x0E7F).contains(v) { thai += 1 }
            else if (0x0600...0x06FF).contains(v) { arabic += 1 }
            else if (0x0900...0x097F).contains(v) { devanagari += 1 }
        }
        let hasNonChineseScript = kana > 0 || hangul > 0 || cyrillic > 0 || thai > 0 || arabic > 0 || devanagari > 0
        let titleSaysChinese = cjk > 0 && !hasNonChineseScript && latin <= cjk
        let titleSaysNonChinese = hasNonChineseScript || (latin > 0 && cjk == 0)
        let audioBucket = SubtitleLanguageBucket.detect(language: audioLanguage, title: audioTitle)
        let rawAudioLang = (audioLanguage ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let explicitAudioCode: String? = (!rawAudioLang.isEmpty && !["und", "unknown", "none", "mis", "mul", "zxx"].contains(rawAudioLang)) ? rawAudioLang : nil
        let isDub = ["国配", "台配", "粤配", "中配", "配音", "dub"].contains { (audioTitle ?? "").lowercased().contains($0) }
        let isChineseOriginal = (titleSaysChinese && !audioBucket.isForeign) || (!hasNonChineseScript && audioBucket.isChinese && !isDub)
        let preferredForeign: SubtitleLanguageBucket?
        var activeCode: String? = nil
        if isChineseOriginal || audioBucket.isChinese { preferredForeign = nil }
        else if audioBucket.isForeign { preferredForeign = audioBucket }
        else if let code = explicitAudioCode { preferredForeign = nil; activeCode = code }
        else if kana > 0 { preferredForeign = .japanese } else if hangul > 0 { preferredForeign = .korean }
        else if cyrillic > 0 { preferredForeign = .russian } else if thai > 0 { preferredForeign = .thai }
        else if arabic > 0 { preferredForeign = .arabic } else if devanagari > 0 { preferredForeign = .hindi }
        else if titleSaysNonChinese { preferredForeign = .english } else { preferredForeign = nil }
        return SubtitleMediaOriginContext(isChineseOriginal: isChineseOriginal, preferredForeignBucket: preferredForeign, activeAudioLanguageCode: activeCode)
    }
}

public struct SubtitleDefaultPlan: Sendable, Equatable {
    public let primaryIndex: Int?
    public let secondaryIndex: Int?
    public let primaryIsBilingual: Bool
    public let primaryIsPGS: Bool
    public let shouldAutoSimplifyPrimary: Bool

    public init(
        primaryIndex: Int?, secondaryIndex: Int? = nil,
        primaryIsBilingual: Bool = false, primaryIsPGS: Bool = false, shouldAutoSimplifyPrimary: Bool = false
    ) {
        self.primaryIndex = primaryIndex; self.secondaryIndex = secondaryIndex
        self.primaryIsBilingual = primaryIsBilingual; self.primaryIsPGS = primaryIsPGS
        self.shouldAutoSimplifyPrimary = shouldAutoSimplifyPrimary
    }
}

public struct SubtitleTrackPreference: Codable, Equatable, Sendable {
    public var isDisabled: Bool
    public var language: String?
    public var titleHint: String?
    public var codec: String?
    public var isExternal: Bool
    public var embyStreamIndex: Int?
    public var localFilePath: String?

    public init(
        isDisabled: Bool = false, language: String? = nil, titleHint: String? = nil, codec: String? = nil,
        isExternal: Bool = false, embyStreamIndex: Int? = nil, localFilePath: String? = nil
    ) {
        self.isDisabled = isDisabled; self.language = language; self.titleHint = titleHint; self.codec = codec
        self.isExternal = isExternal; self.embyStreamIndex = embyStreamIndex; self.localFilePath = localFilePath
    }

    public static var disabled: SubtitleTrackPreference { SubtitleTrackPreference(isDisabled: true) }
    public var languageBucket: SubtitleLanguageBucket { SubtitleLanguageBucket.detect(language: language, title: titleHint) }
}

public struct SeriesSubtitleMemory: Codable, Equatable, Sendable {
    public var primary: SubtitleTrackPreference?
    public var secondary: SubtitleTrackPreference?
    public var updatedAt: Date

    public init(primary: SubtitleTrackPreference? = nil, secondary: SubtitleTrackPreference? = nil, updatedAt: Date = Date()) {
        self.primary = primary; self.secondary = secondary; self.updatedAt = updatedAt
    }
}

public struct SubtitleTrackCandidate: Sendable {
    public let id: String
    public let language: String?
    public let title: String
    public let codec: String?
    public let isExternal: Bool
    public let embyIndex: Int?
    public let avStreamIndex: Int?
    public let isDefault: Bool

    public init(
        id: String, language: String?, title: String, codec: String?,
        isExternal: Bool, embyIndex: Int?, avStreamIndex: Int?, isDefault: Bool = false
    ) {
        self.id = id; self.language = language; self.title = title; self.codec = codec
        self.isExternal = isExternal; self.embyIndex = embyIndex; self.avStreamIndex = avStreamIndex; self.isDefault = isDefault
    }
}

public enum SubtitleTrackMatcher {
    private static let descriptorTokens: [String] = [
        "简英", "简中英", "繁英", "简体", "繁体", "繁體", "双语", "雙語", "特效", "chs", "cht", "ass", "srt", "vtt",
        "pgs", "sup", "forced", "sdh", "commentary", "zh-cn", "zh-tw", "zh-hk", "中英", "中日"
    ]

    public static func bestMatchIndex(in candidates: [SubtitleTrackCandidate], for preference: SubtitleTrackPreference) -> Int? {
        guard !preference.isDisabled, !candidates.isEmpty else { return nil }
        let targetBucket = preference.languageBucket
        let prefLang = (preference.language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefTitle = (preference.titleHint ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefCodec = (preference.codec ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var bestIndex: Int?
        var bestScore = Int.min
        for (idx, candidate) in candidates.enumerated() {
            var score = 0
            let candLang = (candidate.language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let candTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let candCodec = (candidate.codec ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let candBucket = SubtitleLanguageBucket.detect(language: candidate.language, title: candidate.title)

            if let wantedEmbyIdx = preference.embyStreamIndex, candidate.embyIndex == wantedEmbyIdx {
                let bucketConflict = (targetBucket != .other && candBucket != .other && targetBucket != candBucket && !(targetBucket.isChinese && candBucket.isChinese))
                score += bucketConflict ? 5 : 45
            }
            if candidate.isExternal == preference.isExternal { score += 12 }
            if !prefLang.isEmpty && !candLang.isEmpty {
                if prefLang == candLang { score += 24 }
                else if targetBucket.isChinese && candBucket.isChinese { score += 18 }
            }
            if targetBucket != .other {
                if candBucket == targetBucket { score += 64 }
                else if targetBucket.isChinese && candBucket.isChinese { score += 22 }
                else if candBucket != .other { score -= 45 }
                else { score -= 15 }
            }
            if !prefTitle.isEmpty && !candTitle.isEmpty {
                if prefTitle == candTitle { score += 55 }
                else if candTitle.contains(prefTitle) || prefTitle.contains(candTitle) { score += 28 }
                for token in descriptorTokens where prefTitle.contains(token) && candTitle.contains(token) { score += 10 }
            }
            if !prefCodec.isEmpty && !candCodec.isEmpty && prefCodec == candCodec { score += 10 }
            if candidate.isDefault { score += 2 }
            if score > bestScore { bestScore = score; bestIndex = idx }
        }
        return (bestIndex != nil && bestScore >= 10) ? bestIndex : nil
    }

    public static func isBitmapCodec(_ codec: String?) -> Bool {
        let c = (codec ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["pgs", "hdmv_pgs", "sup", "dvd_subtitle", "vobsub", "dvb_subtitle", "xsub"].contains { c.contains($0) }
    }

    public static func isPGSCodec(_ codec: String?) -> Bool {
        let c = (codec ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return c.contains("pgs") || c.contains("hdmv_pgs") || c.contains("sup")
    }

    public static func isBilingualTrack(language: String?, title: String?) -> Bool {
        let combined = normalizedCombined(language: language, title: title)
        let directTokens = [
            "简英", "簡英", "简中英", "简中/英", "简/英", "繁英", "繁/英", "繁中英", "中英", "中/英",
            "中日", "中韩", "中韓", "简日", "繁日", "繁中/日", "简韩", "繁韩", "繁韓",
            "中法", "中德", "中西", "双语", "雙語", "bilingual",
            "chs&eng", "chs+eng", "chs_eng", "chs/eng", "cht&eng", "cht+eng", "cht_eng", "cht/eng",
            "chs&en", "chs+en", "cht&en", "cht+en", "zh&en", "zh+en", "zh-en", "zh_en", "zh/en",
            "chs&jp", "cht&jp", "chs/jp", "cht/jp", "sc&en", "sc+en", "sc_en", "sc/en", "sc&jp",
            "tc&en", "tc+en", "tc_en", "tc/en", "tc&jp"
        ]
        if directTokens.contains(where: { combined.contains($0) }) { return true }
        let bucket = SubtitleLanguageBucket.detect(language: language, title: title)
        guard bucket.isChinese else { return false }
        let explicitForeignWords = [
            "english", "英文", "英语", "英語", "japanese", "日文", "日语", "日語",
            "korean", "韩文", "韩语", "韓文", "韓語", "french", "法文", "法语", "法語",
            "german", "德文", "德语", "德語", "spanish", "西文", "西班牙语", "西班牙語"
        ]
        if explicitForeignWords.contains(where: { combined.contains($0) }) { return true }
        let lang = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let langTokens = Set(lang.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init))
        if !langTokens.isDisjoint(with: ["en", "eng", "ja", "jp", "jpn", "ko", "kr", "kor", "fr", "fra", "fre", "de", "deu", "ger", "es", "spa", "ru", "rus", "it", "ita", "pt", "por", "th", "tha", "original"]) {
            return true
        }
        let asciiTokens = Set(combined.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init))
        return !asciiTokens.isDisjoint(with: ["eng", "jpn", "kor", "fra", "fre", "deu", "ger", "spa"])
    }

    public static func needsAutoSimplified(language: String?, title: String?, codec: String?) -> Bool {
        guard !isBitmapCodec(codec) else { return false }
        let combined = normalizedCombined(language: language, title: title)
        let tokens = Set(combined.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init))
        if !tokens.isDisjoint(with: ["chs", "sc"]) ||
            ["简", "zh-cn", "zh-hans", "zh-sg", "zh_cn", "zh_hans", "zh_sg", "sc&en", "sc+en", "sc_en", "sc/en", "sc&jp"].contains(where: { combined.contains($0) }) {
            return false
        }
        let tradTokens = ["zh-tw", "zh-hk", "zh-mo", "zh-hant", "zh_tw", "zh_hk", "zh_mo", "zh_hant", "繁體", "繁体", "繁中", "繁英", "繁/英", "繁中英", "繁日", "繁中/日", "繁韩", "繁韓", "tc&en", "tc+en", "tc_en", "tc/en", "tc&jp"]
        return !tokens.isDisjoint(with: ["cht", "tc", "big5"]) ||
            tradTokens.contains(where: { combined.contains($0) }) ||
            SubtitleLanguageBucket.detect(language: language, title: title) == .traditionalChinese
    }

    public static func defaultSelectionPlan(
        in candidates: [SubtitleTrackCandidate],
        origin: SubtitleMediaOriginContext = SubtitleMediaOriginContext()
    ) -> SubtitleDefaultPlan {
        guard !candidates.isEmpty else { return SubtitleDefaultPlan(primaryIndex: nil) }

        // Priority 1: Ready-made bilingual track (PGS or text), excluding commentary/forced/signs.
        var bestBiIdx: Int?
        var bestBiScore = Int.min
        for (idx, c) in candidates.enumerated() {
            let combined = normalizedCombined(language: c.language, title: c.title)
            guard !isCommentary(combined), !isForced(combined), !isSignsOrSongs(combined),
                  isBilingualTrack(language: c.language, title: c.title) else { continue }
            let bucket = SubtitleLanguageBucket.detect(language: c.language, title: c.title)
            let score = (bucket == .simplifiedChinese ? 200 : 160) + codecTextBonus(c.codec) + (c.isDefault ? 2 : 0)
            if score > bestBiScore { bestBiScore = score; bestBiIdx = idx }
        }
        if let idx = bestBiIdx {
            let c = candidates[idx]
            return SubtitleDefaultPlan(primaryIndex: idx, secondaryIndex: nil, primaryIsBilingual: true, primaryIsPGS: isPGSCodec(c.codec), shouldAutoSimplifyPrimary: needsAutoSimplified(language: c.language, title: c.title, codec: c.codec))
        }

        // Priority 2: Best Chinese primary + optional synthesized foreign secondary.
        var bestZhIdx: Int?
        var bestZhScore = Int.min
        for (idx, c) in candidates.enumerated() {
            let bucket = SubtitleLanguageBucket.detect(language: c.language, title: c.title)
            guard bucket.isChinese else { continue }
            let combined = normalizedCombined(language: c.language, title: c.title)
            var score = (bucket == .simplifiedChinese ? 100 : (bucket == .chineseGeneral ? 80 : 65))
            score += codecTextBonus(c.codec) + (c.isDefault ? 2 : 0)
            if isCommentary(combined) { score -= 120 }
            if isForced(combined) { score -= 50 }
            if isSignsOrSongs(combined) { score -= 80 }
            if score > bestZhScore { bestZhScore = score; bestZhIdx = idx }
        }
        if let priIdx = bestZhIdx, bestZhScore > 0 {
            let c = candidates[priIdx]
            let secIdx = origin.isChineseOriginal ? nil : defaultSecondaryIndex(in: candidates, primaryIndex: priIdx, origin: origin)
            return SubtitleDefaultPlan(primaryIndex: priIdx, secondaryIndex: secIdx, primaryIsBilingual: false, primaryIsPGS: isPGSCodec(c.codec), shouldAutoSimplifyPrimary: needsAutoSimplified(language: c.language, title: c.title, codec: c.codec))
        }

        // Priority 3: No Chinese track -> best non-commentary/non-forced fallback.
        var fallbackIdx = 0
        var fallbackScore = Int.min
        for (idx, c) in candidates.enumerated() {
            let combined = normalizedCombined(language: c.language, title: c.title)
            let bucket = SubtitleLanguageBucket.detect(language: c.language, title: c.title)
            var score = 0
            if let pref = origin.preferredForeignBucket, bucket == pref { score += 80 }
            else if bucket == .english { score += 40 }
            if c.isDefault { score += 10 }
            if isCommentary(combined) { score -= 120 }
            if isForced(combined) { score -= 50 }
            if isSignsOrSongs(combined) { score -= 80 }
            if score > fallbackScore { fallbackScore = score; fallbackIdx = idx }
        }
        let c = candidates[fallbackIdx]
        return SubtitleDefaultPlan(primaryIndex: fallbackIdx, secondaryIndex: nil, primaryIsBilingual: false, primaryIsPGS: isPGSCodec(c.codec))
    }

    public static func defaultSecondaryIndex(
        in candidates: [SubtitleTrackCandidate], primaryIndex: Int, origin: SubtitleMediaOriginContext = SubtitleMediaOriginContext()
    ) -> Int? {
        let targetBucket = origin.preferredForeignBucket
        let targetCode = origin.activeAudioLanguageCode
        guard !origin.isChineseOriginal, !candidates.isEmpty, targetBucket != nil || targetCode != nil else { return nil }
        if candidates.indices.contains(primaryIndex) {
            let p = candidates[primaryIndex]
            let priBucket = SubtitleLanguageBucket.detect(language: p.language, title: p.title)
            guard priBucket.isChinese, !isBilingualTrack(language: p.language, title: p.title) else { return nil }
        }
        var bestIdx: Int?
        var bestScore = Int.min
        for (idx, c) in candidates.enumerated() where idx != primaryIndex {
            let combined = normalizedCombined(language: c.language, title: c.title)
            let bucket = SubtitleLanguageBucket.detect(language: c.language, title: c.title)
            guard !bucket.isChinese, !isBilingualTrack(language: c.language, title: c.title),
                  !isCommentary(combined), !isForced(combined), !isSignsOrSongs(combined) else { continue }
            let matched: Bool = if let pref = targetBucket { bucket == pref }
                else if let code = targetCode { Set((c.language ?? "").lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)).contains(code) }
                else { false }
            guard matched else { continue }
            var score = 100 + codecTextBonus(c.codec) + (c.isDefault ? 2 : 0)
            if isSDH(title: c.title, combined: combined) { score -= 18 }
            if score > bestScore { bestScore = score; bestIdx = idx }
        }
        return bestIdx
    }

    public static func defaultPreferredIndex(in candidates: [SubtitleTrackCandidate]) -> Int? {
        defaultSelectionPlan(in: candidates).primaryIndex
    }

    private static func normalizedCombined(language: String?, title: String?) -> String {
        let lang = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let label = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(lang) \(label)"
    }

    private static func codecTextBonus(_ codec: String?) -> Int {
        let c = (codec ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if c.contains("ass") || c.contains("ssa") { return 10 }
        if c.contains("srt") || c.contains("subrip") || c.contains("vtt") { return 8 }
        return 0
    }

    private static func isCommentary(_ combined: String) -> Bool {
        ["commentary", "评论", "評論", "评述", "評述", "解说", "解說", "解説"].contains { combined.contains($0) }
    }

    private static func isForced(_ combined: String) -> Bool {
        combined.contains("forced") || combined.contains("强制") || combined.contains("強制")
    }

    private static func isSignsOrSongs(_ combined: String) -> Bool {
        ["signs & songs", "signs/songs", "signs and songs", "op/ed", "lyrics"].contains { combined.contains($0) }
    }

    private static func isSDH(title: String, combined: String) -> Bool {
        let combinedTokens = Set(combined.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init))
        let titleTokens = Set(title.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init))
        return combined.contains("hearing impaired") || combined.contains("听障") || combined.contains("聽障") ||
            !combinedTokens.isDisjoint(with: ["sdh", "cc"]) || titleTokens.contains("hi")
    }
}
