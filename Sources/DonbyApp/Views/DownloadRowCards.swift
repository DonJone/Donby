import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

@MainActor
enum DownloadRowByteFormatter {
    static let file: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func string(from byteCount: Int64) -> String {
        file.string(fromByteCount: max(0, byteCount))
    }
}

enum DownloadSemanticColor {
    static let errorRed = Color(red: 0.92, green: 0.28, blue: 0.28)
    static let cautionAmber = Color(red: 0.90, green: 0.56, blue: 0.14)
}

private struct DownloadLiveProgressSample: Equatable {
    let downloadedBytes: Int64
    let totalBytes: Int64
    let speedMBs: Double

    init(_ entry: DownloadEntry) {
        self.downloadedBytes = entry.downloadedBytes
        self.totalBytes = entry.totalBytes
        self.speedMBs = entry.speedMBs
    }
}

struct DownloadsEmptyStateView: View {
    let title: String
    let subtitle: String
    let buttonTitle: String?
    let isLightMode: Bool
    let accentColor: Color
    let accentTextColor: Color
    let action: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            ZStack {
                Circle()
                    .fill(isLightMode ? Color.black.opacity(0.04) : Color.white.opacity(0.05))
                    .frame(width: 60, height: 60)
                DownloadVectorIcon(
                    state: .idle,
                    size: 24,
                    color: DonbyGlassPalette.secondaryText(isLight: isLightMode).opacity(0.7)
                )
            }
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
            Text(subtitle)
                .font(.system(size: 12.5))
                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))

            if let buttonTitle {
                Button(action: action) {
                    Text(buttonTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(accentTextColor)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .frame(minHeight: 26)
                        .background(accentColor)
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DownloadsDetachedMenuButton<Icon: View, MenuItems: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.donbySurfaceStyle) private var surfaceStyle
    let tooltip: String
    let width: CGFloat
    let height: CGFloat
    let isLightMode: Bool
    @ViewBuilder let icon: (Bool) -> Icon
    @ViewBuilder let menuContent: () -> MenuItems

    @State private var hoverBox = DonbyMenuHoverBox()
    @State private var isHovered: Bool = false

    private var fillColor: Color {
        switch (colorScheme == .light, surfaceStyle.isFrosted) {
        case (true, false): return Color.white
        case (true, true): return Color.white.opacity(isHovered ? 0.94 : 0.78)
        case (false, false): return Color(red: 0.175, green: 0.186, blue: 0.224).opacity(isHovered ? 1.0 : 0.92)
        case (false, true): return Color.white.opacity(isHovered ? 0.24 : 0.15)
        }
    }

    var body: some View {
        ZStack {
            ZStack { icon(isHovered) }
                .frame(width: width, height: height)
                .background(
                    Capsule()
                        .fill(fillColor)
                        .shadow(color: Color.black.opacity(colorScheme == .light ? 0.06 : 0.22), radius: isHovered ? 4 : 2, y: 1)
                )
                .overlay(Capsule().strokeBorder(DonbyGlassPalette.cardBorder(for: surfaceStyle), lineWidth: 0.65))
                .allowsHitTesting(false)
                .onAppear {
                    hoverBox.onHoverChange = { isHovered = $0 }
                    isHovered = hoverBox.isHovered
                }
                .onDisappear {
                    hoverBox.setHovered(false)
                    isHovered = false
                }

            Menu { menuContent() } label: {
                Color.clear.frame(width: width, height: height).contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(width: width, height: height)
            .contentShape(Capsule())
            .onHover { hoverBox.setHovered($0) }
            .onDisappear { hoverBox.setHovered(false) }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                hoverBox.setHovered(false)
            }
        }
        .frame(width: width, height: height)
        .help(tooltip)
    }
}

// MARK: - Transfer Queue Entry Row Card

struct DownloadEntryRowCard: View, Equatable {
    @Environment(\.donbySurfaceStyle) private var surfaceStyle
    let entry: DownloadEntry
    let server: EmbyServerConfig?
    let isMissingLocalFile: Bool
    let isLightMode: Bool
    let accentColor: Color
    let accentTextColor: Color
    let onOpenDetail: () -> Void
    let onPlayOffline: () -> Void
    let onPlayFromBeginning: () -> Void
    let onRevealInFinder: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onRedownload: () -> Void
    let onPromoteToManual: () -> Void
    let onRemoveRecordOnly: () -> Void
    let onRequestDelete: () -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry == rhs.entry
            && lhs.server == rhs.server
            && lhs.isMissingLocalFile == rhs.isMissingLocalFile
            && lhs.isLightMode == rhs.isLightMode
            && lhs.accentColor == rhs.accentColor
            && lhs.accentTextColor == rhs.accentTextColor
    }

    private var secondaryInfoLine: String? {
        var parts: [String] = []
        if let sub = entry.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty { parts.append(sub) }
        if let badge = entry.resolutionBadge, !badge.isEmpty { parts.append(badge) }
        if !entry.serverName.isEmpty { parts.append(entry.serverName) }
        if entry.origin == .autoArchivedFromCache { parts.append(L10n.t("downloads.row.text.001", "自动归档")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 14) {
            MediaArtworkView(server: server, item: entry.hydratedItemSnapshot, kind: .primary, maxWidth: 160)
                .frame(width: 46, height: 66)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DonbyGlassPalette.separator(isLight: isLightMode), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(entry.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                        .lineLimit(1)

                    if isMissingLocalFile {
                        Text(L10n.t("downloads.row.label.002", "文件已移除"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DownloadSemanticColor.errorRed)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(DownloadSemanticColor.errorRed.opacity(0.12))
                            .clipShape(Capsule())
                    }
                }

                if let info = secondaryInfoLine {
                    Text(info)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                        .lineLimit(1)
                }

                if entry.status == .downloading || entry.status == .queued {
                    ActiveDownloadEntryProgressMetrics(entry: entry, isLightMode: isLightMode, accentColor: accentColor)
                } else {
                    DownloadEntryMetricsContent(
                        status: entry.status,
                        isYieldingForPlayback: false,
                        isMissingLocalFile: isMissingLocalFile,
                        downloadedBytes: entry.downloadedBytes,
                        totalBytes: entry.totalBytes,
                        speedMBs: entry.speedMBs,
                        progressFraction: entry.progressFraction,
                        offlineSubtitlesCount: entry.offlineSubtitles.count,
                        errorMessage: entry.errorMessage,
                        isLightMode: isLightMode,
                        accentColor: accentColor
                    )
                }
            }

            Spacer(minLength: 10)
            trailingActions
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(DonbyGlassPalette.cardBackground(for: surfaceStyle))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isHovered ? accentColor.opacity(0.35) : DonbyGlassPalette.cardBorder(for: surfaceStyle), lineWidth: isHovered ? 0.85 : 0.65)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { isHovered = $0 }
        .onTapGesture {
            if entry.status == .completed && !isMissingLocalFile { onPlayOffline() } else { onOpenDetail() }
        }
        .contextMenu {
            if entry.status == .completed && !isMissingLocalFile {
                Button(L10n.t("downloads.row.action.003", "离线播放")) { onPlayOffline() }
                Button(L10n.t("downloads.row.action.004", "从头播放")) { onPlayFromBeginning() }
            }
            if isMissingLocalFile {
                Button(L10n.t("downloads.row.action.005", "重新下载")) { onRedownload() }
            } else if entry.status == .downloading || entry.status == .queued {
                Button(L10n.t("downloads.row.action.006", "暂停下载")) { onPause() }
            } else if entry.status == .paused {
                Button(L10n.t("downloads.row.action.007", "继续下载")) { onResume() }
            } else if entry.status == .failed {
                Button(L10n.t("downloads.row.action.008", "重试下载")) { onResume() }
            }
            if entry.origin == .autoArchivedFromCache && !isMissingLocalFile {
                Button(L10n.t("downloads.row.action.009", "转为手动保留")) { onPromoteToManual() }
            }
            Button(L10n.t("downloads.row.action.010", "查看在线详情")) { onOpenDetail() }
            if !isMissingLocalFile && entry.status == .completed {
                Button(L10n.t("downloads.row.action.011", "在访达中显示")) { onRevealInFinder() }
            }
            Divider()
            if isMissingLocalFile {
                Button(L10n.t("downloads.row.action.012", "移除记录"), role: .destructive) { onRemoveRecordOnly() }
            } else {
                Button(entry.status == .completed ? L10n.t("downloads.row.text.014", "删除离线文件") : L10n.t("downloads.row.text.013", "取消并删除"), role: .destructive) { onRequestDelete() }
            }
        }
    }

    @ViewBuilder
    private var trailingActions: some View {
        HStack(spacing: 8) {
            if isMissingLocalFile {
                actionPill(primary: true, action: onRedownload) { Text(L10n.t("downloads.row.action.005", "重新下载")) }
                trashButton(tooltip: L10n.t("downloads.row.action.012", "移除记录"), action: onRemoveRecordOnly)
            } else {
                if entry.origin == .autoArchivedFromCache {
                    ToolbarVectorButton(tooltip: L10n.t("downloads.row.action.009", "转为手动保留"), action: onPromoteToManual) { _ in
                        BookmarkVectorIcon(size: 13.5, color: DownloadSemanticColor.cautionAmber)
                    }
                }
                if entry.status == .completed {
                    ToolbarVectorButton(tooltip: L10n.t("downloads.row.action.011", "在访达中显示"), action: onRevealInFinder) { hovered in
                        let col = isLightMode ? (hovered ? Color.black : Color(white: 0.34)) : (hovered ? .white : Color(white: 0.85))
                        FinderRevealVectorIcon(size: 13.5, color: col)
                    }
                    actionPill(primary: true, action: onPlayOffline) {
                        HStack(spacing: 5) { PlayVectorIcon(size: 11, color: accentTextColor); Text(L10n.t("common.play", "播放")) }
                    }
                } else if entry.status == .downloading || entry.status == .queued {
                    actionPill(primary: false, action: onPause) {
                        HStack(spacing: 5) {
                            PauseVectorIcon(size: 10.5, color: DonbyGlassPalette.primaryText(isLight: isLightMode))
                            Text(L10n.t("common.pause", "暂停"))
                        }
                    }
                } else {
                    actionPill(primary: true, action: onResume) {
                        HStack(spacing: 5) {
                            DownloadVectorIcon(state: .idle, size: 12, color: accentTextColor)
                            Text(entry.status == .failed ? L10n.t("common.retry", "重试") : L10n.t("downloads.row.text.015", "继续"))
                        }
                    }
                }
                trashButton(tooltip: entry.status == .completed ? L10n.t("downloads.row.text.014", "删除离线文件") : L10n.t("downloads.row.text.016", "取消并移除任务"), action: onRequestDelete)
            }
        }
    }

    private func actionPill<Content: View>(primary: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> Content) -> some View {
        Button(action: action) {
            label()
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(primary ? accentTextColor : DonbyGlassPalette.primaryText(isLight: isLightMode))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(minHeight: 26)
                .background {
                    if primary { Capsule().fill(accentColor) } else { Color.clear.donbyLiquidGlassCapsule() }
                }
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func trashButton(tooltip: String, action: @escaping () -> Void) -> some View {
        ToolbarVectorButton(tooltip: tooltip, action: action) { hovered in
            TrashVectorIcon(size: 13.5, color: hovered ? DownloadSemanticColor.errorRed : DownloadSemanticColor.errorRed.opacity(0.82))
        }
    }
}

private struct ActiveDownloadEntryProgressMetrics: View {
    @ObservedObject private var downloadManager = DonbyDownloadManager.shared
    let entry: DownloadEntry
    let isLightMode: Bool
    let accentColor: Color
    @State private var liveSample: DownloadLiveProgressSample? = nil

    var body: some View {
        let dl = liveSample?.downloadedBytes ?? entry.downloadedBytes
        let total = liveSample?.totalBytes ?? entry.totalBytes
        let speed = liveSample?.speedMBs ?? entry.speedMBs
        let frac = total > 0 ? min(1.0, max(0.0, Double(dl) / Double(total))) : (entry.status == .completed ? 1.0 : 0.0)

        DownloadEntryMetricsContent(
            status: entry.status,
            isYieldingForPlayback: downloadManager.isYieldingForPlayback,
            isMissingLocalFile: false,
            downloadedBytes: dl,
            totalBytes: total,
            speedMBs: speed,
            progressFraction: frac,
            offlineSubtitlesCount: entry.offlineSubtitles.count,
            errorMessage: entry.errorMessage,
            isLightMode: isLightMode,
            accentColor: accentColor
        )
        .onAppear { syncSample(from: DonbyDownloadManager.shared.entry(for: entry.assetKey)) }
        .onReceive(DonbyDownloadManager.shared.$entries) { entries in
            syncSample(from: entries.first(where: { $0.assetKey == entry.assetKey }))
        }
    }

    private func syncSample(from current: DownloadEntry?) {
        guard let current else { return }
        let sample = DownloadLiveProgressSample(current)
        if sample != liveSample { liveSample = sample }
    }
}

private struct DownloadEntryMetricsContent: View {
    let status: DownloadTaskStatus
    let isYieldingForPlayback: Bool
    let isMissingLocalFile: Bool
    let downloadedBytes: Int64
    let totalBytes: Int64
    let speedMBs: Double
    let progressFraction: Double
    let offlineSubtitlesCount: Int
    let errorMessage: String?
    let isLightMode: Bool
    let accentColor: Color

    private var isYieldingActive: Bool {
        isYieldingForPlayback && (status == .downloading || status == .queued)
    }

    private var statusColor: Color {
        if isMissingLocalFile || status == .failed { return DownloadSemanticColor.errorRed }
        if isYieldingActive || status == .queued { return DownloadSemanticColor.cautionAmber }
        return status == .downloading ? accentColor : DonbyGlassPalette.secondaryText(isLight: isLightMode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !isMissingLocalFile && status != .completed {
                FractionalProgressBar(
                    fraction: progressFraction,
                    color: status == .failed ? DownloadSemanticColor.errorRed : (isYieldingActive ? DownloadSemanticColor.cautionAmber : accentColor),
                    height: 3.5,
                    trackColor: isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.12)
                )
            }

            HStack(spacing: 10) {
                Text(isMissingLocalFile ? L10n.t("downloads.row.text.018", "需要重新下载") : (isYieldingActive ? L10n.t("downloads.row.text.017", "已为播放让路") : status.displayTitle))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(statusColor)

                if status == .completed {
                    if totalBytes > 0 {
                        Text(DownloadRowByteFormatter.string(from: totalBytes))
                            .font(.system(size: 11.5)).monospacedDigit()
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                    }
                } else {
                    let totalStr = totalBytes > 0 ? DownloadRowByteFormatter.string(from: totalBytes) : L10n.t("downloads.row.text.019", "计算中")
                    Text("\(DownloadRowByteFormatter.string(from: downloadedBytes)) / \(totalStr)")
                        .font(.system(size: 11.5)).monospacedDigit()
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                    if totalBytes > 0 {
                        Text("\(Int((min(1.0, max(0.0, progressFraction)) * 100).rounded()))%")
                            .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                    }
                }

                if !isYieldingActive && status == .downloading && speedMBs > 0.01 {
                    Text(String(format: "%.1f MB/s", speedMBs))
                        .font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(accentColor)
                }

                if offlineSubtitlesCount > 0 {
                    Text(L10n.f("downloads.row.label.020", "%@ 份字幕", "\(offlineSubtitlesCount)"))
                        .font(.system(size: 11.5)).monospacedDigit()
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                }
            }

            if status == .failed, let err = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundStyle(DownloadSemanticColor.errorRed)
                    .lineLimit(2)
            }
        }
    }
}

// MARK: - Streaming Cache Row Card

struct CachedAssetRowCard: View, Equatable {
    @Environment(\.donbySurfaceStyle) private var surfaceStyle
    let summary: CachedMediaSummary
    let server: EmbyServerConfig?
    let isLightMode: Bool
    let accentColor: Color
    let accentTextColor: Color
    let onPlay: () -> Void
    let onPromoteToOffline: () -> Void
    let onRemoveCache: () -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.summary == rhs.summary
            && lhs.server == rhs.server
            && lhs.isLightMode == rhs.isLightMode
            && lhs.accentColor == rhs.accentColor
            && lhs.accentTextColor == rhs.accentTextColor
    }

    var body: some View {
        let previewItem = summary.itemSnapshot ?? EmbyItem(
            id: summary.itemId ?? summary.assetKey,
            name: summary.displayTitle,
            type: "Movie",
            uhdPosterURL: summary.posterURLString
        )
        let infoParts: [String] = [
            summary.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines),
            server?.name,
            summary.isFullyCached ? L10n.t("downloads.row.text.022", "已完整缓存") : L10n.t("downloads.row.text.021", "部分缓存")
        ].compactMap { ($0?.isEmpty == false) ? $0 : nil }

        HStack(spacing: 14) {
            MediaArtworkView(server: server, item: previewItem, kind: .primary, maxWidth: 160)
                .frame(width: 46, height: 66)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DonbyGlassPalette.separator(isLight: isLightMode), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 5) {
                Text(summary.displayTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                    .lineLimit(1)

                Text(infoParts.joined(separator: " · "))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                    .lineLimit(1)

                FractionalProgressBar(
                    fraction: summary.progressFraction,
                    color: accentColor,
                    height: 3.5,
                    trackColor: isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.12)
                )

                HStack(spacing: 10) {
                    Text("\(Int((summary.progressFraction * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(accentColor)
                    let totalStr = summary.totalBytes > 0 ? DownloadRowByteFormatter.string(from: summary.totalBytes) : L10n.t("downloads.row.text.023", "未知大小")
                    Text("\(DownloadRowByteFormatter.string(from: summary.cachedBytes)) / \(totalStr)")
                        .font(.system(size: 11.5)).monospacedDigit()
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                Button(action: onPlay) {
                    HStack(spacing: 5) {
                        PlayVectorIcon(size: 10.5, color: DonbyGlassPalette.primaryText(isLight: isLightMode))
                        Text(L10n.t("common.play", "播放"))
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                    .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 26)
                    .donbyLiquidGlassCapsule()
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onPromoteToOffline) {
                    HStack(spacing: 5) {
                        DownloadVectorIcon(state: summary.isFullyCached ? .completed : .idle, size: 12, color: accentTextColor)
                        Text(summary.isFullyCached ? L10n.t("downloads.row.text.025", "保存至离线库") : L10n.t("downloads.row.text.024", "断点续传下载"))
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accentTextColor)
                    .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 26)
                    .background(accentColor).clipShape(Capsule()).contentShape(Capsule())
                }
                .buttonStyle(.plain)

                ToolbarVectorButton(tooltip: L10n.t("downloads.row.text.026", "清理此项缓存"), action: onRemoveCache) { hovered in
                    TrashVectorIcon(size: 13.5, color: hovered ? DownloadSemanticColor.errorRed : DownloadSemanticColor.errorRed.opacity(0.82))
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(DonbyGlassPalette.cardBackground(for: surfaceStyle))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isHovered ? accentColor.opacity(0.35) : DonbyGlassPalette.cardBorder(for: surfaceStyle), lineWidth: isHovered ? 0.85 : 0.65)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { isHovered = $0 }
        .onTapGesture { onPlay() }
        .contextMenu {
            Button(L10n.t("common.play", "播放")) { onPlay() }
            Button(summary.isFullyCached ? L10n.t("downloads.row.text.025", "保存至离线库") : L10n.t("downloads.row.text.024", "断点续传下载")) { onPromoteToOffline() }
            Divider()
            Button(L10n.t("downloads.row.text.026", "清理此项缓存"), role: .destructive) { onRemoveCache() }
        }
    }
}

// MARK: - Compact Active Transfer Strip

struct CompactActiveTransferStripView: View {
    @Environment(\.donbySurfaceStyle) private var surfaceStyle
    @ObservedObject private var downloadManager = DonbyDownloadManager.shared
    let isLightMode: Bool
    let accentColor: Color
    let accentTextColor: Color
    let onPause: (String) -> Void
    let onResume: (DownloadEntry) -> Void
    let onOpenQueue: () -> Void

    private var activeOrAttentionEntries: [DownloadEntry] {
        downloadManager.entries.filter {
            !$0.isHiddenFromQueue && ($0.status == .downloading || $0.status == .queued || $0.status == .failed)
        }
    }

    var body: some View {
        let allItems = activeOrAttentionEntries
        let items = Array(allItems.prefix(3))
        if !items.isEmpty {
            VStack(spacing: 6) {
                ForEach(items) { entry in
                    let isYielding = downloadManager.isYieldingForPlayback && (entry.status == .downloading || entry.status == .queued)
                    let barColor: Color = entry.status == .failed
                        ? DownloadSemanticColor.errorRed
                        : (isYielding ? DownloadSemanticColor.cautionAmber : accentColor)
                    HStack(spacing: 10) {
                        Circle().fill(barColor).frame(width: 6.5, height: 6.5)

                        Button(action: onOpenQueue) {
                            Text(entry.subtitle.map { "\(entry.title) · \($0)" } ?? entry.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        FractionalProgressBar(
                            fraction: entry.progressFraction,
                            color: barColor,
                            height: 3.5,
                            trackColor: isLightMode ? Color.black.opacity(0.08) : Color.white.opacity(0.12)
                        )
                        .frame(width: 110)

                        Group {
                            if isYielding {
                                Text(L10n.t("downloads.row.text.017", "已为播放让路")).foregroundStyle(DownloadSemanticColor.cautionAmber)
                            } else if entry.status == .downloading && entry.speedMBs > 0.01 {
                                Text(String(format: "%.1f MB/s", entry.speedMBs)).foregroundStyle(accentColor)
                            } else {
                                Text(entry.status.displayTitle)
                                    .foregroundStyle(entry.status == .failed ? DownloadSemanticColor.errorRed : DonbyGlassPalette.secondaryText(isLight: isLightMode))
                            }
                        }
                        .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                        .frame(width: 84, alignment: .trailing)

                        if entry.status == .downloading || entry.status == .queued {
                            Button { onPause(entry.assetKey) } label: {
                                Text(L10n.t("common.pause", "暂停"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                                    .padding(.horizontal, 10).padding(.vertical, 4).frame(minHeight: 24)
                                    .donbyLiquidGlassCapsule().contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button { onResume(entry) } label: {
                                Text(entry.status == .failed ? L10n.t("common.retry", "重试") : L10n.t("downloads.row.text.015", "继续"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(accentTextColor)
                                    .padding(.horizontal, 10).padding(.vertical, 4).frame(minHeight: 24)
                                    .background(accentColor).clipShape(Capsule()).contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(DonbyGlassPalette.cardBackground(for: surfaceStyle))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DonbyGlassPalette.cardBorder(for: surfaceStyle), lineWidth: 0.6))
                }

                if allItems.count > 3 {
                    HStack {
                        Spacer()
                        Button(action: onOpenQueue) {
                            HStack(spacing: 4) {
                                Text(L10n.f("downloads.row.label.027", "查看全部 %@ 项", "\(allItems.count)")).font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                                Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold))
                            }
                            .foregroundStyle(accentColor).padding(.horizontal, 6).padding(.vertical, 2).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 2)
        }
    }
}
