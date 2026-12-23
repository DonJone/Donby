import SwiftUI
import DonbyCore
import DonbyNetwork

extension SeriesCollectionDetailView {
    var logoArtworkResolution: (item: EmbyItem, server: EmbyServerConfig?) {
        if let box = collection?.boxSetItem {
            let boxServer = appState.servers.first(where: { $0.id == collection?.primaryServerId }) ?? effectiveServer
            return (box, boxServer)
        }
        if initialItem.isBoxSet {
            return (initialItem, effectiveServer)
        }
        if let c = collection {
            return (c.makeSyntheticBoxSetItem(), nil)
        }
        let srv = initialItem.id.hasPrefix("tmdb:") ? nil : effectiveServer
        return (initialItem, srv)
    }

    var displayTitle: String {
        let name = collection?.displayName ?? ""
        if !name.isEmpty { return name }
        return SeriesCollectionInfo.cleanedCollectionName(initialItem.name)
    }

    var heroOriginalSubtitle: String {
        let candidate = (collection?.originalName ?? collection?.boxSetItem?.originalTitle ?? initialItem.originalTitle ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, candidate.caseInsensitiveCompare(displayTitle) != .orderedSame else { return "" }
        return candidate
    }

    var displayOverview: String {
        let raw = collection?.overview ?? initialItem.overview ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var sourceCaption: String {
        switch collection?.source {
        case .hybrid:
            return L10n.t("collection.hero.text.001", "Emby 合集 · TMDB 系列")
        case .embyBoxSet:
            return L10n.t("collection.hero.text.002", "Emby 合集")
        case .tmdbCollection:
            return L10n.t("collection.hero.text.003", "TMDB 系列")
        case nil:
            return L10n.t("collection.hero.text.004", "系列合集")
        }
    }

    var averageTMDBRating: Double? {
        guard let parts = collection?.parts, !parts.isEmpty else { return nil }
        let scores = parts.compactMap { part -> Double? in
            let v = part.voteAverage ?? part.matchedItem?.communityRating
            guard let v, v > 0 else { return nil }
            return v
        }
        guard !scores.isEmpty else { return nil }
        return scores.reduce(0, +) / Double(scores.count)
    }

    var releaseYearSpanText: String? {
        guard let parts = collection?.parts else { return nil }
        let years = parts.compactMap(\.displayYear)
        guard let minYear = years.min(), let maxYear = years.max() else { return nil }
        return minYear == maxYear ? "\(minYear)" : "\(minYear) – \(maxYear)"
    }

    var downloadedPartsCount: Int {
        guard let parts = collection?.parts else { return 0 }
        return parts.reduce(into: 0) { count, part in
            if let itemId = part.matchedItem?.id, observedDownloadIndex.completedItemIds.contains(itemId) {
                count += 1
            }
        }
    }

    var firstPlayablePart: SeriesCollectionPart? {
        collection?.parts.first(where: \.isAvailable)
    }

    var nextPlayableOrderIndex: Int? {
        guard let nextId = collection?.nextPlayablePart?.id else { return nil }
        return indexedParts.first(where: { $0.part.id == nextId })?.orderIndex
    }

    var playButtonTitle: String {
        if shouldShowContinueWatching {
            if let idx = nextPlayableOrderIndex, idx > 1 {
                return L10n.f("collection.hero.text.005", "继续观看 · 第 %@ 部", "\(idx)")
            }
            return L10n.t("collection.hero.text.006", "继续观看")
        }
        return L10n.t("collection.hero.text.007", "开始观看")
    }

    func seriesMetaSummaryLine(for c: SeriesCollectionInfo) -> String {
        var segments: [String] = []
        if let span = releaseYearSpanText {
            segments.append(span)
        }
        segments.append(L10n.f("collection.hero.text.008", "共 %@ 部", "\(c.totalCount)"))
        segments.append(L10n.f("collection.hero.text.009", "已收录 %@ 部", "\(c.availableCount)"))
        segments.append(L10n.f("collection.hero.text.010", "已观看 %@ 部", "\(c.playedCount)"))
        return segments.joined(separator: " · ")
    }

    // MARK: - Hero Header

    func heroHeaderSection(
        heroHeight: CGFloat,
        artworkItem: EmbyItem,
        artworkServer: EmbyServerConfig?,
        canvasCol: Color
    ) -> some View {
        let style = appState.surfaceStyle
        let light = appState.isLightMode
        let solidCanvas = DonbyGlassPalette.solidCanvas(for: style)
        let logoArtwork = logoArtworkResolution
        let contentTopOffset = max(210, heroHeight * 0.57)

        return ZStack(alignment: .topLeading) {
            canvasCol

            ZStack(alignment: .top) {
                if style.isFrosted {
                    MediaArtworkView(server: artworkServer, item: artworkItem, kind: .backdrop, maxWidth: 3840, alignment: .top)
                        .frame(maxWidth: .infinity)
                        .frame(height: heroHeight)
                        .clipped()
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0.0),
                                    .init(color: .black, location: 0.40),
                                    .init(color: .black.opacity(0.62), location: 0.58),
                                    .init(color: .black.opacity(0.18), location: 0.78),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                } else {
                    MediaArtworkView(server: artworkServer, item: artworkItem, kind: .backdrop, maxWidth: 3840, alignment: .top)
                        .frame(maxWidth: .infinity)
                        .frame(height: heroHeight)
                        .clipped()

                    LinearGradient(
                        stops: light ? [
                            .init(color: .clear, location: 0.0),
                            .init(color: .clear, location: 0.36),
                            .init(color: solidCanvas.opacity(0.42), location: 0.52),
                            .init(color: solidCanvas.opacity(0.84), location: 0.65),
                            .init(color: solidCanvas.opacity(0.97), location: 0.80),
                            .init(color: solidCanvas, location: 1.0)
                        ] : [
                            .init(color: .clear, location: 0.0),
                            .init(color: .clear, location: 0.42),
                            .init(color: solidCanvas.opacity(0.34), location: 0.56),
                            .init(color: solidCanvas.opacity(0.80), location: 0.70),
                            .init(color: solidCanvas.opacity(0.96), location: 0.84),
                            .init(color: solidCanvas, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: heroHeight)
                    .allowsHitTesting(false)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                Color.clear
                    .frame(height: contentTopOffset)
                    .allowsHitTesting(false)

                ClearLogoHeaderView(
                    server: logoArtwork.server,
                    item: logoArtwork.item,
                    isLightMode: light,
                    showTitle: displayTitle,
                    subtitle: heroOriginalSubtitle
                )
                .shadow(color: Color.black.opacity(light ? 0.16 : 0.0), radius: 5, y: 1.5)
                .frame(minHeight: 58, alignment: .bottomLeading)

                HStack(alignment: .top, spacing: 28) {
                    heroActionColumn

                    heroMetadataColumn(isLight: light)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 16)
        }
        .frame(minHeight: heroHeight, alignment: .topLeading)
    }

    private var heroActionColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 11) {
                if let firstPart = firstPlayablePart, let firstItem = firstPart.matchedItem {
                    let firstServer = appState.servers.first(where: { $0.id == firstPart.matchedServerId }) ?? effectiveServer
                    LiquidGlassCircleButton(
                        systemImage: "arrow.counterclockwise",
                        size: 38,
                        tooltip: L10n.t("collection.hero.text.011", "从第一部开始播放")
                    ) {
                        Task { await appState.startPlayback(item: firstItem, serverOverride: firstServer) }
                    }
                }

                if let boxSet = collection?.boxSetItem {
                    let isFav = boxSet.userData?.isFavorite == true
                    LiquidGlassCircleButton(
                        systemImage: isFav ? "heart.fill" : "heart",
                        iconColor: isFav ? appState.lightSurfaceAccentColor : nil,
                        size: 38,
                        tooltip: L10n.t("collection.hero.text.012", "加入 / 取消收藏")
                    ) {
                        Task { await toggleBoxSetFavorite(boxSet) }
                    }
                }

                LiquidGlassVectorCircleButton(size: 38, tooltip: L10n.t("collection.hero.text.013", "刷新合集信息")) {
                    refreshToken &+= 1
                } icon: {
                    RefreshVectorIcon(
                        size: 14.5,
                        color: Color(red: 0.12, green: 0.12, blue: 0.14),
                        isSpinning: isLoading
                    )
                }
            }

            if let nextPart = collection?.nextPlayablePart, let targetItem = nextPart.matchedItem {
                let targetServer = appState.servers.first(where: { $0.id == nextPart.matchedServerId }) ?? effectiveServer
                LiquidGlassCapsuleButton(
                    title: playButtonTitle,
                    systemImage: "play.fill",
                    tint: nil,
                    progressFraction: targetItem.progressFraction,
                    horizontalPadding: 24,
                    verticalPadding: 11,
                    fontSize: 13.5
                ) {
                    Task { await appState.startPlayback(item: targetItem, serverOverride: targetServer) }
                }
            }
        }
    }

    private func heroMetadataColumn(isLight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 12) {
                if let avg = averageTMDBRating {
                    HStack(spacing: 5) {
                        TMDBStackedBadgeIcon(height: 17)
                        Text(String(format: "%.1f", avg))
                            .font(.system(size: 13.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLight))
                    }
                    .fixedSize()
                    .help(L10n.f("collection.hero.help.014", "TMDB 系列均分 %@ / 10", "\(String(format: "%.1f", avg))"))
                }

                sourceEmblemBadge(isLight: isLight, hasTMDBRating: averageTMDBRating != nil)

                if downloadedPartsCount > 0 {
                    DonbyDownloadedBadgePill(
                        text: L10n.f("collection.hero.text.015", "已下载 %@ 部", "\(downloadedPartsCount)"),
                        isCompleted: true,
                        accentColor: appState.overlayAccentColor,
                        fontSize: 10.5
                    )
                }
            }
            .frame(minHeight: 24, alignment: .leading)

            if let c = collection {
                Text(seriesMetaSummaryLine(for: c))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLight))
                    .lineLimit(1)
            }

            if !displayOverview.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(displayOverview)
                        .font(.system(size: 12.5))
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLight))
                        .lineSpacing(3)
                        .lineLimit(isOverviewExpanded ? nil : 3)
                        .frame(maxWidth: 600, alignment: .leading)

                    if displayOverview.count > 110 {
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) { isOverviewExpanded.toggle() }
                        } label: {
                            Text(isOverviewExpanded ? L10n.t("collection.hero.text.017", "收起") : L10n.t("collection.hero.text.016", "展开"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(appState.lightSurfaceAccentColor)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func sourceEmblemBadge(isLight: Bool, hasTMDBRating: Bool) -> some View {
        HStack(spacing: 5) {
            switch collection?.source {
            case .embyBoxSet, .hybrid:
                EmbyVectorMark(size: 14)
            case .tmdbCollection:
                if !hasTMDBRating {
                    TMDBStackedBadgeIcon(height: 11.5)
                } else {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLight))
                }
            case nil:
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLight))
            }
            Text(sourceCaption)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLight).opacity(0.84))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(isLight ? Color.black.opacity(0.06) : Color.white.opacity(0.10))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(DonbyGlassPalette.separator(isLight: isLight), lineWidth: 0.75)
        )
        .fixedSize()
    }

    private func toggleBoxSetFavorite(_ boxSet: EmbyItem) async {
        let boxServer = appState.servers.first(where: { $0.id == collection?.primaryServerId }) ?? effectiveServer
        let updated = await appState.toggleFavorite(for: boxSet, serverOverride: boxServer)
        guard let current = collection else { return }
        let refreshed = SeriesCollectionInfo(
            id: current.id,
            source: current.source,
            name: current.name,
            originalName: current.originalName,
            overview: current.overview,
            tmdbCollectionId: current.tmdbCollectionId,
            boxSetItem: updated,
            primaryServerId: current.primaryServerId,
            posterURL: current.posterURL,
            backdropURL: current.backdropURL,
            parts: current.parts
        )
        collection = refreshed
        appState.storeSeriesCollection(refreshed, forItemId: initialItem.id)
    }
}
