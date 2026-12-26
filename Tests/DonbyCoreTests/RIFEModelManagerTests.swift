import Combine
import CryptoKit
import Foundation
import Testing
@testable import DonbyCore

private struct MockResponsePlan: @unchecked Sendable {
    let statusCode: Int
    let headers: [String: String]
    let chunks: [Data]
    let pauseAfterFirstChunk: DispatchSemaphore?
    let firstChunkSentSignal: DispatchSemaphore?
    let transportError: Error?
}

private final class MockRIFEURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var plans: [URL: MockResponsePlan] = [:]

    private let cancelLock = NSLock()
    private var cancelled = false

    static func register(url: URL, plan: MockResponsePlan) {
        lock.lock()
        plans[url] = plan
        lock.unlock()
    }

    static func unregister(url: URL) {
        lock.lock()
        plans.removeValue(forKey: url)
        lock.unlock()
    }

    private static func plan(for url: URL) -> MockResponsePlan? {
        lock.lock()
        defer { lock.unlock() }
        return plans[url]
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        return plan(for: url) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let plan = Self.plan(for: url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            if let error = plan.transportError {
                self.client?.urlProtocol(self, didFailWithError: error)
                return
            }

            let response = HTTPURLResponse(
                url: url,
                statusCode: plan.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: plan.headers
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

            for (index, chunk) in plan.chunks.enumerated() {
                if self.isCancelled() {
                    return
                }
                self.client?.urlProtocol(self, didLoad: chunk)
                if index == 0 {
                    plan.firstChunkSentSignal?.signal()
                    if let gate = plan.pauseAfterFirstChunk {
                        _ = gate.wait(timeout: .now() + 5.0)
                    }
                }
            }

            if self.isCancelled() {
                return
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        cancelLock.lock()
        cancelled = true
        cancelLock.unlock()
        if let url = request.url, let plan = Self.plan(for: url) {
            plan.pauseAfterFirstChunk?.signal()
        }
    }

    private func isCancelled() -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelled
    }
}

private func makeMockSessionConfig() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockRIFEURLProtocol.self]
    return config
}

private func sha256Hex(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func waitUntil(
    timeoutSeconds: TimeInterval = 5.0,
    condition: @MainActor @escaping () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return await condition()
}

@Suite("RIFEModelManager Tests", .serialized)
struct RIFEModelManagerTests {
    @Test func descriptorConstantsAndDownloadStateHelpers() {
        let desc = RIFEModelDescriptor.rifeV426
        #expect(desc.id == "rife-v4.26")
        #expect(desc.displayName == "RIFE v4.26")
        #expect(desc.fileName == "rife_v4.26.safetensors")
        #expect(desc.expectedBytes == 22_674_688)
        #expect(desc.expectedSHA256 == "151874592c877740e5db11522f4514df569eeafb0a0fcb2696f16e9e8d317c94")

        let sampleURL = URL(fileURLWithPath: "/tmp/model.safetensors")
        #expect(!RIFEModelDownloadState.notDownloaded.isReady)
        #expect(!RIFEModelDownloadState.notDownloaded.isDownloading)
        #expect(RIFEModelDownloadState.notDownloaded.progressPercent == 0)
        #expect(RIFEModelDownloadState.notDownloaded.readyModelURL == nil)

        let dl = RIFEModelDownloadState.downloading(progress: 0.426, bytesReceived: 426, totalBytes: 1000)
        #expect(!dl.isReady)
        #expect(dl.isDownloading)
        #expect(dl.progressPercent == 43)
        #expect(dl.readyModelURL == nil)

        let clampedHigh = RIFEModelDownloadState.downloading(progress: 1.5, bytesReceived: 1500, totalBytes: 1000)
        #expect(clampedHigh.progressPercent == 100)
        let clampedLow = RIFEModelDownloadState.downloading(progress: -0.2, bytesReceived: 0, totalBytes: 1000)
        #expect(clampedLow.progressPercent == 0)

        #expect(!RIFEModelDownloadState.verifying.isReady)
        #expect(RIFEModelDownloadState.verifying.isDownloading)
        #expect(RIFEModelDownloadState.verifying.progressPercent == 100)

        let ready = RIFEModelDownloadState.ready(modelURL: sampleURL)
        #expect(ready.isReady)
        #expect(!ready.isDownloading)
        #expect(ready.progressPercent == 100)
        #expect(ready.readyModelURL == sampleURL)

        let failed = RIFEModelDownloadState.failed(message: "boom")
        #expect(!failed.isReady)
        #expect(!failed.isDownloading)
        #expect(failed.progressPercent == 0)
        #expect(failed.readyModelURL == nil)
    }

    @Test func streamingSHA256MatchesCryptoKitAcrossMultipleChunks() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-rife-sha-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Exceeds one 256 KiB chunk to exercise multi-iteration streaming reads.
        var payload = Data(count: 600 * 1024 + 17)
        for i in 0..<payload.count {
            payload[i] = UInt8((i &* 31 &+ 7) & 0xFF)
        }
        let fileURL = dir.appendingPathComponent("weights.safetensors")
        try payload.write(to: fileURL)

        let computed = try RIFEModelManager.computeSHA256Hex(fileURL: fileURL)
        #expect(computed == sha256Hex(of: payload))
    }

    @Test @MainActor func initialStateReflectsDiskPresenceAndExpectedSize() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-rife-init-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data(repeating: 0xAB, count: 4096)
        let desc = RIFEModelDescriptor(
            id: "test-rife",
            displayName: "Test RIFE",
            fileName: "test_rife.safetensors",
            downloadURL: URL(string: "https://mock.donby.test/init/\(UUID().uuidString)")!,
            expectedBytes: Int64(payload.count),
            expectedSHA256: sha256Hex(of: payload)
        )

        // Empty directory -> .notDownloaded
        let managerEmpty = RIFEModelManager(
            descriptor: desc,
            storageDirectory: dir,
            urlSessionConfiguration: makeMockSessionConfig()
        )
        #expect(managerEmpty.state == .notDownloaded)
        #expect(!managerEmpty.isModelInstalledOnDisk)

        // Truncated file -> still .notDownloaded
        try Data(repeating: 0xAB, count: 100).write(to: managerEmpty.localModelURL)
        managerEmpty.refreshStateFromDisk()
        #expect(managerEmpty.state == .notDownloaded)
        #expect(!managerEmpty.isModelInstalledOnDisk)

        // Pre-populated valid file -> .ready(modelURL:) immediately on init
        try payload.write(to: managerEmpty.localModelURL)
        let managerReady = RIFEModelManager(
            descriptor: desc,
            storageDirectory: dir,
            urlSessionConfiguration: makeMockSessionConfig()
        )
        #expect(managerReady.isModelInstalledOnDisk)
        #expect(managerReady.state == .ready(modelURL: managerReady.localModelURL))
    }

    @Test @MainActor func successfulDownloadPublishesProgressVerifiesAndInstallsAtomically() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-rife-ok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chunk1 = Data(repeating: 0x11, count: 32 * 1024)
        let chunk2 = Data(repeating: 0x22, count: 32 * 1024)
        let chunk3 = Data(repeating: 0x33, count: 32 * 1024)
        let fullPayload = chunk1 + chunk2 + chunk3
        let url = URL(string: "https://mock.donby.test/ok/\(UUID().uuidString)")!

        MockRIFEURLProtocol.register(
            url: url,
            plan: MockResponsePlan(
                statusCode: 200,
                headers: [
                    "Content-Type": "application/octet-stream",
                    "Content-Length": "\(fullPayload.count)"
                ],
                chunks: [chunk1, chunk2, chunk3],
                pauseAfterFirstChunk: nil,
                firstChunkSentSignal: nil,
                transportError: nil
            )
        )
        defer { MockRIFEURLProtocol.unregister(url: url) }

        let desc = RIFEModelDescriptor(
            id: "test-ok",
            displayName: "Test OK",
            fileName: "ok_rife.safetensors",
            downloadURL: url,
            expectedBytes: Int64(fullPayload.count),
            expectedSHA256: sha256Hex(of: fullPayload)
        )
        let manager = RIFEModelManager(
            descriptor: desc,
            storageDirectory: dir,
            urlSessionConfiguration: makeMockSessionConfig()
        )

        var observedStates: [RIFEModelDownloadState] = []
        let cancellable = manager.$state.sink { observedStates.append($0) }
        defer { cancellable.cancel() }

        manager.startDownloadIfNeeded()
        // Calling a second time while active must be an idempotent no-op.
        manager.startDownloadIfNeeded()

        let finished = await waitUntil { manager.state.isReady }
        #expect(finished)
        #expect(manager.state == .ready(modelURL: manager.localModelURL))
        #expect(manager.isModelInstalledOnDisk)

        let installedData = try Data(contentsOf: manager.localModelURL)
        #expect(installedData == fullPayload)

        let partURL = dir.appendingPathComponent("\(desc.fileName).part")
        #expect(!FileManager.default.fileExists(atPath: partURL.path))

        let sawDownloading = observedStates.contains {
            if case .downloading = $0 { return true }
            return false
        }
        let sawVerifying = observedStates.contains(.verifying)
        #expect(sawDownloading)
        #expect(sawVerifying)
    }

    @Test @MainActor func corruptSHA256RejectsCleansPartAndTransitionsToFailed() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-rife-sha-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data(repeating: 0x5A, count: 16 * 1024)
        let url = URL(string: "https://mock.donby.test/corrupt/\(UUID().uuidString)")!

        MockRIFEURLProtocol.register(
            url: url,
            plan: MockResponsePlan(
                statusCode: 200,
                headers: [
                    "Content-Type": "application/octet-stream",
                    "Content-Length": "\(payload.count)"
                ],
                chunks: [payload],
                pauseAfterFirstChunk: nil,
                firstChunkSentSignal: nil,
                transportError: nil
            )
        )
        defer { MockRIFEURLProtocol.unregister(url: url) }

        let desc = RIFEModelDescriptor(
            id: "test-corrupt",
            displayName: "Test Corrupt",
            fileName: "corrupt_rife.safetensors",
            downloadURL: url,
            expectedBytes: Int64(payload.count),
            expectedSHA256: String(repeating: "0", count: 64)
        )
        let manager = RIFEModelManager(
            descriptor: desc,
            storageDirectory: dir,
            urlSessionConfiguration: makeMockSessionConfig()
        )

        manager.startDownloadIfNeeded()

        let failed = await waitUntil {
            if case .failed = manager.state { return true }
            return false
        }
        #expect(failed)
        #expect(!manager.isModelInstalledOnDisk)
        #expect(!FileManager.default.fileExists(atPath: manager.localModelURL.path))
        let partURL = dir.appendingPathComponent("\(desc.fileName).part")
        #expect(!FileManager.default.fileExists(atPath: partURL.path))
    }

    @Test @MainActor func non200HTTPErrorFailsAndCleansPart() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-rife-http-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = URL(string: "https://mock.donby.test/404/\(UUID().uuidString)")!
        let errorBody = Data("Not Found".utf8)

        MockRIFEURLProtocol.register(
            url: url,
            plan: MockResponsePlan(
                statusCode: 404,
                headers: ["Content-Type": "text/plain"],
                chunks: [errorBody],
                pauseAfterFirstChunk: nil,
                firstChunkSentSignal: nil,
                transportError: nil
            )
        )
        defer { MockRIFEURLProtocol.unregister(url: url) }

        let desc = RIFEModelDescriptor(
            id: "test-404",
            displayName: "Test 404",
            fileName: "err_rife.safetensors",
            downloadURL: url,
            expectedBytes: 1024,
            expectedSHA256: ""
        )
        let manager = RIFEModelManager(
            descriptor: desc,
            storageDirectory: dir,
            urlSessionConfiguration: makeMockSessionConfig()
        )

        manager.startDownloadIfNeeded()

        let failed = await waitUntil {
            if case .failed = manager.state { return true }
            return false
        }
        #expect(failed)
        if case .failed(let msg) = manager.state {
            #expect(msg.contains("404"))
        }
        #expect(!FileManager.default.fileExists(atPath: manager.localModelURL.path))
        let partURL = dir.appendingPathComponent("\(desc.fileName).part")
        #expect(!FileManager.default.fileExists(atPath: partURL.path))
    }

    @Test @MainActor func htmlResponseWith200StatusIsRejected() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-rife-html-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let html = Data("<!DOCTYPE html><html><body>Error Page</body></html>".utf8)
        let url = URL(string: "https://mock.donby.test/html/\(UUID().uuidString)")!

        MockRIFEURLProtocol.register(
            url: url,
            plan: MockResponsePlan(
                statusCode: 200,
                headers: ["Content-Type": "text/html; charset=utf-8"],
                chunks: [html],
                pauseAfterFirstChunk: nil,
                firstChunkSentSignal: nil,
                transportError: nil
            )
        )
        defer { MockRIFEURLProtocol.unregister(url: url) }

        let desc = RIFEModelDescriptor(
            id: "test-html",
            displayName: "Test HTML",
            fileName: "html_rife.safetensors",
            downloadURL: url,
            expectedBytes: Int64(html.count),
            expectedSHA256: sha256Hex(of: html)
        )
        let manager = RIFEModelManager(
            descriptor: desc,
            storageDirectory: dir,
            urlSessionConfiguration: makeMockSessionConfig()
        )

        manager.startDownloadIfNeeded()

        let failed = await waitUntil {
            if case .failed = manager.state { return true }
            return false
        }
        #expect(failed)
        #expect(!FileManager.default.fileExists(atPath: manager.localModelURL.path))
    }

    @Test @MainActor func cancelDownloadMidTransferRestoresNotDownloadedWithoutFlashingFailed() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-rife-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chunk1 = Data(repeating: 0x01, count: 16 * 1024)
        let chunk2 = Data(repeating: 0x02, count: 16 * 1024)
        let total = chunk1.count + chunk2.count
        let url = URL(string: "https://mock.donby.test/cancel/\(UUID().uuidString)")!

        let pauseGate = DispatchSemaphore(value: 0)
        let firstChunkSent = DispatchSemaphore(value: 0)

        MockRIFEURLProtocol.register(
            url: url,
            plan: MockResponsePlan(
                statusCode: 200,
                headers: [
                    "Content-Type": "application/octet-stream",
                    "Content-Length": "\(total)"
                ],
                chunks: [chunk1, chunk2],
                pauseAfterFirstChunk: pauseGate,
                firstChunkSentSignal: firstChunkSent,
                transportError: nil
            )
        )
        defer {
            pauseGate.signal()
            MockRIFEURLProtocol.unregister(url: url)
        }

        let desc = RIFEModelDescriptor(
            id: "test-cancel",
            displayName: "Test Cancel",
            fileName: "cancel_rife.safetensors",
            downloadURL: url,
            expectedBytes: Int64(total),
            expectedSHA256: sha256Hex(of: chunk1 + chunk2)
        )
        let manager = RIFEModelManager(
            descriptor: desc,
            storageDirectory: dir,
            urlSessionConfiguration: makeMockSessionConfig()
        )

        var sawFailed = false
        let cancellable = manager.$state.sink { st in
            if case .failed = st {
                sawFailed = true
            }
        }
        defer { cancellable.cancel() }

        manager.startDownloadIfNeeded()

        // Wait for first chunk to arrive and progress to be observed.
        let gotDownloading = await waitUntil {
            if case .downloading(_, let received, _) = manager.state {
                return received > 0
            }
            return false
        }
        #expect(gotDownloading)

        // refreshStateFromDisk during active download must not reset state.
        manager.refreshStateFromDisk()
        #expect(manager.state.isDownloading)

        manager.cancelDownload()
        #expect(manager.state == .notDownloaded)

        // Allow URLSession cancellation callback to fire and verify it never flashes .failed.
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(manager.state == .notDownloaded)
        #expect(!sawFailed)
        #expect(!FileManager.default.fileExists(atPath: manager.localModelURL.path))
        let partURL = dir.appendingPathComponent("\(desc.fileName).part")
        #expect(!FileManager.default.fileExists(atPath: partURL.path))
    }

    @Test @MainActor func deleteModelRemovesInstalledWeightsAndResetsState() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-rife-delete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data(repeating: 0xCC, count: 2048)
        let desc = RIFEModelDescriptor(
            id: "test-delete",
            displayName: "Test Delete",
            fileName: "delete_rife.safetensors",
            downloadURL: URL(string: "https://mock.donby.test/delete/\(UUID().uuidString)")!,
            expectedBytes: Int64(payload.count),
            expectedSHA256: sha256Hex(of: payload)
        )
        let modelURL = dir.appendingPathComponent(desc.fileName)
        let partURL = dir.appendingPathComponent("\(desc.fileName).part")
        try payload.write(to: modelURL)
        try Data(repeating: 0xDD, count: 16).write(to: partURL)

        let manager = RIFEModelManager(
            descriptor: desc,
            storageDirectory: dir,
            urlSessionConfiguration: makeMockSessionConfig()
        )
        #expect(manager.state == .ready(modelURL: modelURL))
        #expect(manager.isModelInstalledOnDisk)

        try manager.deleteModel()
        #expect(manager.state == .notDownloaded)
        #expect(!manager.isModelInstalledOnDisk)
        #expect(!FileManager.default.fileExists(atPath: modelURL.path))
        #expect(!FileManager.default.fileExists(atPath: partURL.path))
    }
}
