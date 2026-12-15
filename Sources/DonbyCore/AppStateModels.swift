import Foundation

public enum MainNavigationTab: String, CaseIterable, Identifiable, Sendable {
    case search = "search"
    case servers = "servers"
    case files = "files"
    case records = "records"
    case downloads = "downloads"
    case iptv = "iptv"
    case settings = "settings"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .files: return L10n.t("tab.files", "文件")
        case .servers: return L10n.t("tab.servers", "服务器")
        case .iptv: return "IPTV"
        case .records: return L10n.t("tab.records", "记录")
        case .downloads: return L10n.t("tab.downloads", "下载")
        case .search: return L10n.t("tab.search", "搜索")
        case .settings: return L10n.t("tab.settings", "设置")
        }
    }

    public var icon: String {
        switch self {
        case .files: return "folder"
        case .servers: return "externaldrive.connected.to.line.below"
        case .iptv: return "sparkles.tv"
        case .records: return "play.rectangle"
        case .downloads: return "arrow.down.circle"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape"
        }
    }
}

public struct ToastMessage: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let icon: String
    public let text: String
    public let isError: Bool

    public init(id: UUID = UUID(), icon: String, text: String, isError: Bool = false) {
        self.id = id; self.icon = icon; self.text = text; self.isError = isError
    }
}

public struct ActivePlaybackSession: Identifiable, Equatable, Sendable {
    public var id: String { "\(server.id.uuidString)|\(item.id)|\(resource.mediaSource.id)" }
    public let server: EmbyServerConfig
    public let item: EmbyItem
    public let episodesQueue: [EmbyItem]
    public let resource: ResolvedPlaybackResource
    public let startPositionSeconds: Double
    public let selectedAudioIndex: Int?
    public let selectedSubtitleIndex: Int?
    public let subtitleExplicitlyOff: Bool

    public init(
        server: EmbyServerConfig,
        item: EmbyItem,
        episodesQueue: [EmbyItem],
        resource: ResolvedPlaybackResource,
        startPositionSeconds: Double,
        selectedAudioIndex: Int? = nil,
        selectedSubtitleIndex: Int? = nil,
        subtitleExplicitlyOff: Bool = false
    ) {
        self.server = server
        self.item = item
        self.episodesQueue = episodesQueue
        self.resource = resource
        self.startPositionSeconds = startPositionSeconds
        self.selectedAudioIndex = selectedAudioIndex
        self.selectedSubtitleIndex = selectedSubtitleIndex
        self.subtitleExplicitlyOff = subtitleExplicitlyOff
    }
}

public struct LocalOrURLMediaItem: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    public var urlString: String
    public var userAgent: String = ""
    public var isLocalFile: Bool = false
    public var addedAt: Date = Date()

    public init(name: String, urlString: String, userAgent: String = "", isLocalFile: Bool = false, addedAt: Date = Date()) {
        self.name = name; self.urlString = urlString; self.userAgent = userAgent; self.isLocalFile = isLocalFile; self.addedAt = addedAt
    }
}

public struct LocalMediaFolder: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    public var path: String
    public var bookmarkData: Data?
    public var isPresetDefault: Bool = false
    public var addedAt: Date = Date()

    public init(id: UUID = UUID(), name: String, path: String, bookmarkData: Data? = nil, isPresetDefault: Bool = false, addedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.path = path
        self.bookmarkData = bookmarkData
        self.isPresetDefault = isPresetDefault
        self.addedAt = addedAt
    }
}

public struct LocalVideoFileInfo: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public var name: String
    public var path: String
    public var fileSizeBytes: Int64
    public var fileExtension: String
    public var modifiedDate: Date

    public init(name: String, path: String, fileSizeBytes: Int64, fileExtension: String, modifiedDate: Date) {
        self.name = name
        self.path = path
        self.fileSizeBytes = fileSizeBytes
        self.fileExtension = fileExtension
        self.modifiedDate = modifiedDate
    }
}

public struct IPTVChannelItem: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    public var group: String
    public var urlString: String

    public init(name: String, group: String, urlString: String) {
        self.name = name; self.group = group; self.urlString = urlString
    }
}

public struct WatchRecordItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String?
    public var posterKey: String?
    public var posterURL: String?
    public var positionSeconds: Double
    public var durationSeconds: Double
    public var lastWatchedAt: Date
    public var sourceType: String // "Emby", "Local", "Network"
    public var streamURLString: String?
    public var embyItemId: String?
    public var resolutionTag: String?
    public var mediaType: String?
    public var seriesId: String?
    public var serverId: UUID?

    public init(
        id: String = UUID().uuidString,
        title: String,
        subtitle: String? = nil,
        posterKey: String? = nil,
        posterURL: String? = nil,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0,
        lastWatchedAt: Date = Date(),
        sourceType: String = "Emby",
        streamURLString: String? = nil,
        embyItemId: String? = nil,
        resolutionTag: String? = "4K UHD",
        mediaType: String? = nil,
        seriesId: String? = nil,
        serverId: UUID? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.posterKey = posterKey
        self.posterURL = posterURL
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.lastWatchedAt = lastWatchedAt
        self.sourceType = sourceType
        self.streamURLString = streamURLString
        self.embyItemId = embyItemId
        self.resolutionTag = resolutionTag
        self.mediaType = mediaType
        self.seriesId = seriesId
        self.serverId = serverId
    }

    public var progressRatio: Double {
        guard durationSeconds > 0 else { return 0 }
        return max(0, min(1.0, positionSeconds / durationSeconds))
    }

    public var progressPercentageString: String {
        "\(Int(progressRatio * 100))%"
    }

    public var remainingMinutesString: String {
        guard durationSeconds > positionSeconds else { return L10n.t("playback.progress.finished", "已看完") }
        let remain = max(1, Int((durationSeconds - positionSeconds) / 60))
        return L10n.f("playback.progress.minutesLeft", "还剩 %@ 分钟", String(describing: remain))
    }
}

public struct IconLibrarySet: Codable, Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let description: String?
    public let icons: [IconLibraryEntry]

    public init(name: String, description: String? = nil, icons: [IconLibraryEntry] = []) {
        self.name = name; self.description = description; self.icons = icons
    }
}

public struct IconLibraryEntry: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(name)|\(url)" }
    public let name: String
    public let url: String

    public init(name: String, url: String) {
        self.name = name; self.url = url
    }
}

public enum AppThemeColor: String, Codable, CaseIterable, Identifiable, Sendable {
    case appleMusicRed = "appleMusicRed"
    case monochrome = "monochrome"
    case blue = "blue"
    case cyan = "cyan"
    case green = "green"
    case purple = "purple"
    case orange = "orange"
    case pink = "pink"
    case indigo = "indigo"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .appleMusicRed: return L10n.t("theme.accent.appleMusicRed", "经典音乐红")
        case .monochrome: return L10n.t("theme.accent.monochrome", "纯黑白极简")
        case .blue: return L10n.t("theme.accent.blue", "经典蓝")
        case .cyan: return L10n.t("theme.accent.cyan", "极光青")
        case .green: return L10n.t("theme.accent.green", "翡翠绿")
        case .purple: return L10n.t("theme.accent.purple", "霓虹紫")
        case .orange: return L10n.t("theme.accent.orange", "活力橙")
        case .pink: return L10n.t("theme.accent.pink", "樱花粉")
        case .indigo: return L10n.t("theme.accent.indigo", "深空靛")
        }
    }
}

public enum AppAppearanceMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case light = "light"
    case dark = "dark"
    case auto = "auto"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .light: return L10n.t("theme.appearance.light", "浅色模式 (默认)")
        case .dark: return L10n.t("theme.appearance.dark", "深色模式")
        case .auto: return L10n.t("theme.appearance.auto", "跟随系统")
        }
    }
}

public struct ThemeColorPalette {
    /// Apple Music App classic dark-mode crimson (#FA2D48)
    public static let appleMusicRedRGB = (r: 0.980, g: 0.176, b: 0.282)

    public static func color(for theme: AppThemeColor) -> (r: Double, g: Double, b: Double) {
        switch theme {
        case .appleMusicRed: return appleMusicRedRGB
        case .monochrome: return (0.12, 0.12, 0.14)
        case .blue: return (0.16, 0.49, 0.96)
        case .cyan: return (0.12, 0.78, 0.92)
        case .green: return (0.18, 0.80, 0.45)
        case .purple: return (0.62, 0.36, 0.98)
        case .orange: return (1.0, 0.55, 0.16)
        case .pink: return (0.96, 0.34, 0.58)
        case .indigo: return (0.38, 0.42, 0.96)
        }
    }
}

public enum PreferredVersionPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case higherBitrate = "higherBitrate"
    case lowerBitrate = "lowerBitrate"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .higherBitrate: return L10n.t("version.preference.higherBitrate.title", "更高码率优先")
        case .lowerBitrate: return L10n.t("version.preference.lowerBitrate.title", "更低码率优先")
        }
    }

    public var shortTitle: String {
        switch self {
        case .higherBitrate: return L10n.t("version.preference.higherBitrate.short", "高码率")
        case .lowerBitrate: return L10n.t("version.preference.lowerBitrate.short", "低码率")
        }
    }

    public var subtitle: String {
        switch self {
        case .higherBitrate: return L10n.t("version.preference.higherBitrate.detail", "自动选择最高码率或高分辨率版本")
        case .lowerBitrate: return L10n.t("version.preference.lowerBitrate.detail", "优先选择较小码率版本以加快加载")
        }
    }
}

public enum ControlBarPositionStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case float = "float"
    case bottom = "bottom"
    public var id: String { rawValue }
    public var title: String { self == .float ? L10n.t("layout.position.float", "悬浮") : L10n.t("layout.position.bottom", "底部") }
}

public enum EmbySortField: String, CaseIterable, Identifiable, Sendable {
    case dateCreated = "DateCreated,SortName"
    case premiereDate = "PremiereDate,SortName"
    case communityRating = "CommunityRating,SortName"
    case hot = "PlayCount,SortName"
    case sortName = "SortName"
    case datePlayed = "DatePlayed,SortName"
    case random = "Random"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .dateCreated: return L10n.t("sort.dateCreated", "添加日期")
        case .premiereDate: return L10n.t("sort.premiereDate", "发行日期")
        case .communityRating: return L10n.t("sort.communityRating", "评分")
        case .hot: return L10n.t("sort.hot", "热门度")
        case .sortName: return L10n.t("sort.sortName", "名称")
        case .datePlayed: return L10n.t("sort.datePlayed", "播放日期")
        case .random: return L10n.t("sort.random", "随机")
        }
    }
}

public struct MediaTitleParser: Sendable {
    private static let videoExtensions = [".mp4", ".mkv", ".mov", ".avi", ".webm", ".ts", ".flv", ".m4v", ".iso", ".rmvb", ".strm"]
    private static let sPattern = try? NSRegularExpression(pattern: #"(?i)[\s._-]*[Ss](\d{1,2})[Ee](\d{1,2})[\s._-]*"#)
    private static let techPattern = try? NSRegularExpression(pattern: #"(?i)\b(2160p|1080p|720p|4k|uhd|web-dl|webrip|bluray|hdrip|hevc|h\.?265|x265|h\.?264|x264|aac|dts|remux|hdr10\+?|dovi)\b"#, options: [])
    private static let epPattern = try? NSRegularExpression(pattern: #"(?i)[\s._-]+(?:EP|E)(\d{1,3})[\s._-]*"#)
    private static let chPattern = try? NSRegularExpression(pattern: #"[\s._-]*第\s*(\d{1,3})\s*集[\s._-]*"#)
    private static let yearPattern = try? NSRegularExpression(pattern: #"[\s._-]+(19\d\d|20\d\d)[\s._-]*"#)

    public struct Result: Sendable {
        public let mainTitle: String
        public let subTitle: String
        public let episodeCode: String?

        public init(mainTitle: String, subTitle: String, episodeCode: String? = nil) {
            self.mainTitle = mainTitle
            self.subTitle = subTitle
            self.episodeCode = episodeCode
        }
    }

    public static func parse(rawName: String) -> Result {
        var clean = rawName
        let lowerClean = clean.lowercased()
        for ext in videoExtensions {
            if lowerClean.hasSuffix(ext) {
                clean = String(clean.dropLast(ext.count))
                break
            }
        }
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Check for SxxExx pattern (e.g., S01E05, s01e05)
        if let match = Self.sPattern?.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
           let r = Range(match.range, in: clean),
           let sRange = Range(match.range(at: 1), in: clean),
           let eRange = Range(match.range(at: 2), in: clean) {
            let sNum = Int(clean[sRange]) ?? 1
            let eNum = Int(clean[eRange]) ?? 1
            let code = String(format: "S%02dE%02d", sNum, eNum)

            var showName = String(clean[..<r.lowerBound]).replacingOccurrences(of: ".", with: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            if showName.isEmpty { showName = L10n.t("media.title.seriesFallback", "剧集") }

            var after = String(clean[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            if let techPattern = Self.techPattern {
                after = techPattern.stringByReplacingMatches(in: after, range: NSRange(after.startIndex..., in: after), withTemplate: "")
                after = after.trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            }

            let sub = after.isEmpty ? L10n.f("media.subtitle.codeWithEpisode", "%1$@ · 第 %2$@ 集", String(describing: code), String(describing: eNum)) : "\(code) · \(after)"
            return Result(mainTitle: showName, subTitle: sub, episodeCode: code)
        }

        // 2. Check for EPxx or Exx pattern (e.g. EP12, E05)
        if let match = Self.epPattern?.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
           let r = Range(match.range, in: clean),
           let eRange = Range(match.range(at: 1), in: clean) {
            let eNum = Int(clean[eRange]) ?? 1
            var showName = String(clean[..<r.lowerBound]).replacingOccurrences(of: ".", with: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            if showName.isEmpty { showName = L10n.t("media.title.seriesFallback", "剧集") }
            return Result(mainTitle: showName, subTitle: L10n.f("media.episode.numbered", "第 %@ 集", String(describing: eNum)), episodeCode: String(format: "E%02d", eNum))
        }

        // 3. Check for Chinese episode pattern (e.g. 第05集, 第5集)
        if let match = Self.chPattern?.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
           let r = Range(match.range, in: clean),
           let eRange = Range(match.range(at: 1), in: clean) {
            let eNum = Int(clean[eRange]) ?? 1
            var showName = String(clean[..<r.lowerBound]).replacingOccurrences(of: ".", with: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            if showName.isEmpty { showName = L10n.t("media.title.seriesFallback", "剧集") }
            return Result(mainTitle: showName, subTitle: L10n.f("media.episode.numbered", "第 %@ 集", String(describing: eNum)), episodeCode: L10n.f("media.episode.compactCode", "第%@集", String(describing: eNum)))
        }

        // 4. Check for Year (Movie pattern, e.g. 2024, 2023)
        if let match = Self.yearPattern?.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
           let r = Range(match.range, in: clean),
           let yRange = Range(match.range(at: 1), in: clean) {
            let year = String(clean[yRange])
            var movieTitle = String(clean[..<r.lowerBound]).replacingOccurrences(of: ".", with: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            if movieTitle.isEmpty { movieTitle = clean }
            return Result(mainTitle: movieTitle, subTitle: L10n.f("media.subtitle.movieOriginal", "%@ · 电影原画", String(describing: year)), episodeCode: nil)
        }

        let formatted = clean.replacingOccurrences(of: ".", with: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
        return Result(mainTitle: formatted.isEmpty ? rawName : formatted, subTitle: L10n.t("media.subtitle.localFile", "本地媒体文件"), episodeCode: nil)
    }
}

public struct DonbyDownloadStatusIndex: Equatable, Sendable {
    public let revision: Int
    public let completedItemIds: Set<String>
    public let inProgressByItemId: [String: Double]
    public let completedCountBySeriesId: [String: Int]
    public let completedCountBySeriesName: [String: Int]

    public static let empty = DonbyDownloadStatusIndex(
        revision: 0,
        completedItemIds: [],
        inProgressByItemId: [:],
        completedCountBySeriesId: [:],
        completedCountBySeriesName: [:]
    )

    public init(
        revision: Int = 0,
        completedItemIds: Set<String>,
        inProgressByItemId: [String: Double],
        completedCountBySeriesId: [String: Int],
        completedCountBySeriesName: [String: Int]
    ) {
        self.revision = revision
        self.completedItemIds = completedItemIds
        self.inProgressByItemId = inProgressByItemId
        self.completedCountBySeriesId = completedCountBySeriesId
        self.completedCountBySeriesName = completedCountBySeriesName
    }

    public func downloadedCount(forSeries item: EmbyItem) -> Int {
        if let byId = completedCountBySeriesId[item.id], byId > 0 {
            return byId
        }
        let lower = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lower.isEmpty, let byName = completedCountBySeriesName[lower], byName > 0 {
            return byName
        }
        return 0
    }

    public func isItemDownloaded(_ item: EmbyItem) -> Bool {
        if item.isSeries {
            return downloadedCount(forSeries: item) > 0
        }
        return completedItemIds.contains(item.id)
    }

    public func badgeText(for item: EmbyItem) -> String? {
        if item.isSeries {
            let cnt = downloadedCount(forSeries: item)
            return cnt > 0 ? L10n.f("download.badge.episodesDownloaded", "已下%@集", String(describing: cnt)) : nil
        }
        if completedItemIds.contains(item.id) {
            return L10n.t("download.badge.downloaded", "已下载")
        }
        if let prog = inProgressByItemId[item.id] {
            return String(format: "%.0f%%", max(0, min(1, prog)) * 100)
        }
        return nil
    }
}
