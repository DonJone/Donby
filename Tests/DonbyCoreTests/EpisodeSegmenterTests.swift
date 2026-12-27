import Foundation
import Testing
@testable import DonbyCore

@Suite("EpisodeSegmenter")
struct EpisodeSegmenterTests {
    private func makeEpisode(
        id: String,
        indexNumber: Int?,
        seasonNumber: Int? = 1
    ) -> EmbyItem {
        EmbyItem(
            id: id,
            name: "Episode \(id)",
            type: "Episode",
            indexNumber: indexNumber,
            parentIndexNumber: seasonNumber
        )
    }

    @Test("Seasons at or below threshold stay unsegmented")
    func belowOrEqualThresholdUnsegmented() {
        let eps50 = (1...50).map { (i: Int) in makeEpisode(id: "e\(i)", indexNumber: i) }
        #expect(!EpisodeSegmenter.shouldSegment(episodeCount: 0))
        #expect(!EpisodeSegmenter.shouldSegment(episodeCount: 24))
        #expect(!EpisodeSegmenter.shouldSegment(episodeCount: 50))
        #expect(EpisodeSegmenter.segments(for: eps50).isEmpty)
        #expect(EpisodeSegmenter.segmentIndex(containingEpisodeId: "e1", in: eps50, segments: []) == nil)
    }

    @Test("Long series like Detective Conan (1152 eps) segments into 50-episode ranges")
    func longSeriesSegmentation() {
        let eps = (1...1152).map { (i: Int) in makeEpisode(id: "conan-\(i)", indexNumber: i) }
        let segs = EpisodeSegmenter.segments(for: eps)

        #expect(segs.count == 24)
        #expect(segs.first?.label == "1-50")
        #expect(segs.first?.range == 0..<50)
        #expect(segs[1].label == "51-100")
        #expect(segs[1].range == 50..<100)
        #expect(segs[22].label == "1101-1150")
        #expect(segs[23].label == "1151-1152")
        #expect(segs[23].count == 2)

        // Verify full lossless coverage
        let reconstructedIds = segs.flatMap { $0.slice(from: eps).map(\.id) }
        #expect(reconstructedIds == eps.map(\.id))

        // Verify episode lookup across segment boundaries
        #expect(EpisodeSegmenter.segmentIndex(containingEpisodeId: "conan-1", in: eps, segments: segs) == 0)
        #expect(EpisodeSegmenter.segmentIndex(containingEpisodeId: "conan-50", in: eps, segments: segs) == 0)
        #expect(EpisodeSegmenter.segmentIndex(containingEpisodeId: "conan-51", in: eps, segments: segs) == 1)
        #expect(EpisodeSegmenter.segmentIndex(containingEpisodeId: "conan-823", in: eps, segments: segs) == 16)
        #expect(EpisodeSegmenter.segmentIndex(containingEpisodeId: "conan-1152", in: eps, segments: segs) == 23)
        #expect(EpisodeSegmenter.segmentIndex(containingEpisodeId: "missing", in: eps, segments: segs) == 0)
        #expect(EpisodeSegmenter.segmentIndex(containingEpisodeId: nil, in: eps, segments: segs) == 0)
    }

    @Test("Single trailing episode uses single-number label without duplicate range")
    func singleTrailingEpisodeLabel() {
        let eps = (1...101).map { (i: Int) in makeEpisode(id: "e\(i)", indexNumber: i) }
        let segs = EpisodeSegmenter.segments(for: eps)

        #expect(segs.count == 3)
        #expect(segs[0].label == "1-50")
        #expect(segs[1].label == "51-100")
        #expect(segs[2].label == "101")
    }

    @Test("Missing index numbers or cross-season queues fall back to 1-based positional labels")
    func irregularNumberingFallback() {
        // Episode numbering with gaps reflects actual index bounds when monotonic within same season
        let gapped = (1...60).map { (i: Int) in makeEpisode(id: "g\(i)", indexNumber: i * 2) }
        let gappedSegs = EpisodeSegmenter.segments(for: gapped)
        #expect(gappedSegs.count == 2)
        #expect(gappedSegs[0].label == "2-100")
        #expect(gappedSegs[1].label == "102-120")

        // Cross-season segment falls back to positional range
        let crossSeason = (1...30).map { (i: Int) in makeEpisode(id: "s1-\(i)", indexNumber: i, seasonNumber: 1) }
            + (1...30).map { (i: Int) in makeEpisode(id: "s2-\(i)", indexNumber: i, seasonNumber: 2) }
        let crossSegs = EpisodeSegmenter.segments(for: crossSeason)
        #expect(crossSegs.count == 2)
        #expect(crossSegs[0].label == "1-50")
        #expect(crossSegs[1].label == "21-30")

        // Nil index numbers fall back to positional range
        let unnumbered = (1...55).map { (i: Int) in makeEpisode(id: "u\(i)", indexNumber: nil) }
        let unnumberedSegs = EpisodeSegmenter.segments(for: unnumbered)
        #expect(unnumberedSegs.count == 2)
        #expect(unnumberedSegs[0].label == "1-50")
        #expect(unnumberedSegs[1].label == "51-55")
    }
}
