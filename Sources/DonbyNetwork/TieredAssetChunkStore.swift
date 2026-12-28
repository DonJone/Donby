import Foundation
import Darwin
import DonbyCore
import DonbyKernelC

// MARK: - Task C: ChunkStore Metadata & KernelRust Slab/Sparse Storage Bridge

public struct ChunkStoreMeta: Codable, Equatable, Sendable {
    public var assetKey: String
    public var totalSize: Int64
    public var chunkSize: Int
    public var completedChunks: Set<Int>
    public var lastAccess: Date
    public var pinned: Bool
    public var sourceURLString: String
    public var estimatedBitrateBps: Int64
    public var serverId: UUID?
    public var itemId: String?
    public var mediaSourceId: String?
    public var displayTitle: String?
    public var subtitle: String?
    public var posterURLString: String?
    public var itemSnapshot: EmbyItem?
    public var mediaSourceSnapshot: MediaSourceInfo?

    public init(
        assetKey: String,
        totalSize: Int64 = 0,
        chunkSize: Int = 524_288,
        completedChunks: Set<Int> = [],
        lastAccess: Date = Date(),
        pinned: Bool = false,
        sourceURLString: String = "",
        estimatedBitrateBps: Int64 = 25_000_000,
        serverId: UUID? = nil,
        itemId: String? = nil,
        mediaSourceId: String? = nil,
        displayTitle: String? = nil,
        subtitle: String? = nil,
        posterURLString: String? = nil,
        itemSnapshot: EmbyItem? = nil,
        mediaSourceSnapshot: MediaSourceInfo? = nil
    ) {
        self.assetKey = assetKey
        self.totalSize = totalSize
        self.chunkSize = max(65_536, chunkSize)
        self.completedChunks = completedChunks
        self.lastAccess = lastAccess
        self.pinned = pinned
        self.sourceURLString = sourceURLString
        self.estimatedBitrateBps = estimatedBitrateBps
        self.serverId = serverId
        self.itemId = itemId
        self.mediaSourceId = mediaSourceId
        self.displayTitle = displayTitle
        self.subtitle = subtitle
        self.posterURLString = posterURLString
        self.itemSnapshot = itemSnapshot
        self.mediaSourceSnapshot = mediaSourceSnapshot
    }

    public var totalChunks: Int {
        guard totalSize > 0, chunkSize > 0 else { return 0 }
        return Int((totalSize + Int64(chunkSize) - 1) / Int64(chunkSize))
    }

    public var isFullyCached: Bool {
        let total = totalChunks
        return total > 0 && completedChunks.count >= total
    }

    public var cachedBytes: Int64 {
        let count = completedChunks.count
        guard count > 0 else { return 0 }
        guard totalSize > 0 else {
            return Int64(count) * Int64(chunkSize)
        }
        let lastIdx = totalChunks - 1
        if completedChunks.contains(lastIdx) {
            let lastLen = max(0, totalSize - Int64(lastIdx) * Int64(chunkSize))
            return min(totalSize, Int64(count - 1) * Int64(chunkSize) + lastLen)
        }
        return min(totalSize, Int64(count) * Int64(chunkSize))
    }
}

public final class TieredAssetChunkStore: @unchecked Sendable {
    public let assetKey: String
    public let assetDirectory: URL
    public let dataFileURL: URL
    public let metaFileURL: URL
    public let chunksDirectoryURL: URL

    internal let lock = NSLock()
    internal let metaWriteLock = NSLock()
    internal let metaWriteQueue = DispatchQueue(label: "com.donby.chunkstore.meta", qos: .utility)
    internal var meta: ChunkStoreMeta
    internal var isClosedForDisk: Bool = false
    internal var isRemovedFromDisk: Bool = false
    internal var maxMemoryBytes: Int
    internal var persistDisk: Bool
    internal var didNotifyFullyCached: Bool = false
    internal let rawStore: OpaquePointer?
    public var isStorageUnavailable: Bool { rawStore == nil }

    public init(
        assetKey: String,
        rootDirectory: URL,
        chunkSize: Int = 524_288,
        maxMemoryBytes: Int = 524_288_000,
        persistDisk: Bool = true
    ) {
        self.assetKey = assetKey
        self.assetDirectory = rootDirectory.appendingPathComponent(assetKey, isDirectory: true)
        self.dataFileURL = assetDirectory.appendingPathComponent("media.bin")
        self.metaFileURL = assetDirectory.appendingPathComponent("meta.json")
        self.chunksDirectoryURL = assetDirectory.appendingPathComponent("chunks", isDirectory: true)
        self.maxMemoryBytes = max(32 * 1024 * 1024, min(2_147_483_648, maxMemoryBytes))
        self.persistDisk = persistDisk

        try? FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)
        let loadedMeta: ChunkStoreMeta
        if let data = try? Data(contentsOf: metaFileURL),
           let loaded = try? JSONDecoder().decode(ChunkStoreMeta.self, from: data) {
            loadedMeta = loaded
        } else {
            loadedMeta = ChunkStoreMeta(assetKey: assetKey, chunkSize: chunkSize)
        }

        let assetDirPath = self.assetDirectory.path
        let seedIndices = loadedMeta.completedChunks.map { Int32($0) }
        var effectivePersist = persistDisk || loadedMeta.pinned
        let openNative: (String, Bool, Bool) -> OpaquePointer? = { path, persist, pinned in
            seedIndices.withUnsafeBufferPointer { buf in
                path.withCString { cPath in
                    dk_net_store_open(
                        cPath,
                        loadedMeta.totalSize,
                        Int32(loadedMeta.chunkSize),
                        persist,
                        pinned,
                        buf.baseAddress,
                        Int32(buf.count)
                    )
                }
            }
        }
        var openedStore = openNative(assetDirPath, effectivePersist, loadedMeta.pinned)
        if openedStore == nil && effectivePersist {
            DonbyLogger.shared.log(
                "KernelRust DKChunkStore 持久化打开失败，降级为纯内存模式 (\(assetKey))",
                level: .warning,
                subsystem: "TurboCache"
            )
            effectivePersist = false
            self.persistDisk = false
            self.isClosedForDisk = true
            let fallbackDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("donby-mem-fallback-\(assetKey)", isDirectory: true)
            openedStore = openNative(fallbackDir.path, false, false)
        }
        if openedStore == nil {
            DonbyLogger.shared.log(
                "KernelRust DKChunkStore 初始化失败（可能磁盘已满或权限受限），已禁用此缓存句柄 (\(assetKey))",
                level: .error,
                subsystem: "TurboCache"
            )
            effectivePersist = false
            self.persistDisk = false
            self.isClosedForDisk = true
        }
        self.rawStore = openedStore
        if let openedStore {
            dk_net_store_update_config(openedStore, Int64(self.maxMemoryBytes), effectivePersist)
        }

        var syncedMeta = loadedMeta
        syncedMeta.lastAccess = Date()
        let reconciled = openedStore.map { Self.fetchCompletedIndices(from: $0) } ?? []
        let prunedCount = max(0, syncedMeta.completedChunks.count - reconciled.count)
        syncedMeta.completedChunks = reconciled
        self.meta = syncedMeta
        self.didNotifyFullyCached = syncedMeta.isFullyCached

        if prunedCount > 0 && openedStore != nil {
            DonbyLogger.shared.log(
                "检测到缓存索引与磁盘文件不一致，已自动清理 \(prunedCount) 个缺失/空洞分片 (\(assetKey))",
                level: .warning,
                subsystem: "TurboCache"
            )
            if effectivePersist {
                writeMetaSnapshotToDisk(syncedMeta)
            }
        }
    }

    deinit {
        lock.lock()
        let shouldPersist = (persistDisk || meta.pinned) && !isClosedForDisk && !isRemovedFromDisk
        let snapshot = shouldPersist ? meta : nil
        lock.unlock()
        if let snapshot {
            writeMetaSnapshotToDisk(snapshot)
        }
        if let rawStore {
            dk_net_store_release(rawStore)
        }
    }

    public func currentMeta() -> ChunkStoreMeta {
        lock.lock()
        defer { lock.unlock() }
        return meta
    }

    public func cachedBytesFast() -> Int64 {
        guard let rawStore else { return 0 }
        var cached: Int64 = 0
        var total: Int64 = 0
        var full = false
        dk_net_store_get_progress(rawStore, &cached, &total, &full)
        return cached
    }

    public func progressFast() -> (cachedBytes: Int64, totalBytes: Int64, isFullyCached: Bool) {
        guard let rawStore else { return (0, totalSizeFast(), false) }
        var cached: Int64 = 0
        var total: Int64 = 0
        var full = false
        dk_net_store_get_progress(rawStore, &cached, &total, &full)
        return (cached, total, full)
    }

    public func contiguousCachedEndOffset(fromByteOffset offset: Int64) -> Int64 {
        guard let rawStore else { return max(0, offset) }
        return dk_net_store_contiguous_cached_end_offset(rawStore, max(0, offset))
    }

    public func totalSizeFast() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return meta.totalSize
    }

    public var activeReaderCount: Int {
        guard let rawStore else { return 0 }
        return Int(dk_net_store_active_readers(rawStore))
    }

    public func retainReader() {
        guard let rawStore else { return }
        dk_net_store_retain_reader(rawStore)
    }

    public func releaseReader() -> Int {
        guard let rawStore else { return 0 }
        return Int(dk_net_store_release_reader(rawStore))
    }

    public func updateCachedMetadata(
        serverId: UUID?,
        itemId: String?,
        mediaSourceId: String?,
        displayTitle: String?,
        subtitle: String?,
        posterURLString: String?,
        itemSnapshot: EmbyItem?,
        mediaSourceSnapshot: MediaSourceInfo?
    ) {
        lock.lock()
        guard !isRemovedFromDisk else {
            lock.unlock()
            return
        }
        meta.serverId = serverId ?? meta.serverId
        meta.itemId = itemId ?? meta.itemId
        meta.mediaSourceId = mediaSourceId ?? meta.mediaSourceId
        meta.displayTitle = displayTitle ?? meta.displayTitle
        meta.subtitle = subtitle ?? meta.subtitle
        meta.posterURLString = posterURLString ?? meta.posterURLString
        if let itemSnapshot { meta.itemSnapshot = itemSnapshot }
        if let mediaSourceSnapshot { meta.mediaSourceSnapshot = mediaSourceSnapshot }
        meta.lastAccess = Date()
        let shouldPersist = (persistDisk || meta.pinned) && !isClosedForDisk && !isRemovedFromDisk
        let snapshot = meta
        lock.unlock()
        if shouldPersist {
            writeMetaSnapshotToDisk(snapshot)
        }
    }

    public func updateConfiguration(maxMemoryBytes: Int, persistDisk: Bool) {
        let clampedMem = max(32 * 1024 * 1024, min(2_147_483_648, maxMemoryBytes))
        lock.lock()
        guard !isRemovedFromDisk else {
            lock.unlock()
            return
        }
        self.maxMemoryBytes = clampedMem
        let effectivePersist = persistDisk || meta.pinned
        self.persistDisk = effectivePersist
        self.isClosedForDisk = false
        lock.unlock()
        if let rawStore {
            dk_net_store_update_config(rawStore, Int64(clampedMem), effectivePersist)
        }
    }

    public func setPinned(_ pinned: Bool) {
        lock.lock()
        guard !isRemovedFromDisk else {
            lock.unlock()
            return
        }
        meta.pinned = pinned
        if pinned {
            persistDisk = true
        }
        let shouldPersist = !isClosedForDisk && !isRemovedFromDisk
        let snapshot = meta
        lock.unlock()
        if let rawStore {
            dk_net_store_set_pinned(rawStore, pinned)
        }
        if shouldPersist {
            writeMetaSnapshotToDisk(snapshot)
        }
    }

    public func setTotalSize(_ totalSize: Int64, sourceURL: String? = nil) {
        var snapshot: ChunkStoreMeta? = nil
        var changedTotal = false
        lock.lock()
        if !isRemovedFromDisk && totalSize > 0 && meta.totalSize != totalSize {
            meta.totalSize = totalSize
            changedTotal = true
            if let sourceURL, !sourceURL.isEmpty {
                meta.sourceURLString = sourceURL
            }
            if (persistDisk || meta.pinned) && !isClosedForDisk {
                snapshot = meta
            }
        }
        lock.unlock()
        if changedTotal, let rawStore {
            dk_net_store_set_total_size(rawStore, totalSize)
        }
        if let snapshot {
            writeMetaSnapshotToDisk(snapshot)
        }
    }

    public func hasChunk(_ index: Int) -> Bool {
        guard let rawStore else { return false }
        return dk_net_store_has_chunk(rawStore, Int32(index))
    }

    /// Creates a cache-only native `DKThumbnailer` backed strictly by already-cached L1/L2 chunks (zero network I/O).
    public func createCacheOnlyThumbnailer() -> OpaquePointer? {
        guard let rawStore else { return nil }
        lock.lock()
        let removed = isRemovedFromDisk || isClosedForDisk
        lock.unlock()
        guard !removed else { return nil }
        return dk_thumbnailer_create_from_store(rawStore)
    }

    public func expectedChunkLength(for index: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return expectedChunkLenLocked(index: index)
    }

    public func storeChunk(index: Int, data: Data, cacheInMemory: Bool = true) {
        guard !data.isEmpty, let rawStore else { return }
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            dk_net_store_write_slice(rawStore, Int32(index), ptr, Int32(raw.count), cacheInMemory)
        }
        recordChunkCompletedFromNative(index: index)
    }

    internal func recordChunkCompletedFromNative(index: Int) {
        lock.lock()
        guard !isRemovedFromDisk else {
            lock.unlock()
            return
        }
        meta.completedChunks.insert(index)
        meta.lastAccess = Date()
        let shouldNotifyFull = meta.isFullyCached && !didNotifyFullyCached
        if shouldNotifyFull {
            didNotifyFullyCached = true
        }
        let snapshot = shouldNotifyFull ? meta : nil
        lock.unlock()

        if let snapshot {
            if persistDisk || snapshot.pinned {
                if snapshot.totalSize > 0, !verifyDiskCoverageForMaterialization(expectedSize: snapshot.totalSize) {
                    return
                }
                metaWriteQueue.async { [weak self] in
                    self?.writeMetaSnapshotToDisk(snapshot)
                }
            }
            DonbyTurboCacheEngine.shared.notifyAssetFullyCached(snapshot)
        }
    }

    public func readChunkBytes(index: Int, offsetInChunk: Int, into dst: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        guard count > 0, offsetInChunk >= 0, let rawStore else { return -1 }
        let n = Int(dk_net_store_read_bytes(rawStore, Int32(index), Int32(offsetInChunk), dst, Int32(count)))
        if n < 0 {
            evictStaleCompletedChunk(index: index)
        }
        return n
    }

    public func readChunk(index: Int) -> Data? {
        guard let rawStore else { return nil }
        let len = expectedChunkLength(for: index)
        guard len > 0 else { return nil }
        var data = Data(count: len)
        let n = data.withUnsafeMutableBytes { raw -> Int in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
            return Int(dk_net_store_read_bytes(rawStore, Int32(index), 0, ptr, Int32(len)))
        }
        if n < 0 {
            evictStaleCompletedChunk(index: index)
            return nil
        }
        if n < len {
            data.removeSubrange(n..<len)
        }
        return data
    }

    private func evictStaleCompletedChunk(index: Int) {
        var evictedSnapshot: ChunkStoreMeta? = nil
        lock.lock()
        if meta.completedChunks.remove(index) != nil {
            didNotifyFullyCached = false
            if (persistDisk || meta.pinned) && !isClosedForDisk && !isRemovedFromDisk {
                evictedSnapshot = meta
            }
        }
        lock.unlock()
        if let evictedSnapshot {
            metaWriteQueue.async { [weak self] in
                self?.writeMetaSnapshotToDisk(evictedSnapshot)
            }
        }
    }

    public func evictBehindCursor(cursorChunk: Int, keepBackChunks: Int = 8) {
        guard let rawStore else { return }
        dk_net_store_evict_behind_cursor(rawStore, Int32(cursorChunk), Int32(keepBackChunks))
    }

    public func evictDistantChunks(aroundChunk centerChunk: Int, keepBackChunks: Int = 16, keepAheadChunks: Int = 48) {
        guard let rawStore else { return }
        dk_net_store_evict_distant_chunks(rawStore, Int32(centerChunk), Int32(keepBackChunks), Int32(keepAheadChunks))
    }

    public func flushMeta() {
        var reconciledIndices: Set<Int>? = nil
        if let rawStore {
            dk_net_store_flush(rawStore)
            reconciledIndices = Self.fetchCompletedIndices(from: rawStore)
        }
        metaWriteQueue.sync {}
        lock.lock()
        if let reconciledIndices, !isRemovedFromDisk {
            meta.completedChunks = reconciledIndices
            didNotifyFullyCached = meta.isFullyCached
        }
        let snapshot = meta
        let shouldPersist = (persistDisk || meta.pinned) && !isClosedForDisk && !isRemovedFromDisk
        lock.unlock()
        if shouldPersist {
            writeMetaSnapshotToDisk(snapshot)
        }
    }

    /// Flushes async disk writes, resyncs Swift's completed chunk set from Rust's bitmap,
    /// and verifies every chunk in `0..<totalChunks` plus physical extents of `media.bin`
    /// covering `[0, expectedSize)` with zero sparse holes.
    public func verifyDiskCoverageForMaterialization(expectedSize: Int64) -> Bool {
        guard expectedSize > 0, let rawStore else { return false }
        dk_net_store_flush(rawStore)
        let indices = Self.fetchCompletedIndices(from: rawStore)
        metaWriteQueue.sync {}

        lock.lock()
        if isRemovedFromDisk {
            lock.unlock()
            return false
        }
        let changed = meta.completedChunks != indices
        meta.completedChunks = indices
        didNotifyFullyCached = meta.isFullyCached
        let totalSize = meta.totalSize
        let chunkSize = meta.chunkSize
        let shouldPersist = changed && (persistDisk || meta.pinned) && !isClosedForDisk && !isRemovedFromDisk
        let snapshot = meta
        lock.unlock()

        if shouldPersist {
            writeMetaSnapshotToDisk(snapshot)
        }
        guard totalSize == expectedSize || totalSize == 0 else { return false }
        let totalChunks = Int((expectedSize + Int64(chunkSize) - 1) / Int64(chunkSize))
        guard totalChunks > 0, indices.count >= totalChunks else { return false }
        for idx in 0..<totalChunks where !indices.contains(idx) {
            return false
        }
        return Self.isFileRangePhysicallyAllocated(url: dataFileURL, expectedSize: expectedSize)
    }

    private static func isFileRangePhysicallyAllocated(url: URL, expectedSize: Int64) -> Bool {
        guard expectedSize > 0 else { return false }
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= expectedSize else { return false }
        var pos: off_t = 0
        while pos < expectedSize {
            let dataStart = Darwin.lseek(fd, pos, SEEK_DATA)
            if dataStart < 0 || dataStart > pos { return false }
            let holeStart = Darwin.lseek(fd, dataStart, SEEK_HOLE)
            if holeStart <= dataStart { return false }
            pos = holeStart
        }
        return true
    }

    public func trimIdleMemoryKeepingPinned() {
        if let rawStore {
            dk_net_store_trim_idle_keeping_pinned(rawStore)
        }
        malloc_zone_pressure_relief(nil, 0)
    }

    public func closeFileHandles() {
        if let rawStore {
            dk_net_store_close_handles(rawStore)
        }
        metaWriteQueue.sync {}
        lock.lock()
        let wasRemoved = isRemovedFromDisk
        isClosedForDisk = true
        let snapshot = meta
        let shouldPersist = (persistDisk || meta.pinned) && !wasRemoved
        lock.unlock()
        if shouldPersist {
            writeMetaSnapshotToDisk(snapshot)
        }
    }

    public func invalidateForRemoval() {
        lock.lock()
        isRemovedFromDisk = true
        isClosedForDisk = true
        lock.unlock()
        if let rawStore {
            dk_net_store_invalidate_for_removal(rawStore)
        }
        metaWriteQueue.sync {}
    }

    internal func expectedChunkLenLocked(index: Int) -> Int {
        guard meta.totalSize > 0 else { return meta.chunkSize }
        let start = Int64(index) * Int64(meta.chunkSize)
        if start >= meta.totalSize { return 0 }
        return Int(min(Int64(meta.chunkSize), meta.totalSize - start))
    }

    internal func writeMetaSnapshotToDisk(_ snapshot: ChunkStoreMeta) {
        guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
        metaWriteLock.lock()
        defer { metaWriteLock.unlock() }
        lock.lock()
        let removed = isRemovedFromDisk
        lock.unlock()
        guard !removed else { return }
        try? FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)
        try? encoded.write(to: metaFileURL, options: .atomic)
    }

    private static func fetchCompletedIndices(from store: OpaquePointer) -> Set<Int> {
        let count = Int(dk_net_store_copy_completed_indices(store, nil, 0))
        guard count > 0 else { return [] }
        var buf = [Int32](repeating: 0, count: count)
        let copied = buf.withUnsafeMutableBufferPointer { ptr in
            Int(dk_net_store_copy_completed_indices(store, ptr.baseAddress, Int32(count)))
        }
        return Set(buf.prefix(min(count, copied)).map { Int($0) })
    }
}
