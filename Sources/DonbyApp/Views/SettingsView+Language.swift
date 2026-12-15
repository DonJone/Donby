import SwiftUI
import DonbyCore

// MARK: - Interface Language Picker (General Settings)

struct DonbyInterfaceLanguageRow: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var localeManager = DonbyLocaleManager.shared

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("settings.language.title", "界面语言"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: appState.isLightMode))
                Text(L10n.t("settings.language.subtitle", "切换后界面文字将立即更新"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: appState.isLightMode))
            }
            Spacer()
            Picker("", selection: $localeManager.selectedLanguage) {
                ForEach(DonbyLanguage.allCases) { lang in
                    Text(lang.nativeDisplayName).tag(lang)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 180)
            .tint(appState.accentColor)
        }
    }
}
