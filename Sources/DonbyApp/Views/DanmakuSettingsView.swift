import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

/// Settings tab for universal DandanPlay v2 danmaku API sources (Emby, Jellyfin, UHDNow, local media)
/// and real-time CoreText danmaku style configuration.
public struct DanmakuSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var store = DanmakuSettingsStore.shared

    @State private var editingSource: DanmakuSourceConfig? = nil
    @State private var isCreatingSource: Bool = false
    @State private var testResultsById: [String: DanmakuConnectionTestResult] = [:]
    @State private var testingSourceIds: Set<String> = []

    public init() {}

    private var subtleFill: Color {
        appState.isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.06)
    }

    private var detectedBuiltInSources: [(serverName: String, source: DanmakuSourceConfig)] {
        appState.servers.compactMap { srv in
            guard let builtIn = store.builtInSources(for: srv).first else { return nil }
            return (srv.name, builtIn)
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text("弹幕")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text("管理弹幕源与显示样式")
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }

            generalToggleCard
            apiSourcesCard
            styleCard
        }
        .sheet(isPresented: $isCreatingSource) {
            DanmakuSourceEditorSheet(
                existing: nil,
                servers: appState.servers,
                onSave: { newSource in
                    store.upsertSource(newSource)
                    appState.showToast("已添加弹幕源「\(newSource.name)」", icon: "checkmark.circle.fill")
                }
            )
            .environmentObject(appState)
        }
        .sheet(item: $editingSource) { source in
            DanmakuSourceEditorSheet(
                existing: source,
                servers: appState.servers,
                onSave: { updated in
                    store.upsertSource(updated)
                    testResultsById.removeValue(forKey: updated.id)
                    appState.showToast("已保存弹幕源「\(updated.name)」", icon: "checkmark.circle.fill")
                }
            )
            .environmentObject(appState)
        }
    }

    // MARK: - 1. Master Switch Card

    private var generalToggleCard: some View {
        cardContainer(spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("启用弹幕")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text("播放时自动加载匹配弹幕")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
                Spacer()
                Toggle("", isOn: $appState.enableDanmaku)
                    .labelsHidden()
                    .toggleStyle(
                        DonbySwitchToggleStyle(
                            isLightMode: appState.isLightMode,
                            accentColor: appState.accentColor,
                            accentTextColor: appState.accentTextColor
                        )
                    )
            }
        }
    }

    // MARK: - 2. API Sources Card

    private var apiSourcesCard: some View {
        cardContainer(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("弹幕源")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text("支持弹弹play v2 接口，按顺序自动匹配")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
                Spacer()
                Button {
                    isCreatingSource = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                        Text("添加")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(appState.accentTextColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6.5)
                    .background(Capsule(style: .continuous).fill(appState.accentColor))
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if !detectedBuiltInSources.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("内置源")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))

                    ForEach(detectedBuiltInSources, id: \.source.id) { entry in
                        HStack(spacing: 10) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(appState.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.source.name)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                                Text("已自动接入「\(entry.serverName)」")
                                    .font(.system(size: 11))
                                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            }
                            Spacer()
                            Text("内置")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(subtleFill))
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(subtleFill))
                    }
                }
            }

            if store.customSources.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("尚未添加自定义弹幕源")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                    Text("点击右上角「添加」填写接口地址，如 https://danmu.example.com")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(subtleFill))
            } else {
                VStack(spacing: 8) {
                    ForEach(Array(store.customSources.enumerated()), id: \.element.id) { index, source in
                        customSourceRow(source: source, index: index, total: store.customSources.count)
                    }
                }
            }
        }
    }

    private func customSourceRow(source: DanmakuSourceConfig, index: Int, total: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { source.isEnabled },
                    set: { newVal in
                        var updated = source
                        updated.isEnabled = newVal
                        store.upsertSource(updated)
                    }
                ))
                .labelsHidden()
                .toggleStyle(
                    DonbySwitchToggleStyle(
                        isLightMode: appState.isLightMode,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor,
                        compact: true
                    )
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(source.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        Text(scopeLabel(for: source.scope))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(subtleFill))
                    }
                    Text(source.maskedDisplayURL)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                        .lineLimit(1)
                }

                Spacer()

                HStack(spacing: 4) {
                    if total > 1 {
                        iconActionButton("chevron.up", help: "提高优先级", disabled: index == 0) {
                            store.moveSource(id: source.id, direction: -1)
                        }
                        iconActionButton("chevron.down", help: "降低优先级", disabled: index == total - 1) {
                            store.moveSource(id: source.id, direction: 1)
                        }
                    }

                    Button {
                        Task { await runTest(for: source) }
                    } label: {
                        HStack(spacing: 4) {
                            if testingSourceIds.contains(source.id) {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text("测试")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                        }
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(subtleFill))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(testingSourceIds.contains(source.id))

                    iconActionButton("pencil", help: "编辑") {
                        editingSource = source
                    }

                    iconActionButton("trash", help: "删除") {
                        store.deleteSource(id: source.id)
                        testResultsById.removeValue(forKey: source.id)
                    }
                }
            }

            if let result = testResultsById[source.id] {
                HStack(spacing: 6) {
                    Image(systemName: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(result.ok ? Color.green : Color.orange)
                    Text(result.message)
                        .font(.system(size: 11))
                        .foregroundStyle(result.ok ? Color.green : Color.orange)
                }
                .padding(.leading, 44)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(subtleFill)
        )
    }

    private func iconActionButton(
        _ symbol: String,
        help: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
                .frame(width: 26, height: 26)
                .background(Circle().fill(subtleFill))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .help(help)
    }

    private func scopeLabel(for scope: DanmakuSourceScope) -> String {
        switch scope {
        case .global:
            return "全局通用"
        case .server(let serverId):
            if let srv = appState.servers.first(where: { $0.serverId == serverId }) {
                return "仅 \(srv.name)"
            }
            return "指定服务器"
        }
    }

    private func runTest(for source: DanmakuSourceConfig) async {
        testingSourceIds.insert(source.id)
        defer { testingSourceIds.remove(source.id) }
        let res = await DanmakuClient.shared.testConnection(source: source)
        testResultsById[source.id] = res
    }

    // MARK: - 3. Style & Live Preview Card

    private var styleCard: some View {
        cardContainer(spacing: 14) {
            HStack {
                Text("外观与样式")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Spacer()
                if !store.style.isDefault {
                    Button("恢复默认") {
                        store.resetStyle()
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(appState.accentColor)
                    .buttonStyle(.plain)
                }
            }

            DanmakuStylePreviewCanvas(style: store.style)

            HStack {
                Text("字体")
                    .font(.system(size: 13))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Spacer()
                DonbySegmentedControl(
                    options: DanmakuFontFamily.allCases,
                    selection: $store.style.fontFamily,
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
                Text("字重")
                    .font(.system(size: 13))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Spacer()
                DonbySegmentedControl(
                    options: DanmakuFontWeight.allCases,
                    selection: $store.style.fontWeight,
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
                Text("显示区域")
                    .font(.system(size: 13))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Spacer()
                DonbySegmentedControl(
                    options: DanmakuDisplayArea.allCases,
                    selection: $store.style.displayArea,
                    isLightMode: appState.isLightMode,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    fontSize: 11.5,
                    horizontalPadding: 11,
                    verticalPadding: 5,
                    title: { $0.title }
                )
            }

            settingsSliderRow(
                label: "字号 \(Int(store.style.fontSize)) pt",
                value: $store.style.fontSize,
                range: 14...34,
                step: 1
            )

            settingsSliderRow(
                label: "外描边 \(store.style.strokeStrength < 0.05 ? "关闭" : String(format: "%.1fx", store.style.strokeStrength))",
                value: $store.style.strokeStrength,
                range: 0.0...2.0,
                step: 0.1
            )

            settingsSliderRow(
                label: "不透明度 \(Int(round(store.style.opacity * 100)))%",
                value: $store.style.opacity,
                range: 0.25...1.0,
                step: 0.05
            )

            settingsSliderRow(
                label: String(format: "滚动速度 %.1fx", store.style.speed),
                value: $store.style.speed,
                range: 0.6...1.8,
                step: 0.1
            )

            settingsSliderRow(
                label: "同屏上限 \(store.style.maxConcurrent) 条",
                value: Binding(
                    get: { Double(store.style.maxConcurrent) },
                    set: { store.style.maxConcurrent = Int(round($0)) }
                ),
                range: 12...80,
                step: 4
            )

            HStack(spacing: 18) {
                Toggle("柔和阴影", isOn: $store.style.shadowEnabled)
                Toggle("顶部弹幕", isOn: $store.style.showTop)
                Toggle("底部弹幕", isOn: $store.style.showBottom)
                Toggle("彩色弹幕", isOn: $store.style.showColor)
            }
            .font(.system(size: 12.5))
            .toggleStyle(
                DonbySwitchToggleStyle(
                    isLightMode: appState.isLightMode,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    compact: true
                )
            )
        }
    }

    private func settingsSliderRow(
        label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                .frame(width: 126, alignment: .leading)
            DonbySlider(
                value: value,
                in: range,
                step: step,
                isLightMode: appState.isLightMode,
                accentColor: appState.accentColor
            )
        }
    }

    private func cardContainer<Content: View>(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(DonbyGlassPalette.cardBackground(isLight: appState.isLightMode))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DonbyGlassPalette.separator(isLight: appState.isLightMode), lineWidth: 0.6)
        )
    }
}

// MARK: - Add / Edit Danmaku API Source Sheet

private struct DanmakuSourceEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appState: AppState

    let existing: DanmakuSourceConfig?
    let servers: [EmbyServerConfig]
    let onSave: (DanmakuSourceConfig) -> Void

    @State private var name: String
    @State private var baseURL: String
    @State private var authHeaderName: String
    @State private var authToken: String
    @State private var selectedScopeServerId: String
    @State private var isTesting: Bool = false
    @State private var testResult: DanmakuConnectionTestResult? = nil

    init(
        existing: DanmakuSourceConfig?,
        servers: [EmbyServerConfig],
        onSave: @escaping (DanmakuSourceConfig) -> Void
    ) {
        self.existing = existing
        self.servers = servers
        self.onSave = onSave
        self._name = State(initialValue: existing?.name ?? "")
        self._baseURL = State(initialValue: existing?.baseURL ?? "")
        self._authHeaderName = State(initialValue: existing?.authHeaderName ?? "")
        self._authToken = State(initialValue: existing?.authToken ?? "")
        self._selectedScopeServerId = State(initialValue: existing?.scope.boundServerId ?? "")
    }

    private var normalizedPreview: String? {
        DanmakuEndpointNormalizer.normalizeBaseURL(baseURL)
    }

    private var draftSource: DanmakuSourceConfig {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName: String = {
            if let url = normalizedPreview.flatMap(URL.init(string:)), let host = url.host {
                return host
            }
            return "自定义弹幕 API"
        }()
        let scope: DanmakuSourceScope = selectedScopeServerId.isEmpty
            ? .global
            : .server(serverId: selectedScopeServerId)
        return DanmakuSourceConfig(
            id: existing?.id ?? UUID().uuidString,
            name: trimmedName.isEmpty ? fallbackName : trimmedName,
            baseURL: normalizedPreview ?? baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            authToken: authToken.trimmingCharacters(in: .whitespacesAndNewlines),
            authHeaderName: authHeaderName.trimmingCharacters(in: .whitespacesAndNewlines),
            isEnabled: existing?.isEnabled ?? true,
            scope: scope,
            isBuiltIn: false
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(existing == nil ? "添加弹幕源" : "编辑弹幕源")
                    .font(.system(size: 16, weight: .bold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .bold))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("名称")
                    .font(.system(size: 12, weight: .semibold))
                TextField("留空自动使用域名", text: $name)
                    .donbyFlatTextField(isLight: appState.isLightMode)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("接口地址")
                    .font(.system(size: 12, weight: .semibold))
                TextField("https://danmu.example.com", text: $baseURL)
                    .donbyFlatTextField(isLight: appState.isLightMode)
                if let preview = normalizedPreview {
                    Text("\(preview)/api/v2/...")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("适用范围")
                    .font(.system(size: 12, weight: .semibold))
                Picker("", selection: $selectedScopeServerId) {
                    Text("所有服务器与本地").tag("")
                    ForEach(servers, id: \.serverId) { srv in
                        Text("仅 \(srv.name)").tag(srv.serverId)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            DisclosureGroup("鉴权 Header（可选）") {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Header 名称（默认 Authorization）", text: $authHeaderName)
                        .donbyFlatTextField(isLight: appState.isLightMode)
                    TextField("Token", text: $authToken)
                        .donbyFlatTextField(isLight: appState.isLightMode)
                }
                .padding(.top, 6)
            }
            .font(.system(size: 12))

            if let testResult {
                HStack(spacing: 6) {
                    Image(systemName: testResult.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(testResult.ok ? Color.green : Color.orange)
                    Text(testResult.message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(testResult.ok ? Color.green : Color.orange)
                }
            }

            HStack {
                Button {
                    Task {
                        isTesting = true
                        testResult = await DanmakuClient.shared.testConnection(source: draftSource)
                        isTesting = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        }
                        Text("测试连接")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(normalizedPreview == nil || isTesting)

                Spacer()

                Button("取消") { dismiss() }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10)

                Button {
                    onSave(draftSource)
                    dismiss()
                } label: {
                    Text("保存")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(appState.accentTextColor)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(appState.accentColor))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(normalizedPreview == nil)
            }
        }
        .padding(22)
        .frame(width: 500)
    }
}
