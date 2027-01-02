import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

// MARK: - Player Right Drawer: Danmaku Panel

public struct DanmakuPlayerDrawerView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var controller: DanmakuPlayerController
    @ObservedObject private var store = DanmakuSettingsStore.shared
    let server: EmbyServerConfig
    let currentItem: EmbyItem
    let currentMediaSource: MediaSourceInfo
    let accentTint: Color

    private var availableSources: [DanmakuSourceConfig] {
        store.effectiveSources(for: server)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 1. Toggle & Source Status Card
            PlayerDrawerGlassCard {
                HStack {
                    Text(L10n.t("danmaku.player.drawer.toggle", "弹幕开关"))
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Toggle("", isOn: $appState.enableDanmaku)
                        .labelsHidden()
                        .toggleStyle(
                            DonbySwitchToggleStyle(
                                isLightMode: false,
                                accentColor: accentTint,
                                accentTextColor: appState.isMonochromeTheme ? .black : .white,
                                compact: true
                            )
                        )
                }

                if controller.isLoading {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(L10n.t("danmaku.player.drawer.matching", "正在从弹幕 API 匹配..."))
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                } else if !controller.matchedTitle.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.f("danmaku.player.drawer.matched_summary", "%1$@（%2$lld 条）", String(describing: controller.matchedTitle), Int(controller.track?.comments.count ?? 0)))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.90))
                            .lineLimit(2)
                        if !controller.activeSourceName.isEmpty {
                            Text(Self.sourceLabel(controller.activeSourceName, controller.activePlatform))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.56))
                        }
                    }
                } else if availableSources.isEmpty {
                    Text(L10n.t("danmaku.player.drawer.no_source_hint", "尚未配置弹幕源，前往设置添加即可使用。"))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.68))
                        .fixedSize(horizontal: false, vertical: true)
                } else if !controller.statusHint.isEmpty {
                    Text(controller.statusHint)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.66))
                }

                HStack(spacing: 6) {
                    drawerActionButton(title: L10n.t("danmaku.player.drawer.manual_match", "手动匹配"), icon: "magnifyingglass") {
                        controller.showPickerSheet = true
                    }
                    .disabled(availableSources.isEmpty)
                    .opacity(availableSources.isEmpty ? 0.45 : 1)

                    drawerActionButton(title: L10n.t("danmaku.player.source.local_xml", "本地 XML"), icon: "doc.badge.plus") {
                        controller.importLocalXML(appState: appState)
                    }
                }

                drawerActionButton(
                    title: availableSources.isEmpty ? L10n.t("danmaku.player.drawer.configure_sources", "配置弹幕源...") : L10n.f("danmaku.player.drawer.manage_sources", "管理弹幕源 (%lld)", Int(availableSources.count)),
                    icon: "slider.horizontal.3"
                ) {
                    store.openSettings(appState: appState)
                }
            }

            // 2. Time Offset Sync Card
            PlayerDrawerGlassCard {
                HStack {
                    Text(L10n.t("danmaku.player.drawer.time_offset", "时间偏移"))
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Text(String(format: "%+.1fs", controller.timeOffsetSeconds))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.82))
                }

                HStack(spacing: 5) {
                    offsetPill("-1s") { controller.adjustTimeOffset(delta: -1.0) }
                    offsetPill("-0.5s") { controller.adjustTimeOffset(delta: -0.5) }
                    offsetPill(L10n.t("player.common.reset", "重置")) { controller.resetTimeOffset() }
                    offsetPill("+0.5s") { controller.adjustTimeOffset(delta: 0.5) }
                    offsetPill("+1s") { controller.adjustTimeOffset(delta: 1.0) }
                }
            }

            // 3. Appearance & Density Card
            PlayerDrawerGlassCard {
                HStack {
                    Text(L10n.t("danmaku.player.drawer.display_style", "显示样式"))
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    if !store.style.isDefault {
                        Button(L10n.t("player.common.restore_defaults", "恢复默认")) {
                            store.resetStyle()
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .buttonStyle(.plain)
                    }
                }

                // Font family
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.t("danmaku.player.drawer.font", "字体"))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.66))
                    PlayerDrawerSegmentedPill(
                        options: DanmakuFontFamily.allCases,
                        selection: store.style.fontFamily,
                        title: { $0.title },
                        onSelect: { store.style.fontFamily = $0 }
                    )
                }

                // Display area
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.t("danmaku.player.drawer.display_area", "显示区域"))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.66))
                    PlayerDrawerSegmentedPill(
                        options: DanmakuDisplayArea.allCases,
                        selection: store.style.displayArea,
                        title: { $0.title },
                        onSelect: { store.style.displayArea = $0 }
                    )
                }

                sliderRow(
                    title: L10n.t("danmaku.player.drawer.font_size", "字号"),
                    valueText: "\(Int(store.style.fontSize)) pt",
                    value: $store.style.fontSize,
                    range: 14...34,
                    step: 1
                )

                sliderRow(
                    title: L10n.t("danmaku.player.drawer.opacity", "不透明度"),
                    valueText: "\(Int(round(store.style.opacity * 100)))%",
                    value: $store.style.opacity,
                    range: 0.25...1.0,
                    step: 0.05
                )

                sliderRow(
                    title: L10n.t("danmaku.player.drawer.scroll_speed", "滚动速度"),
                    valueText: String(format: "%.1fx", store.style.speed),
                    value: $store.style.speed,
                    range: DanmakuStyleSettings.minSpeed...DanmakuStyleSettings.maxSpeed,
                    step: 0.1
                )

                sliderRow(
                    title: L10n.t("danmaku.player.drawer.stroke", "外描边"),
                    valueText: store.style.strokeStrength < 0.05 ? L10n.t("player.common.off", "关闭") : String(format: "%.1fx", store.style.strokeStrength),
                    value: $store.style.strokeStrength,
                    range: 0.0...2.0,
                    step: 0.1
                )

                HStack(spacing: 8) {
                    compactFilterChip(L10n.t("danmaku.player.filter.top", "顶部"), isOn: $store.style.showTop)
                    compactFilterChip(L10n.t("danmaku.player.filter.bottom", "底部"), isOn: $store.style.showBottom)
                    compactFilterChip(L10n.t("danmaku.player.filter.color", "彩色"), isOn: $store.style.showColor)
                }
            }
        }
    }

    private func drawerActionButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                PlayerDrawerRowBackground(
                    isSelected: false,
                    isMonochromeTheme: appState.isMonochromeTheme,
                    accentColor: appState.accentColor
                )
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func offsetPill(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.90))
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(Capsule(style: .continuous).fill(Color.white.opacity(0.10)))
                .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.68))
                Spacer()
                Text(valueText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.86))
            }
            DonbySlider(
                value: value,
                in: range,
                step: step,
                isLightMode: false,
                accentColor: accentTint
            )
        }
    }

    private func compactFilterChip(_ title: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isOn.wrappedValue ? (appState.isMonochromeTheme ? .black : .white) : .white.opacity(0.62))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5.5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isOn.wrappedValue ? accentTint.opacity(appState.isMonochromeTheme ? 0.92 : 0.80) : Color.white.opacity(0.08))
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Manual Danmaku Picker Sheet (Multi-Source)

public struct DanmakuPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    public let sources: [DanmakuSourceConfig]
    public let initialKeyword: String
    public let onSelectEpisode: (DanmakuSourceConfig, String, [DanmakuEpisodeOption], DanmakuEpisodeOption, [DanmakuComment]) -> Void

    @State private var selectedSourceId: String
    @State private var keyword: String
    @State private var animes: [DanmakuAnimeMatch] = []
    @State private var selectedAnime: DanmakuAnimeMatch? = nil
    @State private var episodes: [DanmakuEpisodeOption] = []
    @State private var isSearching: Bool = false
    @State private var loadingEpisodeId: Int? = nil
    @State private var errorMessage: String? = nil

    public init(
        sources: [DanmakuSourceConfig],
        initialKeyword: String,
        initialSourceId: String? = nil,
        onSelectEpisode: @escaping (DanmakuSourceConfig, String, [DanmakuEpisodeOption], DanmakuEpisodeOption, [DanmakuComment]) -> Void
    ) {
        self.sources = sources
        self.initialKeyword = initialKeyword
        self.onSelectEpisode = onSelectEpisode
        self._selectedSourceId = State(initialValue: sources.first(where: { $0.id == initialSourceId })?.id ?? sources.first?.id ?? "")
        self._keyword = State(initialValue: initialKeyword)
    }

    private var activeSource: DanmakuSourceConfig? {
        sources.first(where: { $0.id == selectedSourceId }) ?? sources.first
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.t("danmaku.player.search.title", "手动匹配弹幕"))
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.white.opacity(0.10)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
            }

            if sources.count > 1 {
                HStack(spacing: 8) {
                    Text(L10n.t("danmaku.player.search.source", "弹幕源"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(sources) { src in
                                let isSel = src.id == activeSource?.id
                                Button {
                                    selectedSourceId = src.id
                                    Task { await runSearch() }
                                } label: {
                                    Text(src.name)
                                        .font(.system(size: 11.5, weight: isSel ? .semibold : .regular))
                                        .foregroundStyle(isSel ? .black : .white.opacity(0.85))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Capsule().fill(isSel ? Color.white : Color.white.opacity(0.10)))
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField(L10n.t("danmaku.player.search.placeholder", "输入片名或番剧名搜索"), text: $keyword)
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    .donbyFlatTextField(isLight: false)
                    .onSubmit { Task { await runSearch() } }
                Button {
                    Task { await runSearch() }
                } label: {
                    Text(L10n.t("danmaku.player.search.button", "搜索"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color.white)
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSearching || activeSource == nil)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.f("danmaku.player.search.animes_header", "剧目 (%lld)", Int(animes.count)))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(animes) { anime in
                                let isSel = selectedAnime?.animeId == anime.animeId
                                Button {
                                    selectedAnime = anime
                                } label: {
                                    HStack {
                                        Text(anime.animeTitle)
                                            .font(.system(size: 12, weight: isSel ? .semibold : .regular))
                                            .foregroundStyle(.white)
                                            .lineLimit(2)
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(RoundedRectangle(cornerRadius: 7).fill(isSel ? Color.white.opacity(0.18) : Color.white.opacity(0.05)))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(height: 250)
                }
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.f("danmaku.player.search.episodes_header", "分集 (%lld)", Int(episodes.count)))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(episodes) { ep in
                                Button {
                                    Task { await pickEpisode(ep) }
                                } label: {
                                    HStack {
                                        Text(ep.episodeTitle)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white)
                                            .lineLimit(2)
                                        Spacer()
                                        if loadingEpisodeId == ep.episodeId {
                                            ProgressView().controlSize(.mini)
                                        }
                                    }
                                    .padding(8)
                                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(loadingEpisodeId != nil)
                            }
                        }
                    }
                    .frame(height: 250)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(20)
        .frame(width: 580)
        .background(Color(red: 0.09, green: 0.095, blue: 0.115))
        .preferredColorScheme(.dark)
        .task {
            if !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await runSearch()
            }
        }
        .task(id: "\(selectedSourceId)|\(selectedAnime?.animeId ?? 0)") {
            guard let animeId = selectedAnime?.animeId, let source = activeSource else {
                episodes = []
                return
            }
            await loadEpisodes(source: source, animeId: animeId)
        }
    }

    private func runSearch() async {
        guard let source = activeSource else { return }
        isSearching = true
        errorMessage = nil
        defer { isSearching = false }
        do {
            let found = try await DanmakuClient.shared.searchAnime(source: source, keyword: keyword)
            guard !Task.isCancelled else { return }
            animes = found
            selectedAnime = found.first
            if found.isEmpty {
                episodes = []
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadEpisodes(source: DanmakuSourceConfig, animeId: Int) async {
        errorMessage = nil
        do {
            let fetched = try await DanmakuClient.shared.fetchBangumiEpisodes(source: source, animeId: animeId)
            guard !Task.isCancelled else { return }
            episodes = fetched
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func pickEpisode(_ ep: DanmakuEpisodeOption) async {
        guard let source = activeSource else { return }
        loadingEpisodeId = ep.episodeId
        errorMessage = nil
        defer { loadingEpisodeId = nil }
        do {
            let list = try await DanmakuClient.shared.fetchComments(source: source, commentId: ep.episodeId)
            onSelectEpisode(source, selectedAnime?.animeTitle ?? keyword, episodes, ep, list)
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

extension DanmakuPlayerDrawerView {
    /// Source name plus the episode-level platform when it is a named one (not .other or unknown).
    static func sourceLabel(_ sourceName: String, _ platform: DanmakuPlatform?) -> String {
        guard let platform, platform != .other else { return L10n.f("danmaku.player.source.label", "来源：%@", String(describing: sourceName)) }
        return L10n.f("danmaku.player.source.label_with_platform", "来源：%1$@ · %2$@", String(describing: sourceName), String(describing: platform.displayName))
    }
}
