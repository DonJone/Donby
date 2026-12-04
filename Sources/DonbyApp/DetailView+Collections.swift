import SwiftUI
import DonbyCore
import DonbyNetwork

extension DetailView {
    private static let seriesPosterWidth: CGFloat = 148
    private static let seriesPosterHeight: CGFloat = 222
    private static let seriesPosterCornerRadius: CGFloat = 10

    func collectionMatchesItem(_ collection: SeriesCollectionInfo, item target: EmbyItem) -> Bool {
        if collection.boxSetItem?.id == target.id { return true }
        return collection.parts.contains { part in
            if part.matchedItem?.id == target.id { return true }
            if let partTmdb = part.tmdbId, let targetTmdb = target.tmdbIntId, partTmdb == targetTmdb {
                return true
            }
            return false
        }
    }

    @MainActor
    func loadSeriesCollectionIfNeeded() async {
        activeSeriesCollectionTask?.cancel()
        activeSeriesCollectionTask = nil

        let currentItem = self.item
        if let existing = seriesCollection, !collectionMatchesItem(existing, item: currentItem) {
            seriesCollection = nil
        }

        guard !currentItem.isBoxSet, !currentItem.isEpisode else {
            seriesCollection = nil
            return
        }

        let server = effectiveDetailServer
        let loggedIn = appState.loggedInServers

        let task = Task {
            let resolved = await TMDBCollectionService.shared.resolveCollectionForItem(
                item: currentItem,
                server: server,
                allLoggedInServers: loggedIn
            )
            guard !Task.isCancelled, self.item.id == currentItem.id else { return }
            if let info = resolved,
               info.parts.count >= 2 || (info.source == .embyBoxSet && !info.parts.isEmpty) {
                appState.storeSeriesCollection(info, forItemId: currentItem.id)
                self.seriesCollection = info
            } else {
                self.seriesCollection = nil
            }
        }
        activeSeriesCollectionTask = task

        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        if activeSeriesCollectionTask == task {
            activeSeriesCollectionTask = nil
        }
    }

    @ViewBuilder
    var seriesCollectionSection: some View {
        if let collection = seriesCollection, !collection.parts.isEmpty {
            let isLight = appState.isLightMode
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("所属系列")
                            .font(.system(size: 16.5, weight: .bold))
                            .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLight))

                        if !collection.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("·")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLight))
                            Text(collection.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLight).opacity(0.9))
                                .lineLimit(1)
                        }

                        Text("已收录 \(collection.availableCount)/\(collection.totalCount) 部")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLight))
                            .padding(.leading, 2)
                    }

                    Spacer(minLength: 12)

                    Button {
                        appState.openSeriesCollection(collection)
                    } label: {
                        HStack(spacing: 4) {
                            Text("查看全部")
                                .font(.system(size: 12, weight: .semibold))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLight))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule(style: .continuous)
                                .fill(DonbyGlassPalette.cardBackground(isLight: isLight))
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(DonbyGlassPalette.separator(isLight: isLight), lineWidth: 0.75)
                        )
                        .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .contentShape(Capsule(style: .continuous))
                }
                .padding(.horizontal, 28)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 15) {
                        ForEach(Array(collection.parts.enumerated()), id: \.element.id) { idx, part in
                            seriesCollectionPartCard(part: part, index: idx)
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    @ViewBuilder
    private func seriesCollectionPartCard(part: SeriesCollectionPart, index: Int) -> some View {
        let isCurrent = (part.matchedItem?.id == item.id)
            || (part.tmdbId != nil && part.tmdbId == item.tmdbIntId)

        if let matched = part.matchedItem {
            let owningServer = appState.servers.first(where: { $0.id == part.matchedServerId }) ?? effectiveDetailServer
            let appearance = appState.cardAppearance(for: owningServer, downloadStatusIndex: observedDownloadIndex)
            let isCrossServer = part.matchedServerId != nil && part.matchedServerId != effectiveDetailServer?.id
            let crossServerName = part.matchedServerName?.trimmingCharacters(in: .whitespacesAndNewlines)

            ZStack(alignment: .topLeading) {
                PosterCardView(
                    item: matched,
                    width: Self.seriesPosterWidth,
                    appearance: appearance,
                    onSelect: {
                        if !isCurrent {
                            appState.openDetail(for: matched, serverId: part.matchedServerId ?? owningServer?.id)
                        }
                    }
                )
                .equatable()

                if isCurrent {
                    RoundedRectangle(cornerRadius: Self.seriesPosterCornerRadius, style: .continuous)
                        .strokeBorder(appState.accentColor, lineWidth: 2)
                        .frame(width: Self.seriesPosterWidth, height: Self.seriesPosterHeight)
                        .allowsHitTesting(false)
                }

                VStack(alignment: .leading, spacing: 4) {
                    if isCurrent {
                        smokedGlassBadge("当前")
                    }
                    if isCrossServer, let name = crossServerName, !name.isEmpty {
                        smokedGlassBadge(name)
                    }
                }
                .padding(7)
                .frame(width: Self.seriesPosterWidth, alignment: .leading)
                .allowsHitTesting(false)
            }
        } else {
            uncollectedSeriesPartCard(part: part, index: index)
        }
    }

    private func uncollectedSeriesPartCard(part: SeriesCollectionPart, index: Int) -> some View {
        let synthetic = EmbyItem(
            id: "tmdb-movie-\(part.tmdbId ?? index)",
            name: part.displayTitle,
            type: "Movie",
            productionYear: part.displayYear,
            uhdPosterURL: part.posterURL
        )
        let isLight = appState.isLightMode
        let subtitleText = part.displayYear.map { "\($0)" } ?? "未收录"

        return VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                MediaArtworkView(server: nil, item: synthetic, kind: .primary, maxWidth: 420)
                    .frame(width: Self.seriesPosterWidth, height: Self.seriesPosterHeight)
                    .opacity(0.56)
                    .clipShape(RoundedRectangle(cornerRadius: Self.seriesPosterCornerRadius, style: .continuous))

                RoundedRectangle(cornerRadius: Self.seriesPosterCornerRadius, style: .continuous)
                    .strokeBorder(DonbyGlassPalette.separator(isLight: isLight), lineWidth: 0.75)
                    .frame(width: Self.seriesPosterWidth, height: Self.seriesPosterHeight)

                smokedGlassBadge("未收录")
                    .padding(7)
            }
            .frame(width: Self.seriesPosterWidth, height: Self.seriesPosterHeight)

            VStack(alignment: .leading, spacing: 2) {
                Text(part.displayTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLight).opacity(0.75))
                    .lineLimit(1)

                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLight))
                    .lineLimit(1)
            }
            .frame(width: Self.seriesPosterWidth, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            appState.showToast("当前已登录服务器未收录《\(part.displayTitle)》", icon: "film")
        }
    }

    private func smokedGlassBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(Color.black.opacity(0.68), in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
            )
    }
}
