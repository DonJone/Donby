import Foundation
import Testing
@testable import DonbyCore

@Suite("HomeHeroRotationTests")
struct HomeHeroRotationTests {
    private func makeQualityPool(movies: Int, series: Int) -> (views: [EmbyItem], latest: [String: [EmbyItem]]) {
        let views = [
            EmbyItem(id: "lib_movies", name: "电影", type: "CollectionFolder"),
            EmbyItem(id: "lib_series", name: "欧美剧", type: "CollectionFolder")
        ]
        let movieItems: [EmbyItem] = (0..<movies).map { i in
            let rating = 8.6 - Double(i) * 0.02
            let critic = 95.0 - Double(i % 15)
            let year = 1995 + (i % 25)
            return EmbyItem(
                id: "movie_\(i)",
                name: "Classic Movie \(i)",
                originalTitle: "Classic Movie \(i)",
                type: "Movie",
                genres: ["剧情", "科幻"],
                communityRating: rating,
                criticRating: critic,
                productionYear: year,
                backdropImageTags: ["bd_\(i)"]
            )
        }
        let seriesItems: [EmbyItem] = (0..<series).map { i in
            let rating = 8.7 - Double(i) * 0.02
            let critic = 94.0 - Double(i % 12)
            let year = 2010 + (i % 14)
            return EmbyItem(
                id: "series_\(i)",
                name: "Acclaimed Series \(i)",
                originalTitle: "Acclaimed Series \(i)",
                type: "Series",
                genres: ["剧情", "犯罪"],
                communityRating: rating,
                criticRating: critic,
                productionYear: year,
                childCount: 4,
                backdropImageTags: ["bd_s_\(i)"]
            )
        }
        return (views, ["lib_movies": movieItems, "lib_series": seriesItems])
    }

    @Test("rotationSlot increments once per hour and stays stable within the same hour")
    func rotationSlotChangesHourly() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let hourStart = floor(base.timeIntervalSince1970 / 3600) * 3600
        let t0 = Date(timeIntervalSince1970: hourStart)
        let t1 = Date(timeIntervalSince1970: hourStart + 1800)
        let t2 = Date(timeIntervalSince1970: hourStart + 3599)
        let tNext = Date(timeIntervalSince1970: hourStart + 3600)

        let slot0 = HomeHeroCurator.rotationSlot(for: t0)
        #expect(HomeHeroCurator.rotationSlot(for: t1) == slot0)
        #expect(HomeHeroCurator.rotationSlot(for: t2) == slot0)
        #expect(HomeHeroCurator.rotationSlot(for: tNext) == slot0 + 1)
    }

    @Test("Hourly rotation produces disjoint batches across consecutive hours without repeats")
    func consecutiveHoursProduceDisjointBatches() {
        let pool = makeQualityPool(movies: 24, series: 24)
        var allSeen = Set<String>()
        var batches: [[String]] = []

        // Full 6-hour rotation cycle (96..101)
        for slot in Int64(96)..<Int64(102) {
            let picks = HomeHeroCurator.selectHeroItems(
                libraryViews: pool.views,
                latestByLibrary: pool.latest,
                maxCount: 8,
                referenceYear: 2026,
                rotationSlot: slot
            )
            #expect(picks.count == 8)
            let ids = picks.map(\.id)
            batches.append(ids)
            for id in ids {
                #expect(allSeen.insert(id).inserted, "Item \(id) repeated within 6-hour rotation cycle")
            }
        }
        #expect(allSeen.count == 48)
        #expect(batches[0] != batches[1])

        // Crossing into the next cycle with rolling 3-hour history avoids immediate repeats
        let recentThreeHours = Set(batches.suffix(3).flatMap { $0 })
        let nextCycleFirst = HomeHeroCurator.selectHeroItems(
            libraryViews: pool.views,
            latestByLibrary: pool.latest,
            maxCount: 8,
            referenceYear: 2026,
            rotationSlot: 102,
            recentlyShownIds: recentThreeHours
        )
        #expect(nextCycleFirst.count == 8)
        #expect(Set(nextCycleFirst.map(\.id)).isDisjoint(with: recentThreeHours))
    }

    @Test("Same rotationSlot is deterministic across repeated calls")
    func sameSlotIsDeterministic() {
        let pool = makeQualityPool(movies: 24, series: 24)
        let first = HomeHeroCurator.selectHeroItems(
            libraryViews: pool.views,
            latestByLibrary: pool.latest,
            maxCount: 8,
            referenceYear: 2026,
            rotationSlot: 420
        )
        let second = HomeHeroCurator.selectHeroItems(
            libraryViews: pool.views,
            latestByLibrary: pool.latest,
            maxCount: 8,
            referenceYear: 2026,
            rotationSlot: 420
        )
        #expect(first.map(\.id) == second.map(\.id))
    }

    @Test("recentlyShownIds soft-deprioritizes prior items even when slot repeats")
    func recentlyShownIdsAvoidsRepeats() {
        let pool = makeQualityPool(movies: 20, series: 20)
        let initial = HomeHeroCurator.selectHeroItems(
            libraryViews: pool.views,
            latestByLibrary: pool.latest,
            maxCount: 8,
            referenceYear: 2026,
            rotationSlot: 500
        )
        let recent = Set(initial.map(\.id))
        let next = HomeHeroCurator.selectHeroItems(
            libraryViews: pool.views,
            latestByLibrary: pool.latest,
            maxCount: 8,
            referenceYear: 2026,
            rotationSlot: 500,
            recentlyShownIds: recent
        )
        #expect(next.count == 8)
        #expect(Set(next.map(\.id)).isDisjoint(with: recent))
    }

    @Test("Hourly rotation still excludes anime on non-anime servers")
    func rotationPreservesQualityAndExclusionFilters() {
        let pool = makeQualityPool(movies: 12, series: 12)
        let animeItem = EmbyItem(
            id: "anime_1",
            name: "进击的巨人",
            originalTitle: "進撃の巨人",
            type: "Series",
            genres: ["动画", "动作"],
            communityRating: 9.2,
            criticRating: 98,
            productionYear: 2013,
            backdropImageTags: ["bd_a"]
        )
        for slot in Int64(200)..<Int64(204) {
            let picks = HomeHeroCurator.selectHeroItems(
                libraryViews: pool.views,
                latestByLibrary: pool.latest,
                extraCandidates: [animeItem],
                maxCount: 8,
                referenceYear: 2026,
                serverName: "我的影视服",
                rotationSlot: slot
            )
            #expect(!picks.contains(where: { $0.id == "anime_1" }))
        }
    }
}
