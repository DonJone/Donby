import Foundation

/// A contiguous slice of episodes belonging to a long season or playback queue.
public struct EpisodeSegment: Identifiable, Hashable, Sendable {
    /// Zero-based segment index (`0, 1, 2, ...`).
    public let id: Int
    /// Zero-based half-open range into the source episodes array (`lowerBound..<upperBound`).
    public let range: Range<Int>
    /// Compact language-neutral label such as `"1-50"`, `"51-100"`, or `"1101-1150"`.
    public let label: String

    public init(id: Int, range: Range<Int>, label: String) {
        self.id = id
        self.range = range
        self.label = label
    }

    /// Number of episodes contained in this segment.
    public var count: Int { range.count }

    /// Safe slice accessor into `episodes` clamped to valid bounds.
    public func slice(from episodes: [EmbyItem]) -> ArraySlice<EmbyItem> {
        let lower = max(0, min(range.lowerBound, episodes.count))
        let upper = max(lower, min(range.upperBound, episodes.count))
        return episodes[lower..<upper]
    }
}

/// Deterministic, order-preserving segmenter for long episode lists
/// (such as Detective Conan, One Piece, and other 50+ episode seasons).
public enum EpisodeSegmenter {
    /// Minimum episode count required to activate segmentation.
    /// Seasons with `<= 50` episodes stay unsegmented for zero visual clutter.
    public static let defaultThreshold: Int = 50
    /// Number of episodes per segment when segmentation is active.
    public static let defaultSegmentSize: Int = 50

    /// Returns whether the given episode count should be segmented.
    public static func shouldSegment(
        episodeCount: Int,
        threshold: Int = defaultThreshold
    ) -> Bool {
        episodeCount > max(1, threshold)
    }

    /// Partitions `episodes` into contiguous segments of `segmentSize` when `episodes.count > threshold`.
    /// Returns an empty array when segmentation is not needed (`episodes.count <= threshold`).
    public static func segments(
        for episodes: [EmbyItem],
        threshold: Int = defaultThreshold,
        segmentSize: Int = defaultSegmentSize
    ) -> [EpisodeSegment] {
        let count = episodes.count
        guard shouldSegment(episodeCount: count, threshold: threshold) else {
            return []
        }
        let step = max(1, segmentSize)
        var result: [EpisodeSegment] = []
        result.reserveCapacity((count + step - 1) / step)

        var start = 0
        var segmentId = 0
        while start < count {
            let end = min(start + step, count)
            let range = start..<end
            let label = makeLabel(for: episodes[range], fallbackRange: range)
            result.append(EpisodeSegment(id: segmentId, range: range, label: label))
            start = end
            segmentId += 1
        }
        return result
    }

    /// Finds the segment index (`0..<segments.count`) containing the episode with `episodeId`.
    /// Falls back to `0` if `segments` is non-empty and `episodeId` is nil or not found.
    public static func segmentIndex(
        containingEpisodeId episodeId: String?,
        in episodes: [EmbyItem],
        segments: [EpisodeSegment]
    ) -> Int? {
        guard !segments.isEmpty else { return nil }
        guard let episodeId,
              let epIdx = episodes.firstIndex(where: { $0.id == episodeId }) else {
            return 0
        }
        for (idx, segment) in segments.enumerated() {
            if segment.range.lowerBound <= epIdx && epIdx < segment.range.upperBound {
                return idx
            }
        }
        return 0
    }

    /// Builds a readable numeric range label for a segment slice.
    /// Prefers actual `indexNumber` bounds when endpoints belong to the same season
    /// and are monotonically ordered (`0 <= first <= last`), otherwise falls back
    /// to 1-based positional indices (`start+1...end`).
    static func makeLabel(
        for slice: ArraySlice<EmbyItem>,
        fallbackRange: Range<Int>
    ) -> String {
        guard let first = slice.first, let last = slice.last else {
            return ""
        }
        let fallbackStart = fallbackRange.lowerBound + 1
        let fallbackEnd = fallbackRange.upperBound

        let sameSeason = (first.parentIndexNumber == last.parentIndexNumber)
        if sameSeason,
           let firstNum = first.indexNumber,
           let lastNum = last.indexNumber,
           firstNum >= 0,
           lastNum >= firstNum {
            return firstNum == lastNum ? "\(firstNum)" : "\(firstNum)-\(lastNum)"
        }

        return fallbackStart == fallbackEnd ? "\(fallbackStart)" : "\(fallbackStart)-\(fallbackEnd)"
    }
}
