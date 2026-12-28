import SwiftUI
import DonbyCore

public struct MTVExternalSourcesSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: MTVViewModel

    private enum SourceTab: Hashable, CaseIterable {
        case subsonic
        case webdav
        case m3u
        case appleMusic

        var kind: MTVSourceKind {
            switch self {
            case .subsonic: return .subsonic
            case .webdav: return .webdav
            case .m3u: return .m3u
            case .appleMusic: return .appleMusic
            }
        }

        var shortTitle: String {
            switch self {
            case .subsonic: return "Subsonic"
            case .webdav: return "WebDAV"
            case .m3u: return "M3U / STRM"
            case .appleMusic: return "Apple Music"
            }
        }
    }

    @State private var activeTab: SourceTab = .subsonic
    @State private var draftName: String = ""
    @State private var draftURL: String = ""
    @State private var draftUsername: String = ""
    @State private var draftSecret: String = ""
    @State private var editingDraftId: String? = nil
    @State private var appleMusicToggle: Bool = false
    @State private var appleMusicCountryInput: String = "cn"

    public init(viewModel: MTVViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let style = appState.surfaceStyle
        let isLight = appState.isLightMode

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("mtv.external.title", "外部音源与订阅管理"))
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Text(L10n.t("mtv.external.subtitle", "配置 OpenSubsonic、WebDAV、M3U/JSON/STRM 与 Apple Music 路线 A。"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(DonbyGlassPalette.cardBackground(for: style)))
                }
                .buttonStyle(.plain)
            }
            .padding(18)

            HStack {
                DonbySegmentedControl(
                    options: SourceTab.allCases,
                    selection: $activeTab,
                    isLightMode: isLight,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    fontSize: 11.5,
                    expandsEqually: true
                ) { $0.shortTitle }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 12)

            Divider().opacity(0.14)

            if activeTab == .appleMusic {
                appleMusicPanel(style: style, isLight: isLight)
            } else {
                standardDraftPanel(kind: activeTab.kind, style: style, isLight: isLight)
            }
        }
        .frame(width: 680, height: 520)
        .background(DonbyWindowBackdrop(style: style, role: .sheet))
        .onAppear {
            appleMusicToggle = viewModel.appleMusicEnabled
            appleMusicCountryInput = viewModel.appleMusicCountry
        }
        .donbyOnChange(of: activeTab) { _ in
            resetEditor()
        }
    }

    // MARK: - Apple Music Route A Panel

    private func appleMusicPanel(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("mtv.external.appleMusic.enable", "启用 Apple Music（路线 A）"))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                        Text(L10n.t("mtv.external.appleMusic.desc", "使用公开 iTunes Search API 检索并通过 music:// 深链唤起 macOS Music.app 播放，无需 MusicKit 权限。"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle("", isOn: $appleMusicToggle)
                        .labelsHidden()
                        .toggleStyle(
                            DonbySwitchToggleStyle(
                                isLightMode: isLight,
                                accentColor: appState.accentColor,
                                accentTextColor: appState.accentTextColor
                            )
                        )
                }

                Divider().opacity(0.14)

                HStack {
                    Text(L10n.t("mtv.external.appleMusic.country", "Storefront 地区代码"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Spacer()
                    TextField("cn / us / jp / hk", text: $appleMusicCountryInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(.horizontal, 10)
                        .frame(width: 140, height: 30)
                        .background(RoundedRectangle(cornerRadius: 8).fill(DonbyGlassPalette.cardBackground(for: style)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7))
                }

                HStack {
                    Spacer()
                    LiquidGlassCapsuleButton(
                        title: L10n.t("mtv.external.save", "保存设置"),
                        systemImage: "checkmark",
                        tint: appState.accentColor,
                        textColorOverride: appState.accentTextColor,
                        horizontalPadding: 16,
                        verticalPadding: 6.5,
                        fontSize: 12,
                        smokedDark: !isLight
                    ) {
                        viewModel.setAppleMusicConfig(enabled: appleMusicToggle, country: appleMusicCountryInput)
                        appState.showToast(L10n.t("mtv.external.appleMusic.saved", "Apple Music 路线 A 设置已保存"), icon: "checkmark.circle.fill")
                    }
                }
            }
            .padding(18)
            .background(RoundedRectangle(cornerRadius: 12).fill(DonbyGlassPalette.cardBackground(for: style)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7))

            Spacer()
        }
        .padding(18)
    }

    // MARK: - Subsonic / WebDAV / M3U Draft Panel

    private func standardDraftPanel(kind: MTVSourceKind, style: DonbySurfaceStyle, isLight: Bool) -> some View {
        let existing = viewModel.drafts(for: kind)

        return HStack(alignment: .top, spacing: 14) {
            // Existing list
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.f("mtv.external.configured", "已配置 (%ld)", existing.count))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))

                if existing.isEmpty {
                    Text(L10n.t("mtv.external.emptyList", "暂无条目，在右侧添加。"))
                        .font(.system(size: 12))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(RoundedRectangle(cornerRadius: 10).fill(DonbyGlassPalette.cardBackground(for: style)))
                } else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(existing) { item in
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                                            .lineLimit(1)
                                        Text(item.baseURLString)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button {
                                        loadForEditing(item)
                                    } label: {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 11))
                                            .foregroundStyle(appState.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                    Button {
                                        viewModel.deleteExternalDraft(id: item.id)
                                        if editingDraftId == item.id { resetEditor() }
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 11))
                                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 9).fill(DonbyGlassPalette.cardBackground(for: style)))
                            }
                        }
                    }
                }
            }
            .frame(width: 250)

            // Editor form
            VStack(alignment: .leading, spacing: 12) {
                Text(editingDraftId == nil ? L10n.t("mtv.external.addNew", "新增数据源") : L10n.t("mtv.external.edit", "编辑数据源"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))

                labeledField(title: L10n.t("mtv.external.field.name", "显示名称"), placeholder: "My Navidrome", text: $draftName, style: style)
                labeledField(
                    title: kind == .m3u ? L10n.t("mtv.external.field.m3uURL", "订阅 URL 或本地路径") : L10n.t("mtv.external.field.url", "服务器地址"),
                    placeholder: kind == .m3u ? "https://example.com/list.m3u" : "https://music.example.com",
                    text: $draftURL,
                    style: style
                )

                if kind != .m3u {
                    labeledField(title: L10n.t("mtv.external.field.user", "用户名"), placeholder: "user", text: $draftUsername, style: style)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("mtv.external.field.secret", "密码 / Token（仅提交到加密 Vault）"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        SecureField("••••••••", text: $draftSecret)
                            .textFieldStyle(.plain)
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 8).fill(DonbyGlassPalette.cardBackground(for: style)))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7))
                    }

                    Text(L10n.t("mtv.external.vaultNotice", "明文密码不会写入 UserDefaults；将在加密 Vault 通道持久化。"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }

                Spacer()

                HStack {
                    if editingDraftId != nil {
                        Button(L10n.t("mtv.external.cancelEdit", "取消编辑")) {
                            resetEditor()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    }
                    Spacer()
                    LiquidGlassCapsuleButton(
                        title: L10n.t("mtv.external.save", "保存"),
                        systemImage: "checkmark",
                        tint: appState.accentColor,
                        textColorOverride: appState.accentTextColor,
                        horizontalPadding: 16,
                        verticalPadding: 6.5,
                        fontSize: 12,
                        smokedDark: !isLight
                    ) {
                        let name = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let url = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty, !url.isEmpty else { return }
                        let draft = MTVExternalSourceDraft(
                            id: editingDraftId ?? UUID().uuidString,
                            kind: kind,
                            name: name,
                            baseURLString: url,
                            username: draftUsername.trimmingCharacters(in: .whitespacesAndNewlines),
                            isEnabled: true
                        )
                        viewModel.upsertExternalDraft(draft, secretInput: draftSecret.isEmpty ? nil : draftSecret)
                        resetEditor()
                        appState.showToast(L10n.t("mtv.external.saved", "数据源配置已保存"), icon: "checkmark.circle.fill")
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12).fill(DonbyGlassPalette.cardBackground(for: style)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7))
        }
        .padding(18)
    }

    private func labeledField(title: String, placeholder: String, text: Binding<String>, style: DonbySurfaceStyle) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8).fill(DonbyGlassPalette.cardBackground(for: style)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7))
        }
    }

    private func loadForEditing(_ item: MTVExternalSourceDraft) {
        editingDraftId = item.id
        draftName = item.name
        draftURL = item.baseURLString
        draftUsername = item.username
        draftSecret = ""
    }

    private func resetEditor() {
        editingDraftId = nil
        draftName = ""
        draftURL = ""
        draftUsername = ""
        draftSecret = ""
    }
}
