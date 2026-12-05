import SwiftUI
import AppKit
import DonbyNetwork
import DonbyKernelC

private final class PreviewChunkFetchContext: @unchecked Sendable {
    let turboHandle: TurboStreamByteHandle
    let isCancelled: @Sendable () -> Bool
    let registerCancel: (@escaping @Sendable () -> Void) -> Void

    init(
        turboHandle: TurboStreamByteHandle,
        isCancelled: @escaping @Sendable () -> Bool,
        registerCancel: @escaping (@escaping @Sendable () -> Void) -> Void
    ) {
        self.turboHandle = turboHandle
        self.isCancelled = isCancelled
        self.registerCancel = registerCancel
    }
}

private func dkPreviewFetchChunkTrampoline(_ opaque: UnsafeMutableRawPointer?, _ chunkIdx: Int32) -> Bool {
    guard let opaque else { return false }
    let ctx = Unmanaged<PreviewChunkFetchContext>.fromOpaque(opaque).takeUnretainedValue()
    return ctx.turboHandle.fetchSingleChunkForPreview(
        chunkIndex: Int(chunkIdx),
        timeout: 4.5,
        isCancelled: ctx.isCancelled,
        registerCancel: ctx.registerCancel
    )
}

/// Coordinates non-blocking timeline preview thumbnails for local/downloaded media
/// and Turbo-backed remote streams (instant cache-only + debounced on-demand single-frame Range fetch).
final class PlayerTimelinePreviewEngine: ObservableObject, @unchecked Sendable {
    enum Source: @unchecked Sendable {
        case none
        case localPath(String)
        case chunkStore(TieredAssetChunkStore, turboHandle: TurboStreamByteHandle?)

        var isStoreBacked: Bool {
            if case .chunkStore = self { return true }
            return false
        }

        var turboHandle: TurboStreamByteHandle? {
            if case .chunkStore(_, let handle) = self { return handle }
            return nil
        }
    }

    /// Published strictly to the leaf `PlayerScrubberPreviewOverlayView` so hover preview updates
    /// never trigger re-renders in `PlayerView` or `PlayerTimelineClockSectionView`.
    @Published private(set) var previewImage: NSImage? = nil

    private let workerQueue = DispatchQueue(label: "com.donby.player.timeline-preview", qos: .utility)
    private let stateLock = NSLock()

    // MainActor-only fast-path guard to skip redundant 120Hz hover calls when the bucket already has a frame
    private var lastMainActorBucket: Int? = nil

    // Protected by `stateLock`
    private var generation: UInt64 = 0
    private var networkToken: UInt64 = 0
    private var source: Source = .none
    private var isPreviewActive: Bool = false
    private var pendingRequest: (bucket: Int, time: Double, generation: UInt64)? = nil
    private var scheduledNetworkBucket: Int? = nil
    private var pendingNetworkFetch: (bucket: Int, time: Double, generation: UInt64, token: UInt64)? = nil
    private var activeNetworkCancel: (@Sendable () -> Void)? = nil
    private var workerScheduled: Bool = false
    private var imageCache: [Int: NSImage] = [:]
    private var lruOrder: [Int] = []
    private var uncachedBucketsUntil: [Int: TimeInterval] = [:]

    // Accessed strictly on `workerQueue`
    private var nativeThumbnailer: OpaquePointer? = nil
    private var nativeGeneration: UInt64 = 0
    private var lastOpenFailUptime: TimeInterval = 0

    private let maxCachedImages = 120
    private let maxThumbnailWidthPx: Int32 = 320
    private let storeMaxPtsDeltaSeconds: Double = 22.0
    private let uncachedRetryCooldownSeconds: TimeInterval = 2.0
    private let openRetryCooldownSeconds: TimeInterval = 2.0
    private let onDemandDebounceSeconds: TimeInterval = 0.04
    private let maxOnDemandFetchChunks: Int32 = 4

    deinit {
        let thumb = nativeThumbnailer
        nativeThumbnailer = nil
        if let thumb {
            dk_thumbnailer_destroy(thumb)
        }
    }

    /// Configures the preview source for a newly started local/downloaded playback session.
    func configure(localPath: String) {
        configure(source: localPath.isEmpty ? .none : .localPath(localPath))
    }

    /// Configures the preview source for a Turbo-backed remote playback session.
    func configure(chunkStore: TieredAssetChunkStore, turboHandle: TurboStreamByteHandle? = nil) {
        configure(source: .chunkStore(chunkStore, turboHandle: turboHandle))
    }

    /// Clears all cached thumbnails and tears down the native thumbnailer session.
    func reset() {
        configure(source: .none)
    }

    private func configure(source newSource: Source) {
        stateLock.lock()
        generation &+= 1
        networkToken &+= 1
        let targetGen = generation
        source = newSource
        isPreviewActive = false
        pendingRequest = nil
        scheduledNetworkBucket = nil
        pendingNetworkFetch = nil
        let cancelToRun = activeNetworkCancel
        activeNetworkCancel = nil
        imageCache.removeAll(keepingCapacity: false)
        lruOrder.removeAll(keepingCapacity: false)
        uncachedBucketsUntil.removeAll(keepingCapacity: false)
        stateLock.unlock()
        cancelToRun?()

        DispatchQueue.main.async { [weak self] in
            self?.lastMainActorBucket = nil
            self?.previewImage = nil
        }

        workerQueue.async { [weak self] in
            guard let self else { return }
            self.destroyNativeThumbnailerOnWorker()
            self.nativeGeneration = targetGen
            self.lastOpenFailUptime = 0
        }

        // Pre-warm the persistent thumbnailer off the startup critical path so the first hover is instant.
        let prewarmDelay: TimeInterval?
        switch newSource {
        case .none: prewarmDelay = nil
        case .localPath: prewarmDelay = 0.35
        case .chunkStore: prewarmDelay = 0.85
        }
        if let prewarmDelay {
            let runPrewarm: (Bool) -> Void = { [weak self] allowRetry in
                guard let self else { return }
                self.stateLock.lock()
                let stillCurrent = (self.generation == targetGen)
                let src = self.source
                self.stateLock.unlock()
                guard stillCurrent else { return }
                guard let thumb = self.ensureNativeThumbnailerOnWorker(for: targetGen, source: src) else {
                    if allowRetry, case .chunkStore = src {
                        self.workerQueue.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                            guard let self else { return }
                            self.stateLock.lock()
                            let ok = (self.generation == targetGen)
                            let retrySrc = self.source
                            self.stateLock.unlock()
                            guard ok, let retryThumb = self.ensureNativeThumbnailerOnWorker(for: targetGen, source: retrySrc) else { return }
                            self.ensureIndexOnWorkerIfNeeded(thumb: retryThumb, source: retrySrc, targetGen: targetGen)
                        }
                    }
                    return
                }
                self.ensureIndexOnWorkerIfNeeded(thumb: thumb, source: src, targetGen: targetGen)
            }
            workerQueue.asyncAfter(deadline: .now() + prewarmDelay) {
                runPrewarm(true)
            }
        }
    }

    private func ensureIndexOnWorkerIfNeeded(thumb: OpaquePointer, source: Source, targetGen: UInt64) {
        guard let turboHandle = source.turboHandle else { return }
        if dk_thumbnailer_has_index(thumb) {
            turboHandle.preconnectPreviewSession()
            return
        }
        let ctx = PreviewChunkFetchContext(
            turboHandle: turboHandle,
            isCancelled: { [weak self] in
                guard let self else { return true }
                self.stateLock.lock()
                defer { self.stateLock.unlock() }
                return self.generation != targetGen
            },
            registerCancel: { _ in }
        )
        let retained = Unmanaged.passRetained(ctx)
        defer { retained.release() }
        _ = dk_thumbnailer_ensure_index(thumb, retained.toOpaque(), dkPreviewFetchChunkTrampoline, 4)
    }

    /// Requests a preview frame for the hovered/scrubbed timestamp.
    func requestPreview(at seconds: Double, duration: Double) {
        let safeDuration = max(1.0, duration)
        let clamped = max(0.0, min(safeDuration, seconds))
        let bucketStep = Self.bucketIntervalSeconds(for: safeDuration)
        let bucket = Int((clamped / bucketStep).rounded())

        if Thread.isMainThread, lastMainActorBucket == bucket, previewImage != nil {
            return
        }
        let bucketChanged = !Thread.isMainThread || lastMainActorBucket != bucket
        if Thread.isMainThread {
            lastMainActorBucket = bucket
        }

        let targetSec = max(0.0, min(safeDuration, Double(bucket) * bucketStep))

        stateLock.lock()
        if case .none = source {
            stateLock.unlock()
            return
        }
        isPreviewActive = true
        let currentGen = generation
        var cancelToRun: (@Sendable () -> Void)? = nil

        if let cached = imageCache[bucket] {
            touchLRULocked(bucket: bucket)
            pendingRequest = nil
            if bucketChanged {
                networkToken &+= 1
                scheduledNetworkBucket = nil
                pendingNetworkFetch = nil
                cancelToRun = activeNetworkCancel
                activeNetworkCancel = nil
            }
            stateLock.unlock()
            cancelToRun?()
            if Thread.isMainThread {
                if self.previewImage !== cached {
                    self.previewImage = cached
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isGenerationAndHoverActive(currentGen) else { return }
                    self.previewImage = cached
                }
            }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        if source.isStoreBacked, let retryAfter = uncachedBucketsUntil[bucket], now < retryAfter {
            if bucketChanged {
                networkToken &+= 1
                scheduledNetworkBucket = nil
                pendingNetworkFetch = nil
                cancelToRun = activeNetworkCancel
                activeNetworkCancel = nil
            }
            pendingRequest = nil
            stateLock.unlock()
            cancelToRun?()
            publishPreviewImage(nil, forGeneration: currentGen)
            return
        }

        // If the cursor stayed in the same uncached bucket while an on-demand fetch is already debouncing/running,
        // do not cancel or restart it on 120Hz hover jitter.
        if !bucketChanged && (pendingNetworkFetch?.bucket == bucket || scheduledNetworkBucket == bucket) {
            stateLock.unlock()
            return
        }

        if bucketChanged {
            networkToken &+= 1
            scheduledNetworkBucket = nil
            pendingNetworkFetch = nil
            cancelToRun = activeNetworkCancel
            activeNetworkCancel = nil
        }

        pendingRequest = (bucket: bucket, time: targetSec, generation: currentGen)
        let shouldSchedule = !workerScheduled
        if shouldSchedule {
            workerScheduled = true
        }
        stateLock.unlock()
        cancelToRun?()

        if shouldSchedule {
            workerQueue.async { [weak self] in
                self?.drainPendingRequestsOnWorker()
            }
        }
    }

    /// Clears the active preview when hover/scrubbing ends.
    func clearHoverPreview() {
        stateLock.lock()
        isPreviewActive = false
        networkToken &+= 1
        pendingRequest = nil
        scheduledNetworkBucket = nil
        pendingNetworkFetch = nil
        let cancelToRun = activeNetworkCancel
        activeNetworkCancel = nil
        stateLock.unlock()
        cancelToRun?()

        if Thread.isMainThread {
            lastMainActorBucket = nil
            if previewImage != nil {
                previewImage = nil
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.lastMainActorBucket = nil
                self?.previewImage = nil
            }
        }
    }

    static func bucketIntervalSeconds(for duration: Double) -> Double {
        max(1.0, min(5.0, (duration / 360.0).rounded()))
    }

    private func isGenerationAndHoverActive(_ expectedGen: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation == expectedGen && isPreviewActive
    }

    private func publishPreviewImage(_ image: NSImage?, forGeneration expectedGen: UInt64) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.isGenerationAndHoverActive(expectedGen) else {
                if self.previewImage != nil {
                    self.previewImage = nil
                }
                return
            }
            if self.previewImage !== image {
                self.previewImage = image
            }
        }
    }

    private func touchLRULocked(bucket: Int) {
        if let idx = lruOrder.firstIndex(of: bucket) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(bucket)
    }

    private func storeCachedImageLocked(bucket: Int, image: NSImage) {
        imageCache[bucket] = image
        touchLRULocked(bucket: bucket)
        while lruOrder.count > maxCachedImages {
            let evicted = lruOrder.removeFirst()
            imageCache.removeValue(forKey: evicted)
        }
    }

    private func destroyNativeThumbnailerOnWorker() {
        if let thumb = nativeThumbnailer {
            dk_thumbnailer_destroy(thumb)
            nativeThumbnailer = nil
        }
    }

    private func ensureNativeThumbnailerOnWorker(for expectedGen: UInt64, source: Source) -> OpaquePointer? {
        if nativeGeneration != expectedGen {
            destroyNativeThumbnailerOnWorker()
            nativeGeneration = expectedGen
            lastOpenFailUptime = 0
        }
        if let existing = nativeThumbnailer {
            return existing
        }

        let now = ProcessInfo.processInfo.systemUptime
        if lastOpenFailUptime > 0 && (now - lastOpenFailUptime) < openRetryCooldownSeconds {
            return nil
        }

        let created: OpaquePointer?
        switch source {
        case .none:
            return nil
        case .localPath(let path):
            created = path.withCString { dk_thumbnailer_create_from_path($0) }
        case .chunkStore(let store, _):
            created = store.createCacheOnlyThumbnailer()
        }

        if let created {
            nativeThumbnailer = created
            lastOpenFailUptime = 0
            return created
        } else {
            lastOpenFailUptime = now
            return nil
        }
    }

    private func scheduleOnDemandFetch(bucket: Int, time: Double, generation expectedGen: UInt64, token expectedToken: UInt64) {
        workerQueue.asyncAfter(deadline: .now() + onDemandDebounceSeconds) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let stillValid = (self.generation == expectedGen)
                && self.isPreviewActive
                && (self.networkToken == expectedToken)
                && (self.imageCache[bucket] == nil)
                && (self.pendingRequest == nil)
            if !stillValid {
                self.stateLock.unlock()
                return
            }
            self.pendingNetworkFetch = (bucket: bucket, time: time, generation: expectedGen, token: expectedToken)
            let shouldSchedule = !self.workerScheduled
            if shouldSchedule {
                self.workerScheduled = true
            }
            self.stateLock.unlock()
            if shouldSchedule {
                self.drainPendingRequestsOnWorker()
            }
        }
    }

    private func extractWithOnDemandFetch(
        thumb: OpaquePointer,
        time: Double,
        turboHandle: TurboStreamByteHandle,
        expectedGen: UInt64,
        expectedToken: UInt64
    ) -> CGImage? {
        let ctx = PreviewChunkFetchContext(
            turboHandle: turboHandle,
            isCancelled: { [weak self] in
                guard let self else { return true }
                self.stateLock.lock()
                defer { self.stateLock.unlock() }
                return self.generation != expectedGen || !self.isPreviewActive || self.networkToken != expectedToken
            },
            registerCancel: { [weak self] cancel in
                guard let self else {
                    cancel()
                    return
                }
                self.stateLock.lock()
                let cancelled = (self.generation != expectedGen) || !self.isPreviewActive || (self.networkToken != expectedToken)
                if !cancelled {
                    self.activeNetworkCancel = cancel
                }
                self.stateLock.unlock()
                if cancelled {
                    cancel()
                }
            }
        )
        let retained = Unmanaged.passRetained(ctx)
        defer { retained.release() }
        let img = dk_thumbnailer_extract_with_fetch(
            thumb,
            time,
            maxThumbnailWidthPx,
            storeMaxPtsDeltaSeconds,
            retained.toOpaque(),
            dkPreviewFetchChunkTrampoline,
            maxOnDemandFetchChunks
        )?.takeRetainedValue()
        stateLock.lock()
        if networkToken == expectedToken {
            activeNetworkCancel = nil
        }
        stateLock.unlock()
        return img
    }

    private func drainPendingRequestsOnWorker() {
        while true {
            stateLock.lock()
            if let req = pendingRequest {
                pendingRequest = nil
                let currentGen = generation
                let currentToken = networkToken
                let currentSource = source
                let stillActive = isPreviewActive
                if req.generation != currentGen || !stillActive {
                    stateLock.unlock()
                    continue
                }
                if let cached = imageCache[req.bucket] {
                    touchLRULocked(bucket: req.bucket)
                    stateLock.unlock()
                    publishPreviewImage(cached, forGeneration: currentGen)
                    continue
                }
                stateLock.unlock()

                guard let thumb = ensureNativeThumbnailerOnWorker(for: currentGen, source: currentSource) else {
                    publishPreviewImage(nil, forGeneration: currentGen)
                    continue
                }

                // Avoid running a cache-only seek before container Cues/index are loaded on network streams:
                // a cache-only miss on EOF Cues clears Matroska's deferred-Cues flag and forces a full reopen.
                let skipCacheOnlyProbe = (currentSource.turboHandle != nil) && !dk_thumbnailer_has_index(thumb)
                let maxPtsDelta = currentSource.isStoreBacked ? storeMaxPtsDeltaSeconds : 0.0
                let cgImage: CGImage? = skipCacheOnlyProbe
                    ? nil
                    : dk_thumbnailer_extract(thumb, req.time, maxThumbnailWidthPx, maxPtsDelta)?.takeRetainedValue()

                stateLock.lock()
                let validAfterDecode = (generation == currentGen)
                let activeAfterDecode = isPreviewActive
                let tokenStillCurrent = (networkToken == currentToken)
                if let cgImage, validAfterDecode {
                    let nsImage = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                    uncachedBucketsUntil.removeValue(forKey: req.bucket)
                    storeCachedImageLocked(bucket: req.bucket, image: nsImage)
                    stateLock.unlock()
                    if activeAfterDecode {
                        publishPreviewImage(nsImage, forGeneration: currentGen)
                    }
                } else {
                    let hasNewer = (pendingRequest != nil)
                    let canFetchOnDemand = validAfterDecode
                        && activeAfterDecode
                        && tokenStillCurrent
                        && !hasNewer
                        && (currentSource.turboHandle != nil)
                    if validAfterDecode && currentSource.isStoreBacked && !canFetchOnDemand {
                        let now = ProcessInfo.processInfo.systemUptime
                        uncachedBucketsUntil[req.bucket] = now + uncachedRetryCooldownSeconds
                        if uncachedBucketsUntil.count > 128 {
                            uncachedBucketsUntil = uncachedBucketsUntil.filter { $0.value > now }
                        }
                    }
                    if canFetchOnDemand {
                        scheduledNetworkBucket = req.bucket
                    }
                    stateLock.unlock()
                    if validAfterDecode && activeAfterDecode && !hasNewer {
                        publishPreviewImage(nil, forGeneration: currentGen)
                    }
                    if canFetchOnDemand {
                        scheduleOnDemandFetch(
                            bucket: req.bucket,
                            time: req.time,
                            generation: currentGen,
                            token: currentToken
                        )
                    }
                }
                continue
            }

            if let netReq = pendingNetworkFetch {
                pendingNetworkFetch = nil
                let currentGen = generation
                let currentSource = source
                let valid = (netReq.generation == currentGen) && isPreviewActive && (networkToken == netReq.token)
                if !valid {
                    stateLock.unlock()
                    continue
                }
                if let cached = imageCache[netReq.bucket] {
                    touchLRULocked(bucket: netReq.bucket)
                    stateLock.unlock()
                    publishPreviewImage(cached, forGeneration: currentGen)
                    continue
                }
                guard let turboHandle = currentSource.turboHandle else {
                    stateLock.unlock()
                    continue
                }
                stateLock.unlock()

                guard let thumb = ensureNativeThumbnailerOnWorker(for: currentGen, source: currentSource) else {
                    continue
                }
                let cgImage = extractWithOnDemandFetch(
                    thumb: thumb,
                    time: netReq.time,
                    turboHandle: turboHandle,
                    expectedGen: currentGen,
                    expectedToken: netReq.token
                )

                stateLock.lock()
                let validAfterFetch = (generation == currentGen)
                let stillSameToken = (networkToken == netReq.token)
                let activeAfterFetch = isPreviewActive
                if scheduledNetworkBucket == netReq.bucket {
                    scheduledNetworkBucket = nil
                }
                if let cgImage, validAfterFetch {
                    let nsImage = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                    uncachedBucketsUntil.removeValue(forKey: netReq.bucket)
                    storeCachedImageLocked(bucket: netReq.bucket, image: nsImage)
                    stateLock.unlock()
                    if activeAfterFetch && stillSameToken {
                        publishPreviewImage(nsImage, forGeneration: currentGen)
                    }
                } else {
                    if validAfterFetch && stillSameToken {
                        let now = ProcessInfo.processInfo.systemUptime
                        uncachedBucketsUntil[netReq.bucket] = now + uncachedRetryCooldownSeconds
                        if uncachedBucketsUntil.count > 128 {
                            uncachedBucketsUntil = uncachedBucketsUntil.filter { $0.value > now }
                        }
                    }
                    stateLock.unlock()
                }
                continue
            }

            workerScheduled = false
            stateLock.unlock()
            return
        }
    }
}

/// Leaf overlay view observing `PlayerTimelinePreviewEngine` so thumbnail swaps only re-render the floating card.
struct PlayerScrubberPreviewOverlayView: View {
    @ObservedObject var previewEngine: PlayerTimelinePreviewEngine
    let previewTime: Double
    let previewX: CGFloat
    let scrubberWidth: CGFloat
    let formatTime: (Double) -> String

    private var cardSize: CGSize {
        let baseWidth: CGFloat = min(224, max(168, scrubberWidth * 0.30))
        guard let img = previewEngine.previewImage, img.size.width > 0, img.size.height > 0 else {
            return CGSize(width: baseWidth, height: baseWidth * 9.0 / 16.0)
        }
        let rawAspect = img.size.width / img.size.height
        let clampedAspect = min(2.4, max(4.0 / 3.0, rawAspect))
        return CGSize(width: baseWidth, height: (baseWidth / clampedAspect).rounded())
    }

    var body: some View {
        if let image = previewEngine.previewImage {
            let size = cardSize
            let halfW = size.width * 0.5
            let clampedX = min(max(halfW, previewX), max(halfW, scrubberWidth - halfW))

            ZStack(alignment: .bottom) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size.width, height: size.height)
                    .clipped()

                LinearGradient(
                    colors: [
                        Color.clear,
                        Color.black.opacity(0.42),
                        Color.black.opacity(0.76)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 34)

                Text(formatTime(previewTime))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .shadow(color: Color.black.opacity(0.8), radius: 2, y: 1)
                    .padding(.bottom, 6)
            }
            .frame(width: size.width, height: size.height)
            .background(Color(red: 0.05, green: 0.055, blue: 0.07))
            .clipShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.78), lineWidth: 1.2)
            )
            .shadow(color: Color.black.opacity(0.65), radius: 12, y: 4)
            .position(x: clampedX, y: -(size.height * 0.5 + 16))
            .allowsHitTesting(false)
        } else {
            Text(formatTime(previewTime))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Color(red: 0.06, green: 0.065, blue: 0.08).opacity(0.92))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.6))
                )
                .position(x: min(max(26, previewX), max(26, scrubberWidth - 26)), y: -14)
                .allowsHitTesting(false)
        }
    }
}
