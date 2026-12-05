import Foundation
import DonbyCore

extension TurboStreamByteHandle {
    private final class PreviewBurstState: @unchecked Sendable {
        let store: TieredAssetChunkStore
        let startChunk: Int
        let endChunk: Int
        let chunkSize: Int
        let totalSize: Int64
        let startUptime: TimeInterval
        weak var task: URLSessionDataTask?

        // Accessed only on PreviewStreamDelegate's serial delegateQueue
        var buffer = Data()
        var nextWriteChunk: Int

        // Protected by `lock`
        let lock = NSLock()
        var status: Int = 0
        var errMsg: String? = nil
        var completedUpTo: Int
        var finished: Bool = false
        var failed: Bool = false
        var waiters: [(targetChunk: Int, sem: DispatchSemaphore)] = []

        init(store: TieredAssetChunkStore, startChunk: Int, count: Int, chunkSize: Int, totalSize: Int64) {
            self.store = store
            self.startChunk = startChunk
            self.endChunk = startChunk + count - 1
            self.chunkSize = chunkSize
            self.totalSize = totalSize
            self.startUptime = ProcessInfo.processInfo.systemUptime
            self.nextWriteChunk = startChunk
            self.completedUpTo = startChunk - 1
        }

        func wakeSatisfiedWaitersLocked() {
            var remaining: [(targetChunk: Int, sem: DispatchSemaphore)] = []
            for w in waiters {
                if finished || failed || completedUpTo >= w.targetChunk {
                    w.sem.signal()
                } else {
                    remaining.append(w)
                }
            }
            waiters = remaining
        }
    }

    private final class PreviewStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let lock = NSLock()
        var burstsByTaskId: [Int: PreviewBurstState] = [:]
        var activeBursts: [ObjectIdentifier: [PreviewBurstState]] = [:]

        func register(_ burst: PreviewBurstState, task: URLSessionDataTask, storeKey: ObjectIdentifier) {
            burst.task = task
            lock.lock()
            burstsByTaskId[task.taskIdentifier] = burst
            activeBursts[storeKey, default: []].append(burst)
            lock.unlock()
        }

        func findCoveringBurst(storeKey: ObjectIdentifier, chunkIndex: Int) -> PreviewBurstState? {
            lock.lock()
            let list = activeBursts[storeKey] ?? []
            lock.unlock()
            for b in list {
                guard chunkIndex >= b.startChunk && chunkIndex <= b.endChunk else { continue }
                b.lock.lock()
                let usable = !b.failed && (!b.finished || b.completedUpTo >= chunkIndex)
                b.lock.unlock()
                if usable { return b }
            }
            return nil
        }

        private func removeBurst(taskId: Int) -> PreviewBurstState? {
            lock.lock()
            let burst = burstsByTaskId.removeValue(forKey: taskId)
            if let burst {
                let key = ObjectIdentifier(burst.store)
                if var list = activeBursts[key] {
                    list.removeAll { $0 === burst }
                    if list.isEmpty {
                        activeBursts.removeValue(forKey: key)
                    } else {
                        activeBursts[key] = list
                    }
                }
            }
            lock.unlock()
            return burst
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            var req = request
            if let origHost = task.originalRequest?.url?.host?.lowercased(),
               let newHost = request.url?.host?.lowercased(),
               origHost != newHost {
                req.setValue(nil, forHTTPHeaderField: "Authorization")
                req.setValue(nil, forHTTPHeaderField: "X-Emby-Authorization")
                req.setValue(nil, forHTTPHeaderField: "X-Emby-Token")
            }
            completionHandler(req)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            lock.lock()
            let burst = burstsByTaskId[dataTask.taskIdentifier]
            lock.unlock()
            guard let burst else {
                completionHandler(.allow)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                burst.lock.lock()
                burst.failed = true
                burst.errMsg = "non-http"
                burst.wakeSatisfiedWaitersLocked()
                burst.lock.unlock()
                completionHandler(.cancel)
                return
            }
            let valid = (http.statusCode == 206) || (http.statusCode == 200 && burst.startChunk == 0)
            burst.lock.lock()
            burst.status = http.statusCode
            if !valid {
                burst.failed = true
                burst.errMsg = "http_\(http.statusCode)"
                burst.wakeSatisfiedWaitersLocked()
            }
            burst.lock.unlock()
            completionHandler(valid ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            let burst = burstsByTaskId[dataTask.taskIdentifier]
            lock.unlock()
            guard let burst, !data.isEmpty else { return }

            burst.buffer.append(data)
            var wroteAny = false
            while burst.nextWriteChunk <= burst.endChunk {
                let idx = burst.nextWriteChunk
                let chunkByteStart = Int64(idx) * Int64(burst.chunkSize)
                let chunkLen = Int(min(Int64(burst.chunkSize), burst.totalSize - chunkByteStart))
                guard chunkLen > 0, burst.buffer.count >= chunkLen else { break }
                let slice = burst.buffer.prefix(chunkLen)
                burst.store.storeChunk(index: idx, data: Data(slice), cacheInMemory: true)
                burst.buffer.removeFirst(chunkLen)
                burst.nextWriteChunk += 1
                wroteAny = true
            }
            if wroteAny {
                burst.lock.lock()
                burst.completedUpTo = burst.nextWriteChunk - 1
                burst.wakeSatisfiedWaitersLocked()
                burst.lock.unlock()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let burst = removeBurst(taskId: task.taskIdentifier) else { return }
            burst.lock.lock()
            burst.finished = true
            if let error {
                let nsErr = error as NSError
                burst.failed = true
                burst.errMsg = (nsErr.code == NSURLErrorCancelled) ? "cancelled" : error.localizedDescription
            } else if burst.completedUpTo < burst.startChunk {
                burst.failed = true
                burst.errMsg = "incomplete"
            }
            burst.wakeSatisfiedWaitersLocked()
            burst.lock.unlock()
        }
    }

    private static let previewStreamDelegate = PreviewStreamDelegate()
    private static let previewFetchSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.timeoutIntervalForRequest = 5.0
        cfg.timeoutIntervalForResource = 6.5
        let q = OperationQueue()
        q.name = "com.donby.preview.fetch-delegate"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return URLSession(configuration: cfg, delegate: previewStreamDelegate, delegateQueue: q)
    }()

    /// Warms TCP/TLS/HTTP2 connection on the preview session off the startup path so first hover is fast.
    public func preconnectPreviewSession() {
        condition.lock()
        let closedOrAborted = isClosed || isAborted
        let primaryURL = effectiveStreamURL ?? streamURL
        condition.unlock()
        guard !closedOrAborted else { return }
        let req = TurboStreamingSessionHub.makeRangeRequest(
            url: primaryURL,
            originHost: streamURL.host,
            headers: headers,
            startByte: 0,
            endByte: 0,
            timeout: 3.0
        )
        let task = Self.previewFetchSession.dataTask(with: req)
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }

    /// Streams up to `burstChunks` contiguous uncached chunks in one HTTP Range request and wakes
    /// immediately as soon as `chunkIndex` (first 512 KiB) lands, while trailing chunks keep streaming.
    public func fetchSingleChunkForPreview(
        chunkIndex: Int,
        burstChunks: Int = 4,
        timeout: TimeInterval = 4.5,
        isCancelled: @escaping @Sendable () -> Bool,
        registerCancel: (@escaping @Sendable () -> Void) -> Void
    ) -> Bool {
        guard chunkIndex >= 0, !isCancelled() else { return false }
        if store.hasChunk(chunkIndex) { return true }
        let meta = store.currentMeta()
        let totalSize = meta.totalSize
        let chunkSize = meta.chunkSize
        guard totalSize > 0, chunkSize > 0 else { return false }
        let totalChunks = Int((totalSize + Int64(chunkSize) - 1) / Int64(chunkSize))
        guard chunkIndex < totalChunks else { return false }

        let storeKey = ObjectIdentifier(store)
        let fetchStart = ProcessInfo.processInfo.systemUptime

        // Fast path: if an in-flight streaming burst already covers this chunk, await it with 0 extra RTT.
        if let existing = Self.previewStreamDelegate.findCoveringBurst(storeKey: storeKey, chunkIndex: chunkIndex) {
            let sem = DispatchSemaphore(value: 0)
            existing.lock.lock()
            let alreadyDone = existing.completedUpTo >= chunkIndex
            let alreadyDead = existing.failed || existing.finished
            if !alreadyDone && !alreadyDead {
                existing.waiters.append((targetChunk: chunkIndex, sem: sem))
            }
            existing.lock.unlock()
            if !alreadyDone && !alreadyDead {
                registerCancel { [weak existing] in
                    existing?.task?.cancel()
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + timeout)
            }
            if store.hasChunk(chunkIndex) {
                let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - fetchStart) * 1000.0).rounded())
                DonbyLogger.shared.log(
                    "[PreviewFetch] chunk=#\(chunkIndex) piggyback ok (\(elapsedMs)ms)",
                    level: .info,
                    subsystem: "TurboCache"
                )
                return true
            }
            if isCancelled() { return false }
        }

        let maxCount = max(1, min(burstChunks, totalChunks - chunkIndex))
        var count = 1
        while count < maxCount && !store.hasChunk(chunkIndex + count) {
            count += 1
        }
        let startByte = Int64(chunkIndex) * Int64(chunkSize)
        guard startByte < totalSize else { return false }
        let endByte = min(totalSize - 1, startByte + Int64(count) * Int64(chunkSize) - 1)

        condition.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let stalled = urgentWaitingChunk != nil && (now - urgentWaitStartUptime) > 2.0
        let closedOrAborted = isClosed || isAborted
        let in429 = now < last429BackoffUntil
        let blocked = closedOrAborted || stalled || in429
        let redirectedURL = effectiveStreamURL
        condition.unlock()
        if blocked {
            if !closedOrAborted {
                DonbyLogger.shared.log(
                    "[PreviewFetch] chunk=#\(chunkIndex)+\(count) skipped (stalled=\(stalled), in429=\(in429))",
                    level: .info,
                    subsystem: "TurboCache"
                )
            }
            return false
        }
        guard !isCancelled() else { return false }

        func performStreamingBurst(url: URL) -> (ok: Bool, status: Int, errMsg: String?) {
            let req = TurboStreamingSessionHub.makeRangeRequest(
                url: url,
                originHost: streamURL.host,
                headers: headers,
                startByte: startByte,
                endByte: endByte,
                timeout: timeout
            )
            let burst = PreviewBurstState(
                store: store,
                startChunk: chunkIndex,
                count: count,
                chunkSize: chunkSize,
                totalSize: totalSize
            )
            let sem = DispatchSemaphore(value: 0)
            burst.lock.lock()
            burst.waiters.append((targetChunk: chunkIndex, sem: sem))
            burst.lock.unlock()

            let task = Self.previewFetchSession.dataTask(with: req)
            task.priority = URLSessionTask.highPriority
            Self.previewStreamDelegate.register(burst, task: task, storeKey: storeKey)
            registerCancel {
                task.cancel()
                sem.signal()
            }
            if isCancelled() {
                task.cancel()
                return (false, 0, "cancelled")
            }
            task.resume()
            _ = sem.wait(timeout: .now() + timeout)
            if isCancelled() {
                task.cancel()
                return (false, 0, "cancelled")
            }
            burst.lock.lock()
            let st = burst.status
            let err = burst.errMsg
            let ok = burst.completedUpTo >= chunkIndex || store.hasChunk(chunkIndex)
            burst.lock.unlock()
            if !ok {
                task.cancel()
            }
            return (ok, st, err)
        }

        let primaryURL = redirectedURL ?? streamURL
        var result = performStreamingBurst(url: primaryURL)
        if !result.ok,
           !isCancelled(),
           redirectedURL != nil,
           primaryURL != streamURL,
           (result.status == 403 || result.status == 404 || result.status == 410) {
            result = performStreamingBurst(url: streamURL)
        }

        guard !isCancelled(), result.ok, store.hasChunk(chunkIndex) else {
            if !isCancelled() {
                DonbyLogger.shared.log(
                    "[PreviewFetch] chunk=#\(chunkIndex)+\(count) failed (status=\(result.status), err=\(result.errMsg ?? "timeout"))",
                    level: .warning,
                    subsystem: "TurboCache"
                )
            }
            return false
        }
        let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - fetchStart) * 1000.0).rounded())
        DonbyLogger.shared.log(
            "[PreviewFetch] chunk=#\(chunkIndex)+\(count) first-chunk ok (\(elapsedMs)ms)",
            level: .info,
            subsystem: "TurboCache"
        )
        return true
    }
}
