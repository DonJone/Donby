import SwiftUI
import AppKit
import ImageIO
import DonbyCore

public enum ScrollActivityTracker {
    private static let lock = NSLock()
    private static var _isScrolling = false

    public static var isScrolling: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isScrolling
    }

    public static func setScrolling(_ active: Bool) {
        lock.lock()
        _isScrolling = active
        lock.unlock()
    }
}

// MARK: - Native Artwork & Local Poster Cache
public final class ArtworkImageCache: @unchecked Sendable {
    public static let shared = ArtworkImageCache()
    private let memoryCache = NSCache<NSString, NSImage>()
    private let thumbCGMemoryCache = NSCache<NSString, CGImage>()
    private let fullCGMemoryCache = NSCache<NSString, CGImage>()
    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let colorSpaceLock = NSLock()
    private var _displayColorSpace: CGColorSpace
    private var _displayColorSpaceICC: Data?
    private let diskQueue = DispatchQueue(label: "com.don.ArtworkDiskCache", qos: .background)
    private let decodeOperationQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.don.ArtworkDecode"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = min(max(ProcessInfo.processInfo.activeProcessorCount, 6), 10)
        return q
    }()
    private let fileManager = FileManager.default
    private let cacheDirectoryURL: URL
    private let aliasLock = NSLock()
    private var aliasIndex: [String: String] = [:]
    private var aliasIndexDirty = false
    private var aliasFlushScheduled = false
    private var writesSinceLastPrune: Int = 0
    private let budgetLock = NSLock()
    private var _maxDiskCacheBytes: Int64 = 1024 * 1024 * 1024
    private static let maxDiskCacheAge: TimeInterval = 30 * 86400
    private static let aliasIndexFileName = "alias_index.json"

    private init() {
        let initialCS = CGDisplayCopyColorSpace(CGMainDisplayID())
        self._displayColorSpace = initialCS
        self._displayColorSpaceICC = initialCS.copyICCData() as Data?

        memoryCache.countLimit = 800
        memoryCache.totalCostLimit = 80 * 1024 * 1024 // 80 MB

        thumbCGMemoryCache.countLimit = 1800
        thumbCGMemoryCache.totalCostLimit = 320 * 1024 * 1024 // 320 MB

        fullCGMemoryCache.countLimit = 64
        fullCGMemoryCache.totalCostLimit = 240 * 1024 * 1024 // 240 MB

        let base = DonbyStoragePaths.cachesDirectoryURL
        let dir = base.appendingPathComponent("com.don.Donby/ArtworkCache", isDirectory: true)
        self.cacheDirectoryURL = dir
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshDisplayColorSpaceIfNeeded()
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.flushAliasIndexSync()
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.loadAliasIndex()
        }

        diskQueue.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            self?.pruneDiskCacheIfNeeded()
        }
    }

    public var activeDisplayColorSpace: CGColorSpace {
        colorSpaceLock.lock()
        defer { colorSpaceLock.unlock() }
        return _displayColorSpace
    }

    private func refreshDisplayColorSpaceIfNeeded() {
        let latestCS = CGDisplayCopyColorSpace(CGMainDisplayID())
        let latestICC = latestCS.copyICCData() as Data?
        colorSpaceLock.lock()
        let changed = (latestICC != _displayColorSpaceICC)
        if changed {
            _displayColorSpace = latestCS
            _displayColorSpaceICC = latestICC
        }
        colorSpaceLock.unlock()
        if changed {
            thumbCGMemoryCache.removeAllObjects()
            fullCGMemoryCache.removeAllObjects()
        }
    }

    private func targetCGMemoryCache(for maxPixelSize: Int) -> NSCache<NSString, CGImage> {
        maxPixelSize > 900 ? fullCGMemoryCache : thumbCGMemoryCache
    }

    private func cgCacheKey(for key: String, maxPixelSize: Int) -> NSString {
        let bucket: String
        if maxPixelSize >= 2400 {
            bucket = "uhd"
        } else if maxPixelSize > 900 {
            bucket = "full"
        } else {
            bucket = "thumb"
        }
        return "\(key)#\(bucket)" as NSString
    }

    private func decodedByteCost(for cgImage: CGImage) -> Int {
        max(1, cgImage.bytesPerRow * cgImage.height)
    }

    private func decodedByteCost(for image: NSImage, fallbackBytes: Int) -> Int {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return decodedByteCost(for: cg)
        }
        let estimated = Int(image.size.width * image.size.height) * 4
        return max(1, max(estimated, fallbackBytes))
    }

    private final class DecodeState<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        private var cancelled = false
        private weak var operation: Operation?

        func install(continuation: CheckedContinuation<T?, Never>, operation: Operation) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            self.continuation = continuation; self.operation = operation
            return true
        }
        func finish(_ value: T?) {
            lock.lock(); let cont = continuation; continuation = nil; lock.unlock()
            cont?.resume(returning: value)
        }
        func cancel() {
            lock.lock(); cancelled = true; let cont = continuation; continuation = nil; let op = operation; lock.unlock()
            op?.cancel(); cont?.resume(returning: nil)
        }
    }

    private func runOnDecodeQueue<T>(
        priority: Operation.QueuePriority = .normal,
        escalator: ArtworkPriorityEscalator? = nil,
        _ work: @escaping @Sendable (Operation?) -> T?
    ) async -> T? {
        if Task.isCancelled { return nil }
        let state = DecodeState<T>()
        let initialPriority = escalator.map { $0.currentPriority.rawValue > priority.rawValue ? $0.currentPriority : priority } ?? priority
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                let op = BlockOperation()
                op.queuePriority = initialPriority
                escalator?.registerBoostHook { [weak op] boosted in
                    guard let op, boosted.rawValue > op.queuePriority.rawValue else { return }
                    op.queuePriority = boosted
                }
                op.addExecutionBlock { [weak op] in
                    if op?.isCancelled == true { state.finish(nil); return }
                    state.finish(work(op))
                }
                op.completionBlock = { state.finish(nil) }
                if state.install(continuation: continuation, operation: op) { decodeOperationQueue.addOperation(op) }
                else { continuation.resume(returning: nil) }
            }
        } onCancel: { state.cancel() }
    }

    private func diskFileName(for key: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let cleanPrefix = String(key.filter { $0.isLetter || $0.isNumber }.prefix(24))
        return "\(cleanPrefix)_\(String(hash, radix: 16)).img"
    }

    /// Decodes and downsamples compressed image data in the background using hardware-accelerated ImageIO.
    public func decodeThumbnail(from data: Data, maxPixelSize: Int = 500) -> NSImage? {
        if let cgImg = decodeCGThumbnail(from: data, maxPixelSize: maxPixelSize) {
            return NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
        }
        return NSImage(data: data)
    }

    /// Decodes and downsamples compressed image data into a ready-to-render CGImage.
    public func decodeCGThumbnail(from data: Data, maxPixelSize: Int = 500) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decodeCGThumbnail(fromSource: source, maxPixelSize: maxPixelSize, isPreThumb: false)
    }

    /// Decodes and downsamples an image file on disk directly via ImageIO without copying into a temporary Data buffer.
    public func decodeCGThumbnail(fromURL url: URL, maxPixelSize: Int = 500, isPreThumb: Bool = false) -> CGImage? {
        guard access(url.path, R_OK) == 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return decodeCGThumbnail(fromSource: source, maxPixelSize: maxPixelSize, isPreThumb: isPreThumb)
    }

    private func decodeCGThumbnail(fromSource source: CGImageSource, maxPixelSize: Int, isPreThumb: Bool) -> CGImage? {
        let clampedMaxPixel = min(max(maxPixelSize, 1), 2560)
        let options: [CFString: Any]
        if isPreThumb {
            options = [
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldCache: false
            ]
        } else {
            options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: clampedMaxPixel
            ]
        }
        let rawCG: CGImage?
        if isPreThumb {
            rawCG = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            rawCG = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
        }
        guard let rawCG else {
            return nil
        }
        // Skip CPU Display P3 redraw for large or standard RGB/untagged images; let GPU handle display gamut mapping.
        if max(rawCG.width, rawCG.height) > 900 || clampedMaxPixel > 900 {
            return rawCG
        }
        if rawCG.colorSpace == nil || rawCG.colorSpace?.model == .rgb {
            return rawCG
        }
        return normalizeToDisplaySpace(rawCG)
    }

    private func normalizeToDisplaySpace(_ image: CGImage) -> CGImage {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return image }

        let (targetCS, targetICC): (CGColorSpace, Data?) = {
            colorSpaceLock.lock()
            defer { colorSpaceLock.unlock() }
            return (_displayColorSpace, _displayColorSpaceICC)
        }()

        if image.bitsPerComponent == 8 && image.bitsPerPixel == 32 {
            let alpha = image.alphaInfo
            let byteOrder = image.bitmapInfo.intersection(.byteOrderMask)
            let isLittleFirst = (alpha == .noneSkipFirst || alpha == .premultipliedFirst) && byteOrder == .byteOrder32Little
            let isStandard32bpp = (alpha == .noneSkipLast || alpha == .premultipliedLast) && (byteOrder == .byteOrder32Big || byteOrder.isEmpty)
            if isLittleFirst || isStandard32bpp,
               let imgCS = image.colorSpace,
               imgCS == targetCS || (targetICC != nil && (imgCS.copyICCData() as Data?) == targetICC) {
                return image
            }
        }

        let hasAlpha: Bool = {
            switch image.alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                return true
            default:
                return false
            }
        }()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
            | (hasAlpha ? CGImageAlphaInfo.premultipliedFirst.rawValue : CGImageAlphaInfo.noneSkipFirst.rawValue)

        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: targetCS,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    /// Instantaneous O(1) in-memory lookup. Completely safe to call on Main Thread in body or computed properties.
    public func imageFromMemory(for key: String) -> NSImage? {
        memoryCache.object(forKey: key as NSString)
    }

    func imageFromMemoryFirst(keys: [String]) -> NSImage? {
        for key in keys {
            if let img = imageFromMemory(for: key) { return img }
        }
        return nil
    }

    /// Instantaneous O(1) CGImage in-memory lookup bucketed by target resolution.
    public func cgImageFromMemory(for key: String, maxPixelSize: Int = 500) -> CGImage? {
        targetCGMemoryCache(for: maxPixelSize).object(forKey: cgCacheKey(for: key, maxPixelSize: maxPixelSize))
    }

    /// Asynchronous disk lookup that never blocks the Main Thread or scroll animations.
    public func imageFromDiskAsync(for key: String, maxPixelSize: Int = 500) async -> NSImage? {
        if let mem = memoryCache.object(forKey: key as NSString) {
            return mem
        }
        let fileURL = resolveDiskFileURL(for: key)
        let directURL = cacheDirectoryURL.appendingPathComponent(diskFileName(for: key))
        return await runOnDecodeQueue { [weak self] op in
            if op?.isCancelled == true { return nil }
            guard let self else { return nil }
            let resolvedData: (Data, URL)? = {
                if let d = try? Data(contentsOf: fileURL) { return (d, fileURL) }
                if directURL != fileURL, let d = try? Data(contentsOf: directURL) { return (d, directURL) }
                return nil
            }()
            guard let (data, hitURL) = resolvedData else {
                return nil
            }
            self.diskQueue.async { [weak self] in
                self?.touchIfStale(hitURL)
            }
            if let thumb = self.decodeThumbnail(from: data, maxPixelSize: maxPixelSize) {
                let cost = self.decodedByteCost(for: thumb, fallbackBytes: data.count)
                self.memoryCache.setObject(thumb, forKey: key as NSString, cost: cost)
                return thumb
            }
            return nil
        }
    }

    /// Checks multiple candidate disk keys in one bounded background decode task.
    /// Fast-returns `nil` without entering `decodeOperationQueue` when no candidate file exists on disk.
    public func cgImageFromDiskBatchAsync(
        forKeys keys: [String],
        maxPixelSize: Int = 500,
        priority: Operation.QueuePriority = .normal,
        escalator: ArtworkPriorityEscalator? = nil
    ) async -> CGImage? {
        for key in keys {
            if let mem = cgImageFromMemory(for: key, maxPixelSize: maxPixelSize) {
                return mem
            }
        }
        if Task.isCancelled { return nil }
        let isThumbBucket = maxPixelSize <= 900
        let primaryKey = keys[0]
        let diskThumbURL = isThumbBucket
            ? cacheDirectoryURL.appendingPathComponent(diskFileName(for: "\(primaryKey)#thumb_v1_\(maxPixelSize)"))
            : nil
        let hasDiskThumb = diskThumbURL.map { access($0.path, R_OK) == 0 } ?? false
        var seenURLs = Set<URL>()
        var fileEntries: [(idx: Int, url: URL)] = []
        for (idx, key) in keys.enumerated() {
            let resolved = resolveDiskFileURL(for: key)
            if seenURLs.insert(resolved).inserted, access(resolved.path, R_OK) == 0 { fileEntries.append((idx, resolved)) }
            let direct = cacheDirectoryURL.appendingPathComponent(diskFileName(for: key))
            if direct != resolved && seenURLs.insert(direct).inserted, access(direct.path, R_OK) == 0 { fileEntries.append((idx, direct)) }
        }
        guard hasDiskThumb || !fileEntries.isEmpty else { return nil }
        return await runOnDecodeQueue(priority: priority, escalator: escalator) { [weak self] op in
            if op?.isCancelled == true { return nil }
            guard let self else { return nil }
            for key in keys { if let mem = self.cgImageFromMemory(for: key, maxPixelSize: maxPixelSize) { return mem } }
            let memCache = self.targetCGMemoryCache(for: maxPixelSize)
            if hasDiskThumb, let diskThumbURL,
               let thumbCG = self.decodeCGThumbnail(fromURL: diskThumbURL, maxPixelSize: maxPixelSize, isPreThumb: true) {
                self.diskQueue.async { [weak self] in self?.touchIfStale(diskThumbURL) }
                let cost = self.decodedByteCost(for: thumbCG)
                for (idx, key) in keys.enumerated() {
                    memCache.setObject(thumbCG, forKey: self.cgCacheKey(for: key, maxPixelSize: maxPixelSize), cost: idx == 0 ? cost : 1)
                }
                return thumbCG
            }
            for (idx, fileURL) in fileEntries {
                if op?.isCancelled == true { return nil }
                guard let cgImg = self.decodeCGThumbnail(fromURL: fileURL, maxPixelSize: maxPixelSize) else { continue }
                let sourceBytes = self.fileByteSize(at: fileURL)
                self.diskQueue.async { [weak self] in
                    self?.touchIfStale(fileURL)
                    if let self, let diskThumbURL, sourceBytes > 24_000, !ScrollActivityTracker.isScrolling {
                        self.persistDiskThumbnail(cgImg, to: diskThumbURL)
                    }
                }
                let cost = self.decodedByteCost(for: cgImg)
                memCache.setObject(cgImg, forKey: self.cgCacheKey(for: primaryKey, maxPixelSize: maxPixelSize), cost: cost)
                if idx > 0 { memCache.setObject(cgImg, forKey: self.cgCacheKey(for: keys[idx], maxPixelSize: maxPixelSize), cost: 1) }
                return cgImg
            }
            return nil
        }
    }

    public func image(for key: String) -> NSImage? {
        if let mem = memoryCache.object(forKey: key as NSString) {
            return mem
        }
        // Restrict synchronous disk I/O to background threads so main-thread UI never blocks
        if !Thread.isMainThread {
            let fileURL = resolveDiskFileURL(for: key)
            let directURL = cacheDirectoryURL.appendingPathComponent(diskFileName(for: key))
            let data = (try? Data(contentsOf: fileURL)) ?? (directURL != fileURL ? (try? Data(contentsOf: directURL)) : nil)
            if let data, let img = NSImage(data: data) {
                memoryCache.setObject(img, forKey: key as NSString, cost: decodedByteCost(for: img, fallbackBytes: data.count))
                return img
            }
        }
        return nil
    }

    public func store(_ image: NSImage, for key: String, aliases: [String] = []) {
        let cost = decodedByteCost(for: image, fallbackBytes: 256 * 1024)
        memoryCache.setObject(image, forKey: key as NSString, cost: cost)
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        if let cg {
            let px = max(cg.width, cg.height)
            targetCGMemoryCache(for: px).setObject(cg, forKey: cgCacheKey(for: key, maxPixelSize: px), cost: decodedByteCost(for: cg))
        }
        for alias in aliases where !alias.isEmpty {
            memoryCache.setObject(image, forKey: alias as NSString, cost: 1)
            if let cg {
                let px = max(cg.width, cg.height)
                targetCGMemoryCache(for: px).setObject(cg, forKey: cgCacheKey(for: alias, maxPixelSize: px), cost: 1)
            }
        }
        diskQueue.async { [weak self, cacheDirectoryURL] in
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90]) else {
                return
            }
            guard let self else { return }
            self.writeRawDataToDisk(data, baseDir: cacheDirectoryURL, key: key, aliases: aliases)
            self.recordDiskWriteAndPruneIfNeeded()
        }
    }

    @discardableResult
    public func storeRawData(_ data: Data, for key: String, maxPixelSize: Int = 500, aliases: [String] = []) -> NSImage? {
        let decoded = decodeThumbnail(from: data, maxPixelSize: maxPixelSize) ?? NSImage(data: data)
        if let decoded {
            let cost = decodedByteCost(for: decoded, fallbackBytes: data.count)
            memoryCache.setObject(decoded, forKey: key as NSString, cost: cost)
            for alias in aliases where !alias.isEmpty {
                memoryCache.setObject(decoded, forKey: alias as NSString, cost: 1)
            }
        }
        diskQueue.async { [weak self, cacheDirectoryURL] in
            guard let self else { return }
            self.writeRawDataToDisk(data, baseDir: cacheDirectoryURL, key: key, aliases: aliases)
            self.recordDiskWriteAndPruneIfNeeded()
        }
        return decoded
    }

    public func storeRawDataAsync(_ data: Data, for key: String, maxPixelSize: Int = 500, aliases: [String] = []) async -> NSImage? {
        await runOnDecodeQueue { [weak self] op in
            if op?.isCancelled == true { return nil }
            guard let self else { return nil }
            let decoded = self.decodeThumbnail(from: data, maxPixelSize: maxPixelSize) ?? NSImage(data: data)
            if let decoded {
                let cost = self.decodedByteCost(for: decoded, fallbackBytes: data.count)
                self.memoryCache.setObject(decoded, forKey: key as NSString, cost: cost)
                for alias in aliases where !alias.isEmpty {
                    self.memoryCache.setObject(decoded, forKey: alias as NSString, cost: 1)
                }
            }
            self.diskQueue.async { [weak self] in
                guard let self else { return }
                self.writeRawDataToDisk(data, baseDir: self.cacheDirectoryURL, key: key, aliases: aliases)
                self.recordDiskWriteAndPruneIfNeeded()
            }
            return decoded
        }
    }

    public func storeRawDataCGAsync(
        _ data: Data,
        for key: String,
        maxPixelSize: Int = 500,
        aliases: [String] = [],
        priority: Operation.QueuePriority = .normal,
        escalator: ArtworkPriorityEscalator? = nil,
        overwriteThumb: Bool = false
    ) async -> CGImage? {
        await runOnDecodeQueue(priority: priority, escalator: escalator) { [weak self] op in
            if op?.isCancelled == true { return nil }
            guard let self else { return nil }
            let cgImg = self.decodeCGThumbnail(from: data, maxPixelSize: maxPixelSize)
            if let cgImg {
                let memCache = self.targetCGMemoryCache(for: maxPixelSize)
                let cost = self.decodedByteCost(for: cgImg)
                memCache.setObject(cgImg, forKey: self.cgCacheKey(for: key, maxPixelSize: maxPixelSize), cost: cost)
                for alias in aliases where !alias.isEmpty {
                    memCache.setObject(cgImg, forKey: self.cgCacheKey(for: alias, maxPixelSize: maxPixelSize), cost: 1)
                }
            }
            let diskThumbURL = maxPixelSize <= 900
                ? self.cacheDirectoryURL.appendingPathComponent(self.diskFileName(for: "\(key)#thumb_v1_\(maxPixelSize)"))
                : nil
            self.diskQueue.async { [weak self] in
                guard let self else { return }
                self.writeRawDataToDisk(data, baseDir: self.cacheDirectoryURL, key: key, aliases: aliases)
                if let diskThumbURL, let cgImg, data.count > 24_000 {
                    self.persistDiskThumbnail(cgImg, to: diskThumbURL, overwrite: overwriteThumb)
                }
                self.recordDiskWriteAndPruneIfNeeded()
            }
            return cgImg
        }
    }

    private func fileByteSize(at url: URL) -> Int64 {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return 0 }
        return Int64(st.st_size)
    }

    private func persistDiskThumbnail(_ image: CGImage, to url: URL, overwrite: Bool = false) {
        guard overwrite || !fileManager.fileExists(atPath: url.path) else { return }
        let hasAlpha: Bool = {
            switch image.alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                return true
            default:
                return false
            }
        }()
        let uti: CFString = (hasAlpha ? "public.png" : "public.jpeg") as CFString
        let mdata = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mdata, uti, 1, nil) else { return }
        let props: CFDictionary? = hasAlpha ? nil : ([kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        CGImageDestinationAddImage(dest, image, props)
        guard CGImageDestinationFinalize(dest) else { return }
        try? (mdata as Data).write(to: url, options: .atomic)
    }

    private func writeRawDataToDisk(_ data: Data, baseDir: URL, key: String, aliases: [String]) {
        let canonicalName = diskFileName(for: key)
        let fileURL = baseDir.appendingPathComponent(canonicalName)
        try? data.write(to: fileURL)
        registerAliases(aliases, targetFileName: canonicalName)
    }

    private func resolveDiskFileURL(for key: String) -> URL {
        aliasLock.lock()
        let mapped = aliasIndex[key]
        aliasLock.unlock()
        return cacheDirectoryURL.appendingPathComponent(mapped ?? diskFileName(for: key))
    }

    private func registerAliases(_ aliases: [String], targetFileName: String) {
        let filtered = aliases.filter { !$0.isEmpty }
        guard !filtered.isEmpty else { return }
        var changed = false
        aliasLock.lock()
        for alias in filtered where diskFileName(for: alias) != targetFileName {
            if aliasIndex[alias] != targetFileName {
                aliasIndex[alias] = targetFileName
                changed = true
            }
        }
        if changed {
            aliasIndexDirty = true
        }
        let shouldSchedule = changed && !aliasFlushScheduled
        if shouldSchedule {
            aliasFlushScheduled = true
        }
        aliasLock.unlock()
        if shouldSchedule {
            diskQueue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                self?.flushAliasIndex()
            }
        }
    }

    private func loadAliasIndex() {
        let url = cacheDirectoryURL.appendingPathComponent(Self.aliasIndexFileName)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return
        }
        aliasLock.lock()
        for (k, v) in decoded where aliasIndex[k] == nil {
            aliasIndex[k] = v
        }
        aliasLock.unlock()
    }

    private func flushAliasIndex() {
        aliasLock.lock()
        aliasFlushScheduled = false
        guard aliasIndexDirty else {
            aliasLock.unlock()
            return
        }
        let snapshot = aliasIndex
        aliasIndexDirty = false
        aliasLock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) {
            let url = cacheDirectoryURL.appendingPathComponent(Self.aliasIndexFileName)
            try? data.write(to: url, options: .atomic)
        }
    }

    private func flushAliasIndexSync() {
        flushAliasIndex()
    }

    public func systemAsset(_ name: String) -> NSImage? {
        let key = "asset_\(name)"
        if let cached = image(for: key) { return cached }
        if let img = NSImage(named: name) {
            store(img, for: key)
            return img
        }
        return nil
    }

    public func aliasKeys(_ aliases: [String], to canonicalKey: String) {
        if let img = image(for: canonicalKey) {
            for alias in aliases where !alias.isEmpty {
                memoryCache.setObject(img, forKey: alias as NSString, cost: 1)
            }
            diskQueue.async { [weak self, cacheDirectoryURL] in
                guard let self else { return }
                let canonicalFileName = self.diskFileName(for: canonicalKey)
                let canonicalURL = cacheDirectoryURL.appendingPathComponent(canonicalFileName)
                if self.fileManager.fileExists(atPath: canonicalURL.path) {
                    self.registerAliases(aliases, targetFileName: canonicalFileName)
                    return
                }
                guard let tiff = img.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90]) else {
                    return
                }
                self.writeRawDataToDisk(data, baseDir: cacheDirectoryURL, key: canonicalKey, aliases: aliases)
                self.recordDiskWriteAndPruneIfNeeded()
            }
        }
    }

    private func touchIfStale(_ fileURL: URL) {
        let now = Date()
        if let attrs = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
           let mtime = attrs.contentModificationDate,
           now.timeIntervalSince(mtime) > 86400 {
            try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: fileURL.path)
        }
    }

    private func recordDiskWriteAndPruneIfNeeded() {
        writesSinceLastPrune += 1
        if writesSinceLastPrune >= 100 {
            writesSinceLastPrune = 0
            pruneDiskCacheIfNeeded()
        }
    }

    public func setMaxDiskCacheBytes(_ bytes: Int64) {
        budgetLock.lock()
        _maxDiskCacheBytes = bytes
        budgetLock.unlock()
        if bytes > 0 {
            diskQueue.async { [weak self] in self?.pruneDiskCacheIfNeeded() }
        }
    }

    public func diskCacheSizeBytesAsync() async -> Int64 {
        await withCheckedContinuation { continuation in
            diskQueue.async { [weak self] in
                guard let self else { continuation.resume(returning: 0); return }
                continuation.resume(returning: self.scanDiskCacheByInode(removeExpired: false).totalBytes)
            }
        }
    }

    public func clearAllCacheAsync() async {
        memoryCache.removeAllObjects()
        thumbCGMemoryCache.removeAllObjects()
        fullCGMemoryCache.removeAllObjects()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            diskQueue.async { [weak self] in
                guard let self else { continuation.resume(); return }
                self.aliasLock.lock()
                self.aliasIndex.removeAll()
                self.aliasIndexDirty = false
                self.aliasLock.unlock()
                if let entries = try? self.fileManager.contentsOfDirectory(at: self.cacheDirectoryURL, includingPropertiesForKeys: nil) {
                    for url in entries { try? self.fileManager.removeItem(at: url) }
                }
                continuation.resume()
            }
        }
    }

    private func scanDiskCacheByInode(removeExpired: Bool) -> (byInode: [UInt64: (urls: [URL], size: Int64, mtime: Date)], totalBytes: Int64) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let entries = try? fileManager.contentsOfDirectory(at: cacheDirectoryURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return ([:], 0)
        }
        let cutoff = Date().addingTimeInterval(-Self.maxDiskCacheAge)
        var byInode: [UInt64: (urls: [URL], size: Int64, mtime: Date)] = [:]
        var totalBytes: Int64 = 0
        for url in entries where url.lastPathComponent != Self.aliasIndexFileName {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            let mtime = values.contentModificationDate ?? .distantPast
            if removeExpired && mtime < cutoff {
                try? fileManager.removeItem(at: url)
                continue
            }
            var st = stat()
            let inode: UInt64 = stat(url.path, &st) == 0 ? UInt64(st.st_ino) : UInt64(bitPattern: Int64(url.path.hashValue))
            if var existing = byInode[inode] {
                existing.urls.append(url)
                if mtime > existing.mtime { existing.mtime = mtime }
                byInode[inode] = existing
            } else {
                byInode[inode] = ([url], size, mtime)
                totalBytes += size
            }
        }
        return (byInode, totalBytes)
    }

    private func pruneDiskCacheIfNeeded() {
        var (byInode, totalBytes) = scanDiskCacheByInode(removeExpired: true)
        budgetLock.lock()
        let limitBytes = _maxDiskCacheBytes
        budgetLock.unlock()

        if limitBytes > 0 && totalBytes > limitBytes && !byInode.isEmpty {
            let pruneTarget = Int64(Double(limitBytes) * 0.80)
            for entry in byInode.values.sorted(by: { $0.mtime < $1.mtime }) {
                if totalBytes <= pruneTarget { break }
                for url in entry.urls { try? fileManager.removeItem(at: url) }
                totalBytes -= entry.size
            }
        }

        // Drop alias index entries whose canonical disk file no longer exists
        aliasLock.lock()
        let staleKeys = aliasIndex.compactMap { (alias, targetName) -> String? in
            let targetURL = cacheDirectoryURL.appendingPathComponent(targetName)
            return fileManager.fileExists(atPath: targetURL.path) ? nil : alias
        }
        if !staleKeys.isEmpty {
            for k in staleKeys { aliasIndex.removeValue(forKey: k) }
            aliasIndexDirty = true
        }
        aliasLock.unlock()
        flushAliasIndex()
    }
}
