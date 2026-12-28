import SwiftUI
import DonbyCore

// MARK: - Cross-Server Artist Detail Sheet

public struct MTVArtistDetailSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: MTVViewModel
    let artist: MTVArtistSummary

    public init(viewModel: MTVViewModel, artist: MTVArtistSummary) {
        self.viewModel = viewModel
        self.artist = artist
    }

    public var body: some View {
        let style = appState.surfaceStyle
        let groups = viewModel.artistItems(for: artist)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().fill(DonbyGlassPalette.cardBackground(for: style))
                    if let url = artist.avatarURL, !url.isEmpty {
                        MediaArtworkView(
                            server: nil,
                            item: EmbyItem(id: "artist-sheet-\(artist.id)", name: artist.name, uhdPosterURL: url),
                            kind: .primary,
                            maxWidth: 200
                        )
                        .clipShape(Circle())
                    } else {
                        Text(String(artist.name.prefix(1)).uppercased())
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    }
                }
                .frame(width: 60, height: 60)

                VStack(alignment: .leading, spacing: 4) {
                    Text(artist.name)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Text(
                        L10n.f(
                            "mtv.artist.stats",
                            "演唱会 %ld · MV %ld · 音频 %ld · 来自 %ld 个源",
                            groups.concerts.count,
                            groups.musicVideos.count,
                            groups.audioTracks.count,
                            artist.sourceIds.count
                        )
                    )
                    .font(.system(size: 12))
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
            .padding(20)

            Divider().opacity(0.14)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !groups.concerts.isEmpty {
                        sectionList(title: L10n.t("mtv.kind.concert", "演唱会"), items: groups.concerts, style: style)
                    }
                    if !groups.musicVideos.isEmpty {
                        sectionList(title: L10n.t("mtv.kind.mv", "MV"), items: groups.musicVideos, style: style)
                    }
                    if !groups.audioTracks.isEmpty {
                        sectionList(title: L10n.t("mtv.artist.albumsAndTracks", "专辑与单曲"), items: groups.audioTracks, style: style)
                    }
                    if groups.concerts.isEmpty && groups.musicVideos.isEmpty && groups.audioTracks.isEmpty {
                        Text(L10n.t("mtv.artist.empty", "当前源下暂无该艺人的可播放内容。"))
                            .font(.system(size: 13))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                            .padding(.vertical, 32)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 680, height: 520)
        .background(DonbyWindowBackdrop(style: style, role: .sheet))
    }

    private func sectionList(title: String, items: [MTVMediaItem], style: DonbySurfaceStyle) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(DonbyGlassPalette.primaryText(for: style))

            VStack(spacing: 6) {
                ForEach(items) { item in
                    HStack(spacing: 12) {
                        Image(systemName: item.contentKind.systemImage)
                            .font(.system(size: 14))
                            .foregroundStyle(appState.accentColor)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text(item.sourceName)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(appState.accentColor)
                                if let album = item.album, !album.isEmpty {
                                    Text(album)
                                        .font(.system(size: 11))
                                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                }
                                if let dur = item.durationSeconds, dur > 0 {
                                    Text(MTVFormatters.formatDuration(dur))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                }
                            }
                        }

                        Spacer()

                        Button {
                            viewModel.enqueueItem(item)
                        } label: {
                            Image(systemName: "text.badge.plus")
                                .font(.system(size: 12.5))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        }
                        .buttonStyle(.plain)

                        Button {
                            viewModel.playItem(item, appState: appState)
                            dismiss()
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(appState.accentTextColor)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(appState.accentColor))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(DonbyGlassPalette.cardBackground(for: style))
                    )
                }
            }
        }
    }
}

// MARK: - User Playlists & Up-Next Queue Sheet

public struct MTVPlaylistsAndQueueSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: MTVViewModel

    private enum Tab: Hashable, CaseIterable {
        case queue
        case playlists
    }

    @State private var activeTab: Tab = .queue
    @State private var newPlaylistName: String = ""
    @State private var selectedPlaylistId: String? = nil

    public init(viewModel: MTVViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let style = appState.surfaceStyle
        let isLight = appState.isLightMode

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.t("mtv.playlistsQueue.header", "歌单与待播队列"))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                Spacer()
                DonbySegmentedControl(
                    options: Tab.allCases,
                    selection: $activeTab,
                    isLightMode: isLight,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    fontSize: 11.5
                ) { tab in
                    switch tab {
                    case .queue: return L10n.t("mtv.queue.title", "待播队列")
                    case .playlists: return L10n.t("mtv.playlists.title", "自定义歌单")
                    }
                }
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

            Divider().opacity(0.14)

            if activeTab == .queue {
                queueBody(style: style, isLight: isLight)
            } else {
                playlistsBody(style: style, isLight: isLight)
            }
        }
        .frame(width: 660, height: 480)
        .background(DonbyWindowBackdrop(style: style, role: .sheet))
    }

    private func queueBody(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.f("mtv.queue.count", "%ld 首待播放", viewModel.upNextQueue.count))
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                Spacer()
                if !viewModel.upNextQueue.isEmpty {
                    Button(L10n.t("mtv.queue.playNext", "立即播放队首")) {
                        viewModel.playNextFromQueue(appState: appState)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(appState.accentColor)

                    Button(L10n.t("mtv.queue.clear", "清空队列")) {
                        viewModel.clearQueue()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)

            if viewModel.upNextQueue.isEmpty {
                Text(L10n.t("mtv.queue.empty", "待播队列为空，可在舞台卡片上点击加入待播。"))
                    .font(.system(size: 13))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(viewModel.upNextQueue) { item in
                            HStack(spacing: 10) {
                                Image(systemName: item.contentKind.systemImage)
                                    .foregroundStyle(appState.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                                    Text("\(item.artist) · \(item.sourceName)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                }
                                Spacer()
                                Button {
                                    viewModel.playItem(item, appState: appState)
                                    viewModel.removeFromQueue(itemId: item.id)
                                } label: {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(appState.accentColor)
                                }
                                .buttonStyle(.plain)
                                Button {
                                    viewModel.removeFromQueue(itemId: item.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 9).fill(DonbyGlassPalette.cardBackground(for: style)))
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
                }
            }
        }
    }

    private func playlistsBody(style: DonbySurfaceStyle, isLight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                TextField(L10n.t("mtv.playlists.newPlaceholder", "输入新歌单名称..."), text: $newPlaylistName)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(RoundedRectangle(cornerRadius: 8).fill(DonbyGlassPalette.cardBackground(for: style)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7))
                LiquidGlassCapsuleButton(
                    title: L10n.t("mtv.playlists.create", "创建"),
                    systemImage: "plus",
                    horizontalPadding: 12,
                    verticalPadding: 6,
                    fontSize: 12,
                    smokedDark: !isLight
                ) {
                    viewModel.createPlaylist(name: newPlaylistName)
                    newPlaylistName = ""
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)

            if viewModel.customPlaylists.isEmpty {
                Text(L10n.t("mtv.playlists.empty", "尚未创建歌单。"))
                    .font(.system(size: 13))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(viewModel.customPlaylists) { playlist in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(playlist.name)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                                    Text("\(playlist.entries.count)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                    Spacer()
                                    Button {
                                        viewModel.deletePlaylist(id: playlist.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                    }
                                    .buttonStyle(.plain)
                                }

                                ForEach(playlist.entries) { entry in
                                    HStack(spacing: 8) {
                                        Text(entry.chapterTitle ?? entry.item.title)
                                            .font(.system(size: 12))
                                            .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                                            .lineLimit(1)
                                        Spacer()
                                        Button {
                                            viewModel.playItem(entry.item, appState: appState, startSeconds: entry.startSeconds ?? 0)
                                        } label: {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(appState.accentColor)
                                        }
                                        .buttonStyle(.plain)
                                        Button {
                                            viewModel.removeEntry(id: entry.id, fromPlaylist: playlist.id)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 10))
                                                .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 10).fill(DonbyGlassPalette.cardBackground(for: style)))
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
                }
            }
        }
    }
}

// MARK: - UHDNow Custom Partition Picker Sheet

public struct MTVUHDPartitionPickerSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: MTVViewModel

    @State private var isLoading: Bool = false
    @State private var partitionsByServerId: [String: [MTVLibraryPartitionOption]] = [:]

    public init(viewModel: MTVViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let style = appState.surfaceStyle
        let uhdServers = appState.servers.filter { $0.type == .uhdNative }

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("mtv.uhdPartitions.title", "UHDNow 演唱会分区映射"))
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Text(L10n.t("mtv.uhdPartitions.subtitle", "未勾选自定义分区时，将自动匹配名称包含演唱会/现场/音乐的分区。"))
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

            Divider().opacity(0.14)

            if uhdServers.isEmpty {
                Text(L10n.t("mtv.uhdPartitions.noServers", "当前未配置 UHDNow 服务器，或纯核心构建下未启用 UHD 模块。"))
                    .font(.system(size: 13))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(uhdServers) { server in
                            let sid = server.id.uuidString
                            let options = partitionsByServerId[sid] ?? []
                            let selectedSet = Set(viewModel.customUHDPartitionsByServerId[sid] ?? [])

                            VStack(alignment: .leading, spacing: 8) {
                                Text(server.name.isEmpty ? "UHDNow" : server.name)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))

                                if options.isEmpty {
                                    Text(L10n.t("mtv.uhdPartitions.noPartitions", "暂未获取到分区列表（桥接未注册或网络不可达）。"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                                } else {
                                    ForEach(options) { opt in
                                        let isChecked = selectedSet.contains(opt.id)
                                        Button {
                                            var next = selectedSet
                                            if isChecked { next.remove(opt.id) } else { next.insert(opt.id) }
                                            viewModel.setCustomUHDPartitions(serverId: sid, partitionIds: Array(next).sorted())
                                        } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                                    .foregroundStyle(isChecked ? appState.accentColor : DonbyGlassPalette.secondaryText(for: style))
                                                Text(opt.title)
                                                    .font(.system(size: 12.5))
                                                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                                                if opt.isAutoMatchedConcert {
                                                    Text(L10n.t("mtv.uhdPartitions.autoBadge", "自动匹配"))
                                                        .font(.system(size: 10, weight: .semibold))
                                                        .foregroundStyle(appState.accentColor)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(Capsule().fill(appState.accentColor.opacity(0.14)))
                                                }
                                                Spacer()
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(RoundedRectangle(cornerRadius: 8).fill(DonbyGlassPalette.cardBackground(for: style)))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                    .padding(18)
                }
            }
        }
        .frame(width: 560, height: 420)
        .background(DonbyWindowBackdrop(style: style, role: .sheet))
        .task {
            isLoading = true
            defer { isLoading = false }
            guard let bridge = DonbyMTVSourceRegistry.shared.uhdBridge() else { return }
            var map: [String: [MTVLibraryPartitionOption]] = [:]
            for server in uhdServers {
                map[server.id.uuidString] = await bridge.fetchPartitions(server: server)
            }
            partitionsByServerId = map
        }
    }
}
