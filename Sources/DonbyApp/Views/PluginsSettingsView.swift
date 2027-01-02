import SwiftUI
import AppKit
import UniformTypeIdentifiers
import DonbyCore

/// Settings tab for installing, configuring, testing, updating, and removing
/// sandboxed external JS/JSON plugins (`DonbyPluginKit`) via remote URL or local directory.
public struct PluginsSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var manager = DonbyPluginManager.shared

    @State private var urlInput: String = ""
    @State private var isInstalling: Bool = false
    @State private var statusMessage: String? = nil
    @State private var isStatusError: Bool = false
    @State private var showFormatGuide: Bool = false
    @State private var configuringPlugin: DonbyInstalledPlugin? = nil
    @State private var pendingUninstallPlugin: DonbyInstalledPlugin? = nil
    @State private var busyPluginIds: Set<String> = []
    @State private var testResultByPluginId: [String: (ok: Bool, message: String)] = [:]

    public init() {}

    private var style: DonbySurfaceStyle { appState.surfaceStyle }
    private var isLight: Bool { appState.isLightMode }

    public var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("plugins.settings.title", "插件"))
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                Text(L10n.t("plugins.settings.subtitle", "通过链接或本地文件安装与管理插件"))
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
            }

            installFromURLCard
            installedPluginsCard
        }
        .sheet(item: $configuringPlugin) { plugin in
            PluginAuthConfigSheet(
                plugin: plugin,
                initialValues: manager.configValues(for: plugin.id),
                onSave: { values in
                    do {
                        try manager.saveConfigValues(values, for: plugin.id)
                        appState.showToast(
                            L10n.f("plugins.toast.config_saved", "已保存插件「%@」配置", plugin.manifest.name),
                            icon: "checkmark.circle.fill"
                        )
                    } catch {
                        appState.showToast(error.localizedDescription, icon: "exclamationmark.triangle.fill")
                    }
                }
            )
            .environmentObject(appState)
        }
        .alert(
            L10n.t("plugins.uninstall.alert_title", "移除插件"),
            isPresented: Binding(
                get: { pendingUninstallPlugin != nil },
                set: { if !$0 { pendingUninstallPlugin = nil } }
            ),
            presenting: pendingUninstallPlugin
        ) { plugin in
            Button(L10n.t("common.cancel", "取消"), role: .cancel) {}
            Button(L10n.t("plugins.action.uninstall", "移除"), role: .destructive) {
                performUninstall(plugin)
            }
        } message: { plugin in
            Text(L10n.f("plugins.uninstall.alert_message", "确定移除插件「%@」吗？其本地配置与登录信息也会一并清除。", plugin.manifest.name))
        }
    }

    // MARK: - 1. Install From URL / Local Card

    private var installFromURLCard: some View {
        cardContainer(spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                Text(L10n.t("plugins.install.title", "添加插件"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                Spacer()
                Button {
                    importFromLocalPanel()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 11.5))
                        Text(L10n.t("plugins.install.local_button", "本地导入…"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isInstalling)
            }

            Text(L10n.t("plugins.install.hint", "粘贴插件链接即可安装，或从本地导入插件文件。插件仅在独立安全环境中运行，并按授权范围访问网络。"))
                .font(.system(size: 11.5))
                .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                TextField(
                    L10n.t("plugins.install.url_placeholder", "https://example.com/plugin/manifest.json"),
                    text: $urlInput
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(subtleFill)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7)
                )
                .onSubmit {
                    installFromURL()
                }

                Button {
                    installFromURL()
                } label: {
                    HStack(spacing: 6) {
                        if isInstalling {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 12.5))
                        }
                        Text(isInstalling ? L10n.t("plugins.install.installing", "安装中…") : L10n.t("plugins.install.button", "安装"))
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(appState.accentTextColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(appState.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isInstalling || urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity((isInstalling || urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ? 0.55 : 1)
            }

            if let statusMessage {
                HStack(spacing: 6) {
                    Image(systemName: isStatusError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(isStatusError ? Color.red : Color.green)
                    Text(statusMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(isStatusError ? Color.red : DonbyGlassPalette.primaryText(for: style))
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((isStatusError ? Color.red : Color.green).opacity(isLight ? 0.08 : 0.14))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            DisclosureGroup(
                isExpanded: $showFormatGuide,
                content: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("plugins.guide.caption", "插件配置清单示例（manifest.json）："))
                            .font(.system(size: 11))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        Text(Self.sampleManifestJSON)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(subtleFill)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .padding(.top, 6)
                },
                label: {
                    Text(L10n.t("plugins.guide.toggle", "开发者说明：插件清单格式"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }
            )
        }
    }

    // MARK: - 2. Installed Plugins List Card

    private var installedPluginsCard: some View {
        cardContainer(spacing: 12) {
            HStack {
                Text(L10n.t("plugins.installed.title", "已安装插件"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                Text("\(manager.plugins.count)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(subtleFill)
                    .clipShape(Capsule())
                Spacer()
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([manager.pluginsRootURL])
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                        Text(L10n.t("plugins.installed.open_folder", "在访达中显示"))
                            .font(.system(size: 11.5))
                    }
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }
                .buttonStyle(.plain)
            }

            if manager.plugins.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "puzzlepiece.extension")
                        .font(.system(size: 24))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style).opacity(0.65))
                    Text(L10n.t("plugins.installed.empty", "暂无已安装的插件"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    Text(L10n.t("plugins.installed.empty_hint", "在上方粘贴插件链接，或从本地导入插件文件即可开始使用。"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style).opacity(0.8))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else {
                VStack(spacing: 10) {
                    ForEach(manager.plugins) { plugin in
                        pluginRow(plugin)
                    }
                }
            }
        }
    }

    private func pluginRow(_ plugin: DonbyInstalledPlugin) -> some View {
        let isBusy = busyPluginIds.contains(plugin.id)
        let testResult = testResultByPluginId[plugin.id]

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                pluginIconView(for: plugin)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(plugin.manifest.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                        Text("v\(plugin.manifest.version)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(subtleFill)
                            .clipShape(Capsule())
                        Text(plugin.id)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style).opacity(0.8))
                    }

                    if let desc = plugin.manifest.description, !desc.isEmpty {
                        Text(desc)
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                            .lineLimit(2)
                    }

                    if !plugin.manifest.capabilities.isEmpty || !plugin.manifest.permissions.hosts.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(plugin.manifest.capabilities, id: \.self) { cap in
                                Text(cap.displayTitle)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style).opacity(0.85))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(subtleFill)
                                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            if !plugin.manifest.permissions.hosts.isEmpty {
                                Text(L10n.f("plugins.row.hosts", "访问权限：%@", plugin.manifest.permissions.hosts.joined(separator: ", ")))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                    }

                    if let src = plugin.sourceURL, !src.isEmpty {
                        Text(src)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style).opacity(0.75))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { plugin.isEnabled },
                    set: { manager.setEnabled($0, for: plugin.id) }
                ))
                .labelsHidden()
                .toggleStyle(
                    DonbySwitchToggleStyle(
                        isLightMode: isLight,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor
                    )
                )
            }

            HStack(spacing: 8) {
                if !plugin.manifest.authSchema.isEmpty {
                    smallActionButton(title: L10n.t("plugins.action.configure", "配置"), icon: "slider.horizontal.3") {
                        configuringPlugin = plugin
                    }
                }

                smallActionButton(
                    title: L10n.t("plugins.action.test", "测试"),
                    icon: "checkmark.shield",
                    disabled: !plugin.isEnabled || isBusy
                ) {
                    runPluginTest(plugin)
                }

                if plugin.sourceURL != nil {
                    smallActionButton(
                        title: L10n.t("plugins.action.update", "更新"),
                        icon: "arrow.clockwise",
                        disabled: isBusy
                    ) {
                        runPluginUpdate(plugin)
                    }
                }

                Spacer()

                Button {
                    pendingUninstallPlugin = plugin
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                        Text(L10n.t("plugins.action.uninstall", "移除"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(Color.red.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.red.opacity(isLight ? 0.08 : 0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            }

            if let testResult {
                HStack(spacing: 6) {
                    Image(systemName: testResult.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(testResult.ok ? Color.green : Color.red)
                    Text(testResult.message)
                        .font(.system(size: 11))
                        .foregroundStyle(testResult.ok ? DonbyGlassPalette.secondaryText(for: style) : Color.red)
                        .lineLimit(2)
                }
            }
        }
        .padding(12)
        .background(subtleFill)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func pluginIconView(for plugin: DonbyInstalledPlugin) -> some View {
        if let iconURL = manager.iconURL(for: plugin.id),
           let nsImage = NSImage(contentsOf: iconURL) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(DonbyGlassPalette.cardBackground(for: style))
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
            }
            .frame(width: 34, height: 34)
        }
    }

    private func smallActionButton(title: String, icon: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(DonbyGlassPalette.cardBackground(for: style))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.6)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    // MARK: - Actions

    private func installFromURL() {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isInstalling else { return }
        isInstalling = true
        statusMessage = nil
        isStatusError = false

        Task {
            do {
                let installed = try await manager.installFromURL(trimmed)
                urlInput = ""
                statusMessage = L10n.f("plugins.install.success", "已安装插件「%@」v%@", installed.manifest.name, installed.manifest.version)
                isStatusError = false
                appState.showToast(statusMessage ?? "", icon: "checkmark.circle.fill")
            } catch {
                statusMessage = error.localizedDescription
                isStatusError = true
            }
            isInstalling = false
        }
    }

    private func importFromLocalPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, .folder]
        panel.message = L10n.t("plugins.local_panel.message", "选择插件文件夹或 manifest.json 文件")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let installed = try manager.installFromLocalURL(url)
            statusMessage = L10n.f("plugins.install.success", "已安装插件「%@」v%@", installed.manifest.name, installed.manifest.version)
            isStatusError = false
            appState.showToast(statusMessage ?? "", icon: "checkmark.circle.fill")
        } catch {
            statusMessage = error.localizedDescription
            isStatusError = true
        }
    }

    private func runPluginTest(_ plugin: DonbyInstalledPlugin) {
        busyPluginIds.insert(plugin.id)
        testResultByPluginId.removeValue(forKey: plugin.id)
        Task {
            do {
                let msg = try await manager.testConnection(id: plugin.id)
                testResultByPluginId[plugin.id] = (true, msg)
            } catch {
                testResultByPluginId[plugin.id] = (false, error.localizedDescription)
            }
            busyPluginIds.remove(plugin.id)
        }
    }

    private func runPluginUpdate(_ plugin: DonbyInstalledPlugin) {
        busyPluginIds.insert(plugin.id)
        Task {
            do {
                let updated = try await manager.updatePlugin(id: plugin.id)
                testResultByPluginId[plugin.id] = (
                    true,
                    L10n.f("plugins.update.success", "已更新至 v%@", updated.manifest.version)
                )
            } catch {
                testResultByPluginId[plugin.id] = (false, error.localizedDescription)
            }
            busyPluginIds.remove(plugin.id)
        }
    }

    private func performUninstall(_ plugin: DonbyInstalledPlugin) {
        do {
            try manager.uninstall(id: plugin.id)
            testResultByPluginId.removeValue(forKey: plugin.id)
            appState.showToast(
                L10n.f("plugins.toast.uninstalled", "已移除插件「%@」", plugin.manifest.name),
                icon: "trash.fill"
            )
        } catch {
            statusMessage = error.localizedDescription
            isStatusError = true
        }
    }

    // MARK: - Chrome Helpers

    private var subtleFill: Color {
        isLight ? Color.black.opacity(0.045) : Color.white.opacity(0.06)
    }

    private func cardContainer<Content: View>(spacing: CGFloat = 14, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: spacing) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(DonbyGlassPalette.cardBackground(for: style))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: style == .lightFrosted ? 0.9 : 0.6)
            )
            .shadow(color: DonbyGlassPalette.cardShadow(for: style), radius: style == .lightFrosted ? 8 : 0, y: style == .lightFrosted ? 2 : 0)
    }

    private static let sampleManifestJSON = """
    {
      "id": "com.example.demo",
      "name": "Example Media Plugin",
      "version": "1.0.0",
      "apiVersion": 1,
      "entry": "entry.js",
      "capabilities": ["catalog", "stream"],
      "permissions": { "hosts": ["api.example.com"] },
      "authSchema": [
        { "key": "apiKey", "label": "API Key", "kind": "secret", "required": true }
      ]
    }
    """
}

// MARK: - Declarative Auth / Config Sheet

private struct PluginAuthConfigSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    let plugin: DonbyInstalledPlugin
    let onSave: ([String: String]) -> Void

    @State private var values: [String: String]

    init(plugin: DonbyInstalledPlugin, initialValues: [String: String], onSave: @escaping ([String: String]) -> Void) {
        self.plugin = plugin
        self.onSave = onSave
        var seeded = initialValues
        for field in plugin.manifest.authSchema {
            if seeded[field.key] == nil, let def = field.defaultValue {
                seeded[field.key] = def
            }
        }
        _values = State(initialValue: seeded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.f("plugins.config.title", "插件设置：%@", plugin.manifest.name))
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: appState.surfaceStyle))
                Text(L10n.t("plugins.config.subtitle", "登录信息与密钥将加密保存在本机，各插件数据相互隔离。"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: appState.surfaceStyle))
            }

            VStack(alignment: .leading, spacing: 12) {
                ForEach(plugin.manifest.authSchema) { field in
                    fieldRow(field)
                }
            }

            HStack {
                Spacer()
                Button(L10n.t("common.cancel", "取消")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(L10n.t("common.save", "保存")) {
                    onSave(values)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 440)
    }

    @ViewBuilder
    private func fieldRow(_ field: DonbyPluginAuthField) -> some View {
        let binding = Binding<String>(
            get: { values[field.key] ?? "" },
            set: { values[field.key] = $0 }
        )

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(field.label)
                    .font(.system(size: 12, weight: .semibold))
                if field.required {
                    Text("*")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.red)
                }
            }

            switch field.kind {
            case .secret:
                SecureField(field.placeholder ?? "", text: binding)
                    .textFieldStyle(.roundedBorder)
            case .toggle:
                Toggle(field.placeholder ?? field.label, isOn: Binding(
                    get: { (values[field.key] ?? "").lowercased() == "true" },
                    set: { values[field.key] = $0 ? "true" : "false" }
                ))
            case .text, .url:
                TextField(field.placeholder ?? "", text: binding)
                    .textFieldStyle(.roundedBorder)
            }
        }
    }
}
