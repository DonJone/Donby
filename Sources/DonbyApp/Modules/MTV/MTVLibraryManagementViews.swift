import SwiftUI
import DonbyCore
import DonbyMTVModule

// MARK: - Modern Artist Directory View

public struct MTVArtistDirectoryView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var viewModel: MTVViewModel

    private enum ArtistSort: String, CaseIterable {
        case worksCount
        case name
    }

    @State private var artistSort: ArtistSort = .worksCount

    private let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 196), spacing: 16)
    ]

    private var sortedArtists: [MTVArtistSummary] {
        let q = viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = q.isEmpty
            ? viewModel.artists
            : viewModel.artists.filter { $0.name.lowercased().contains(q) }
        switch artistSort {
        case .worksCount:
            return base.sorted {
                if $0.itemCount != $1.itemCount { return $0.itemCount > $1.itemCount }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        case .name:
            return base.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    public var body: some View {
        let style = appState.surfaceStyle
        let isLight = appState.isLightMode

        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.f("mtv.artists.directoryCount", "已识别 %ld 位艺人", sortedArtists.count))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                Spacer()
                DonbySegmentedControl(
                    options: ArtistSort.allCases,
                    selection: $artistSort,
                    isLightMode: isLight,
                    accentColor: appState.accentColor,
                    accentTextColor: appState.accentTextColor,
                    fontSize: 11,
                    horizontalPadding: 9,
                    verticalPadding: 4
                ) { mode in
                    mode == .worksCount
                        ? L10n.t("mtv.artists.sort.works", "按作品数")
                        : L10n.t("mtv.artists.sort.name", "按名称")
                }
            }

            if sortedArtists.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "person.2.slash")
                        .font(.system(size: 28))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    Text(L10n.t("mtv.artists.empty", "暂无已识别艺人，可前往「待整理」自动识别或手动标注"))
                        .font(.system(size: 13))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(sortedArtists) { artist in
                        artistTile(artist: artist, style: style)
                    }
                }
            }
        }
    }

    private func artistTile(artist: MTVArtistSummary, style: DonbySurfaceStyle) -> some View {
        Button {
            viewModel.presentedArtist = artist
        } label: {
            VStack(spacing: 10) {
                MTVArtistPortraitCircle(
                    artist: artist,
                    size: 92,
                    style: style,
                    isSelected: false,
                    accentColor: appState.accentColor
                )

                VStack(spacing: 3) {
                    Text(artist.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                        .lineLimit(1)

                    Text(artistBreakdown(artist))
                        .font(.system(size: 11))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 16)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DonbyGlassPalette.cardBackground(for: style))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7)
            )
        }
        .buttonStyle(.plain)
    }

    private func artistBreakdown(_ artist: MTVArtistSummary) -> String {
        var parts: [String] = []
        if artist.concertCount > 0 { parts.append("\(artist.concertCount) 演唱会") }
        if artist.musicVideoCount > 0 { parts.append("\(artist.musicVideoCount) MV") }
        if artist.audioTrackCount > 0 { parts.append("\(artist.audioTrackCount) 音频") }
        return parts.isEmpty ? "\(artist.itemCount) 项" : parts.joined(separator: " · ")
    }
}

// MARK: - Shared Artist Portrait Circle (Real Portrait or Refined Monogram, Never Random Posters)

public struct MTVArtistPortraitCircle: View {
    public let artist: MTVArtistSummary
    public let size: CGFloat
    public let style: DonbySurfaceStyle
    public let isSelected: Bool
    public let accentColor: Color

    public init(
        artist: MTVArtistSummary,
        size: CGFloat,
        style: DonbySurfaceStyle,
        isSelected: Bool,
        accentColor: Color
    ) {
        self.artist = artist
        self.size = size
        self.style = style
        self.isSelected = isSelected
        self.accentColor = accentColor
    }

    public var body: some View {
        ZStack {
            Circle()
                .fill(DonbyGlassPalette.cardBackground(for: style))
                .frame(width: size, height: size)

            if let avatarURL = artist.avatarURL, !avatarURL.isEmpty {
                MediaArtworkView(
                    server: nil,
                    item: EmbyItem(id: "mtv-artist-\(artist.id)", name: artist.name, uhdPosterURL: avatarURL),
                    kind: .primary,
                    maxWidth: Int(size * 2.5)
                )
                .frame(width: size, height: size)
                .clipShape(Circle())
            } else {
                Text(monogram(for: artist.name))
                    .font(.system(size: size * 0.34, weight: .bold, design: .rounded))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style).opacity(0.75))
            }
        }
        .overlay(
            Circle().strokeBorder(
                isSelected ? accentColor : DonbyGlassPalette.cardBorder(for: style),
                lineWidth: isSelected ? 2.2 : 0.8
            )
        )
    }

    private func monogram(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "M" }
        let words = trimmed.split(separator: " ")
        if words.count >= 2,
           let a = words[0].first, let b = words[1].first,
           a.isASCII && b.isASCII {
            return "\(a)\(b)".uppercased()
        }
        return String(trimmed.prefix(1)).uppercased()
    }
}

// MARK: - Unmatched Metadata Triage View

public struct MTVUnmatchedTriageView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var viewModel: MTVViewModel

    public var body: some View {
        let style = appState.surfaceStyle
        let isLight = appState.isLightMode
        let list = viewModel.unmatchedItems

        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.f("mtv.triage.title", "待识别与整理（%ld 项）", list.count))
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                    Text(L10n.t("mtv.triage.subtitle", "通过演职员表与公开音乐目录自动补全艺人，或点击单项手动标注。"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                }
                Spacer()
                LiquidGlassCapsuleButton(
                    title: viewModel.isEnrichingMetadata
                        ? L10n.t("mtv.triage.enriching", "识别中...")
                        : L10n.t("mtv.triage.autoEnrich", "自动识别全部"),
                    systemImage: "wand.and.stars",
                    tint: appState.accentColor,
                    textColorOverride: appState.accentTextColor,
                    horizontalPadding: 13,
                    verticalPadding: 6,
                    fontSize: 12,
                    smokedDark: !isLight
                ) {
                    viewModel.triggerManualEnrichment(appState: appState)
                }
                .disabled(viewModel.isEnrichingMetadata || list.isEmpty)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DonbyGlassPalette.cardBackground(for: style))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7)
            )

            if list.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.seal")
                        .font(.system(size: 28))
                        .foregroundStyle(appState.accentColor)
                    Text(L10n.t("mtv.triage.allClean", "所有内容均已归属艺人，媒体库整理完毕。"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
            } else {
                VStack(spacing: 8) {
                    ForEach(list) { item in
                        HStack(spacing: 12) {
                            MediaArtworkView(
                                server: nil,
                                item: EmbyItem(
                                    id: item.id,
                                    name: item.title,
                                    uhdPosterURL: item.artworkURL,
                                    uhdBackdropURL: item.backdropURL
                                ),
                                kind: .backdrop,
                                maxWidth: 240
                            )
                            .frame(width: 88, height: 50)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(item.sourceName)
                                    Text("·")
                                    Text(item.contentKind.displayTitle)
                                    if let year = item.year {
                                        Text("· \(year)")
                                    }
                                }
                                .font(.system(size: 11))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                            }

                            Spacer()

                            LiquidGlassCapsuleButton(
                                title: L10n.t("mtv.action.editMetadata", "标注艺人"),
                                systemImage: "pencil",
                                horizontalPadding: 11,
                                verticalPadding: 5,
                                fontSize: 11.5,
                                smokedDark: !isLight
                            ) {
                                viewModel.editingMetadataItem = item
                            }
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(DonbyGlassPalette.cardBackground(for: style))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.6)
                        )
                    }
                }
            }
        }
    }
}

// MARK: - Per-Item Metadata Editor Sheet

public struct MTVMetadataEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appState: AppState
    @ObservedObject var viewModel: MTVViewModel
    let item: MTVMediaItem

    @State private var titleText: String
    @State private var artistText: String
    @State private var albumText: String
    @State private var yearText: String
    @State private var contentKind: MTVContentKind

    public init(viewModel: MTVViewModel, item: MTVMediaItem) {
        self.viewModel = viewModel
        self.item = item
        _titleText = State(initialValue: item.title)
        _artistText = State(initialValue: item.artist)
        _albumText = State(initialValue: item.album ?? "")
        _yearText = State(initialValue: item.year.map(String.init) ?? "")
        _contentKind = State(initialValue: item.contentKind)
    }

    public var body: some View {
        let style = appState.surfaceStyle
        let isLight = appState.isLightMode

        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.t("mtv.editor.title", "编辑音乐元数据"))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(DonbyGlassPalette.cardBackground(for: style)))
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 10) {
                fieldRow(label: L10n.t("mtv.editor.artist", "艺人 / 乐队"), text: $artistText, style: style)

                if !viewModel.artists.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(viewModel.artists.prefix(12)) { existing in
                                Button {
                                    artistText = existing.name
                                } label: {
                                    Text(existing.name)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(Capsule().fill(DonbyGlassPalette.cardBackground(for: style)))
                                        .overlay(Capsule().strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.6))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                fieldRow(label: L10n.t("mtv.editor.itemTitle", "标题"), text: $titleText, style: style)
                fieldRow(label: L10n.t("mtv.editor.album", "专辑 / 巡演"), text: $albumText, style: style)
                fieldRow(label: L10n.t("mtv.editor.year", "年份"), text: $yearText, style: style)

                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.t("mtv.editor.kind", "内容类型"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    DonbySegmentedControl(
                        options: MTVContentKind.allCases,
                        selection: $contentKind,
                        isLightMode: isLight,
                        accentColor: appState.accentColor,
                        accentTextColor: appState.accentTextColor,
                        fontSize: 11.5,
                        horizontalPadding: 10,
                        verticalPadding: 5
                    ) { $0.displayTitle }
                }
            }

            Spacer(minLength: 4)

            HStack {
                if item.artistConfidence == .userManual {
                    Button {
                        viewModel.clearMetadataOverride(for: item)
                        dismiss()
                    } label: {
                        Text(L10n.t("mtv.editor.reset", "恢复自动识别"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                LiquidGlassCapsuleButton(
                    title: L10n.t("common.save", "保存"),
                    systemImage: "checkmark",
                    tint: appState.accentColor,
                    textColorOverride: appState.accentTextColor,
                    horizontalPadding: 16,
                    verticalPadding: 6.5,
                    fontSize: 12.5,
                    smokedDark: !isLight
                ) {
                    viewModel.saveMetadataOverride(
                        for: item,
                        title: titleText,
                        artist: artistText,
                        album: albumText,
                        yearText: yearText,
                        contentKind: contentKind
                    )
                    dismiss()
                }
            }
        }
        .padding(22)
        .frame(width: 460, height: 420)
        .background(DonbyGlassPalette.canvas(for: style))
    }

    private func fieldRow(label: String, text: Binding<String>, style: DonbySurfaceStyle) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(DonbyGlassPalette.secondaryText(for: style))
            TextField("", text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(DonbyGlassPalette.primaryText(for: style))
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(DonbyGlassPalette.cardBackground(for: style))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(DonbyGlassPalette.cardBorder(for: style), lineWidth: 0.7)
                )
        }
    }
}
