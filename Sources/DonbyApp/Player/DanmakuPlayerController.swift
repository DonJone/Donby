import SwiftUI
import AppKit
import UniformTypeIdentifiers
import DonbyCore
import DonbyNetwork

// MARK: - Persistent Danmaku Store (Sources + Style)

@MainActor
public final class DanmakuSettingsStore: ObservableObject {
    public static let shared = DanmakuSettingsStore()

    private static let sourcesStorageKey = "donby.danmakuSources.v1"
    private static let styleStorageKey = "donby.danmakuStyle.v1"
    private static let priorityStorageKey = "donby.danmakuPriority.v1"

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var isLoading = false

    @Published public var customSources: [DanmakuSourceConfig] = [] {
        didSet {
            guard !isLoading else { return }
            if let data = try? encoder.encode(customSources) {
                UserDefaults.standard.set(data, forKey: Self.sourcesStorageKey)
            }
        }
    }

    @Published public var style: DanmakuStyleSettings = .default {
        didSet {
            guard !isLoading else { return }
            if let data = try? encoder.encode(style) {
                UserDefaults.standard.set(data, forKey: Self.styleStorageKey)
            }
        }
    }

    /// Platform priority; decode and canonicalisation are owned by DonbyCore.
    @Published public var priority: DanmakuPrioritySettings = .default {
        didSet {
            guard !isLoading else { return }
            if let data = try? encoder.encode(priority) {
                UserDefaults.standard.set(data, forKey: Self.priorityStorageKey)
            }
        }
    }

    private init() {
        isLoading = true
        if let data = UserDefaults.standard.data(forKey: Self.sourcesStorageKey),
           let decoded = try? decoder.decode([DanmakuSourceConfig].self, from: data) {
            self.customSources = decoded
        }
        if let data = UserDefaults.standard.data(forKey: Self.styleStorageKey),
           let decoded = try? decoder.decode(DanmakuStyleSettings.self, from: data) {
            self.style = decoded
        }
        if let data = UserDefaults.standard.data(forKey: Self.priorityStorageKey),
           let decoded = try? decoder.decode(DanmakuPrioritySettings.self, from: data) {
            self.priority = decoded
        }
        isLoading = false
    }

    public func effectiveSources(for server: EmbyServerConfig) -> [DanmakuSourceConfig] {
        DonbyDanmakuSourceRegistry.shared.effectiveSources(for: server, customSources: customSources)
    }

    public func builtInSources(for server: EmbyServerConfig) -> [DanmakuSourceConfig] {
        DonbyDanmakuSourceRegistry.shared.builtInSources(for: server)
    }

    public func upsertSource(_ source: DanmakuSourceConfig) {
        if let idx = customSources.firstIndex(where: { $0.id == source.id }) {
            customSources[idx] = source
        } else {
            customSources.append(source)
        }
    }

    public func deleteSource(id: String) {
        customSources.removeAll { $0.id == id }
    }

    public func moveSource(id: String, direction: Int) {
        guard let idx = customSources.firstIndex(where: { $0.id == id }) else { return }
        let target = idx + direction
        guard target >= 0, target < customSources.count else { return }
        let item = customSources.remove(at: idx)
        customSources.insert(item, at: target)
    }

    public func resetStyle() {
        style = .default
    }

    public func setPriorityMode(_ mode: DanmakuSourcePriorityMode) { priority = priority.withMode(mode) }

    public func movePlatform(_ platform: DanmakuPlatform, direction: Int) {
        priority = priority.moving(platform, direction: direction)
    }

    public func setPlatformEnabled(_ platform: DanmakuPlatform, _ enabled: Bool) {
        priority = priority.settingEnabled(platform, enabled)
    }

    public func resetPriority() { priority = .default }

    public func openSettings(appState: AppState) {
        appState.preferredSettingsTabRaw = SettingsSectionTab.danmaku.rawValue
        appState.selectedTab = .settings
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where !(window is DonbyPlayerWindow) {
            if window.canBecomeMain {
                window.makeKeyAndOrderFront(nil)
                break
            }
        }
    }
}

// MARK: - Per-Player Danmaku Session Controller

@MainActor
public final class DanmakuPlayerController: ObservableObject {
    @Published public var track: DanmakuTrack? = nil
    @Published public var matchedTitle: String = ""
    @Published public var activeSourceName: String = ""
    @Published public var activePlatform: DanmakuPlatform? = nil
    @Published public var isLoading: Bool = false
    @Published public var statusHint: String = ""
    @Published public var timeOffsetSeconds: Double = 0.0
    @Published public var showPickerSheet: Bool = false

    private var lastLoadedKey: String = ""
    private var manualBinding: (seriesKey: String, sourceId: String)?

    public init() {}

    public func availableSources(for server: EmbyServerConfig) -> [DanmakuSourceConfig] {
        DanmakuSettingsStore.shared.effectiveSources(for: server)
    }

    public func loadIfNeeded(
        server: EmbyServerConfig,
        item: EmbyItem,
        mediaSource: MediaSourceInfo,
        isEnabled: Bool,
        hasRenderedFirstFrame: Bool,
        force: Bool = false
    ) async {
        guard isEnabled, hasRenderedFirstFrame else { return }
        let sources = availableSources(for: server)
        let priority = DanmakuSettingsStore.shared.priority
        let sourcesFingerprint = DanmakuPriorityPolicy.sourcesFingerprint(sources)
        let loadKey = "\(item.id)|\(mediaSource.id)|\(sourcesFingerprint)|\(priority.fingerprint)"

        if !force, loadKey == lastLoadedKey, track != nil {
            return
        }

        if sources.isEmpty {
            track = nil
            matchedTitle = ""
            activeSourceName = ""
            statusHint = L10n.t("danmaku.player.status.no_source", "尚未配置可用的弹幕 API 源")
            return
        }

        // Yield briefly after first video frame so danmaku fetch never competes with initial stream buffering
        if !force {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
        }

        isLoading = true
        statusHint = L10n.t("danmaku.player.status.matching", "正在匹配弹幕...")
        defer { isLoading = false }

        if let loaded = await DanmakuClient.shared.autoLoadComments(
            sources: sources,
            item: item,
            mediaSource: mediaSource,
            priority: priority
        ) {
            guard !Task.isCancelled else { return }
            lastLoadedKey = loadKey
            matchedTitle = loaded.matchedTitle
            activeSourceName = loaded.source.name
            activePlatform = loaded.platform
            statusHint = ""
            timeOffsetSeconds = 0.0
            track = DanmakuTrack(
                title: loaded.matchedTitle,
                sourceName: loaded.source.name,
                sourceId: loaded.source.id,
                comments: loaded.comments
            )
        } else {
            guard !Task.isCancelled else { return }
            // lastLoadedKey is left unchanged so a failed load is retried on the next trigger.
            track = nil
            matchedTitle = ""
            activeSourceName = ""
            activePlatform = nil
            statusHint = L10n.t("danmaku.player.status.no_match", "未自动匹配到弹幕，可尝试手动搜索或导入 XML")
        }
    }

    public func applyManualSelection(
        source: DanmakuSourceConfig,
        animeTitle: String,
        episodes: [DanmakuEpisodeOption],
        selectedEpisode: DanmakuEpisodeOption,
        comments: [DanmakuComment],
        item: EmbyItem
    ) {
        let label = [animeTitle, selectedEpisode.episodeTitle]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        matchedTitle = label
        activeSourceName = source.name
        activePlatform = selectedEpisode.platform
        statusHint = ""
        timeOffsetSeconds = 0.0
        track = DanmakuTrack(
            title: label,
            sourceName: source.name,
            sourceId: source.id,
            comments: comments
        )
        let seriesKey = DanmakuClient.seriesBindingKey(for: item)
        if !seriesKey.isEmpty, !episodes.isEmpty {
            manualBinding = (seriesKey, source.id)
            Task {
                await DanmakuClient.shared.rememberManualSeriesMatch(
                    seriesKey: seriesKey,
                    sourceId: source.id,
                    animeTitle: animeTitle,
                    episodes: episodes
                )
            }
        }
    }

    public func importLocalXML(appState: AppState) {
        let panel = NSOpenPanel()
        panel.title = L10n.t("danmaku.player.import.panel_title", "导入本地 XML 弹幕文件")
        panel.allowedContentTypes = [.xml]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url) else {
            appState.showToast(L10n.t("danmaku.player.import.read_failed", "无法读取弹幕文件"), icon: "exclamationmark.triangle")
            return
        }
        let parsed = DanmakuCommentParser.parseBilibiliXML(data)
        guard !parsed.isEmpty else {
            appState.showToast(L10n.t("danmaku.player.import.no_valid_comments", "未在 XML 中解析到有效弹幕"), icon: "exclamationmark.triangle")
            return
        }
        let fileTitle = url.deletingPathExtension().lastPathComponent
        matchedTitle = fileTitle
        activeSourceName = L10n.t("danmaku.player.source.local_xml", "本地 XML")
        activePlatform = nil
        statusHint = ""
        timeOffsetSeconds = 0.0
        track = DanmakuTrack(
            title: fileTitle,
            sourceName: L10n.t("danmaku.player.source.local_xml", "本地 XML"),
            sourceId: "local-xml",
            comments: parsed
        )
        appState.enableDanmaku = true
        appState.showToast(L10n.f("danmaku.player.toast.imported", "已导入 %lld 条本地弹幕", Int(parsed.count)), icon: "text.bubble.fill")
    }

    /// Picker default: the playing track's source, then this series' manual binding; nil means first chip.
    public func pickerDefaultSourceId(for item: EmbyItem) -> String? {
        if let id = track?.sourceId { return id }
        guard let bound = manualBinding, bound.seriesKey == DanmakuClient.seriesBindingKey(for: item) else { return nil }
        return bound.sourceId
    }

    public func adjustTimeOffset(delta: Double) {
        timeOffsetSeconds = (round((timeOffsetSeconds + delta) * 10.0) / 10.0)
    }

    public func resetTimeOffset() {
        timeOffsetSeconds = 0.0
    }
}

// MARK: - Top Bar Danmaku Toggle Pill

public struct PlayerTopDanmakuPill: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var controller: DanmakuPlayerController
    let server: EmbyServerConfig
    @Binding var activeDrawer: PlayerDrawerTab?
    let onInteraction: () -> Void

    public var body: some View {
        let count = controller.track?.comments.count ?? 0
        let hasSources = !controller.availableSources(for: server).isEmpty
        Button {
            if !hasSources && count == 0 {
                withAnimation(.easeInOut(duration: 0.18)) {
                    activeDrawer = (activeDrawer == .danmaku) ? nil : .danmaku
                }
            } else {
                appState.enableDanmaku.toggle()
                appState.showToast(
                    appState.enableDanmaku ? L10n.t("danmaku.player.toast.enabled", "已开启弹幕") : L10n.t("danmaku.player.toast.disabled", "已关闭弹幕"),
                    icon: appState.enableDanmaku ? "text.bubble.fill" : "text.bubble"
                )
            }
            onInteraction()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: appState.enableDanmaku ? "text.bubble.fill" : "text.bubble")
                    .font(.system(size: 11.5, weight: .semibold))
                Text(
                    appState.enableDanmaku && count > 0
                        ? L10n.f("danmaku.player.button.title_with_count", "弹幕 %lld", Int(count))
                        : L10n.t("danmaku.player.button.title", "弹幕")
                )
                .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(appState.enableDanmaku ? .white : .white.opacity(0.72))
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                Capsule()
                    .fill(
                        appState.enableDanmaku
                            ? (appState.isMonochromeTheme
                                ? Color(red: 0.08, green: 0.085, blue: 0.105).opacity(0.84)
                                : appState.accentColor.opacity(0.82))
                            : Color(red: 0.06, green: 0.065, blue: 0.08).opacity(0.72)
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                Color.white.opacity(appState.enableDanmaku ? 0.38 : 0.18),
                                lineWidth: 0.7
                            )
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(hasSources ? L10n.t("danmaku.player.button.help_toggle", "切换弹幕开关（更多设置请在右侧抽屉打开「弹幕」）") : L10n.t("danmaku.player.button.help_configure", "打开弹幕面板配置弹幕 API"))
    }
}

