import Foundation
import DonbyCore

/// One bangumi episode plus its server episode number (only bangumi/:id provides it).
struct DanmakuBangumiEpisode: Sendable {
    let option: DanmakuEpisodeOption
    let number: Int?
}

/// Per-call state: attempt counter and time budget from DanmakuPriorityPolicy.
struct DanmakuAutoLoadRun {
    let item: EmbyItem
    let priority: DanmakuPrioritySettings
    let keyword: String
    let season: Int?
    let deadline: Double
    var attempts = 0

    init(item: EmbyItem, priority: DanmakuPrioritySettings) {
        self.item = item
        self.priority = priority
        self.keyword = (item.isEpisode ? (item.seriesName ?? item.name) : item.name)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.season = item.isEpisode ? item.parentIndexNumber : nil
        self.deadline = ProcessInfo.processInfo.systemUptime + DanmakuPriorityPolicy.totalBudgetSeconds
    }

    var canContinue: Bool {
        !Task.isCancelled
            && attempts < DanmakuPriorityPolicy.maxCommentAttempts
            && ProcessInfo.processInfo.systemUptime < deadline
    }
}

// MARK: - Priority-Aware Auto Loader

extension DanmakuClient {
    private enum SourceStep {
        case done(DanmakuAutoLoadResult?)
        case skipped
    }

    /// Auto-matches a movie or episode across the effective danmaku sources.
    /// `sourceFirst` walks sources in order (with `.default` this matches the previous behaviour);
    /// `platformFirst` pools search candidates from every source and ranks them by platform first.
    public func autoLoadComments(
        sources: [DanmakuSourceConfig],
        item: EmbyItem,
        mediaSource: MediaSourceInfo?,
        priority: DanmakuPrioritySettings = .default
    ) async -> DanmakuAutoLoadResult? {
        let resolved = DanmakuPriorityPolicy.resolveSources(sources)
        guard !resolved.isEmpty else { return nil }
        var run = DanmakuAutoLoadRun(item: item, priority: priority)

        if let bound = await loadManualBinding(sources: resolved, run: &run) {
            return bound
        }
        let platformFirst = priority.mode == .platformFirst
        if platformFirst, let pooled = await loadPlatformFirst(sources: resolved, run: &run) {
            return pooled
        }
        for source in resolved {
            guard run.canContinue else { return nil }
            if let hit = await loadFromSource(source, mediaSource: mediaSource, searchHere: !platformFirst, run: &run) {
                return hit
            }
        }
        return nil
    }

    /// A manual series binding preserves the user's chosen anime when switching episodes.
    private func loadManualBinding(
        sources: [DanmakuSourceConfig],
        run: inout DanmakuAutoLoadRun
    ) async -> DanmakuAutoLoadResult? {
        let seriesKey = Self.seriesBindingKey(for: run.item)
        guard run.item.isEpisode, !seriesKey.isEmpty,
              let binding = await DanmakuSessionCache.shared.manualBinding(for: seriesKey),
              let source = sources.first(where: { $0.id == binding.sourceId }) else { return nil }
        let episodes = binding.episodes.map { DanmakuBangumiEpisode(option: $0, number: nil) }
        guard let chosen = Self.pickEpisode(from: episodes, for: run.item) else { return nil }
        return await attemptComments(
            source: source,
            episodeId: chosen.episodeId,
            label: "\(binding.animeTitle) · \(chosen.episodeTitle)",
            platform: chosen.platform,
            run: &run
        )
    }

    /// Pools search candidates from every source, ranks them platform first, then tries them in order.
    private func loadPlatformFirst(
        sources: [DanmakuSourceConfig],
        run: inout DanmakuAutoLoadRun
    ) async -> DanmakuAutoLoadResult? {
        guard !run.keyword.isEmpty else { return nil }
        typealias Candidate = (source: DanmakuSourceConfig, anime: DanmakuAnimeMatch, quality: Int)
        var pool: [Candidate] = []
        for source in sources {
            guard run.canContinue else { break }
            if case .done(let result?) = await loadCached(source: source, run: &run) {
                return result
            }
            guard let results = try? await searchAnime(source: source, keyword: run.keyword) else { continue }
            let item = run.item
            pool += results.map { (source: source, anime: $0, quality: Self.animeQuality($0, for: item)) }
        }
        let ranked = DanmakuPriorityPolicy.rankCandidates(
            pool,
            platform: { $0.anime.platform },
            quality: { $0.quality },
            settings: run.priority
        )
        for candidate in ranked {
            guard run.canContinue else { return nil }
            if case .done(let result?) = await loadAnime(candidate.anime, source: candidate.source, run: &run) {
                return result
            }
        }
        return nil
    }

    /// One source: cached bangumi, ranked keyword candidates (series), fileName match, ranked keyword
    /// candidates (movies). Only a non-empty result ends the walk; failures move on within the budget.
    private func loadFromSource(
        _ source: DanmakuSourceConfig,
        mediaSource: MediaSourceInfo?,
        searchHere: Bool,
        run: inout DanmakuAutoLoadRun
    ) async -> DanmakuAutoLoadResult? {
        let item = run.item
        if case .done(let result?) = await loadCached(source: source, run: &run) { return result }
        if searchHere, item.isEpisode {
            for anime in await rankedAnime(source: source, run: run) {
                if case .done(let result?) = await loadAnime(anime, source: source, run: &run) { return result }
            }
        }

        let matches = (try? await match(
            source: source,
            fileName: Self.matchQueryName(item: item, mediaSource: mediaSource),
            fileSize: mediaSource?.size ?? 0,
            videoDurationSeconds: Int(item.durationSeconds)
        )) ?? []
        let rankedMatches = DanmakuPriorityPolicy.rankCandidates(
            matches,
            platform: { $0.platform },
            quality: { _ in 0 },
            settings: run.priority
        )
        if let best = rankedMatches.first, let epId = best.episodeId {
            let label = [best.animeTitle, best.episodeTitle ?? ""]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            if let hit = await attemptComments(
                source: source,
                episodeId: epId,
                label: label.isEmpty ? item.name : label,
                platform: DanmakuSourceTagExtractor.resolvePlatform(
                    episodeTitle: best.episodeTitle,
                    animeTitle: best.animeTitle,
                    explicitSource: nil
                ),
                run: &run
            ) { return hit }
        }

        guard searchHere, !item.isEpisode else { return nil }
        for anime in await rankedAnime(source: source, run: run) {
            if case .done(let result?) = await loadAnime(anime, source: source, run: &run) { return result }
        }
        return nil
    }

    /// Cached bangumi chosen earlier under the same priority settings (0 ms when switching episodes).
    private func loadCached(source: DanmakuSourceConfig, run: inout DanmakuAutoLoadRun) async -> SourceStep {
        guard !run.keyword.isEmpty,
              let cached = await DanmakuSessionCache.shared.cachedBangumi(
                  sourceId: source.id,
                  keyword: run.keyword,
                  season: run.season,
                  priorityFingerprint: run.priority.fingerprint
              ),
              let chosen = Self.pickEpisode(from: cached.episodes, for: run.item) else { return .skipped }
        return .done(await attemptComments(
            source: source,
            episodeId: chosen.episodeId,
            label: "\(cached.animeTitle) · \(chosen.episodeTitle)",
            platform: chosen.platform ?? cached.platform,
            run: &run
        ))
    }

    /// Fetches the anime's episodes, picks the item's episode and loads its comments.
    /// The bangumi is cached only when comments were actually found.
    private func loadAnime(
        _ anime: DanmakuAnimeMatch,
        source: DanmakuSourceConfig,
        run: inout DanmakuAutoLoadRun
    ) async -> SourceStep {
        guard run.canContinue,
              let episodes = try? await fetchBangumiDetailed(
                  source: source,
                  animeId: anime.animeId,
                  fallbackPlatform: anime.platform
              ),
              !episodes.isEmpty,
              let chosen = Self.pickEpisode(from: episodes, for: run.item) else { return .skipped }
        let result = await attemptComments(
            source: source,
            episodeId: chosen.episodeId,
            label: "\(anime.animeTitle) · \(chosen.episodeTitle)",
            platform: chosen.platform ?? anime.platform,
            run: &run
        )
        if result != nil, !run.keyword.isEmpty {
            await DanmakuSessionCache.shared.storeBangumi(
                sourceId: source.id,
                keyword: run.keyword,
                season: run.season,
                value: .init(
                    animeTitle: anime.animeTitle,
                    platform: anime.platform,
                    episodes: episodes,
                    priorityFingerprint: run.priority.fingerprint
                )
            )
        }
        return .done(result)
    }

    /// One counted comment attempt; nil when the budget is spent, the request fails or it is empty.
    private func attemptComments(
        source: DanmakuSourceConfig,
        episodeId: Int,
        label: String,
        platform: DanmakuPlatform?,
        run: inout DanmakuAutoLoadRun
    ) async -> DanmakuAutoLoadResult? {
        guard run.canContinue else { return nil }
        run.attempts += 1
        guard let comments = try? await fetchComments(source: source, commentId: episodeId),
              !comments.isEmpty else { return nil }
        return DanmakuAutoLoadResult(
            source: source,
            matchedTitle: label,
            episodeId: episodeId,
            comments: comments,
            platform: platform
        )
    }

    private func rankedAnime(source: DanmakuSourceConfig, run: DanmakuAutoLoadRun) async -> [DanmakuAnimeMatch] {
        guard !run.keyword.isEmpty,
              let results = try? await searchAnime(source: source, keyword: run.keyword) else { return [] }
        let item = run.item
        return DanmakuPriorityPolicy.rankCandidates(
            results,
            platform: { $0.platform },
            quality: { Self.animeQuality($0, for: item) },
            settings: run.priority
        )
    }

    // MARK: Matching helpers

    /// Previous pickBestAnime as a score: 1 for a season-hint title match (season > 1), else 0.
    /// Ranked with original order as the tiebreak, `.default` picks exactly what it picked before.
    static func animeQuality(_ anime: DanmakuAnimeMatch, for item: EmbyItem) -> Int {
        guard item.isEpisode, let season = item.parentIndexNumber, season > 1 else { return 0 }
        let hints = ["第\(season)季", "第 \(season) 季", "Season \(season)", "S\(season)", " \(season)"]
        return hints.contains { anime.animeTitle.localizedCaseInsensitiveContains($0) } ? 1 : 0
    }

    /// Movies take the first episode. Series: episodeNumber, then a unique title number, then the
    /// index; nil when nothing fits (never a silent fallback to the first episode).
    static func pickEpisode(from episodes: [DanmakuBangumiEpisode], for item: EmbyItem) -> DanmakuEpisodeOption? {
        guard let first = episodes.first else { return nil }
        guard item.isEpisode else { return first.option }
        guard let target = item.indexNumber, target >= 1 else { return nil }
        if let hit = episodes.first(where: { $0.number == target }) {
            return hit.option
        }
        let byTitle = episodes.filter { titleEpisodeNumber($0.option.episodeTitle) == target }
        if byTitle.count == 1 {
            return byTitle[0].option
        }
        return target <= episodes.count ? episodes[target - 1].option : nil
    }

    /// Episode number from a title such as `【qq】 第3集`, `EP03` or a bare `3`.
    static func titleEpisodeNumber(_ title: String) -> Int? {
        let clean = DanmakuSourceTagExtractor.extract(title).cleanTitle
        let patterns = [
            #"第\s*(\d{1,4})\s*[集话話期]"#,
            #"(?i)(?:^|[^a-z])(?:ep|e)\s*(\d{1,4})(?!\d)"#,
            #"^\s*(\d{1,4})\s*$"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
                  let range = Range(match.range(at: 1), in: clean) else { continue }
            return Int(clean[range])
        }
        return nil
    }

    static func matchQueryName(item: EmbyItem, mediaSource: MediaSourceInfo?) -> String {
        if item.isEpisode, let series = item.seriesName, !series.isEmpty {
            let epStr = item.episodeCodeString ?? (item.indexNumber.map { "E\($0)" } ?? "")
            return "\(series) \(epStr)".trimmingCharacters(in: .whitespaces)
        }
        if let srcName = mediaSource?.name, !srcName.isEmpty, srcName.count >= 4 {
            return "\(item.name) \(srcName)"
        }
        return item.name
    }
}
