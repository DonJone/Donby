import Foundation

// MARK: - Subtitle Style, Dual Subtitles, HDR Peak Nits, PGS Super Resolution & Anti-Occlusion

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

public enum SubtitlePGSSuperResolution: Int, CaseIterable, Codable, Identifiable, Sendable {
    case off = 0
    case standard = 1
    case enhanced = 2

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .off: return L10n.t("subtitle.pgsSR.off", "关闭")
        case .standard: return L10n.t("subtitle.pgsSR.standard", "标准 (边缘重建)")
        case .enhanced: return L10n.t("subtitle.pgsSR.enhanced", "增强 (极致锐利)")
        }
    }

    public var shortTitle: String {
        switch self {
        case .off: return L10n.t("subtitle.pgsSR.short.off", "关闭")
        case .standard: return L10n.t("subtitle.pgsSR.short.standard", "标准")
        case .enhanced: return L10n.t("subtitle.pgsSR.short.enhanced", "增强")
        }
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
    public var pgsSuperResolution: SubtitlePGSSuperResolution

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
        dualLayoutMode: Int = 0,
        pgsSuperResolution: SubtitlePGSSuperResolution = .off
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
        self.pgsSuperResolution = pgsSuperResolution
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case scale, borderWidth, verticalPositionPercent, primaryDelaySeconds, secondaryDelaySeconds
        case overrideASSStyle, forcedOnly, transform, hdrPeakNits, antiOcclusionEnabled
        case unifyPingFangFont, enhanceSecondaryYellow
        case secondaryScale, dualSubtitleGapPx, primaryOnTop, dualLayoutMode
        case pgsSuperResolution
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
        self.pgsSuperResolution = try c.decodeIfPresent(SubtitlePGSSuperResolution.self, forKey: .pgsSuperResolution) ?? .off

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
