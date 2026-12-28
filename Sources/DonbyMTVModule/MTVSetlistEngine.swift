import Foundation
import DonbyCore

// MARK: - Concert Chapter Slice Bookmark

/// Bookmarks a single chapter range `[startSeconds, endSeconds]` from a concert or long video
/// so it can be stored in user playlists and played directly as an individual track slice.
public struct MTVPlaylistSliceEntry: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let parentItem: MTVMediaItem
    public let chapterIndex: Int
    public let trackTitle: String
    public let artist: String
    public let startSeconds: Double
    public let endSeconds: Double
    public let addedAt: Date

    public init(
        id: String? = nil,
        parentItem: MTVMediaItem,
        chapterIndex: Int,
        trackTitle: String,
        artist: String? = nil,
        startSeconds: Double,
        endSeconds: Double,
        addedAt: Date = Date()
    ) {
        let clampedStart = max(0, startSeconds)
        let clampedEnd = max(clampedStart, endSeconds)
        self.id = id ?? "slice|\(parentItem.id)|\(chapterIndex)|\(Int((clampedStart * 10).rounded()))-\(Int((clampedEnd * 10).rounded()))"
        self.parentItem = parentItem
        self.chapterIndex = chapterIndex
        self.trackTitle = trackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.artist = (resolvedArtist?.isEmpty == false) ? resolvedArtist! : parentItem.artist
        self.startSeconds = clampedStart
        self.endSeconds = clampedEnd
        self.addedAt = addedAt
    }

    public init?(
        parentItem: MTVMediaItem,
        chapter: MTVChapterTrack,
        fallbackDurationSeconds: Double? = nil,
        addedAt: Date = Date()
    ) {
        let resolvedEnd = chapter.endSeconds ?? fallbackDurationSeconds ?? parentItem.durationSeconds
        guard let end = resolvedEnd, end > chapter.startSeconds else { return nil }
        self.init(
            parentItem: parentItem,
            chapterIndex: chapter.index,
            trackTitle: chapter.title,
            artist: chapter.artist,
            startSeconds: chapter.startSeconds,
            endSeconds: end,
            addedAt: addedAt
        )
    }

    public var durationSeconds: Double {
        max(0, endSeconds - startSeconds)
    }
}

// MARK: - Setlist Parsing & Chapter Playback Engine

/// Parses raw playback chapters into clean song tracks, tracks active chapter position,
/// handles chapter-level previous/next navigation, single-track loop boundaries, and chapter slice bookmarking.
public struct MTVSetlistEngine: Equatable, Sendable {
    public static let defaultLoopLeadToleranceSeconds: Double = 0.35
    public static let defaultPreviousRestartThresholdSeconds: Double = 3.0

    public private(set) var tracks: [MTVChapterTrack]
    public private(set) var totalDurationSeconds: Double
    public private(set) var activeTrackIndex: Int?
    public var isSingleTrackLoopEnabled: Bool
    public var loopLeadToleranceSeconds: Double
    public var previousRestartThresholdSeconds: Double

    public init(
        tracks: [MTVChapterTrack] = [],
        totalDurationSeconds: Double = 0,
        activeTrackIndex: Int? = nil,
        isSingleTrackLoopEnabled: Bool = false,
        loopLeadToleranceSeconds: Double = MTVSetlistEngine.defaultLoopLeadToleranceSeconds,
        previousRestartThresholdSeconds: Double = MTVSetlistEngine.defaultPreviousRestartThresholdSeconds
    ) {
        self.tracks = tracks
        self.totalDurationSeconds = max(0, totalDurationSeconds)
        if let idx = activeTrackIndex, tracks.indices.contains(idx) {
            self.activeTrackIndex = idx
        } else {
            self.activeTrackIndex = nil
        }
        self.isSingleTrackLoopEnabled = isSingleTrackLoopEnabled
        self.loopLeadToleranceSeconds = max(0.05, loopLeadToleranceSeconds)
        self.previousRestartThresholdSeconds = max(0, previousRestartThresholdSeconds)
    }

    public init(
        chapters: [PlaybackChapterItem],
        totalDurationSeconds: Double,
        isSingleTrackLoopEnabled: Bool = false,
        loopLeadToleranceSeconds: Double = MTVSetlistEngine.defaultLoopLeadToleranceSeconds,
        previousRestartThresholdSeconds: Double = MTVSetlistEngine.defaultPreviousRestartThresholdSeconds
    ) {
        let builtTracks = Self.buildTracks(from: chapters, totalDurationSeconds: totalDurationSeconds)
        self.init(
            tracks: builtTracks,
            totalDurationSeconds: totalDurationSeconds,
            activeTrackIndex: nil,
            isSingleTrackLoopEnabled: isSingleTrackLoopEnabled,
            loopLeadToleranceSeconds: loopLeadToleranceSeconds,
            previousRestartThresholdSeconds: previousRestartThresholdSeconds
        )
    }

    // MARK: - Static Conversion & Title Parsing

    private static let leadingNumberPrefixRegex = try? NSRegularExpression(
        pattern: #"^(?:(?:track|ch|chapter)\s*)?(?:#|\[)?(\d{1,3})(?:\])?(?:\s*(?:\.|、|\)|:|-\s+|–\s+|—\s+)\s*|\s+)"#,
        options: [.caseInsensitive]
    )

    private static let spacedDashSeparators: [String] = [" - ", " – ", " — "]

    /// Parses raw chapter labels such as `"Artist - Title"`, `"01. Song Name"`, or `"02. Artist - Song Name"`.
    public static func parseChapterTitle(_ rawTitle: String, fallbackIndex: Int) -> (title: String, artist: String?) {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("Track \(fallbackIndex + 1)", nil)
        }

        let withoutIndex = stripLeadingTrackNumber(trimmed)
        let working = withoutIndex.isEmpty ? trimmed : withoutIndex

        for separator in spacedDashSeparators {
            if let range = working.range(of: separator) {
                let left = working[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                let right = working[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty, !right.isEmpty, !isPureNumericToken(left) {
                    return (title: right, artist: left)
                }
            }
        }

        return (title: working, artist: nil)
    }

    /// Converts kernel `PlaybackChapterItem` entries and total duration into ordered `[MTVChapterTrack]`.
    public static func buildTracks(
        from chapters: [PlaybackChapterItem],
        totalDurationSeconds: Double
    ) -> [MTVChapterTrack] {
        guard !chapters.isEmpty else { return [] }

        let sorted = chapters.sorted { lhs, rhs in
            if lhs.startSeconds != rhs.startSeconds {
                return lhs.startSeconds < rhs.startSeconds
            }
            return lhs.id < rhs.id
        }

        var result: [MTVChapterTrack] = []
        result.reserveCapacity(sorted.count)

        for (index, chapter) in sorted.enumerated() {
            let start = max(0, chapter.startSeconds)
            let nextStart: Double? = (index + 1 < sorted.count) ? max(0, sorted[index + 1].startSeconds) : nil

            let resolvedEnd: Double?
            if chapter.endSeconds > start {
                resolvedEnd = chapter.endSeconds
            } else if let nextStart, nextStart > start {
                resolvedEnd = nextStart
            } else if totalDurationSeconds > start {
                resolvedEnd = totalDurationSeconds
            } else {
                resolvedEnd = nil
            }

            let parsed = parseChapterTitle(chapter.title, fallbackIndex: index)
            result.append(
                MTVChapterTrack(
                    id: "ch-\(index)-\(Int((start * 10).rounded()))",
                    index: index,
                    title: parsed.title,
                    artist: parsed.artist,
                    startSeconds: start,
                    endSeconds: resolvedEnd
                )
            )
        }

        return result
    }

    // MARK: - Reload & Track Resolution

    public mutating func reload(chapters: [PlaybackChapterItem], totalDurationSeconds: Double) {
        self.tracks = Self.buildTracks(from: chapters, totalDurationSeconds: totalDurationSeconds)
        self.totalDurationSeconds = max(0, totalDurationSeconds)
        if let current = activeTrackIndex, !tracks.indices.contains(current) {
            activeTrackIndex = nil
        }
    }

    public var activeTrack: MTVChapterTrack? {
        guard let activeTrackIndex, tracks.indices.contains(activeTrackIndex) else { return nil }
        return tracks[activeTrackIndex]
    }

    /// Resolves the track index covering `currentTime` (seconds).
    public func trackIndex(at currentTime: Double) -> Int? {
        guard !tracks.isEmpty else { return nil }
        let clampedTime = max(0, currentTime)
        let epsilon = 0.05

        if clampedTime + epsilon < tracks[0].startSeconds {
            return nil
        }

        var matchedIndex = 0
        for idx in tracks.indices {
            if tracks[idx].startSeconds <= clampedTime + epsilon {
                matchedIndex = idx
            } else {
                break
            }
        }
        return matchedIndex
    }

    public func activeTrack(at currentTime: Double) -> MTVChapterTrack? {
        guard let idx = trackIndex(at: currentTime) else { return nil }
        return tracks[idx]
    }

    /// Updates `activeTrackIndex` from current playback timestamp.
    /// When single-track loop is enabled, holds the locked track across its immediate end boundary
    /// so `shouldLoopBackToTrackStart(currentTime:)` fires reliably even if a timer tick overshoots slightly.
    @discardableResult
    public mutating func updatePlaybackTime(_ currentTime: Double) -> MTVChapterTrack? {
        guard !tracks.isEmpty else {
            activeTrackIndex = nil
            return nil
        }

        if isSingleTrackLoopEnabled,
           let lockedIndex = activeTrackIndex,
           tracks.indices.contains(lockedIndex) {
            let locked = tracks[lockedIndex]
            let lockedEnd = effectiveEndSeconds(forTrackAt: lockedIndex)
            let overshootGrace = 5.0
            if let lockedEnd,
               currentTime >= locked.startSeconds - 0.5,
               currentTime <= lockedEnd + overshootGrace {
                return locked
            }
        }

        activeTrackIndex = trackIndex(at: currentTime)
        return activeTrack
    }

    @discardableResult
    public mutating func selectTrack(at index: Int) -> MTVChapterTrack? {
        guard tracks.indices.contains(index) else { return nil }
        activeTrackIndex = index
        return tracks[index]
    }

    public mutating func toggleSingleTrackLoop() {
        isSingleTrackLoopEnabled.toggle()
    }

    // MARK: - Chapter Navigation

    /// Returns the previous chapter track relative to `activeTrackIndex` (or `currentTime`).
    /// When `restartCurrentIfPastThreshold` is true and playback is past `previousRestartThresholdSeconds`
    /// into the current track, returns the current track so callers can restart it.
    public func previousTrack(
        fromCurrentTime currentTime: Double? = nil,
        restartCurrentIfPastThreshold: Bool = false
    ) -> MTVChapterTrack? {
        guard !tracks.isEmpty else { return nil }
        let resolvedIndex: Int?
        if let currentTime {
            resolvedIndex = trackIndex(at: currentTime) ?? activeTrackIndex
        } else {
            resolvedIndex = activeTrackIndex
        }

        guard let idx = resolvedIndex, tracks.indices.contains(idx) else {
            return nil
        }

        if restartCurrentIfPastThreshold,
           let currentTime,
           (currentTime - tracks[idx].startSeconds) > previousRestartThresholdSeconds {
            return tracks[idx]
        }

        let prevIndex = idx - 1
        guard tracks.indices.contains(prevIndex) else { return nil }
        return tracks[prevIndex]
    }

    /// Returns the next chapter track relative to `activeTrackIndex` (or `currentTime`).
    public func nextTrack(fromCurrentTime currentTime: Double? = nil) -> MTVChapterTrack? {
        guard !tracks.isEmpty else { return nil }
        let resolvedIndex: Int?
        if let currentTime {
            resolvedIndex = trackIndex(at: currentTime) ?? activeTrackIndex
        } else {
            resolvedIndex = activeTrackIndex
        }

        guard let idx = resolvedIndex else {
            return tracks.first
        }

        let nextIndex = idx + 1
        guard tracks.indices.contains(nextIndex) else { return nil }
        return tracks[nextIndex]
    }

    /// Advances `activeTrackIndex` to the previous track and returns it if available.
    @discardableResult
    public mutating func stepToPreviousTrack(
        fromCurrentTime currentTime: Double? = nil,
        restartCurrentIfPastThreshold: Bool = false
    ) -> MTVChapterTrack? {
        guard let target = previousTrack(
            fromCurrentTime: currentTime,
            restartCurrentIfPastThreshold: restartCurrentIfPastThreshold
        ) else {
            return nil
        }
        activeTrackIndex = target.index
        return target
    }

    /// Advances `activeTrackIndex` to the next track and returns it if available.
    @discardableResult
    public mutating func stepToNextTrack(fromCurrentTime currentTime: Double? = nil) -> MTVChapterTrack? {
        guard let target = nextTrack(fromCurrentTime: currentTime) else {
            return nil
        }
        activeTrackIndex = target.index
        return target
    }

    // MARK: - Single-Track Loop Boundary Check

    /// Returns `true` when single-track loop is enabled and `currentTime` has reached or passed
    /// the current chapter's loop trigger boundary (`endSeconds - loopLeadToleranceSeconds`).
    public func shouldLoopBackToTrackStart(currentTime: Double) -> Bool {
        loopTargetSeconds(forCurrentTime: currentTime) != nil
    }

    /// Returns the seek target (`startSeconds`) when single-track loop should wrap back to track start.
    public func loopTargetSeconds(forCurrentTime currentTime: Double) -> Double? {
        guard isSingleTrackLoopEnabled, !tracks.isEmpty else { return nil }

        let targetIndex: Int?
        if let locked = activeTrackIndex, tracks.indices.contains(locked) {
            targetIndex = locked
        } else {
            targetIndex = trackIndex(at: currentTime)
        }

        guard let idx = targetIndex,
              let trackEnd = effectiveEndSeconds(forTrackAt: idx) else {
            return nil
        }

        let track = tracks[idx]
        guard trackEnd > track.startSeconds + 0.5 else { return nil }
        let triggerTime = max(track.startSeconds + 0.25, trackEnd - loopLeadToleranceSeconds)
        return currentTime >= triggerTime ? track.startSeconds : nil
    }

    // MARK: - Playlist Slice Bookmarking

    /// Creates a bookmarkable `MTVPlaylistSliceEntry` for the chapter at `index`.
    public func makeSliceEntry(
        forTrackAt index: Int,
        parentItem: MTVMediaItem,
        addedAt: Date = Date()
    ) -> MTVPlaylistSliceEntry? {
        guard tracks.indices.contains(index),
              let endSeconds = effectiveEndSeconds(forTrackAt: index) else {
            return nil
        }
        let track = tracks[index]
        guard endSeconds > track.startSeconds else { return nil }
        return MTVPlaylistSliceEntry(
            parentItem: parentItem,
            chapterIndex: track.index,
            trackTitle: track.title,
            artist: track.artist,
            startSeconds: track.startSeconds,
            endSeconds: endSeconds,
            addedAt: addedAt
        )
    }

    // MARK: - Private Helpers

    private func effectiveEndSeconds(forTrackAt index: Int) -> Double? {
        guard tracks.indices.contains(index) else { return nil }
        let track = tracks[index]
        if let end = track.endSeconds, end > track.startSeconds {
            return end
        }
        if index + 1 < tracks.count, tracks[index + 1].startSeconds > track.startSeconds {
            return tracks[index + 1].startSeconds
        }
        if totalDurationSeconds > track.startSeconds {
            return totalDurationSeconds
        }
        return nil
    }

    private static func stripLeadingTrackNumber(_ text: String) -> String {
        guard let regex = leadingNumberPrefixRegex else { return text }
        let nsRange = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange),
              match.range.location == 0,
              let swiftRange = Range(match.range, in: text) else {
            return text
        }
        // Keep strings that look like "Chapter 1" without any song name following.
        let remainder = text[swiftRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? text : remainder
    }

    private static func isPureNumericToken(_ token: String) -> Bool {
        !token.isEmpty && token.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
    }
}
