import SwiftUI
import DonbyCore

/// Visual 5-mode Appearance selector hosted in General Settings (`浅色` / `浅色磨砂` / `暗色` / `暗色磨砂` / `跟随系统`).
struct DonbyAppearanceModePickerCard: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("settings.label.017", "外观模式"))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(for: appState.surfaceStyle))

            HStack(spacing: 12) {
                ForEach(AppAppearanceMode.allCases) { mode in
                    AppearanceModePreviewTile(
                        mode: mode,
                        isSelected: appState.appearanceMode == mode
                    ) {
                        withAnimation(.easeOut(duration: 0.16)) {
                            appState.appearanceMode = mode
                        }
                    }
                }
            }
        }
    }
}

private struct AppearanceModePreviewTile: View {
    @EnvironmentObject private var appState: AppState
    let mode: AppAppearanceMode
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                previewWindow
                    .frame(height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                isSelected
                                    ? appState.accentColor
                                    : (isHovered
                                        ? DonbyGlassPalette.primaryText(for: appState.surfaceStyle).opacity(0.28)
                                        : DonbyGlassPalette.cardBorder(for: appState.surfaceStyle)),
                                lineWidth: isSelected ? 2.0 : 0.8
                            )
                    )
                    .shadow(
                        color: Color.black.opacity(appState.isLightMode ? (isSelected ? 0.12 : 0.06) : (isSelected ? 0.34 : 0.18)),
                        radius: isSelected ? 6 : 3,
                        y: 2
                    )
                    .scaleEffect(isHovered ? 1.02 : 1.0)
                    .animation(.easeOut(duration: 0.14), value: isHovered)

                Text(mode.title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(
                        isSelected
                            ? DonbyGlassPalette.primaryText(for: appState.surfaceStyle)
                            : DonbyGlassPalette.secondaryText(for: appState.surfaceStyle)
                    )
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var previewWindow: some View {
        switch mode {
        case .light:
            miniWindowLayout(
                sidebarFill: DonbyGlassPalette.sidebarLight,
                canvasFill: DonbyGlassPalette.canvasLight,
                selectedPill: Color(white: 0.18),
                heroFill: Color(red: 0.78, green: 0.80, blue: 0.84),
                cardFill: Color.white.opacity(0.92),
                dividerColor: Color.black.opacity(0.08),
                frostedOverlay: nil
            )
        case .lightFrosted:
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.84, green: 0.91, blue: 1.00),
                        Color(red: 0.98, green: 0.89, blue: 0.92),
                        Color(red: 0.85, green: 0.93, blue: 0.97)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                miniWindowLayout(
                    sidebarFill: Color.white.opacity(0.42),
                    canvasFill: Color.white.opacity(0.26),
                    selectedPill: Color.white.opacity(0.92),
                    heroFill: Color(red: 0.56, green: 0.62, blue: 0.72).opacity(0.35),
                    cardFill: Color.white.opacity(0.76),
                    dividerColor: Color.black.opacity(0.08),
                    frostedOverlay: Color.white.opacity(0.28)
                )
            }
        case .dark:
            miniWindowLayout(
                sidebarFill: DonbyGlassPalette.sidebarDark,
                canvasFill: DonbyGlassPalette.canvasDark,
                selectedPill: Color(red: 0.231, green: 0.243, blue: 0.278),
                heroFill: Color(red: 0.20, green: 0.22, blue: 0.28),
                cardFill: DonbyGlassPalette.cardDark,
                dividerColor: Color.white.opacity(0.08),
                frostedOverlay: nil
            )
        case .darkFrosted:
            darkFrostedPreview
        case .auto:
            GeometryReader { geo in
                ZStack {
                    miniWindowLayout(
                        sidebarFill: DonbyGlassPalette.sidebarLight,
                        canvasFill: DonbyGlassPalette.canvasLight,
                        selectedPill: Color(white: 0.18),
                        heroFill: Color(red: 0.78, green: 0.80, blue: 0.84),
                        cardFill: Color.white.opacity(0.92),
                        dividerColor: Color.black.opacity(0.08),
                        frostedOverlay: nil
                    )

                    darkFrostedPreview
                        .mask(
                            HStack(spacing: 0) {
                                Color.clear.frame(width: geo.size.width * 0.5)
                                Color.black
                            }
                        )
                }
            }
        }
    }

    private var darkFrostedPreview: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.28, green: 0.30, blue: 0.35),
                    Color(red: 0.35, green: 0.24, blue: 0.19),
                    Color(red: 0.19, green: 0.22, blue: 0.30)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            miniWindowLayout(
                sidebarFill: Color.white.opacity(0.11),
                canvasFill: Color(red: 0.08, green: 0.09, blue: 0.13).opacity(0.28),
                selectedPill: Color.white.opacity(0.28),
                heroFill: Color.white.opacity(0.16),
                cardFill: Color.white.opacity(0.13),
                dividerColor: Color.white.opacity(0.18),
                frostedOverlay: Color.white.opacity(0.06)
            )
        }
    }

    private func miniWindowLayout(
        sidebarFill: Color,
        canvasFill: Color,
        selectedPill: Color,
        heroFill: Color,
        cardFill: Color,
        dividerColor: Color,
        frostedOverlay: Color?
    ) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 3) {
                    Circle().fill(Color(red: 0.96, green: 0.36, blue: 0.33)).frame(width: 4.5, height: 4.5)
                    Circle().fill(Color(red: 0.97, green: 0.74, blue: 0.24)).frame(width: 4.5, height: 4.5)
                    Circle().fill(Color(red: 0.28, green: 0.78, blue: 0.34)).frame(width: 4.5, height: 4.5)
                }
                .padding(.bottom, 2)

                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(selectedPill)
                    .frame(height: 7)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(dividerColor.opacity(1.8))
                    .frame(width: 18, height: 4)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(dividerColor.opacity(1.5))
                    .frame(width: 15, height: 4)
                Spacer(minLength: 0)
            }
            .padding(6)
            .frame(width: 32)
            .background(sidebarFill)

            Rectangle()
                .fill(dividerColor)
                .frame(width: 0.75)

            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(heroFill)
                    .frame(height: 28)

                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(cardFill)
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(cardFill)
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(cardFill)
                }
                .frame(height: 16)
            }
            .padding(7)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(canvasFill)
        }
        .overlay {
            if let frostedOverlay {
                LinearGradient(
                    colors: [frostedOverlay, Color.clear],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .allowsHitTesting(false)
            }
        }
    }
}
