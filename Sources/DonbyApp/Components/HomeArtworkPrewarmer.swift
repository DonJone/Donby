import Foundation
import DonbyCore
import DonbyNetwork

/// Priority-ordered, generation-guarded prewarmer for homepage hero, library, continue-watching,
/// and first-screen poster artwork. Warms both TCP/TLS/H2 origins and memory/disk decode caches
/// ahead of `NativeEmbyHomeView` cell layout.
public final class HomeArtworkPrewarmer: @unchecked Sendable {
    public static let shared = HomeArtworkPrewarmer()

    private struct Target: Sendable {
        let item: EmbyItem
        let kind: EmbyImageKind
        let maxWidth: Int
        let priority: Operation.QueuePriority
    }

    private struct CoverValidator {
        var etag: String?
        var lastModified: String?
        var bodyFingerprint: UInt64
        var checkedAt: Date
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var activeSnapshotTask: Task<Void, Never>?
    private var activeSignature: String?
    private var lastCompletedSignature: String?
    private var lastCompletedAt: Date = .distantPast
    private let coverValidatorLock = NSLock()
    private var coverValidators: [String: CoverValidator] = [:]
    private static let minCoverRevalidateInterval: TimeInterval = 60

    private init() {}

    public func cancelAll() {
        lock.lock()
        generation &+= 1
        let prev = activeSnapshotTask
        activeSnapshotTask = nil
        activeSignature = nil
        lastCompletedSignature = nil
        lock.unlock()
        prev?.cancel()
    }

    public func invalidateCoverValidationCooldown() {
        coverValidatorLock.lock()
        for key in coverValidators.keys {
            coverValidators[key]?.checkedAt = .distantPast
        }
        coverValidatorLock.unlock()
    }

    @discardableResult
    public func recordLibraryCoverValidator(key: String, etag: String?, lastModified: String?, data: Data) -> Bool {
        let fp = MediaArtworkView.fnv1a64(data)
        coverValidatorLock.lock(); defer { coverValidatorLock.unlock() }
        let changed = coverValidators[key].map { $0.bodyFingerprint != fp } ?? true
        coverValidators[key] = CoverValidator(etag: etag, lastModified: lastModified, bodyFingerprint: fp, checkedAt: Date())
        return changed
    }

    /// Background conditional HTTP revalidation (`If-None-Match` / `If-Modified-Since`) for library collection covers.
    /// Ensures server-side cover updates (including UHD public/team collection covers) refresh cleanly even when `poster_url` keeps the same path.
    public func revalidateLibraryCoversIfNeeded(
        server: EmbyServerConfig,
        libraries: [EmbyItem],
        force: Bool = false
    ) {
        let targets = libraries.filter { $0.isFolder == true || $0.type == "CollectionFolder" }
        guard !targets.isEmpty else { return }
        Task.detached(priority: .utility) { [self] in
            await withTaskGroup(of: Void.self) { group in
                for lib in targets.prefix(16) {
                    group.addTask {
                        let kind: EmbyImageKind = (lib.backdropImageTags?.isEmpty == false) ? .backdrop : .primary
                        guard let url = MediaArtworkView.candidateURLs(server: server, item: lib, kind: kind, maxWidth: 440).first,
                              url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https" else { return }
                        let primaryKey = MediaArtworkView.cacheKeys(for: lib, kind: kind)[0]
                        let valKey = "\(primaryKey)#\(url.path)\(url.query.map { "?\($0)" } ?? "")"
                        if force { ArtworkDownloadManager.shared.clearNegativeMiss(for: url) }

                        self.coverValidatorLock.lock()
                        let existing = self.coverValidators[valKey]
                        self.coverValidatorLock.unlock()
                        if !force, let existing, Date().timeIntervalSince(existing.checkedAt) < Self.minCoverRevalidateInterval {
                            return
                        }

                        var req = EmbyClient.shared.makeImageRequest(url: url, server: server)
                        if let existing {
                            if let etag = existing.etag, !etag.isEmpty { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
                            if let lm = existing.lastModified, !lm.isEmpty { req.setValue(lm, forHTTPHeaderField: "If-Modified-Since") }
                        }
                        guard let (data, resp) = try? await ArtworkDownloadManager.shared.download(for: req, priority: .low),
                              let http = resp as? HTTPURLResponse else { return }
                        if http.statusCode == 304 {
                            self.coverValidatorLock.lock()
                            if var updated = self.coverValidators[valKey] {
                                if let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty { updated.etag = etag }
                                if let lm = http.value(forHTTPHeaderField: "Last-Modified"), !lm.isEmpty { updated.lastModified = lm }
                                updated.checkedAt = Date()
                                self.coverValidators[valKey] = updated
                            }
                            self.coverValidatorLock.unlock()
                            return
                        }
                        guard (200...299).contains(http.statusCode), data.count > 128 else { return }
                        let changed = self.recordLibraryCoverValidator(
                            key: valKey,
                            etag: http.value(forHTTPHeaderField: "ETag"),
                            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                            data: data
                        )
                        guard changed || force else { return }
                        let targetPx = MediaArtworkView.resolvedTargetPixelSize(kind: kind, maxWidth: 440)
                        if await ArtworkImageCache.shared.storeRawDataCGAsync(
                            data,
                            for: primaryKey,
                            maxPixelSize: targetPx,
                            aliases: [url.absoluteString],
                            priority: .low,
                            overwriteThumb: true
                        ) != nil {
                            await MainActor.run {
                                NotificationCenter.default.post(
                                    name: .donbyLibraryCoverDidUpdate,
                                    object: nil,
                                    userInfo: ["itemId": lib.id]
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    /// Prewarms image host connections and decodes/fetches first-screen homepage artwork in strict visual order.
    public func prewarmHome(
        server: EmbyServerConfig,
        carouselItems: [EmbyItem],
        libraryViews: [EmbyItem],
        resumeItems: [EmbyItem],
        nextUpItems: [EmbyItem],
        latestByLibrary: [String: [EmbyItem]],
        extraPosterShelves: [[EmbyItem]] = []
    ) {
        let targets = buildTargets(
            carouselItems: carouselItems,
            libraryViews: libraryViews,
            resumeItems: resumeItems,
            nextUpItems: nextUpItems,
            latestByLibrary: latestByLibrary,
            extraPosterShelves: extraPosterShelves
        )

        prewarmOrigins(for: server, sampleItems: targets.prefix(16).map(\.item))
        guard !targets.isEmpty else { return }

        let signature = "\(server.activeBaseURL)|" + targets.map { "\($0.item.id):\($0.kind.rawValue):\($0.maxWidth)" }.joined(separator: ",")
        let now = Date()

        lock.lock()
        if activeSnapshotTask != nil, activeSignature == signature {
            lock.unlock()
            return
        }
        if activeSnapshotTask == nil,
           lastCompletedSignature == signature,
           now.timeIntervalSince(lastCompletedAt) < 15.0 {
            lock.unlock()
            return
        }
        generation &+= 1
        let gen = generation
        let prev = activeSnapshotTask
        activeSignature = signature
        let heroTargets = targets.filter { $0.maxWidth >= 1200 }
        let cardTargets = targets.filter { $0.maxWidth < 1200 }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            // Keep prewarm concurrency bounded (<= 4 total: 1 hero slot + 3 card slots) so
            // 2200px hero decodes never starve visible 360px poster cells on decodeOperationQueue.
            await withTaskGroup(of: Void.self) { group in
                if !cardTargets.isEmpty {
                    group.addTask {
                        await Self.runTargets(cardTargets, server: server, maxConcurrent: 3)
                    }
                }
                if !heroTargets.isEmpty {
                    group.addTask {
                        await Self.runTargets(heroTargets, server: server, maxConcurrent: 1)
                    }
                }
            }
            guard let self else { return }
            self.clearTaskIfMatching(gen: gen, signature: signature)
        }
        activeSnapshotTask = task
        lock.unlock()
        prev?.cancel()
    }

    /// Incrementally prewarms a newly arrived cold-load shelf before UI layout finishes.
    public func prewarmShelfItems(
        server: EmbyServerConfig,
        items: [EmbyItem],
        kind: EmbyImageKind,
        maxWidth: Int,
        priority: Operation.QueuePriority = .normal,
        maxCount: Int = 8
    ) {
        let slice = Array(items.prefix(maxCount))
        guard !slice.isEmpty else { return }
        prewarmOrigins(for: server, sampleItems: slice)
        let targets = slice.map { Target(item: $0, kind: kind, maxWidth: maxWidth, priority: priority) }
        Task.detached(priority: priority == .low ? .utility : .userInitiated) {
            await Self.runTargets(targets, server: server, maxConcurrent: 4)
        }
    }

    private func clearTaskIfMatching(gen: UInt64, signature: String) {
        lock.lock()
        if generation == gen {
            activeSnapshotTask = nil
            activeSignature = nil
            lastCompletedSignature = signature
            lastCompletedAt = Date()
        }
        lock.unlock()
    }

    private func prewarmOrigins(for server: EmbyServerConfig, sampleItems: [EmbyItem]) {
        if let baseURL = URL(string: server.activeBaseURL) {
            ArtworkDownloadManager.shared.prewarmOrigin(for: baseURL, server: server)
        }
        var warmedHosts = Set<String>()
        if let baseHost = URL(string: server.activeBaseURL)?.host?.lowercased() {
            warmedHosts.insert(baseHost)
        }
        for item in sampleItems {
            for raw in [item.uhdBackdropURL, item.uhdPosterURL, item.uhdThumbURL] {
                guard let raw, !raw.isEmpty, let url = URL(string: raw),
                      let host = url.host?.lowercased(), !host.isEmpty else { continue }
                if warmedHosts.insert(host).inserted {
                    ArtworkDownloadManager.shared.prewarmOrigin(for: url, server: server)
                    if warmedHosts.count >= 3 { return }
                }
            }
        }
    }

    private func buildTargets(
        carouselItems: [EmbyItem],
        libraryViews: [EmbyItem],
        resumeItems: [EmbyItem],
        nextUpItems: [EmbyItem],
        latestByLibrary: [String: [EmbyItem]],
        extraPosterShelves: [[EmbyItem]]
    ) -> [Target] {
        var targets: [Target] = []
        var seen = Set<String>()

        func appendTarget(item: EmbyItem, kind: EmbyImageKind, maxWidth: Int, priority: Operation.QueuePriority) {
            let dedupKey = "\(item.id)|\(kind.rawValue)|\(maxWidth > 900 ? "f" : "t")"
            guard seen.insert(dedupKey).inserted else { return }
            if MediaArtworkView.cachedCGImageInMemory(item: item, kind: kind, maxWidth: maxWidth) != nil {
                return
            }
            targets.append(Target(item: item, kind: kind, maxWidth: maxWidth, priority: priority))
        }

        // Wave 1: Active hero + immediate next hero slide
        if let firstHero = carouselItems.first {
            appendTarget(item: firstHero, kind: .backdrop, maxWidth: 2200, priority: .veryHigh)
        }
        if carouselItems.count > 1 {
            appendTarget(item: carouselItems[1], kind: .backdrop, maxWidth: 2200, priority: .normal)
        }

        // Wave 2: Library strip ("我的媒体")
        for view in libraryViews.prefix(6) {
            let kind: EmbyImageKind = (view.backdropImageTags?.isEmpty == false) ? .backdrop : .primary
            appendTarget(item: view, kind: kind, maxWidth: 440, priority: .high)
        }

        // Wave 3: Continue watching / Next up landscape cards
        var seenContinue = Set<String>()
        var continueAdded = 0
        for item in resumeItems + nextUpItems {
            guard seenContinue.insert(item.id).inserted else { continue }
            appendTarget(item: item, kind: .thumb, maxWidth: 500, priority: .high)
            continueAdded += 1
            if continueAdded >= 6 { break }
        }

        // Wave 4: Extension poster shelves (e.g. UHD hot) + first 2 visible library shelves
        var shelfOrder: [[EmbyItem]] = extraPosterShelves.filter { !$0.isEmpty }
        for view in libraryViews {
            if let items = latestByLibrary[view.id], !items.isEmpty {
                shelfOrder.append(items)
            }
        }

        for (shelfIndex, items) in shelfOrder.prefix(5).enumerated() {
            let count = shelfIndex < 2 ? 8 : 6
            let pri: Operation.QueuePriority
            switch shelfIndex {
            case 0: pri = .high
            case 1: pri = .normal
            default: pri = .low
            }
            for item in items.prefix(count) {
                appendTarget(item: item, kind: .primary, maxWidth: 360, priority: pri)
            }
        }

        return targets
    }

    private static func runTargets(
        _ targets: [Target],
        server: EmbyServerConfig,
        maxConcurrent: Int
    ) async {
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            let initialCount = min(maxConcurrent, targets.count)
            for _ in 0..<initialCount {
                let target = targets[nextIndex]
                nextIndex += 1
                group.addTask {
                    guard !Task.isCancelled else { return }
                    _ = await MediaArtworkView.loadOrFetchCGImage(
                        server: server,
                        item: target.item,
                        kind: target.kind,
                        maxWidth: target.maxWidth,
                        priority: target.priority
                    )
                }
            }
            while await group.next() != nil {
                guard !Task.isCancelled, nextIndex < targets.count else { continue }
                let target = targets[nextIndex]
                nextIndex += 1
                group.addTask {
                    guard !Task.isCancelled else { return }
                    _ = await MediaArtworkView.loadOrFetchCGImage(
                        server: server,
                        item: target.item,
                        kind: target.kind,
                        maxWidth: target.maxWidth,
                        priority: target.priority
                    )
                }
            }
        }
    }
}
