import SwiftUI
import AppKit
import DonbyNetwork
import DonbyKernelC

/// Coordinates non-blocking, zero-network timeline preview thumbnails for local/downloaded media
/// and already-cached segments of Turbo-backed remote streams.
final class PlayerTimelinePreviewEngine: ObservableObject, @unchecked Sendable {
    enum Source: @unchecked Sendable {
        case none
        case localPath(String)
        case chunkStore(TieredAssetChunkStore)

        var isStoreBacked: Bool {
            if case .chunkStore = self { return true }
            return false
        }
    }

    /// Published strictly to the leaf `PlayerScrubberPreviewOverlayView` so hover preview updates
    /// never trigger re-renders in `PlayerView` or `PlayerTimelineClockSectionView`.
    @Published private(set) var previewImage: NSImage? = nil

    private let workerQueue = DispatchQueue(label: "com.donby.player.timeline-preview", qos: .utility)
    private let stateLock = NSLock()

    // MainActor-only fast-path guard to skip redundant 120Hz hover calls within the same bucket
    private var lastMainActorBucket: Int? = nil

    // Protected by `stateLock`
    private var generation: UInt64 = 0
    private var source: Source = .none
    private var isPreviewActive: Bool = false
    private var pendingRequest: (bucket: Int, time: Double, generation: UInt64)? = nil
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
    private let uncachedRetryCooldownSeconds: TimeInterval = 1.5
    private let openRetryCooldownSeconds: TimeInterval = 2.0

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

    /// Configures the preview source for a Turbo-cached remote playback session (cache-only, zero network).
    func configure(chunkStore: TieredAssetChunkStore) {
        configure(source: .chunkStore(chunkStore))
    }

    /// Clears all cached thumbnails and tears down the native thumbnailer session.
    func reset() {
        configure(source: .none)
    }

    private func configure(source newSource: Source) {
        stateLock.lock()
        generation &+= 1
        let targetGen = generation
        source = newSource
        isPreviewActive = false
        pendingRequest = nil
        imageCache.removeAll(keepingCapacity: false)
        lruOrder.removeAll(keepingCapacity: false)
        uncachedBucketsUntil.removeAll(keepingCapacity: false)
        stateLock.unlock()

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
            workerQueue.asyncAfter(deadline: .now() + prewarmDelay) { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let stillCurrent = (self.generation == targetGen)
                let src = self.source
                self.stateLock.unlock()
                guard stillCurrent else { return }
                _ = self.ensureNativeThumbnailerOnWorker(for: targetGen, source: src)
            }
        }
    }

    /// Requests a preview frame for the hovered/scrubbed timestamp.
    func requestPreview(at seconds: Double, duration: Double) {
        let safeDuration = max(1.0, duration)
        let clamped = max(0.0, min(safeDuration, seconds))
        let bucketStep = Self.bucketIntervalSeconds(for: safeDuration)
        let bucket = Int((clamped / bucketStep).rounded())

        if Thread.isMainThread, lastMainActorBucket == bucket {
            return
        }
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

        if let cached = imageCache[bucket] {
            touchLRULocked(bucket: bucket)
            pendingRequest = nil
            stateLock.unlock()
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
            pendingRequest = nil
            stateLock.unlock()
            publishPreviewImage(nil, forGeneration: currentGen)
            return
        }

        pendingRequest = (bucket: bucket, time: targetSec, generation: currentGen)
        let shouldSchedule = !workerScheduled
        if shouldSchedule {
            workerScheduled = true
        }
        stateLock.unlock()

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
        pendingRequest = nil
        stateLock.unlock()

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
        case .chunkStore(let store):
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

    private func drainPendingRequestsOnWorker() {
        while true {
            stateLock.lock()
            guard let req = pendingRequest else {
                workerScheduled = false
                stateLock.unlock()
                return
            }
            pendingRequest = nil
            let currentGen = generation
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

            let maxPtsDelta = currentSource.isStoreBacked ? storeMaxPtsDeltaSeconds : 0.0
            let cgImage = dk_thumbnailer_extract(thumb, req.time, maxThumbnailWidthPx, maxPtsDelta)?.takeRetainedValue()

            stateLock.lock()
            let validAfterDecode = (generation == currentGen)
            let activeAfterDecode = isPreviewActive
            if let cgImage, validAfterDecode {
                let nsImage = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
                uncachedBucketsUntil.removeValue(forKey: req.bucket)
                storeCachedImageLocked(bucket: req.bucket, image: nsImage)
                stateLock.unlock()
                // Publish immediately even when a newer hover position is queued so continuous scrubbing stays fluid.
                if activeAfterDecode {
                    publishPreviewImage(nsImage, forGeneration: currentGen)
                }
            } else {
                if validAfterDecode && currentSource.isStoreBacked {
                    let now = ProcessInfo.processInfo.systemUptime
                    uncachedBucketsUntil[req.bucket] = now + uncachedRetryCooldownSeconds
                    if uncachedBucketsUntil.count > 128 {
                        uncachedBucketsUntil = uncachedBucketsUntil.filter { $0.value > now }
                    }
                }
                let hasNewer = (pendingRequest != nil)
                stateLock.unlock()
                if validAfterDecode && activeAfterDecode && !hasNewer {
                    publishPreviewImage(nil, forGeneration: currentGen)
                }
            }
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
