import Combine
import CryptoKit
import Foundation

/// Immutable metadata identifying a downloadable AI Super Frame (RIFE) model weight artifact.
public struct RIFEModelDescriptor: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let fileName: String
    public let downloadURL: URL
    public let expectedBytes: Int64
    public let expectedSHA256: String

    public init(
        id: String,
        displayName: String,
        fileName: String,
        downloadURL: URL,
        expectedBytes: Int64,
        expectedSHA256: String
    ) {
        self.id = id
        self.displayName = displayName
        self.fileName = fileName
        self.downloadURL = downloadURL
        self.expectedBytes = expectedBytes
        self.expectedSHA256 = expectedSHA256
    }

    public static let rifeV426 = RIFEModelDescriptor(
        id: "rife-v4.26",
        displayName: "RIFE v4.26",
        fileName: "rife_v4.26.safetensors",
        downloadURL: URL(string: "https://huggingface.co/Comfy-Org/frame_interpolation/resolve/main/frame_interpolation/rife_v4.26.safetensors")!,
        expectedBytes: 22_674_688,
        expectedSHA256: "151874592c877740e5db11522f4514df569eeafb0a0fcb2696f16e9e8d317c94"
    )
}

/// Lifecycle state of the on-disk AI Super Frame (RIFE) model weights.
public enum RIFEModelDownloadState: Sendable, Equatable {
    case notDownloaded
    case downloading(progress: Double, bytesReceived: Int64, totalBytes: Int64)
    case verifying
    case ready(modelURL: URL)
    case failed(message: String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isDownloading: Bool {
        switch self {
        case .downloading, .verifying:
            return true
        case .notDownloaded, .ready, .failed:
            return false
        }
    }

    public var progressPercent: Int {
        switch self {
        case .downloading(let progress, _, _):
            guard progress.isFinite else { return 0 }
            let clamped = min(max(progress, 0.0), 1.0)
            return Int((clamped * 100.0).rounded())
        case .verifying, .ready:
            return 100
        case .notDownloaded, .failed:
            return 0
        }
    }

    public var readyModelURL: URL? {
        if case .ready(let url) = self { return url }
        return nil
    }
}

/// Manages on-demand downloading, streaming SHA-256 verification, atomic installation,
/// cancellation, and removal of RIFE AI Super Frame weights under `DONBY_HOME`.
public final class RIFEModelManager: ObservableObject, @unchecked Sendable {
    public static let shared = RIFEModelManager()

    @Published public private(set) var state: RIFEModelDownloadState

    public let descriptor: RIFEModelDescriptor
    public let storageDirectory: URL

    public var localModelURL: URL {
        storageDirectory.appendingPathComponent(descriptor.fileName, isDirectory: false)
    }

    private var partFileURL: URL {
        storageDirectory.appendingPathComponent("\(descriptor.fileName).part", isDirectory: false)
    }

    public var isModelInstalledOnDisk: Bool {
        Self.verifyInstalledFile(at: localModelURL, expectedBytes: descriptor.expectedBytes)
    }

    private let lock = NSLock()
    private let verificationQueue = DispatchQueue(
        label: "com.don.Donby.RIFEModelManager.verify",
        qos: .utility
    )
    private let delegateProxy: DownloadDelegateProxy
    private let urlSession: URLSession

    private var currentState: RIFEModelDownloadState
    /// Incremented whenever a download lifecycle starts, is cancelled, deleted, or refreshed.
    private var lifecycleEpoch: UInt64 = 0
    /// Strictly increasing sequence number for state publications within and across epochs.
    private var publishSequence: UInt64 = 0
    /// Highest sequence number actually applied to `@Published var state`.
    private var lastAppliedSequence: UInt64 = 0
    private var activeTask: URLSessionDownloadTask?
    private var lastProgressEmitTime: CFAbsoluteTime = 0
    private var lastProgressEmitPercent: Int = -1

    public init(
        descriptor: RIFEModelDescriptor = .rifeV426,
        storageDirectory: URL? = nil,
        urlSessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.descriptor = descriptor
        let resolvedDir = storageDirectory
            ?? DonbyStoragePaths.applicationSupportDirectoryURL
                .appendingPathComponent("Donby/Models/SuperFrame", isDirectory: true)
        self.storageDirectory = resolvedDir

        let modelURL = resolvedDir.appendingPathComponent(descriptor.fileName, isDirectory: false)
        let initialState: RIFEModelDownloadState = Self.verifyInstalledFile(
            at: modelURL,
            expectedBytes: descriptor.expectedBytes
        ) ? .ready(modelURL: modelURL) : .notDownloaded
        self.currentState = initialState
        self._state = Published(initialValue: initialState)

        let proxy = DownloadDelegateProxy()
        self.delegateProxy = proxy

        let config: URLSessionConfiguration
        if let provided = urlSessionConfiguration {
            config = provided
        } else {
            let defaultConfig = URLSessionConfiguration.default
            defaultConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
            defaultConfig.timeoutIntervalForRequest = 30
            defaultConfig.timeoutIntervalForResource = 600
            config = defaultConfig
        }

        let delegateQueue = OperationQueue()
        delegateQueue.name = "com.don.Donby.RIFEModelManager.delegate"
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.qualityOfService = .utility

        self.urlSession = URLSession(configuration: config, delegate: proxy, delegateQueue: delegateQueue)
        proxy.owner = self

        refreshStateFromDisk()
    }

    deinit {
        delegateProxy.owner = nil
        urlSession.invalidateAndCancel()
    }

    /// Re-checks disk presence without disturbing an in-flight download or verification.
    public func refreshStateFromDisk() {
        let transition: (RIFEModelDownloadState, UInt64, UInt64)? = withLock {
            guard !currentState.isDownloading else { return nil }
            let diskState = currentDiskStateLocked()
            if diskState == currentState { return nil }
            lifecycleEpoch &+= 1
            publishSequence &+= 1
            currentState = diskState
            return (diskState, lifecycleEpoch, publishSequence)
        }
        if let (newState, epoch, seq) = transition {
            publishState(newState, epoch: epoch, sequence: seq, isProgressUpdate: false)
        }
    }

    /// Starts downloading model weights if not already installed or actively downloading.
    public func startDownloadIfNeeded() {
        var taskToResume: URLSessionDownloadTask?
        var publishPayload: (RIFEModelDownloadState, UInt64, UInt64)?

        withLock {
            if currentState.isDownloading {
                return
            }
            if Self.verifyInstalledFile(at: localModelURL, expectedBytes: descriptor.expectedBytes) {
                let readyState = RIFEModelDownloadState.ready(modelURL: localModelURL)
                if currentState != readyState {
                    lifecycleEpoch &+= 1
                    publishSequence &+= 1
                    currentState = readyState
                    publishPayload = (readyState, lifecycleEpoch, publishSequence)
                }
                return
            }

            try? FileManager.default.createDirectory(
                at: storageDirectory,
                withIntermediateDirectories: true
            )
            try? FileManager.default.removeItem(at: partFileURL)

            lifecycleEpoch &+= 1
            publishSequence &+= 1
            lastProgressEmitTime = 0
            lastProgressEmitPercent = -1

            let initialTotal = max(descriptor.expectedBytes, 0)
            let downloadingState = RIFEModelDownloadState.downloading(
                progress: 0.0,
                bytesReceived: 0,
                totalBytes: initialTotal
            )
            currentState = downloadingState
            publishPayload = (downloadingState, lifecycleEpoch, publishSequence)

            var request = URLRequest(url: descriptor.downloadURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let task = urlSession.downloadTask(with: request)
            activeTask = task
            taskToResume = task
        }

        if let (newState, epoch, seq) = publishPayload {
            publishState(newState, epoch: epoch, sequence: seq, isProgressUpdate: false)
        }
        taskToResume?.resume()
    }

    /// Cancels any active download/verification, deletes partial files, and restores disk state.
    public func cancelDownload() {
        let result: (URLSessionDownloadTask?, RIFEModelDownloadState, UInt64, UInt64) = withLock {
            let task = activeTask
            activeTask = nil
            lifecycleEpoch &+= 1
            publishSequence &+= 1
            try? FileManager.default.removeItem(at: partFileURL)
            let diskState = currentDiskStateLocked()
            currentState = diskState
            return (task, diskState, lifecycleEpoch, publishSequence)
        }
        result.0?.cancel()
        publishState(result.1, epoch: result.2, sequence: result.3, isProgressUpdate: false)
    }

    /// Cancels any active transfer and deletes both installed weights and partial files.
    public func deleteModel() throws {
        var taskToCancel: URLSessionDownloadTask?
        var epoch: UInt64 = 0
        var seq: UInt64 = 0

        try withLock {
            taskToCancel = activeTask
            activeTask = nil
            lifecycleEpoch &+= 1
            publishSequence &+= 1
            epoch = lifecycleEpoch
            seq = publishSequence

            let fm = FileManager.default
            try? fm.removeItem(at: partFileURL)
            if fm.fileExists(atPath: localModelURL.path) {
                try fm.removeItem(at: localModelURL)
            }
            currentState = .notDownloaded
        }

        taskToCancel?.cancel()
        publishState(.notDownloaded, epoch: epoch, sequence: seq, isProgressUpdate: false)
    }

    /// Computes lowercase hex SHA-256 of a file using streaming 256 KiB reads.
    public static func computeSHA256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 256 * 1024
        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: chunkSize)
            }
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Delegate Handlers

    fileprivate func handleProgress(
        task: URLSessionDownloadTask,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let payload: (RIFEModelDownloadState, UInt64, UInt64)? = withLock {
            guard activeTask === task else { return nil }
            guard case .downloading = currentState else { return nil }

            let resolvedTotal = max(totalBytesExpectedToWrite, descriptor.expectedBytes)
            let progress: Double
            if resolvedTotal > 0 {
                progress = min(max(Double(totalBytesWritten) / Double(resolvedTotal), 0.0), 1.0)
            } else {
                progress = 0.0
            }
            let percent = Int((progress * 100.0).rounded())

            let percentChanged = lastProgressEmitPercent < 0 || abs(percent - lastProgressEmitPercent) >= 1
            let timeElapsed = (now - lastProgressEmitTime) >= 0.15
            let completed = resolvedTotal > 0 && totalBytesWritten >= resolvedTotal
            guard percentChanged || timeElapsed || completed else { return nil }

            lastProgressEmitTime = now
            lastProgressEmitPercent = percent

            let updated = RIFEModelDownloadState.downloading(
                progress: progress,
                bytesReceived: max(totalBytesWritten, 0),
                totalBytes: max(resolvedTotal, 0)
            )
            publishSequence &+= 1
            currentState = updated
            return (updated, lifecycleEpoch, publishSequence)
        }

        if let (newState, epoch, seq) = payload {
            publishState(newState, epoch: epoch, sequence: seq, isProgressUpdate: true)
        }
    }

    fileprivate func handleDownloadFinished(task: URLSessionDownloadTask, location: URL) {
        let isActive: Bool = withLock { activeTask === task }
        guard isActive else { return }

        if let httpResponse = task.response as? HTTPURLResponse {
            if !(200...299).contains(httpResponse.statusCode) {
                failActiveTask(task, message: "HTTP \(httpResponse.statusCode)")
                return
            }
            let mimeType = httpResponse.mimeType?.lowercased() ?? ""
            let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if mimeType.contains("html") || contentType.contains("text/html") {
                failActiveTask(task, message: "Unexpected HTML response")
                return
            }
        }

        do {
            let fm = FileManager.default
            try fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            try? fm.removeItem(at: partFileURL)
            try fm.moveItem(at: location, to: partFileURL)
        } catch {
            try? FileManager.default.removeItem(at: partFileURL)
            failActiveTask(task, message: error.localizedDescription)
            return
        }

        if Self.looksLikeHTMLDocument(fileURL: partFileURL) {
            try? FileManager.default.removeItem(at: partFileURL)
            failActiveTask(task, message: "Downloaded file is HTML instead of model weights")
            return
        }

        let actualSize = Self.fileSizeBytes(at: partFileURL) ?? -1
        if descriptor.expectedBytes > 0 && actualSize != descriptor.expectedBytes {
            try? FileManager.default.removeItem(at: partFileURL)
            failActiveTask(
                task,
                message: "Size mismatch: expected \(descriptor.expectedBytes) bytes, got \(actualSize) bytes"
            )
            return
        }

        let verifyTransition: (UInt64, UInt64)? = withLock {
            guard activeTask === task else {
                try? FileManager.default.removeItem(at: partFileURL)
                return nil
            }
            activeTask = nil
            publishSequence &+= 1
            currentState = .verifying
            return (lifecycleEpoch, publishSequence)
        }

        guard let (verifyEpoch, verifySeq) = verifyTransition else { return }
        publishState(.verifying, epoch: verifyEpoch, sequence: verifySeq, isProgressUpdate: false)

        let expectedSHA256 = descriptor.expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let partURL = partFileURL
        let destinationURL = localModelURL

        verificationQueue.async { [weak self] in
            guard let self else { return }
            guard self.isEpochCurrent(verifyEpoch) else {
                try? FileManager.default.removeItem(at: partURL)
                return
            }

            do {
                let actualSHA256 = try Self.computeSHA256Hex(fileURL: partURL)
                guard self.isEpochCurrent(verifyEpoch) else {
                    try? FileManager.default.removeItem(at: partURL)
                    return
                }

                if !expectedSHA256.isEmpty && actualSHA256.lowercased() != expectedSHA256 {
                    try? FileManager.default.removeItem(at: partURL)
                    self.transitionVerificationFailure(
                        expectedEpoch: verifyEpoch,
                        message: "SHA-256 verification failed"
                    )
                    return
                }

                let readyPayload: (RIFEModelDownloadState, UInt64, UInt64)? = try self.withLock {
                    guard self.lifecycleEpoch == verifyEpoch else {
                        try? FileManager.default.removeItem(at: partURL)
                        return nil
                    }
                    let fm = FileManager.default
                    if fm.fileExists(atPath: destinationURL.path) {
                        _ = try fm.replaceItemAt(destinationURL, withItemAt: partURL)
                    } else {
                        try fm.moveItem(at: partURL, to: destinationURL)
                    }
                    try? fm.removeItem(at: partURL)
                    self.publishSequence &+= 1
                    let readyState = RIFEModelDownloadState.ready(modelURL: destinationURL)
                    self.currentState = readyState
                    return (readyState, verifyEpoch, self.publishSequence)
                }

                if let (readyState, readyEpoch, readySeq) = readyPayload {
                    self.publishState(readyState, epoch: readyEpoch, sequence: readySeq, isProgressUpdate: false)
                }
            } catch {
                try? FileManager.default.removeItem(at: partURL)
                self.transitionVerificationFailure(
                    expectedEpoch: verifyEpoch,
                    message: error.localizedDescription
                )
            }
        }
    }

    fileprivate func handleTaskCompleted(task: URLSessionTask, error: Error?) {
        guard let error else { return }

        let nsError = error as NSError
        let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled

        let payload: (RIFEModelDownloadState, UInt64, UInt64)? = withLock {
            guard activeTask === task else { return nil }
            activeTask = nil
            lifecycleEpoch &+= 1
            publishSequence &+= 1
            try? FileManager.default.removeItem(at: partFileURL)

            if isCancelled {
                let diskState = currentDiskStateLocked()
                currentState = diskState
                return (diskState, lifecycleEpoch, publishSequence)
            }

            let failedState = RIFEModelDownloadState.failed(message: error.localizedDescription)
            currentState = failedState
            return (failedState, lifecycleEpoch, publishSequence)
        }

        if let (newState, epoch, seq) = payload {
            publishState(newState, epoch: epoch, sequence: seq, isProgressUpdate: false)
        }
    }

    // MARK: - Internal Helpers

    private func failActiveTask(_ task: URLSessionDownloadTask, message: String) {
        let payload: (RIFEModelDownloadState, UInt64, UInt64)? = withLock {
            guard activeTask === task else { return nil }
            activeTask = nil
            publishSequence &+= 1
            try? FileManager.default.removeItem(at: partFileURL)
            let failedState = RIFEModelDownloadState.failed(message: message)
            currentState = failedState
            return (failedState, lifecycleEpoch, publishSequence)
        }
        if let (failedState, epoch, seq) = payload {
            publishState(failedState, epoch: epoch, sequence: seq, isProgressUpdate: false)
        }
    }

    private func transitionVerificationFailure(expectedEpoch: UInt64, message: String) {
        let payload: (RIFEModelDownloadState, UInt64, UInt64)? = withLock {
            guard lifecycleEpoch == expectedEpoch else { return nil }
            publishSequence &+= 1
            let failedState = RIFEModelDownloadState.failed(message: message)
            currentState = failedState
            return (failedState, expectedEpoch, publishSequence)
        }
        if let (failedState, epoch, seq) = payload {
            publishState(failedState, epoch: epoch, sequence: seq, isProgressUpdate: false)
        }
    }

    private func isEpochCurrent(_ epoch: UInt64) -> Bool {
        withLock { lifecycleEpoch == epoch }
    }

    private func currentDiskStateLocked() -> RIFEModelDownloadState {
        Self.verifyInstalledFile(at: localModelURL, expectedBytes: descriptor.expectedBytes)
            ? .ready(modelURL: localModelURL)
            : .notDownloaded
    }

    private func publishState(
        _ newState: RIFEModelDownloadState,
        epoch: UInt64,
        sequence: UInt64,
        isProgressUpdate: Bool
    ) {
        let apply = { [weak self] in
            guard let self else { return }
            let shouldApply: Bool = self.withLock {
                guard self.lifecycleEpoch == epoch else { return false }
                guard sequence > self.lastAppliedSequence else { return false }
                if isProgressUpdate {
                    guard case .downloading = self.currentState else { return false }
                }
                self.lastAppliedSequence = sequence
                return true
            }
            if shouldApply {
                self.state = newState
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private static func fileSizeBytes(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber else {
            return nil
        }
        return number.int64Value
    }

    private static func verifyInstalledFile(at url: URL, expectedBytes: Int64) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        if expectedBytes > 0 {
            guard let size = fileSizeBytes(at: url) else { return false }
            return size == expectedBytes
        }
        return true
    }

    private static func looksLikeHTMLDocument(fileURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 64), !head.isEmpty,
              let prefix = String(data: head, encoding: .utf8) else {
            return false
        }
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("<!doctype html") || trimmed.hasPrefix("<html")
    }
}

private final class DownloadDelegateProxy: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    weak var owner: RIFEModelManager?

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        owner?.handleProgress(
            task: downloadTask,
            totalBytesWritten: totalBytesWritten,
            totalBytesExpectedToWrite: totalBytesExpectedToWrite
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        owner?.handleDownloadFinished(task: downloadTask, location: location)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        owner?.handleTaskCompleted(task: task, error: error)
    }
}
