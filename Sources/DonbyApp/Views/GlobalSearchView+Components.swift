import SwiftUI
import AppKit
import DonbyCore

private func searchServerTypeBadge(_ type: ServerType) -> String {
    type.shortBadgeName
}

struct SearchServerPickerButton: View {
    @Environment(\.donbySurfaceStyle) private var surfaceStyle
    let servers: [EmbyServerConfig]
    let selectedServerId: UUID?
    let isLightMode: Bool
    let accentColor: Color
    let onSelect: (UUID?) -> Void

    @State private var isHovered: Bool = false

    private var selectedServer: EmbyServerConfig? {
        guard let selectedServerId else { return nil }
        return servers.first(where: { $0.id == selectedServerId })
    }

    private var displayTitle: String {
        selectedServer?.disambiguatedDisplayTitle(in: servers) ?? L10n.t("search.components.text.001", "所有服务器")
    }

    private func menuTitle(for server: EmbyServerConfig) -> String {
        server.disambiguatedDisplayTitle(in: servers)
    }

    var body: some View {
        ZStack {
            HStack(spacing: 7) {
                Image(systemName: "server.rack")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(
                        isHovered || selectedServerId != nil
                            ? accentColor
                            : DonbyGlassPalette.secondaryText(isLight: isLightMode)
                    )
                Text(displayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(
                        isHovered
                            ? accentColor
                            : DonbyGlassPalette.secondaryText(isLight: isLightMode)
                    )
            }
            .padding(.horizontal, 13)
            .frame(height: 44)
            .frame(maxWidth: 210)
            .background(DonbyGlassPalette.cardBackground(for: surfaceStyle))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isHovered
                            ? accentColor.opacity(0.45)
                            : DonbyGlassPalette.cardBorder(for: surfaceStyle),
                        lineWidth: 0.8
                    )
            )
            .allowsHitTesting(false)
        }
        .overlay {
            Menu {
                Button {
                    onSelect(nil)
                } label: {
                    if selectedServerId == nil {
                        Label(L10n.t("search.components.text.001", "所有服务器"), systemImage: "checkmark")
                    } else {
                        Text(L10n.t("search.components.text.001", "所有服务器"))
                    }
                }

                if !servers.isEmpty {
                    Divider()
                    ForEach(servers) { server in
                        Button {
                            onSelect(server.id)
                        } label: {
                            if selectedServerId == server.id {
                                Label(menuTitle(for: server), systemImage: "checkmark")
                            } else {
                                Text(menuTitle(for: server))
                            }
                        }
                    }
                }
            } label: {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onHover { isHovered = $0 }
            .onDisappear { isHovered = false }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                isHovered = false
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct SearchServerSectionHeader: View {
    let server: EmbyServerConfig
    let disambiguationSubtitle: String?
    let count: Int
    let isLightMode: Bool
    let accentColor: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "server.rack")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(accentColor)

            Text(server.cardDisplayTitle)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                .lineLimit(1)

            if let subtitle = disambiguationSubtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(accentColor.opacity(isLightMode ? 0.12 : 0.18))
                    .clipShape(Capsule())
                    .lineLimit(1)
            }

            Text(searchServerTypeBadge(server.type))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.08))
                .clipShape(Capsule())

            Text("(\(count))")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
        }
    }
}

struct SearchHistoryFlowGrid: View {
    let items: [String]
    let isLightMode: Bool
    let onSelect: (String) -> Void
    let onDelete: (String) -> Void

    var body: some View {
        SearchHistoryChipLayout(horizontalSpacing: 8, verticalSpacing: 8) {
            ForEach(items, id: \.self) { term in
                SearchHistoryChip(
                    term: term,
                    isLightMode: isLightMode,
                    onSelect: { onSelect(term) },
                    onDelete: { onDelete(term) }
                )
            }
        }
    }
}

private struct SearchHistoryChip: View {
    let term: String
    let isLightMode: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onSelect) {
                Text(term)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isHovered ? 1.0 : 0.0)
            .allowsHitTesting(isHovered)
            .accessibilityHidden(!isHovered)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(isLightMode
                      ? Color.black.opacity(isHovered ? 0.08 : 0.05)
                      : Color.white.opacity(isHovered ? 0.13 : 0.08))
        )
        .overlay(
            Capsule()
                .strokeBorder(DonbyGlassPalette.separator(isLight: isLightMode), lineWidth: 0.5)
        )
        .onHover { isHovered = $0 }
    }
}

private struct SearchHistoryChipLayout: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += sz.width + horizontalSpacing
            usedWidth = max(usedWidth, min(maxWidth, x - horizontalSpacing))
            rowHeight = max(rowHeight, sz.height)
        }
        return CGSize(width: usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + horizontalSpacing
            rowHeight = max(rowHeight, sz.height)
        }
    }
}

struct SearchLocalFilesSection: View {
    @Environment(\.donbySurfaceStyle) private var surfaceStyle
    let files: [LocalOrURLMediaItem]
    @Binding var showAll: Bool
    let initialCap: Int
    let isLightMode: Bool
    let accentColor: Color
    let accentTextColor: Color
    let onPlay: (LocalOrURLMediaItem) -> Void

    var body: some View {
        let displayedFiles = showAll || files.count <= initialCap
            ? files
            : Array(files.prefix(initialCap))
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.f("search.components.label.002", "本地与网络流 (%@)", "\(files.count)"))
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))

            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(displayedFiles) { file in
                    HStack {
                        Image(systemName: file.isLocalFile ? "film" : "link")
                            .foregroundStyle(accentColor)
                        Text(file.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                        Spacer()
                        Button {
                            onPlay(file)
                        } label: {
                            Text(L10n.t("common.play", "播放"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(accentTextColor)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(accentColor)
                                .clipShape(Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(12)
                    .background(DonbyGlassPalette.cardBackground(for: surfaceStyle))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(DonbyGlassPalette.cardBorder(for: surfaceStyle), lineWidth: 0.6)
                    )
                }
            }

            if !showAll && files.count > initialCap {
                Button {
                    showAll = true
                } label: {
                    Text(L10n.f("search.components.label.003", "显示全部 %@ 项", "\(files.count)"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.06))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct SearchIPTVChannelsSection: View {
    @Environment(\.donbySurfaceStyle) private var surfaceStyle
    let channels: [IPTVChannelItem]
    @Binding var showAll: Bool
    let initialCap: Int
    let isLightMode: Bool
    let accentColor: Color
    let accentTextColor: Color
    let onPlay: (IPTVChannelItem) -> Void

    var body: some View {
        let displayedChannels = showAll || channels.count <= initialCap
            ? channels
            : Array(channels.prefix(initialCap))
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.f("search.components.label.004", "IPTV 频道 (%@)", "\(channels.count)"))
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))

            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(displayedChannels) { ch in
                    HStack {
                        Image(systemName: "tv")
                            .foregroundStyle(Color.purple)
                        Text(ch.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                        Text(ch.group)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            onPlay(ch)
                        } label: {
                            Text(L10n.t("common.play", "播放"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(accentTextColor)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(accentColor)
                                .clipShape(Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(12)
                    .background(DonbyGlassPalette.cardBackground(for: surfaceStyle))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(DonbyGlassPalette.cardBorder(for: surfaceStyle), lineWidth: 0.6)
                    )
                }
            }

            if !showAll && channels.count > initialCap {
                Button {
                    showAll = true
                } label: {
                    Text(L10n.f("search.components.label.005", "显示全部 %@ 个频道", "\(channels.count)"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.06))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
