import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

// MARK: - Settings View (Preferences)
public enum SettingsSectionTab: String, CaseIterable, Identifiable {
    case general = "基础设置"
    case player = "播放"
    case danmaku = "弹幕"
    case network = "网络与缓存"
    case trakt = "Trakt"
    case logs = "运行日志"
    case about = "关于"

    public var id: String { rawValue }
    public var localizedTitle: String { L10n.t("settings.tab.\(self)", rawValue) }

    public var icon: String {
        switch self {
        case .general: "gearshape.fill"
        case .player: "play.circle.fill"
        case .danmaku: "text.bubble.fill"
        case .network: "network"
        case .trakt: "arrow.triangle.2.circlepath"
        case .logs: "terminal.fill"
        case .about: "info.circle.fill"
        }
    }
}

public struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var updater = AppUpdateManager.shared
    @State private var currentTab: SettingsSectionTab = .general
    @State private var unpinnedCacheBytes: Int64 = 0
    @State private var pinnedDownloadBytes: Int64 = 0
    @State private var hasLoadedCacheUsage: Bool = false
    @State private var isClearingCache: Bool = false
    @State private var cacheRefreshToken: Int = 0
    @State private var imageCacheBytes: Int64 = 0
    @State private var metadataCacheBytes: Int64 = 0
    @State private var hasLoadedImageCacheUsage: Bool = false
    @State private var isClearingImageCache: Bool = false
    @State private var imageCacheRefreshToken: Int = 0
    private static let cacheByteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter(); f.countStyle = .file; return f
    }()
    public init() {}

    public var body: some View {
        HStack(spacing: 0) {
            // Settings Sidebar Tabs
            VStack(alignment: .leading, spacing: 4) {
                if appState.isSidebarCollapsed {
                    HStack(spacing: 0) {
                        Spacer()
                        Button {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                appState.isSidebarCollapsed = false
                            }
                        } label: {
                            DonbyToolbarCircleView(systemName: "sidebar.left")
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .padding(.trailing, 12)
                        .padding(.top, appState.isWindowFullScreen ? 4 : 8)
                    }
                    .frame(height: appState.isWindowFullScreen ? 46 : 52)
                }

                Text(L10n.t("settings.label.001", "偏好设置"))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    .padding(.horizontal, 16)
                    .padding(.top, appState.isSidebarCollapsed ? 6 : 24)
                    .padding(.bottom, 12)

                ForEach(SettingsSectionTab.allCases) { tab in
                    let isSel = (currentTab == tab)
                    SettingsTabRowButton(
                        tab: tab,
                        isSelected: isSel,
                        showBadgeDot: tab == .about && updater.availableRelease != nil
                    ) {
                        currentTab = tab
                        appState.preferredSettingsTabRaw = tab.rawValue
                    }
                }

                Spacer()
            }
            .frame(width: 190)
            .background(DonbyGlassPalette.sidebar(isLight: appState.isLightMode))

            Rectangle()
                .fill(DonbyGlassPalette.separator(isLight: appState.isLightMode))
                .frame(width: 1)

            // Content Area
            if currentTab == .logs {
                LogViewerSheet(isModal: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        switch currentTab {
                        case .general: generalSettingsTab
                        case .player: playerSettingsTab
                        case .danmaku: DanmakuSettingsView()
                        case .network: networkSettingsTab
                        case .trakt: TraktSettingsView()
                        case .logs: EmptyView()
                        case .about: aboutSettingsTab
                        }
                    }
                    .padding(32)
                    .frame(maxWidth: 680, alignment: .leading)
                    .toggleStyle(
                        DonbyCheckboxToggleStyle(
                            isLightMode: appState.isLightMode,
                            accentColor: appState.accentColor,
                            accentTextColor: appState.accentTextColor
                        )
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DonbyGlassPalette.canvas(isLight: appState.isLightMode))
            }
        }
        .onAppear {
            if let matched = SettingsSectionTab(rawValue: appState.preferredSettingsTabRaw) {
                currentTab = matched
            }
        }
        .donbyOnChange(of: appState.preferredSettingsTabRaw) { newRaw in
            if let matched = SettingsSectionTab(rawValue: newRaw), currentTab != matched {
                currentTab = matched
            }
        }
    }

    // 1. 基础设置
    private var generalSettingsTab: some View {
        VStack(alignment: .leading, spacing: 24) {
            settingsHeader(title: L10n.t("settings.title.003", "基础设置"), subtitle: L10n.t("settings.subtitle.002", "启动页面、外观主题与界面显示"))
            settingsCard(spacing: 14) { DonbyInterfaceLanguageRow() }

            // 启动页面
            settingsCard(spacing: 14) {
                Text(L10n.t("settings.label.004", "启动页面"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

                HStack {
                    Text(L10n.t("settings.label.005", "默认打开"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbyGlassMenuPicker(
                        options: ["servers", "files", "iptv", "records"],
                        selection: $appState.defaultStartupModule,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        width: 220
                    ) { mod in
                        switch mod {
                        case "servers": return L10n.t("settings.text.006", "服务器 (Emby / Jellyfin)")
                        case "files": return L10n.t("settings.text.007", "本地文件")
                        case "iptv": return L10n.t("settings.text.008", "IPTV 直播")
                        case "records": return L10n.t("settings.text.009", "观看记录")
                        default: return mod
                        }
                    }
                }

                if appState.defaultStartupModule == "servers" {
                    Divider().opacity(0.12)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.t("settings.label.010", "默认服务器"))
                                .font(.system(size: 13))
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            Text(L10n.t("settings.label.011", "启动后直接打开选定服务器媒体库"))
                                .font(.system(size: 11))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        }
                        Spacer()
                        DonbyGlassMenuPicker(
                            options: [""] + appState.servers.map { $0.id.uuidString },
                            selection: $appState.defaultStartupServerId,
                            isLightMode: appState.isLightMode,
                            accentColor: appState.accentColor,
                            width: 220
                        ) { idStr in
                            if idStr.isEmpty { return L10n.t("settings.text.012", "服务器列表") }
                            guard let srv = appState.servers.first(where: { $0.id.uuidString == idStr }) else { return L10n.t("settings.text.012", "服务器列表") }
                            return srv.name.isEmpty ? L10n.t("settings.text.013", "未命名服务器") : srv.name
                        }
                    }
                }

                Divider().opacity(0.12)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("settings.label.014", "默认文件夹"))
                            .font(.system(size: 13))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Text(L10n.t("settings.label.015", "进入「文件」页面时默认打开的目录"))
                            .font(.system(size: 11))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    }
                    Spacer()
                    DonbyGlassMenuPicker(
                        options: [""] + appState.localFolders.map { $0.id.uuidString },
                        selection: $appState.defaultFilesFolderId,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        width: 220
                    ) { idStr in
                        if idStr.isEmpty { return L10n.t("settings.text.016", "全部文件夹") }
                        return appState.localFolders.first(where: { $0.id.uuidString == idStr })?.name ?? L10n.t("settings.text.016", "全部文件夹")
                    }
                }
            }

            // Appearance Mode (Light / Dark / Auto)
            settingsCard(spacing: 12) {
                Text(L10n.t("settings.label.017", "外观模式"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

                DonbySegmentedControl(
                    options: AppAppearanceMode.allCases,
                    selection: Binding(
                        get: { appState.appearanceMode },
                        set: { appState.appearanceMode = $0 }
                    ),
                    isLightMode: appState.isLightMode,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    fontSize: 12.5,
                    horizontalPadding: 14,
                    verticalPadding: 6,
                    expandsEqually: true,
                    title: { $0.title }
                )
                .frame(maxWidth: 360, alignment: .leading)
            }

            // Theme Accent Color
            settingsCard(spacing: 12) {
                Text(L10n.t("settings.label.018", "主题强调色"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 10)], spacing: 10) {
                    ForEach(AppThemeColor.allCases) { theme in
                        let isSel = (appState.themeColorRaw == theme.rawValue)
                        let col: Color = {
                            if theme == .monochrome {
                                return appState.isLightMode ? Color(white: 0.15) : Color(white: 0.90)
                            }
                            let rgb = ThemeColorPalette.color(for: theme)
                            return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
                        }()

                        Button {
                            appState.themeColorRaw = theme.rawValue
                        } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    Circle().fill(col).frame(width: 32, height: 32)
                                    if isSel {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 13, weight: .bold))
                                            .foregroundStyle(theme == .monochrome && !appState.isLightMode ? .black : .white)
                                    }
                                }
                                Text(theme.title)
                                    .font(.system(size: 11.5, weight: isSel ? .bold : .regular))
                                    .foregroundStyle(isSel ? DonbyGlassPalette.primaryText(isLight: appState.isLightMode) : DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(isSel ? (appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.08)) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Sidebar and Glass
            settingsCard(spacing: 16) {
                Text(L10n.t("settings.label.019", "界面与显示"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

                Toggle(L10n.t("settings.toggle.020", "默认折叠侧边栏"), isOn: $appState.defaultSidebarCollapsed)
                Toggle(L10n.t("settings.toggle.021", "界面透明材质"), isOn: $appState.displayAeroGlass)
                Toggle(L10n.t("settings.toggle.022", "卡片显示评分"), isOn: $appState.showRatingBadge)
                Toggle(L10n.t("settings.toggle.023", "显示媒体规格统计"), isOn: $appState.displayMediaStatistics)
            }

            DonbyExtensionSettingsCard()
        }
    }

    // 2. 播放
    private var playerSettingsTab: some View {
        VStack(alignment: .leading, spacing: 24) {
            settingsHeader(title: L10n.t("common.play", "播放"), subtitle: L10n.t("settings.subtitle.024", "解码、控制栏、片头片尾与字幕偏好"))

            settingsCard(spacing: 16) {
                Toggle(L10n.t("settings.toggle.025", "使用硬件解码"), isOn: $appState.enableHardwareDecode)
                Text(L10n.t("settings.label.026", "通过 VideoToolbox 硬件加速解码 HEVC / H.264 视频"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                Divider().opacity(appState.isLightMode ? 0.30 : 0.12)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(L10n.t("settings.label.027", "默认优先版本选择"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Spacer()
                        DonbySegmentedControl(
                            options: PreferredVersionPreset.allCases,
                            selection: Binding(
                                get: { appState.preferredVersionPreset },
                                set: { appState.preferredVersionPreset = $0 }
                            ),
                            isLightMode: appState.isLightMode,
                            accentColor: appState.accentColor,
                            accentTextColor: appState.accentTextColor,
                            fontSize: 11.5,
                            horizontalPadding: 10,
                            verticalPadding: 5,
                            title: { $0.title }
                        )
                    }
                    Text(appState.preferredVersionPreset.subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }

                Divider().opacity(appState.isLightMode ? 0.30 : 0.12)

                HStack {
                    Text(L10n.t("settings.label.028", "控制栏显示样式"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbySegmentedControl(
                        options: [ControlBarPositionStyle.float, ControlBarPositionStyle.bottom],
                        selection: Binding(
                            get: { appState.controlBarStyle },
                            set: { appState.controlBarStyleRaw = $0.rawValue }
                        ),
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor,
                        fontSize: 11.5,
                        horizontalPadding: 10,
                        verticalPadding: 5,
                        title: { $0 == .float ? L10n.t("settings.text.030", "悬浮胶囊栏") : L10n.t("settings.text.029", "通栏底部栏") }
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Toggle(L10n.t("settings.toggle.031", "播放页面显示剩余时长"), isOn: $appState.showRemainingTime)
                    Text(L10n.t("settings.label.032", "用剩余时长替代总时长显示")).font(.system(size: 11.5)).foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }

                HStack {
                    Text(L10n.t("settings.label.033", "默认播放倍速"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbyGlassMenuPicker(
                        options: [0.5, 0.75, 1.0, 1.25, 1.5, 2.0],
                        selection: $appState.defaultPlaySpeed,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        width: 100
                    ) { String(format: "%.2gx", $0) }
                }

                Divider().opacity(appState.isLightMode ? 0.30 : 0.12)

                HStack {
                    Text(L10n.t("settings.label.034", "跳过片头秒数"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    Stepper(L10n.f("settings.text.035", "%@ 秒", "\(appState.opSeconds)"), value: $appState.opSeconds, in: 0...300, step: 5)
                }

                HStack {
                    Text(L10n.t("settings.label.036", "跳过片尾秒数"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    Stepper(L10n.f("settings.text.035", "%@ 秒", "\(appState.edSeconds)"), value: $appState.edSeconds, in: 0...300, step: 5)
                }

                Toggle(L10n.t("settings.toggle.037", "自动跳过片头片尾"), isOn: $appState.autoSkipIntroOutro)
                Toggle(L10n.t("settings.toggle.038", "片尾自动播放下一集"), isOn: $appState.autoNextEpisode)
            }

            settingsCard(spacing: 14) {
                Text(L10n.t("settings.label.039", "字幕偏好"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))

                HStack {
                    Text(L10n.t("settings.label.040", "简繁转换"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbySegmentedControl(
                        options: SubtitleTextTransform.allCases,
                        selection: $appState.subtitleStyle.transform,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor,
                        fontSize: 11.5,
                        horizontalPadding: 11,
                        verticalPadding: 5,
                        title: { $0.title }
                    )
                }

                HStack {
                    Text(L10n.t("settings.label.041", "HDR 字幕亮度"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbyGlassMenuPicker(
                        options: SubtitleHDRPeakNits.allCases,
                        selection: $appState.subtitleStyle.hdrPeakNits,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        width: 170
                    ) { $0.title }
                }

                HStack(spacing: 12) {
                    Text(String(format: L10n.t("settings.text.042", "字幕缩放 %.2fx"), appState.subtitleStyle.scale))
                        .font(.system(size: 13))
                        .frame(width: 118, alignment: .leading)
                    DonbySlider(
                        value: $appState.subtitleStyle.scale,
                        in: 0.6...1.8,
                        step: 0.05,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor
                    )
                }

                HStack(spacing: 12) {
                    Text(L10n.f("settings.label.043", "垂直位置 %@%%", "\(Int(appState.subtitleStyle.verticalPositionPercent))"))
                        .font(.system(size: 13))
                        .frame(width: 118, alignment: .leading)
                    DonbySlider(
                        value: $appState.subtitleStyle.verticalPositionPercent,
                        in: 60...100,
                        step: 1,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor
                    )
                }

                Toggle(L10n.t("settings.toggle.044", "覆盖 ASS 默认样式"), isOn: $appState.subtitleStyle.overrideASSStyle)
                Toggle(L10n.t("settings.toggle.045", "控制栏显示时上移字幕"), isOn: $appState.subtitleStyle.antiOcclusionEnabled)
                Toggle(L10n.t("settings.toggle.046", "记忆剧集字幕选择"), isOn: $appState.rememberSubtitleSelection)
            }

            WatchPartySettingsSection()
        }
    }

    // 3. 网络与缓存
    private var networkSettingsTab: some View {
        VStack(alignment: .leading, spacing: 24) {
            settingsHeader(title: L10n.t("settings.title.048", "网络与缓存"), subtitle: L10n.t("settings.subtitle.047", "线路同步、并发缓冲与缓存管理"))

            settingsCard(spacing: 16) {
                Toggle(L10n.t("settings.toggle.049", "自动同步服务器线路"), isOn: $appState.autoSyncDomains)
                Text(L10n.t("settings.label.050", "连接时获取服务端扩展线路列表"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                Divider().opacity(appState.isLightMode ? 0.30 : 0.12)

                Toggle(L10n.t("settings.toggle.051", "缓存 302 重定向地址"), isOn: $appState.enable302Cache)
                Text(L10n.t("settings.label.052", "记住重定向后的媒体节点地址，减少重复跳转耗时"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                Divider().opacity(appState.isLightMode ? 0.30 : 0.12)

                Toggle(L10n.t("settings.toggle.053", "多线程并发加载 (Turbo)"), isOn: $appState.turboEnabled)
                Text(L10n.t("settings.label.054", "分段并发拉取媒体数据，受服务器账户并发配额限制"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                HStack {
                    Text(L10n.t("settings.label.055", "单流最大并发数"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    Stepper(L10n.f("settings.text.056", "%@ 线程", "\(appState.turboConnectionBudget)"), value: $appState.turboConnectionBudget, in: 1...8, step: 1)
                }

                HStack {
                    Text(L10n.t("settings.label.057", "内存分片缓存"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbyGlassMenuPicker(
                        options: [250, 500, 1024],
                        selection: $appState.turboMemoryCacheMB,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        width: 150
                    ) { mb in
                        mb == 500 ? L10n.t("settings.text.058", "500 MB (推荐)") : "\(mb) MB"
                    }
                }

                HStack {
                    Text(L10n.t("settings.label.059", "磁盘临时缓存上限"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbyGlassMenuPicker(
                        options: [512, 2048, 4096, 8192],
                        selection: $appState.turboDiskCacheMB,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        width: 185
                    ) { mb in
                        switch mb {
                        case 512: return "512 MB"
                        case 2048: return L10n.t("settings.text.060", "2048 MB (2 GB · 推荐)")
                        case 4096: return "4096 MB (4 GB)"
                        case 8192: return "8192 MB (8 GB)"
                        default: return "\(mb) MB"
                        }
                    }
                    .onChange(of: appState.turboDiskCacheMB) { newLimitMB in
                        let bytes = Int64(max(128, newLimitMB)) * 1024 * 1024
                        DonbyTurboCacheEngine.shared.setDiskBudget(maxDiskBytes: bytes, sweepNow: true)
                        Task {
                            try? await Task.sleep(nanoseconds: 400_000_000)
                            cacheRefreshToken &+= 1
                        }
                    }
                }

                Toggle(L10n.t("settings.toggle.061", "进入详情页自动预加载"), isOn: $appState.detailPreloadEnabled)
                Text(L10n.t("settings.label.062", "打开详情页时按当前播放按钮的起播位置（续播进度或自动跳过片头落点）在后台预读码流，点击播放更快起播（开启后将消耗对应流量）"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                HStack {
                    Text(L10n.t("settings.label.063", "详情页预加载时长"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbyGlassMenuPicker(
                        options: [15, 30, 60, 300],
                        selection: $appState.detailPreloadSeconds,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        width: 150
                    ) { sec in
                        switch sec {
                        case 15: return L10n.t("settings.text.064", "15 秒 (默认)")
                        case 300: return L10n.t("settings.text.065", "5 分钟")
                        default: return L10n.f("settings.text.035", "%@ 秒", "\(sec)")
                        }
                    }
                    .disabled(!appState.detailPreloadEnabled)
                }
                .padding(.leading, 22)
                .opacity(appState.detailPreloadEnabled ? 1.0 : 0.55)

                Toggle(L10n.t("settings.toggle.066", "完整缓存后自动归档到离线库"), isOn: $appState.autoSaveFullCacheToOffline)
                Text(L10n.t("settings.label.067", "单集或影片缓存至 100% 时保存至 ~/Movies/Donby（需账户允许下载）"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                VStack(alignment: .leading, spacing: 4) {
                    Toggle(L10n.t("settings.toggle.068", "播放结束后清理自动归档"), isOn: $appState.autoDeleteAutoArchivedAfterPlayback)
                        .disabled(!appState.autoSaveFullCacheToOffline)
                    Text(L10n.t("settings.label.069", "仅清理自动归档文件及关联字幕，保留手动下载的内容"))
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
                .padding(.leading, 22)
                .opacity(appState.autoSaveFullCacheToOffline ? 1.0 : 0.55)

                HStack {
                    Group {
                        if hasLoadedCacheUsage {
                            let unpinnedText = Self.cacheByteFormatter.string(fromByteCount: max(0, unpinnedCacheBytes))
                            let pinnedText = Self.cacheByteFormatter.string(fromByteCount: max(0, pinnedDownloadBytes))
                            Text(L10n.f("settings.label.070", "临时缓存：%1$@ · 离线文件：%2$@", "\(unpinnedText)", "\(pinnedText)"))
                        } else {
                            Text(L10n.t("settings.label.071", "临时缓存：计算中... · 离线文件：计算中..."))
                        }
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    Spacer()
                    Button {
                        guard !isClearingCache else { return }
                        isClearingCache = true
                        Task {
                            await DonbyTurboCacheEngine.shared.clearAllUnpinnedCacheAsync()
                            isClearingCache = false
                            cacheRefreshToken &+= 1
                            appState.showToast(L10n.t("settings.toast.072", "已清理临时缓存"), icon: "checkmark.circle.fill")
                        }
                    } label: {
                        Text(L10n.t("settings.label.073", "清理临时缓存"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(minHeight: 24)
                            .donbyLiquidGlassCapsule()
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isClearingCache)
                }
                .task(id: cacheRefreshToken) {
                    let usage = await DonbyTurboCacheEngine.shared.calculateDiskUsageAsync()
                    guard !Task.isCancelled else { return }
                    unpinnedCacheBytes = usage.unpinnedCacheBytes
                    pinnedDownloadBytes = usage.pinnedDownloadBytes
                    hasLoadedCacheUsage = true
                }

                Divider().opacity(appState.isLightMode ? 0.30 : 0.12)

                HStack {
                    Text(L10n.t("settings.label.074", "解码预读缓冲"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbyGlassMenuPicker(
                        options: [128, 256, 512, 1024],
                        selection: $appState.cachePoolSizeMB,
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        width: 150
                    ) { mb in
                        mb == 256 ? L10n.t("settings.text.075", "256 MB (推荐)") : "\(mb) MB"
                    }
                }
                Text(L10n.t("settings.label.076", "播放期间的前向码流预读内存大小"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }

            settingsCard(spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("settings.label.077", "图片与元数据缓存"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text(L10n.t("settings.label.078", "缓存海报、剧照、主页快照与多平台评分，加速多服务器切换与主页秒开"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }

                HStack {
                    Text(L10n.t("settings.label.079", "图片与元数据缓存上限")).font(.system(size: 13)).foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Spacer()
                    DonbyGlassMenuPicker(options: [256, 512, 1024, 2048, 4096, 8192, 0], selection: $appState.imageMetadataCacheLimitMB, isLightMode: appState.isLightMode, accentColor: appState.accentColor, width: 170) { mb in
                        switch mb {
                        case 256: return "256 MB"
                        case 512: return "512 MB"
                        case 1024: return L10n.t("settings.text.080", "1 GB (推荐)")
                        case 2048: return "2 GB"
                        case 4096: return "4 GB"
                        case 8192: return "8 GB"
                        case 0: return L10n.t("settings.text.081", "无限制")
                        default: return "\(mb) MB"
                        }
                    }
                }
                HStack {
                    Group {
                        if hasLoadedImageCacheUsage {
                            let imgText = Self.cacheByteFormatter.string(fromByteCount: max(0, imageCacheBytes))
                            let metaText = Self.cacheByteFormatter.string(fromByteCount: max(0, metadataCacheBytes))
                            let totalText = Self.cacheByteFormatter.string(fromByteCount: max(0, imageCacheBytes + metadataCacheBytes))
                            Text(L10n.f("settings.label.082", "图片缓存：%1$@ · 元数据缓存：%2$@（共 %3$@）", "\(imgText)", "\(metaText)", "\(totalText)"))
                        } else {
                            Text(L10n.t("settings.label.083", "图片与元数据缓存：计算中..."))
                        }
                    }
                    .font(.system(size: 11.5)).foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                    Spacer()
                    Button {
                        guard !isClearingImageCache else { return }
                        isClearingImageCache = true
                        Task {
                            await ImageMetadataCacheCoordinator.shared.clearAllAsync()
                            isClearingImageCache = false
                            imageCacheRefreshToken &+= 1
                            appState.showToast(L10n.t("settings.toast.084", "已清理图片与元数据缓存"), icon: "checkmark.circle.fill")
                        }
                    } label: {
                        Text(L10n.t("settings.label.085", "清理图片与元数据缓存"))
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 24).donbyLiquidGlassCapsule().contentShape(Capsule())
                    }
                    .buttonStyle(.plain).disabled(isClearingImageCache)
                }
                .task(id: imageCacheRefreshToken) {
                    let usage = await ImageMetadataCacheCoordinator.shared.measureUsageAsync()
                    guard !Task.isCancelled else { return }
                    imageCacheBytes = usage.imageBytes; metadataCacheBytes = usage.metadataBytes; hasLoadedImageCacheUsage = true
                }
                .onChange(of: appState.imageMetadataCacheLimitMB) { newLimit in
                    Task {
                        await ImageMetadataCacheCoordinator.shared.enforceDiskLimitMBAsync(newLimit)
                        imageCacheRefreshToken &+= 1
                    }
                }
            }
        }
    }

    /// Unified full-width Settings card container so every card across all tabs shares identical width and styling.
    private func settingsCard<Content: View>(alignment: HorizontalAlignment = .leading, spacing: CGFloat = 14, padding: CGFloat = 18, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: alignment, spacing: spacing) { content() }
            .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading)
            .padding(padding)
            .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6))
    }

    func settingsHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 18, weight: .bold)).foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
            Text(subtitle).font(.system(size: 12)).foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
        }
    }
}

private struct SettingsTabRowButton: View {
    @EnvironmentObject var appState: AppState
    let tab: SettingsSectionTab
    let isSelected: Bool
    var showBadgeDot: Bool = false
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: tab.icon).font(.system(size: 14)).frame(width: 20)
                    .foregroundStyle(isSelected ? appState.accentTextColor : (isHovered ? DonbyGlassPalette.primaryText(isLight: appState.isLightMode) : DonbyGlassPalette.secondaryText(isLight: appState.isLightMode)))
                Text(tab.localizedTitle).font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? appState.accentTextColor : DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Spacer()
                if showBadgeDot { Circle().fill(isSelected ? appState.accentTextColor : appState.accentColor).frame(width: 6, height: 6) }
            }
            .padding(.horizontal, 14).frame(height: 34)
            .background(Group {
                if isSelected { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(appState.accentColor) }
                else if isHovered { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.07)) }
                else { Color.clear }
            })
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain).padding(.horizontal, 10).onHover { isHovered = $0 }
    }
}
