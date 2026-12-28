import Foundation
import DonbyCore

// MARK: - Playlist Entry & User Playlist Models

/// Unified playlist / queue entry representing either a whole media item or a chapter slice.
public enum MTVPlaylistEntry: Codable, Identifiable, Hashable, Sendable {
    case item(MTVMediaItem)
    case chapterSlice(MTVPlaylistSliceEntry)

    public var id: String {
        switch self {
        case .item(let media):
            return "item|\(media.id)"
        case .chapterSlice(let slice):
            return "slice|\(slice.id)"
        }
    }

    public var mediaItem: MTVMediaItem {
        switch self {
        case .item(let media):
            return media
        case .chapterSlice(let slice):
            return slice.parentItem
        }
    }

    public var title: String {
        switch self {
        case .item(let media):
            return media.title
        case .chapterSlice(let slice):
            return slice.trackTitle
        }
    }

    public var artist: String {
        switch self {
        case .item(let media):
            return media.artist
        case .chapterSlice(let slice):
            return slice.artist
        }
    }

    public var startSeconds: Double {
        switch self {
        case .item:
            return 0
        case .chapterSlice(let slice):
            return slice.startSeconds
        }
    }

    public var endSeconds: Double? {
        switch self {
        case .item(let media):
            return media.durationSeconds
        case .chapterSlice(let slice):
            return slice.endSeconds
        }
    }

    public var durationSeconds: Double? {
        switch self {
        case .item(let media):
            return media.durationSeconds
        case .chapterSlice(let slice):
            return slice.durationSeconds
        }
    }

    public var artworkURL: String? {
        mediaItem.artworkURL
    }

    public var isChapterSlice: Bool {
        if case .chapterSlice = self { return true }
        return false
    }
}

public struct MTVUserPlaylist: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var entries: [MTVPlaylistEntry]
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        entries: [MTVPlaylistEntry] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.entries = entries
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var itemCount: Int {
        entries.count
    }

    public var wholeItems: [MTVMediaItem] {
        entries.compactMap { entry in
            if case .item(let media) = entry { return media }
            return nil
        }
    }

    public var sliceEntries: [MTVPlaylistSliceEntry] {
        entries.compactMap { entry in
            if case .chapterSlice(let slice) = entry { return slice }
            return nil
        }
    }
}

// MARK: - Playback Queue State Machine

public enum MTVQueueRepeatMode: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case off = "off"
    case repeatAll = "repeatAll"
    case repeatOne = "repeatOne"

    public var id: String { rawValue }
}

/// Up-next playback queue supporting whole items, chapter slices, shuffle ordering, and repeat modes.
public struct MTVPlaybackQueue: Codable, Equatable, Sendable {
    public private(set) var entries: [MTVPlaylistEntry]
    public private(set) var currentIndex: Int?
    public private(set) var isShuffleEnabled: Bool
    public var repeatMode: MTVQueueRepeatMode
    public private(set) var shuffleOrder: [Int]

    public init(
        entries: [MTVPlaylistEntry] = [],
        currentIndex: Int? = nil,
        isShuffleEnabled: Bool = false,
        repeatMode: MTVQueueRepeatMode = .off,
        shuffleOrder: [Int] = []
    ) {
        self.entries = entries
        if let idx = currentIndex, entries.indices.contains(idx) {
            self.currentIndex = idx
        } else {
            self.currentIndex = entries.isEmpty ? nil : 0
        }
        self.isShuffleEnabled = isShuffleEnabled
        self.repeatMode = repeatMode
        if isShuffleEnabled && Self.isValidShuffleOrder(shuffleOrder, count: entries.count) {
            self.shuffleOrder = shuffleOrder
        } else if isShuffleEnabled {
            var rng = SystemRandomNumberGenerator()
            self.shuffleOrder = Self.makeShuffleOrder(
                count: entries.count,
                anchoringIndex: self.currentIndex,
                using: &rng
            )
        } else {
            self.shuffleOrder = []
        }
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    public var currentEntry: MTVPlaylistEntry? {
        guard let currentIndex, entries.indices.contains(currentIndex) else { return nil }
        return entries[currentIndex]
    }

    /// Returns entries ordered in the active playback sequence (sequential or shuffled).
    public var activeOrderedEntries: [MTVPlaylistEntry] {
        activeIndexOrder().map { entries[$0] }
    }

    /// Returns upcoming entries strictly after the current entry in the active playback sequence.
    public var upNextEntries: [MTVPlaylistEntry] {
        guard let currentIndex, entries.indices.contains(currentIndex) else { return [] }
        let order = activeIndexOrder()
        guard let pos = order.firstIndex(of: currentIndex), pos + 1 < order.count else {
            return []
        }
        return order[(pos + 1)...].map { entries[$0] }
    }

    public var hasNext: Bool {
        guard !entries.isEmpty, let currentIndex else { return false }
        if repeatMode != .off { return true }
        let order = activeIndexOrder()
        guard let pos = order.firstIndex(of: currentIndex) else { return false }
        return pos + 1 < order.count
    }

    public var hasPrevious: Bool {
        guard !entries.isEmpty, let currentIndex else { return false }
        if repeatMode == .repeatAll { return true }
        let order = activeIndexOrder()
        guard let pos = order.firstIndex(of: currentIndex) else { return false }
        return pos > 0
    }

    // MARK: - Queue Mutations

    public mutating func replaceQueue(with entries: [MTVPlaylistEntry], startAt index: Int = 0) {
        self.entries = entries
        if entries.isEmpty {
            self.currentIndex = nil
            self.shuffleOrder = []
        } else {
            self.currentIndex = min(max(0, index), entries.count - 1)
            if isShuffleEnabled {
                var rng = SystemRandomNumberGenerator()
                self.shuffleOrder = Self.makeShuffleOrder(
                    count: entries.count,
                    anchoringIndex: self.currentIndex,
                    using: &rng
                )
            } else {
                self.shuffleOrder = []
            }
        }
    }

    public mutating func replaceQueue(with items: [MTVMediaItem], startAt index: Int = 0) {
        replaceQueue(with: items.map { .item($0) }, startAt: index)
    }

    public mutating func enqueue(_ entry: MTVPlaylistEntry) {
        entries.append(entry)
        let newIndex = entries.count - 1
        if currentIndex == nil {
            currentIndex = 0
        }
        if isShuffleEnabled {
            shuffleOrder.append(newIndex)
        }
    }

    public mutating func enqueue(_ item: MTVMediaItem) {
        enqueue(.item(item))
    }

    public mutating func enqueueNext(_ entry: MTVPlaylistEntry) {
        guard let currentIndex, entries.indices.contains(currentIndex) else {
            enqueue(entry)
            return
        }
        let insertionIndex = currentIndex + 1
        entries.insert(entry, at: insertionIndex)
        if isShuffleEnabled {
            shuffleOrder = shuffleOrder.map { $0 >= insertionIndex ? $0 + 1 : $0 }
            if let currentPos = shuffleOrder.firstIndex(of: currentIndex) {
                shuffleOrder.insert(insertionIndex, at: currentPos + 1)
            } else {
                shuffleOrder.append(insertionIndex)
            }
        }
    }

    public mutating func enqueueNext(_ item: MTVMediaItem) {
        enqueueNext(.item(item))
    }

    public mutating func remove(at index: Int) {
        guard entries.indices.contains(index) else { return }
        entries.remove(at: index)

        if entries.isEmpty {
            currentIndex = nil
            shuffleOrder = []
            return
        }

        if let current = currentIndex {
            if current == index {
                currentIndex = min(index, entries.count - 1)
            } else if current > index {
                currentIndex = current - 1
            }
        }

        if isShuffleEnabled {
            shuffleOrder.removeAll { $0 == index }
            shuffleOrder = shuffleOrder.map { $0 > index ? $0 - 1 : $0 }
            if !Self.isValidShuffleOrder(shuffleOrder, count: entries.count) {
                var rng = SystemRandomNumberGenerator()
                shuffleOrder = Self.makeShuffleOrder(
                    count: entries.count,
                    anchoringIndex: currentIndex,
                    using: &rng
                )
            }
        }
    }

    public mutating func move(from sourceIndex: Int, to destinationIndex: Int) {
        guard entries.indices.contains(sourceIndex),
              entries.indices.contains(destinationIndex),
              sourceIndex != destinationIndex else {
            return
        }
        let element = entries.remove(at: sourceIndex)
        entries.insert(element, at: destinationIndex)

        if let current = currentIndex {
            if current == sourceIndex {
                currentIndex = destinationIndex
            } else if sourceIndex < current && destinationIndex >= current {
                currentIndex = current - 1
            } else if sourceIndex > current && destinationIndex <= current {
                currentIndex = current + 1
            }
        }

        if isShuffleEnabled {
            shuffleOrder = shuffleOrder.map { idx in
                if idx == sourceIndex {
                    return destinationIndex
                } else if sourceIndex < idx && destinationIndex >= idx {
                    return idx - 1
                } else if sourceIndex > idx && destinationIndex <= idx {
                    return idx + 1
                }
                return idx
            }
        }
    }

    public mutating func clear() {
        entries.removeAll()
        currentIndex = nil
        shuffleOrder.removeAll()
    }

    public mutating func setShuffleEnabled(_ enabled: Bool) {
        var rng = SystemRandomNumberGenerator()
        setShuffleEnabled(enabled, using: &rng)
    }

    public mutating func setShuffleEnabled<G: RandomNumberGenerator>(
        _ enabled: Bool,
        using generator: inout G
    ) {
        isShuffleEnabled = enabled
        if enabled {
            shuffleOrder = Self.makeShuffleOrder(
                count: entries.count,
                anchoringIndex: currentIndex,
                using: &generator
            )
        } else {
            shuffleOrder = []
        }
    }

    @discardableResult
    public mutating func cycleRepeatMode() -> MTVQueueRepeatMode {
        switch repeatMode {
        case .off: repeatMode = .repeatAll
        case .repeatAll: repeatMode = .repeatOne
        case .repeatOne: repeatMode = .off
        }
        return repeatMode
    }

    @discardableResult
    public mutating func jump(to index: Int) -> MTVPlaylistEntry? {
        guard entries.indices.contains(index) else { return nil }
        currentIndex = index
        return entries[index]
    }

    /// Advances the queue to the next entry respecting shuffle and repeat mode.
    /// - Parameter manualSkip: When `true`, `.repeatOne` advances to the next entry instead of repeating.
    @discardableResult
    public mutating func advance(manualSkip: Bool = false) -> MTVPlaylistEntry? {
        guard !entries.isEmpty else { return nil }
        guard let currentIndex else {
            let first = activeIndexOrder().first ?? 0
            self.currentIndex = first
            return entries[first]
        }

        if repeatMode == .repeatOne && !manualSkip {
            return entries[currentIndex]
        }

        let order = activeIndexOrder()
        guard let pos = order.firstIndex(of: currentIndex) else {
            self.currentIndex = order.first
            return self.currentIndex.map { entries[$0] }
        }

        if pos + 1 < order.count {
            let nextIndex = order[pos + 1]
            self.currentIndex = nextIndex
            return entries[nextIndex]
        }

        if repeatMode == .repeatAll {
            let firstIndex = order[0]
            self.currentIndex = firstIndex
            return entries[firstIndex]
        }

        return nil
    }

    /// Moves to the previous entry in the active play sequence.
    @discardableResult
    public mutating func previous() -> MTVPlaylistEntry? {
        guard !entries.isEmpty else { return nil }
        guard let currentIndex else {
            let first = activeIndexOrder().first ?? 0
            self.currentIndex = first
            return entries[first]
        }

        let order = activeIndexOrder()
        guard let pos = order.firstIndex(of: currentIndex) else {
            self.currentIndex = order.first
            return self.currentIndex.map { entries[$0] }
        }

        if pos > 0 {
            let prevIndex = order[pos - 1]
            self.currentIndex = prevIndex
            return entries[prevIndex]
        }

        if repeatMode == .repeatAll, let lastIndex = order.last {
            self.currentIndex = lastIndex
            return entries[lastIndex]
        }

        return nil
    }

    // MARK: - Private Shuffle Helpers

    private func activeIndexOrder() -> [Int] {
        guard !entries.isEmpty else { return [] }
        if isShuffleEnabled && Self.isValidShuffleOrder(shuffleOrder, count: entries.count) {
            return shuffleOrder
        }
        return Array(entries.indices)
    }

    private static func isValidShuffleOrder(_ order: [Int], count: Int) -> Bool {
        guard order.count == count else { return false }
        var seen = Set<Int>()
        seen.reserveCapacity(count)
        for idx in order {
            guard idx >= 0 && idx < count && seen.insert(idx).inserted else {
                return false
            }
        }
        return true
    }

    private static func makeShuffleOrder<G: RandomNumberGenerator>(
        count: Int,
        anchoringIndex: Int?,
        using generator: inout G
    ) -> [Int] {
        guard count > 0 else { return [] }
        var remaining = Array(0..<count)
        if let anchor = anchoringIndex, anchor >= 0 && anchor < count {
            remaining.remove(at: anchor)
            remaining.shuffle(using: &generator)
            return [anchor] + remaining
        }
        remaining.shuffle(using: &generator)
        return remaining
    }
}

// MARK: - Persistent Playlist & Queue Store

public struct MTVPlaylistPersistencePayload: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var playlists: [MTVUserPlaylist]
    public var queue: MTVPlaybackQueue

    public init(
        schemaVersion: Int = MTVPlaylistPersistencePayload.currentSchemaVersion,
        playlists: [MTVUserPlaylist] = [],
        queue: MTVPlaybackQueue = MTVPlaybackQueue()
    ) {
        self.schemaVersion = schemaVersion
        self.playlists = playlists
        self.queue = queue
    }
}

/// Thread-safe JSON store persisting user playlists and playback queue under
/// `DonbyStoragePaths.applicationSupportDirectoryURL/Donby/mtv_playlists.v1.json`
/// (with injectable base directory for isolated unit testing).
public final class MTVPlaylistStore: @unchecked Sendable {
    public static let shared = MTVPlaylistStore()
    public static let fileName = "mtv_playlists.v1.json"

    public let storageFileURL: URL

    private let lock = NSLock()
    private var cachedPayload: MTVPlaylistPersistencePayload

    public static var defaultStorageDirectoryURL: URL {
        DonbyStoragePaths.applicationSupportDirectoryURL
            .appendingPathComponent("Donby", isDirectory: true)
    }

    public init(baseDirectoryURL: URL? = nil) {
        let dirURL = baseDirectoryURL ?? Self.defaultStorageDirectoryURL
        self.storageFileURL = dirURL.appendingPathComponent(Self.fileName, isDirectory: false)
        self.cachedPayload = Self.readPayloadFromDisk(at: self.storageFileURL)
    }

    // MARK: - Reload

    @discardableResult
    public func reloadFromDisk() -> MTVPlaylistPersistencePayload {
        let loaded = Self.readPayloadFromDisk(at: storageFileURL)
        lock.lock()
        cachedPayload = loaded
        lock.unlock()
        return loaded
    }

    public func snapshot() -> MTVPlaylistPersistencePayload {
        lock.lock()
        defer { lock.unlock() }
        return cachedPayload
    }

    // MARK: - Playlist CRUD

    public func allPlaylists() -> [MTVUserPlaylist] {
        lock.lock()
        defer { lock.unlock() }
        return cachedPayload.playlists
    }

    public func playlist(id: UUID) -> MTVUserPlaylist? {
        lock.lock()
        defer { lock.unlock() }
        return cachedPayload.playlists.first { $0.id == id }
    }

    @discardableResult
    public func createPlaylist(
        name: String,
        initialEntries: [MTVPlaylistEntry] = [],
        now: Date = Date()
    ) -> MTVUserPlaylist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmed.isEmpty ? "Untitled Playlist" : trimmed
        let playlist = MTVUserPlaylist(
            name: effectiveName,
            entries: initialEntries,
            createdAt: now,
            updatedAt: now
        )
        mutateAndPersist { payload in
            payload.playlists.append(playlist)
        }
        return playlist
    }

    public func renamePlaylist(id: UUID, newName: String, now: Date = Date()) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutateAndPersist { payload in
            guard let idx = payload.playlists.firstIndex(where: { $0.id == id }) else { return }
            payload.playlists[idx].name = trimmed
            payload.playlists[idx].updatedAt = now
        }
    }

    public func deletePlaylist(id: UUID) {
        mutateAndPersist { payload in
            payload.playlists.removeAll { $0.id == id }
        }
    }

    public func addItem(_ item: MTVMediaItem, toPlaylist id: UUID, now: Date = Date()) {
        addEntry(.item(item), toPlaylist: id, now: now)
    }

    public func addSlice(_ slice: MTVPlaylistSliceEntry, toPlaylist id: UUID, now: Date = Date()) {
        addEntry(.chapterSlice(slice), toPlaylist: id, now: now)
    }

    public func addEntry(_ entry: MTVPlaylistEntry, toPlaylist id: UUID, now: Date = Date()) {
        mutateAndPersist { payload in
            guard let idx = payload.playlists.firstIndex(where: { $0.id == id }) else { return }
            if !payload.playlists[idx].entries.contains(where: { $0.id == entry.id }) {
                payload.playlists[idx].entries.append(entry)
                payload.playlists[idx].updatedAt = now
            }
        }
    }

    public func removeEntry(entryId: String, fromPlaylist id: UUID, now: Date = Date()) {
        mutateAndPersist { payload in
            guard let idx = payload.playlists.firstIndex(where: { $0.id == id }) else { return }
            payload.playlists[idx].entries.removeAll { $0.id == entryId }
            payload.playlists[idx].updatedAt = now
        }
    }

    // MARK: - Playback Queue Persistence

    public func currentQueue() -> MTVPlaybackQueue {
        lock.lock()
        defer { lock.unlock() }
        return cachedPayload.queue
    }

    @discardableResult
    public func updateQueue(_ transform: (inout MTVPlaybackQueue) -> Void) -> MTVPlaybackQueue {
        var result = MTVPlaybackQueue()
        mutateAndPersist { payload in
            transform(&payload.queue)
            result = payload.queue
        }
        return result
    }

    public func replaceQueue(_ queue: MTVPlaybackQueue) {
        mutateAndPersist { payload in
            payload.queue = queue
        }
    }

    public func clearAll() {
        mutateAndPersist { payload in
            payload = MTVPlaylistPersistencePayload()
        }
    }

    // MARK: - Disk I/O

    private func mutateAndPersist(_ mutate: (inout MTVPlaylistPersistencePayload) -> Void) {
        lock.lock()
        mutate(&cachedPayload)
        let toWrite = cachedPayload
        lock.unlock()
        Self.writePayloadToDisk(toWrite, at: storageFileURL)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func readPayloadFromDisk(at fileURL: URL) -> MTVPlaylistPersistencePayload {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? makeDecoder().decode(MTVPlaylistPersistencePayload.self, from: data) else {
            return MTVPlaylistPersistencePayload()
        }
        return decoded
    }

    private static func writePayloadToDisk(_ payload: MTVPlaylistPersistencePayload, at fileURL: URL) {
        let dirURL = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            let data = try makeEncoder().encode(payload)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Keep in-memory state intact if disk write fails in restricted environments.
        }
    }
}
