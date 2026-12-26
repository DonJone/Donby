import Foundation
import Network
import DonbyCore
import DonbyKernelC

// MARK: - Public Media Source & Endpoint Types

public enum CastMediaSource: @unchecked Sendable {
    case localFile(URL)
    case turboStream(handle: TurboStreamByteHandle, totalSize: Int64?)
    case remotePassthrough(url: URL, headers: [String: String])
}

public struct CastServedEndpoints: Sendable {
    public let mediaURL: URL; public let subtitleVTTURL: URL?; public let subtitleSRTURL: URL?
    public let routeDecision: CastRouteDecision; public let probedDuration: Double; public let probedAudioNeedsTranscode: Bool
    public init(mediaURL: URL, subtitleVTTURL: URL?, subtitleSRTURL: URL?, routeDecision: CastRouteDecision, probedDuration: Double, probedAudioNeedsTranscode: Bool) {
        self.mediaURL = mediaURL; self.subtitleVTTURL = subtitleVTTURL; self.subtitleSRTURL = subtitleSRTURL
        self.routeDecision = routeDecision; self.probedDuration = probedDuration; self.probedAudioNeedsTranscode = probedAudioNeedsTranscode
    }
}

public enum CastServerError: LocalizedError, Sendable {
    case listenerFailed(String)
    case remuxOpenFailed(String)
    case fileNotFound(String)
    case noLANAddress

    public var errorDescription: String? {
        switch self {
        case .listenerFailed(let detail): return "本地投屏媒体服务启动失败：\(detail)"
        case .remuxOpenFailed(let detail): return "本地无损封装初始化失败：\(detail)"
        case .fileNotFound(let path): return "本地媒体文件不存在：\(path)"
        case .noLANAddress: return "未检测到可用的局域网 IPv4 地址，请检查 Wi-Fi 或有线网络。"
        }
    }
}

// MARK: - Custom AVIO Bridge Callbacks for DKCastRemuxer

private func dkCastTurboReadCB(_ opaque: UnsafeMutableRawPointer?, _ buf: UnsafeMutablePointer<UInt8>?, _ size: Int32) -> Int32 {
    guard let opaque, let buf, size > 0 else { return -1 }
    return Int32(Unmanaged<TurboStreamByteHandle>.fromOpaque(opaque).takeUnretainedValue().read(into: buf, count: Int(size)))
}

private func dkCastTurboSeekCB(_ opaque: UnsafeMutableRawPointer?, _ offset: Int64, _ whence: Int32) -> Int64 {
    guard let opaque else { return -1 }
    return Unmanaged<TurboStreamByteHandle>.fromOpaque(opaque).takeUnretainedValue().seek(offset: offset, whence: whence)
}

private func dkCastTurboAbortCB(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<TurboStreamByteHandle>.fromOpaque(opaque).takeUnretainedValue().abort()
}

private func dkCastTurboCloseCB(_ opaque: UnsafeMutableRawPointer?) {
    // Lifecycle is owned by CastActiveSession.tearDownSync so a remux open failure can safely fall back to directRange.
    _ = opaque
}

// MARK: - HTTP Parsing & Range Helpers

struct ParsedHTTPRequest { let method: String; let path: String; let queryItems: [String: String]; let headers: [String: String] }
enum ByteRangeResolution { case valid(start: Int64, end: Int64, statusLine: String, contentRange: String?); case unsatisfiable }

enum CastHTTPHelper {
    static let maxHeaderBytes = 65_536
    static let streamChunkSize = 262_144
    static let dlnaFeatures = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
    static let dlnaStreamingFeatures = "DLNA.ORG_OP=00;DLNA.ORG_CI=1;DLNA.ORG_FLAGS=01700000000000000000000000000000"
    static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    static func parseRequest(from rawHeaderData: Data) -> ParsedHTTPRequest? {
        guard let text = String(data: rawHeaderData, encoding: .utf8) ?? String(data: rawHeaderData, encoding: .isoLatin1) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first, !first.isEmpty else { return nil }
        let parts = first.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        var target = String(parts[1])
        var queryItems: [String: String] = [:]
        if let qIdx = target.firstIndex(of: "?") {
            let qStr = String(target[target.index(after: qIdx)...])
            target = String(target[..<qIdx])
            for pair in qStr.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                    let v = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                    queryItems[k] = v
                }
            }
        }
        if let decoded = target.removingPercentEncoding { target = decoded }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return ParsedHTTPRequest(method: String(parts[0]).uppercased(), path: target, queryItems: queryItems, headers: headers)
    }

    static func resolveByteRange(_ headerValue: String?, totalSize: Int64) -> ByteRangeResolution {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .valid(start: 0, end: max(0, totalSize - 1), statusLine: "200 OK", contentRange: nil)
        }
        guard totalSize > 0, raw.lowercased().hasPrefix("bytes=") else { return .unsatisfiable }
        let spec = String(raw.dropFirst(6)).split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        guard let dash = spec.firstIndex(of: "-") else { return .unsatisfiable }
        let left = String(spec[..<dash]).trimmingCharacters(in: .whitespaces)
        let right = String(spec[spec.index(after: dash)...]).trimmingCharacters(in: .whitespaces)
        let start: Int64
        let end: Int64
        if left.isEmpty {
            guard let suffix = Int64(right), suffix > 0 else { return .unsatisfiable }
            start = max(0, totalSize - suffix); end = totalSize - 1
        } else {
            guard let s = Int64(left), s >= 0, s < totalSize else { return .unsatisfiable }
            start = s
            if right.isEmpty { end = totalSize - 1 }
            else { guard let e = Int64(right), e >= start else { return .unsatisfiable }; end = min(e, totalSize - 1) }
        }
        return .valid(start: start, end: end, statusLine: "206 Partial Content", contentRange: "bytes \(start)-\(end)/\(totalSize)")
    }

    static func buildHeader(statusLine: String, contentType: String? = nil, contentLength: Int64? = nil, isMedia: Bool = false, extra: [(String, String)] = []) -> Data {
        var lines = ["HTTP/1.1 \(statusLine)", "Server: DonbyCast/1.0", "Connection: close"]
        if let contentType { lines.append("Content-Type: \(contentType)") }
        if let contentLength { lines.append("Content-Length: \(contentLength)") }
        if isMedia {
            lines.append("Accept-Ranges: bytes")
            lines.append("transferMode.dlna.org: Streaming")
            lines.append("contentFeatures.dlna.org: \(dlnaFeatures)")
        }
        for (k, v) in extra { lines.append("\(k): \(v)") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    static func escapeHLSQuoted(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    }
}

// MARK: - Streaming Remote Passthrough Proxy

final class CastRemoteProxyBridge: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let connection: NWConnection
    private let isHead: Bool
    private let subtitleSRTURLString: String?
    private let onComplete: (CastRemoteProxyBridge) -> Void
    private let lock = NSLock()
    private var urlSession: URLSession?
    private var dataTask: URLSessionDataTask?
    private var didFinish = false

    init(connection: NWConnection, isHead: Bool, subtitleSRTURLString: String? = nil, onComplete: @escaping (CastRemoteProxyBridge) -> Void) {
        self.connection = connection; self.isHead = isHead; self.subtitleSRTURLString = subtitleSRTURLString; self.onComplete = onComplete
        super.init()
    }

    func start(url: URL, upstreamHeaders: [String: String], clientRangeHeader: String?) {
        var req = URLRequest(url: url)
        req.httpMethod = isHead ? "HEAD" : "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in upstreamHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if let clientRangeHeader, !clientRangeHeader.isEmpty { req.setValue(clientRangeHeader, forHTTPHeaderField: "Range") }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false; cfg.timeoutIntervalForRequest = 20; cfg.timeoutIntervalForResource = 0
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
        let task = session.dataTask(with: req)
        let ok = lock.withLock { guard !didFinish else { return false }; urlSession = session; dataTask = task; return true }
        if ok { task.resume() } else { session.invalidateAndCancel() }
    }

    func cancel() {
        let (done, task, session) = lock.withLock { () -> (Bool, URLSessionDataTask?, URLSession?) in
            let d = didFinish; didFinish = true; let t = dataTask; let s = urlSession; dataTask = nil; urlSession = nil; return (d, t, s)
        }
        task?.cancel(); session?.invalidateAndCancel()
        if !done { connection.cancel(); onComplete(self) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            connection.send(content: CastHTTPHelper.buildHeader(statusLine: "502 Bad Gateway", contentLength: 0), isComplete: true, completion: .contentProcessed { [weak self] _ in self?.finishCleanly() })
            return
        }
        let statusText = HTTPURLResponse.localizedString(forStatusCode: http.statusCode).capitalized
        let mime = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        var extra: [(String, String)] = http.value(forHTTPHeaderField: "Content-Range").map { [("Content-Range", $0)] } ?? []
        if let subURL = subtitleSRTURLString, !subURL.isEmpty {
            extra.append(("CaptionInfo.sec", subURL))
        }
        let len = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? (http.expectedContentLength > 0 ? http.expectedContentLength : nil)
        let hdr = CastHTTPHelper.buildHeader(statusLine: "\(http.statusCode) \(statusText)", contentType: mime, contentLength: len, isMedia: true, extra: extra)
        if isHead {
            connection.send(content: hdr, isComplete: true, completion: .contentProcessed { [weak self] _ in self?.finishCleanly() })
            completionHandler(.cancel); return
        }
        connection.send(content: hdr, completion: .contentProcessed { [weak self] err in if err != nil { self?.cancel() } })
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty, !lock.withLock({ didFinish }) else { if lock.withLock({ didFinish }) { dataTask.cancel() }; return }
        let sem = DispatchSemaphore(value: 0); var failed = false
        connection.send(content: data, completion: .contentProcessed { err in if err != nil { failed = true }; sem.signal() })
        _ = sem.wait(timeout: .now() + 15.0)
        if failed { cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let sanitized = CrossHostAuthRedirectPolicy.sanitizedRedirectRequest(from: task.originalRequest?.url, responseURL: response.url, newRequest: request)
        completionHandler(sanitized)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, (error as NSError).code != NSURLErrorCancelled {
            DonbyLogger.shared.log("投屏远程透传代理结束: \(PlaybackDiagnosticsRedactor.redact(error.localizedDescription))", level: .debug, subsystem: "CastServer")
        }
        finishCleanly()
    }

    private func finishCleanly() {
        let session = lock.withLock { () -> URLSession? in guard !didFinish else { return nil }; didFinish = true; let s = urlSession; dataTask = nil; urlSession = nil; return s }
        guard let session else { return }
        session.finishTasksAndInvalidate()
        connection.send(content: nil, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.connection.cancel(); self.onComplete(self)
        })
    }
}

// MARK: - Active Session State

final class CastFMP4StreamCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    private weak var connection: NWConnection?
    init(connection: NWConnection? = nil) { self.connection = connection }
    var isCancelled: Bool { lock.withLock { _cancelled } }
    func cancel() {
        let conn = lock.withLock { () -> NWConnection? in
            _cancelled = true
            let c = connection; connection = nil; return c
        }
        conn?.cancel()
    }
}

final class CastActiveSession: @unchecked Sendable {
    static let segmentDuration: Double = 4.0
    static let maxCachedSegments = 6

    let token: String
    let source: CastMediaSource
    let routeDecision: CastRouteDecision
    let subtitle: CastSubtitleAsset?
    let subtitleSRTURLString: String?
    let probedDuration: Double
    let segmentCount: Int
    let turboIOLock = NSLock()

    private let lock = NSLock()
    private var _totalSize: Int64
    private var _isInvalidated = false
    private var _isTornDown = false
    private var remuxer: OpaquePointer?
    private var segmentCache: [Int: Data] = [:]
    private var segmentLRU: [Int] = []
    private var lastProducedIndex: Int = -1
    private var activeProxies: [ObjectIdentifier: CastRemoteProxyBridge] = [:]
    private var activeFMP4Cancel: CastFMP4StreamCancellation?

    func beginFMP4StreamCancellation(for connection: NWConnection) -> CastFMP4StreamCancellation {
        let next = CastFMP4StreamCancellation(connection: connection)
        let prev = lock.withLock { () -> CastFMP4StreamCancellation? in
            let old = activeFMP4Cancel
            activeFMP4Cancel = next
            return old
        }
        prev?.cancel()
        return next
    }

    func activeRemuxerPointer() -> OpaquePointer? {
        lock.withLock { _isInvalidated ? nil : remuxer }
    }

    var turboHandle: TurboStreamByteHandle? { if case .turboStream(let h, _) = source { return h }; return nil }
    var isInvalidated: Bool { lock.withLock { _isInvalidated } }
    var totalSize: Int64 { lock.withLock { _totalSize } }
    var hasRemuxer: Bool { lock.withLock { remuxer != nil } }

    init(token: String, source: CastMediaSource, totalSize: Int64, routeDecision: CastRouteDecision, subtitle: CastSubtitleAsset?, subtitleSRTURLString: String?, remuxer: OpaquePointer?, probedDuration: Double) {
        self.token = token; self.source = source; self._totalSize = totalSize
        self.routeDecision = routeDecision; self.subtitle = subtitle; self.subtitleSRTURLString = subtitleSRTURLString
        self.remuxer = remuxer; self.probedDuration = probedDuration
        self.segmentCount = max(1, Int(ceil(max(probedDuration, Self.segmentDuration) / Self.segmentDuration)))
    }

    func updateTotalSize(_ size: Int64) { if size > 0 { lock.withLock { _totalSize = size } } }

    func durationForSegment(_ index: Int) -> Double {
        if index < segmentCount - 1 { return Self.segmentDuration }
        let rem = max(probedDuration, Self.segmentDuration) - Double(index) * Self.segmentDuration
        return rem > 0.05 ? rem : Self.segmentDuration
    }

    private func touchLRULocked(_ index: Int) {
        if let pos = segmentLRU.firstIndex(of: index) { segmentLRU.remove(at: pos) }
        segmentLRU.append(index)
    }

    func cachedSegment(at index: Int) -> Data? {
        lock.withLock { guard let data = segmentCache[index] else { return nil }; touchLRULocked(index); return data }
    }

    func storeSegment(_ data: Data, at index: Int) {
        lock.withLock {
            guard !_isInvalidated else { return }
            segmentCache[index] = data; touchLRULocked(index)
            while segmentLRU.count > Self.maxCachedSegments { segmentCache.removeValue(forKey: segmentLRU.removeFirst()) }
        }
    }

    func registerProxy(_ proxy: CastRemoteProxyBridge) {
        let rejected = lock.withLock { () -> Bool in
            if _isInvalidated { return true }
            activeProxies[ObjectIdentifier(proxy)] = proxy; return false
        }
        if rejected { proxy.cancel() }
    }

    func unregisterProxy(_ proxy: CastRemoteProxyBridge) {
        lock.withLock { _ = activeProxies.removeValue(forKey: ObjectIdentifier(proxy)) }
    }

    func produceSegmentOnRemuxQueue(index: Int) -> Data? {
        if let cached = cachedSegment(at: index) { return cached }
        guard let (ptrRemux, needSeek) = lock.withLock({ () -> (OpaquePointer, Bool)? in
            guard !_isInvalidated, let ptr = remuxer else { return nil }
            return (ptr, index != lastProducedIndex + 1)
        }) else { return nil }
        var outBuf: UnsafeMutablePointer<UInt8>? = nil; var outLen: Int32 = 0; var outActualDur: Double = 0
        let rc = dk_cast_remux_produce_ts_segment(ptrRemux, Double(index) * Self.segmentDuration, durationForSegment(index), needSeek, &outBuf, &outLen, &outActualDur)
        defer { if let outBuf { dk_cast_remux_free_buffer(outBuf) } }
        guard rc == 0, let ptr = outBuf, outLen > 0 else { return nil }
        let data = Data(bytes: ptr, count: Int(outLen))
        lock.withLock { lastProducedIndex = index }
        storeSegment(data, at: index)
        return data
    }

    func buildMasterPlaylist() -> Data {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-INDEPENDENT-SEGMENTS"]
        if let sub = subtitle {
            let name = CastHTTPHelper.escapeHLSQuoted(sub.title.isEmpty ? "Subtitles" : sub.title)
            let lang = CastHTTPHelper.escapeHLSQuoted(sub.language.isEmpty ? "und" : sub.language)
            lines.append("#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(name)\",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE=\"\(lang)\",URI=\"sub.m3u8\"")
            lines.append("#EXT-X-STREAM-INF:BANDWIDTH=12000000,SUBTITLES=\"subs\"")
        } else {
            lines.append("#EXT-X-STREAM-INF:BANDWIDTH=12000000")
        }
        lines.append("video.m3u8")
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    func buildVideoPlaylist() -> Data {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:6", "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD"]
        lines.reserveCapacity(segmentCount * 2 + 6)
        for idx in 0..<segmentCount { lines.append(String(format: "#EXTINF:%.3f,", durationForSegment(idx))); lines.append("seg_\(idx).ts") }
        lines.append("#EXT-X-ENDLIST")
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    func buildSubtitlePlaylist() -> Data {
        let eff = max(probedDuration, Self.segmentDuration)
        let lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:\(max(6, Int(ceil(eff))))", "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD", String(format: "#EXTINF:%.3f,", eff), "sub.vtt", "#EXT-X-ENDLIST"]
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    func tearDownSync(on remuxQueue: DispatchQueue) {
        let work: (OpaquePointer?, [CastRemoteProxyBridge], CastFMP4StreamCancellation?)? = lock.withLock {
            guard !_isTornDown else { return nil }
            _isInvalidated = true; _isTornDown = true
            let r = remuxer; let p = Array(activeProxies.values); let fc = activeFMP4Cancel
            activeProxies.removeAll(); segmentCache.removeAll(); segmentLRU.removeAll(); activeFMP4Cancel = nil
            return (r, p, fc)
        }
        guard let (abortPtr, proxyList, fmp4Cancel) = work else { return }
        fmp4Cancel?.cancel()
        for proxy in proxyList { proxy.cancel() }
        if let abortPtr { dk_cast_remux_request_abort(abortPtr) }
        turboHandle?.abort()
        let handle = turboHandle
        let done = DispatchSemaphore(value: 0)
        remuxQueue.async {
            let ptr = self.lock.withLock { let p = self.remuxer; self.remuxer = nil; return p }
            if let ptr { dk_cast_remux_close(ptr) }
            handle?.close()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2.0)
    }
}

// MARK: - CastLocalMediaServer

public final class CastLocalMediaServer: @unchecked Sendable {
    public static let maxActiveConnections = 32
    public static let headerReadTimeoutSeconds: TimeInterval = 5.0
    let stateLock = NSLock()
    private let listenerQueue = DispatchQueue(label: "com.donby.cast.http.listener", qos: .userInitiated)
    let ioQueue = DispatchQueue(label: "com.donby.cast.http.io", qos: .userInitiated, attributes: .concurrent)
    let remuxQueue = DispatchQueue(label: "com.donby.cast.remux.serial", qos: .userInitiated)

    private var listener: NWListener?
    private var _listeningPort: UInt16 = 0
    private var activeSession: CastActiveSession?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]

    public init() {}
    deinit { stop() }

    public var listeningPort: UInt16 { stateLock.withLock { _listeningPort } }
    public var activeTurboWireSpeedMBs: Double { stateLock.withLock({ activeSession?.turboHandle })?.currentWireSpeedMBs ?? 0.0 }

    public func start() throws -> UInt16 {
        if let existing = stateLock.withLock({ listener != nil && _listeningPort > 0 ? _listeningPort : nil }) { return existing }
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp); params.allowLocalEndpointReuse = true
        let newListener: NWListener
        do { newListener = try NWListener(using: params, on: .any) }
        catch { throw CastServerError.listenerFailed(error.localizedDescription) }

        let sem = DispatchSemaphore(value: 0); let startupLock = NSLock()
        var signaled = false; var startupError: String?; var resolvedPort: UInt16 = 0
        newListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let p = newListener.port?.rawValue ?? 0
                if startupLock.withLock({ guard !signaled else { return false }; signaled = true; resolvedPort = p; return true }) { sem.signal() }
            case .failed(let err):
                if startupLock.withLock({ guard !signaled else { return false }; signaled = true; startupError = err.localizedDescription; return true }) { sem.signal() }
                else {
                    DonbyLogger.shared.log("本地投屏媒体服务监听中断: \(err.localizedDescription)", level: .error, subsystem: "CastServer")
                    if let self { self.stateLock.withLock { if self.listener === newListener { self.listener = nil; self._listeningPort = 0 } } }
                }
            default: break
            }
        }
        newListener.newConnectionHandler = { [weak self] conn in self?.acceptConnection(conn) }
        newListener.start(queue: listenerQueue)

        let waited = sem.wait(timeout: .now() + 2.0)
        let (finalPort, finalError) = startupLock.withLock { (resolvedPort, startupError) }
        guard waited == .success, finalError == nil, finalPort > 0 else {
            newListener.cancel(); throw CastServerError.listenerFailed(finalError ?? "监听端口就绪超时")
        }
        stateLock.withLock { listener = newListener; _listeningPort = finalPort }
        DonbyLogger.shared.log("本地投屏媒体服务已启动 (port=\(finalPort))", level: .info, subsystem: "CastServer")
        return finalPort
    }

    public func configureSession(lanIP: String, source: CastMediaSource, metadata: CastMediaDescriptor, routeDecision: CastRouteDecision, subtitle: CastSubtitleAsset?) throws -> CastServedEndpoints {
        let cleanIP = lanIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanIP.isEmpty else { throw CastServerError.noLANAddress }
        let port = try start()
        clearSession()

        var resolvedSize: Int64 = -1
        switch source {
        case .localFile(let fileURL):
            guard FileManager.default.fileExists(atPath: fileURL.path) else { throw CastServerError.fileNotFound(fileURL.path) }
            if let num = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber { resolvedSize = num.int64Value }
        case .turboStream(let handle, let knownSize):
            var size = knownSize ?? handle.store.totalSizeFast()
            if size <= 0 { let probed = handle.seek(offset: 0, whence: 0x10000); if probed > 0 { size = probed } }
            resolvedSize = size
        case .remotePassthrough: resolvedSize = -1
        }

        var effectiveRoute = routeDecision; var remuxerPtr: OpaquePointer? = nil
        var probedDuration = metadata.durationSeconds; var probedAudioNeedsTranscode = false

        let remuxForceAAC: Bool? = {
            switch routeDecision {
            case .losslessHLS(let forceAAC): return forceAAC
            case .losslessFragmentedMP4(let forceAAC): return forceAAC
            case .burnedInSubtitleTS: return true
            case .directRange: return nil
            }
        }()

        if let forceAAC = remuxForceAAC {
            var probe = DKCastMediaProbe()
            let prefAudio = Int32(metadata.preferredAudioStreamIndex ?? -1)
            let opened: OpaquePointer? = remuxQueue.sync {
                switch source {
                case .localFile(let url): return url.path.withCString { dk_cast_remux_open_path($0, prefAudio, forceAAC, &probe) }
                case .turboStream(let handle, _):
                    return dk_cast_remux_open_custom_io(dkCastTurboReadCB, dkCastTurboSeekCB, dkCastTurboAbortCB, dkCastTurboCloseCB, Unmanaged.passUnretained(handle).toOpaque(), prefAudio, forceAAC, &probe)
                case .remotePassthrough(let url, _): return url.absoluteString.withCString { dk_cast_remux_open_path($0, prefAudio, forceAAC, &probe) }
                }
            }
            if let opened {
                remuxerPtr = opened
                if probe.duration_sec.isFinite && probe.duration_sec > 0.5 { probedDuration = probe.duration_sec }
                probedAudioNeedsTranscode = probe.audio_needs_transcode || forceAAC
                if case .turboStream(let handle, _) = source { handle.markInitialOpenCompleted() }
            } else {
                let fallbackExt = inferFallbackExtension(source: source, metadata: metadata)
                let fallbackMime = CastMimeTypes.mimeType(forExtension: fallbackExt)
                effectiveRoute = .directRange(mimeType: fallbackMime, fileExtension: fallbackExt)
                if case .turboStream(let handle, _) = source {
                    _ = handle.seek(offset: 0, whence: SEEK_SET)
                    if resolvedSize <= 0 { let s = handle.store.totalSizeFast(); if s > 0 { resolvedSize = s } }
                }
                DonbyLogger.shared.log("无损封装初始化失败，自动降级为原画直推 (ext=\(fallbackExt), mime=\(fallbackMime))", level: .warning, subsystem: "CastServer")
            }
        }

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let base = "http://\(cleanIP):\(port)/cast/\(token)"
        let subtitleSRTURL: URL? = (subtitle?.srtData != nil) ? URL(string: "\(base)/sub.srt") : nil
        let session = CastActiveSession(
            token: token, source: source, totalSize: resolvedSize, routeDecision: effectiveRoute,
            subtitle: subtitle, subtitleSRTURLString: subtitleSRTURL?.absoluteString,
            remuxer: remuxerPtr, probedDuration: probedDuration
        )
        stateLock.withLock { activeSession = session }

        let mediaURL: URL
        switch effectiveRoute {
        case .losslessHLS:
            mediaURL = URL(string: "\(base)/\(subtitle != nil ? "master.m3u8" : "video.m3u8")")!
        case .losslessFragmentedMP4:
            let startSec = max(0, metadata.startPositionSeconds)
            let suffix = startSec > 0.5 ? String(format: "?t=%.3f", startSec) : ""
            mediaURL = URL(string: "\(base)/stream.mp4\(suffix)")!
        case .burnedInSubtitleTS:
            let startSec = max(0, metadata.startPositionSeconds)
            let suffix = startSec > 0.5 ? String(format: "?t=%.3f", startSec) : ""
            mediaURL = URL(string: "\(base)/burnin.ts\(suffix)")!
        case .directRange(_, let fileExt):
            let ext = fileExt.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            mediaURL = URL(string: "\(base)/direct.\(ext.isEmpty ? "mp4" : ext)")!
        }

        DonbyLogger.shared.log("投屏媒体会话已就绪 (duration=\(String(format: "%.1f", probedDuration))s, size=\(resolvedSize), sub=\(subtitle != nil))", level: .info, subsystem: "CastServer")
        return CastServedEndpoints(
            mediaURL: mediaURL, subtitleVTTURL: subtitle != nil ? URL(string: "\(base)/sub.vtt") : nil,
            subtitleSRTURL: subtitleSRTURL,
            routeDecision: effectiveRoute, probedDuration: probedDuration, probedAudioNeedsTranscode: probedAudioNeedsTranscode
        )
    }

    public func clearSession() {
        let (oldSession, connections): (CastActiveSession?, [NWConnection]) = stateLock.withLock {
            let s = activeSession; activeSession = nil; let c = Array(activeConnections.values); activeConnections.removeAll(); return (s, c)
        }
        for conn in connections { conn.cancel() }
        oldSession?.tearDownSync(on: remuxQueue)
    }

    public func stop() {
        clearSession()
        stateLock.withLock({ let l = listener; listener = nil; _listeningPort = 0; return l })?.cancel()
    }

    // MARK: - HTTP Connection & Route Dispatch

    private func acceptConnection(_ connection: NWConnection) {
        let accepted = stateLock.withLock { () -> Bool in
            guard activeConnections.count < Self.maxActiveConnections else { return false }
            activeConnections[ObjectIdentifier(connection)] = connection
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.removeConnection(connection) }
            else if case .failed = state { self?.removeConnection(connection) }
        }
        let timeout = DispatchWorkItem { [weak connection] in connection?.cancel() }
        listenerQueue.asyncAfter(deadline: .now() + Self.headerReadTimeoutSeconds, execute: timeout)
        connection.start(queue: listenerQueue)
        receiveHTTPHeader(on: connection, buffer: Data(), timeout: timeout)
    }

    private func removeConnection(_ connection: NWConnection) {
        stateLock.withLock { _ = activeConnections.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    private func receiveHTTPHeader(on connection: NWConnection, buffer: Data, timeout: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { timeout.cancel(); connection.cancel(); return }
            var acc = buffer; if let data, !data.isEmpty { acc.append(data) }
            if let range = acc.range(of: CastHTTPHelper.headerTerminator) {
                timeout.cancel()
                let slice = acc.subdata(in: 0..<range.lowerBound)
                self.ioQueue.async { self.handleRawRequest(slice, on: connection) }; return
            }
            if acc.count > CastHTTPHelper.maxHeaderBytes { timeout.cancel(); self.sendStatus("431 Request Header Fields Too Large", on: connection); return }
            if isComplete { timeout.cancel(); connection.cancel(); return }
            self.receiveHTTPHeader(on: connection, buffer: acc, timeout: timeout)
        }
    }

    private func handleRawRequest(_ headerData: Data, on connection: NWConnection) {
        guard let req = CastHTTPHelper.parseRequest(from: headerData) else { sendStatus("400 Bad Request", on: connection); return }
        if req.method == "OPTIONS" {
            sendAndClose(CastHTTPHelper.buildHeader(statusLine: "204 No Content", contentLength: 0, extra: [("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS"), ("Access-Control-Allow-Headers", "Range, Content-Type")]), on: connection); return
        }
        guard req.method == "GET" || req.method == "HEAD" else { sendStatus("405 Method Not Allowed", on: connection); return }
        let parts = req.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 3, parts[0] == "cast" else { sendStatus("404 Not Found", on: connection); return }
        guard let session = stateLock.withLock({ activeSession }), !session.isInvalidated, session.token == parts[1] else { sendStatus("403 Forbidden", on: connection); return }

        let endpoint = parts[2]; let rangeHdr = req.headers["range"]
        let m3u8 = "application/vnd.apple.mpegurl"; let noCache = [("Cache-Control", "no-cache")]
        switch endpoint {
        case "stream.mp4":
            guard session.hasRemuxer else { sendStatus("404 Not Found", on: connection); return }
            serveFMP4Stream(request: req, session: session, on: connection)
        case "burnin.ts":
            guard session.hasRemuxer else { sendStatus("404 Not Found", on: connection); return }
            serveBurnInTSStream(request: req, session: session, on: connection)
        case "master.m3u8": sendMemoryData(session.buildMasterPlaylist(), mime: m3u8, isMedia: false, range: rangeHdr, method: req.method, extra: noCache, on: connection)
        case "video.m3u8": sendMemoryData(session.buildVideoPlaylist(), mime: m3u8, isMedia: false, range: rangeHdr, method: req.method, extra: noCache, on: connection)
        case "sub.m3u8":
            guard session.subtitle != nil else { sendStatus("404 Not Found", on: connection); return }
            sendMemoryData(session.buildSubtitlePlaylist(), mime: m3u8, isMedia: false, range: rangeHdr, method: req.method, extra: noCache, on: connection)
        case "sub.vtt":
            guard let sub = session.subtitle else { sendStatus("404 Not Found", on: connection); return }
            sendMemoryData(sub.webVTTData, mime: "text/vtt; charset=utf-8", isMedia: false, range: rangeHdr, method: req.method, on: connection)
        case "sub.srt":
            guard let srt = session.subtitle?.srtData else { sendStatus("404 Not Found", on: connection); return }
            DonbyLogger.shared.log("投屏客户端请求外挂字幕 (/sub.srt, method=\(req.method), bytes=\(srt.count))", level: .info, subsystem: "CastServer")
            sendMemoryData(srt, mime: "text/srt; charset=utf-8", isMedia: false, range: rangeHdr, method: req.method, extra: [("transferMode.dlna.org", "Background")], on: connection)
        default:
            if endpoint.hasPrefix("seg_") && endpoint.hasSuffix(".ts"), session.hasRemuxer,
               let idx = Int(endpoint.dropFirst(4).dropLast(3)), idx >= 0, idx < session.segmentCount {
                serveHLSSegment(index: idx, request: req, session: session, on: connection)
            } else if endpoint.hasPrefix("direct.") {
                serveDirectMedia(request: req, session: session, on: connection)
            } else {
                sendStatus("404 Not Found", on: connection)
            }
        }
    }

    // MARK: - HLS Segments & Direct Range Streaming

    private func serveHLSSegment(index: Int, request: ParsedHTTPRequest, session: CastActiveSession, on connection: NWConnection) {
        if let cached = session.cachedSegment(at: index) {
            sendMemoryData(cached, mime: "video/mp2t", isMedia: true, range: request.headers["range"], method: request.method, on: connection)
            prefetchSegment(index + 1, session: session); return
        }
        remuxQueue.async { [weak self] in
            guard let self else { connection.cancel(); return }
            guard !session.isInvalidated else { self.sendStatus("503 Service Unavailable", on: connection); return }
            guard let tsData = session.produceSegmentOnRemuxQueue(index: index) else { self.sendStatus("500 Internal Server Error", on: connection); return }
            self.sendMemoryData(tsData, mime: "video/mp2t", isMedia: true, range: request.headers["range"], method: request.method, on: connection)
            self.prefetchSegment(index + 1, session: session)
        }
    }

    private func prefetchSegment(_ nextIndex: Int, session: CastActiveSession) {
        guard nextIndex < session.segmentCount, !session.isInvalidated, session.cachedSegment(at: nextIndex) == nil else { return }
        remuxQueue.async { guard !session.isInvalidated, session.cachedSegment(at: nextIndex) == nil else { return }; _ = session.produceSegmentOnRemuxQueue(index: nextIndex) }
    }

    private func serveDirectMedia(request: ParsedHTTPRequest, session: CastActiveSession, on connection: NWConnection) {
        let mime: String = { if case .directRange(let m, _) = session.routeDecision { return m }; return "video/mp4" }()
        switch session.source {
        case .remotePassthrough(let url, let headers):
            let proxy = CastRemoteProxyBridge(connection: connection, isHead: request.method == "HEAD", subtitleSRTURLString: session.subtitleSRTURLString) { [weak session, weak self] done in
                session?.unregisterProxy(done); self?.removeConnection(connection)
            }
            session.registerProxy(proxy)
            proxy.start(url: url, upstreamHeaders: headers, clientRangeHeader: request.headers["range"])
        case .localFile(let fileURL):
            var total = session.totalSize
            if total <= 0, let n = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber { total = n.int64Value; session.updateTotalSize(total) }
            guard total > 0 else { sendStatus("404 Not Found", on: connection); return }
            streamSeekable(totalSize: total, mime: mime, request: request, session: session, on: connection) { start in
                guard let fh = try? FileHandle(forReadingFrom: fileURL) else { return nil }
                do { try fh.seek(toOffset: UInt64(start)) } catch { try? fh.close(); return nil }
                return ({ (try? fh.read(upToCount: $0)) ?? Data() }, { try? fh.close() })
            }
        case .turboStream(let handle, _):
            var total = session.totalSize
            if total <= 0 {
                let probed = session.turboIOLock.withLock { let f = handle.store.totalSizeFast(); return f > 0 ? f : handle.seek(offset: 0, whence: 0x10000) }
                if probed > 0 { total = probed; session.updateTotalSize(probed) }
            }
            guard total > 0 else { sendStatus("503 Service Unavailable", on: connection); return }
            streamSeekable(totalSize: total, mime: mime, request: request, session: session, on: connection) { start in
                var cursor = start
                return ({ maxBytes in
                    var chunk = Data(count: maxBytes)
                    let n: Int = session.turboIOLock.withLock {
                        guard !session.isInvalidated, handle.seek(offset: cursor, whence: SEEK_SET) >= 0 else { return -1 }
                        return chunk.withUnsafeMutableBytes { raw in
                            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                            return handle.read(into: base, count: maxBytes)
                        }
                    }
                    guard n > 0 else { return Data() }
                    cursor += Int64(n); if n < chunk.count { chunk.count = n }; return chunk
                }, {})
            }
        }
    }

    private func streamSeekable(totalSize: Int64, mime: String, request: ParsedHTTPRequest, session: CastActiveSession, on connection: NWConnection, openReader: (Int64) -> (readChunk: (Int) -> Data, closeReader: () -> Void)?) {
        guard case .valid(let start, let end, let statusLine, let contentRange) = CastHTTPHelper.resolveByteRange(request.headers["range"], totalSize: totalSize) else {
            sendAndClose(CastHTTPHelper.buildHeader(statusLine: "416 Range Not Satisfiable", contentLength: 0, extra: [("Content-Range", "bytes */\(totalSize)")]), on: connection); return
        }
        let len = end - start + 1
        var extraHeaders: [(String, String)] = contentRange.map { [("Content-Range", $0)] } ?? []
        if let subURL = session.subtitleSRTURLString, !subURL.isEmpty {
            extraHeaders.append(("CaptionInfo.sec", subURL))
        }
        let hdr = CastHTTPHelper.buildHeader(statusLine: statusLine, contentType: mime, contentLength: len, isMedia: true, extra: extraHeaders)
        if request.method == "HEAD" { sendAndClose(hdr, on: connection); return }
        guard let reader = openReader(start) else { sendStatus("500 Internal Server Error", on: connection); return }
        connection.send(content: hdr, completion: .contentProcessed { [weak self] err in
            guard let self, err == nil, !session.isInvalidated else { reader.closeReader(); connection.cancel(); return }
            self.pumpChunk(remaining: len, session: session, connection: connection, readChunk: reader.readChunk, closeReader: reader.closeReader)
        })
    }

    private func pumpChunk(remaining: Int64, session: CastActiveSession, connection: NWConnection, readChunk: @escaping (Int) -> Data, closeReader: @escaping () -> Void) {
        ioQueue.async { [weak self] in
            guard let self else { closeReader(); connection.cancel(); return }
            guard !session.isInvalidated, remaining > 0 else {
                closeReader(); connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() }); return
            }
            let chunk = readChunk(Int(min(Int64(CastHTTPHelper.streamChunkSize), remaining)))
            guard !chunk.isEmpty, !session.isInvalidated else { closeReader(); connection.cancel(); return }
            let nextRemaining = remaining - Int64(chunk.count); let isFinal = nextRemaining <= 0
            connection.send(content: chunk, isComplete: isFinal, completion: .contentProcessed { [weak self] err in
                if err != nil || isFinal || session.isInvalidated { closeReader(); connection.cancel(); return }
                self?.pumpChunk(remaining: nextRemaining, session: session, connection: connection, readChunk: readChunk, closeReader: closeReader)
            })
        }
    }

    private func sendMemoryData(_ data: Data, mime: String, isMedia: Bool, range: String?, method: String, extra: [(String, String)] = [], on connection: NWConnection) {
        let total = Int64(data.count)
        guard case .valid(let start, let end, let statusLine, let contentRange) = CastHTTPHelper.resolveByteRange(range, totalSize: total) else {
            sendAndClose(CastHTTPHelper.buildHeader(statusLine: "416 Range Not Satisfiable", contentLength: 0, extra: [("Content-Range", "bytes */\(total)")]), on: connection); return
        }
        let slice = data.isEmpty ? Data() : data.subdata(in: Int(start)..<(Int(end) + 1))
        var hdrs = extra; if let contentRange { hdrs.append(("Content-Range", contentRange)) }
        let headerData = CastHTTPHelper.buildHeader(statusLine: statusLine, contentType: mime, contentLength: Int64(slice.count), isMedia: isMedia, extra: hdrs)
        if method == "HEAD" || slice.isEmpty { sendAndClose(headerData, on: connection); return }
        var payload = Data(capacity: headerData.count + slice.count); payload.append(headerData); payload.append(slice)
        sendAndClose(payload, on: connection)
    }

    func sendStatus(_ statusLine: String, on connection: NWConnection) {
        sendAndClose(CastHTTPHelper.buildHeader(statusLine: statusLine, contentLength: 0), on: connection)
    }

    func sendAndClose(_ payload: Data, on connection: NWConnection) {
        connection.send(content: payload, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func inferFallbackExtension(source: CastMediaSource, metadata: CastMediaDescriptor) -> String {
        let metaExt = CastMimeTypes.normalizedExtension(from: metadata.containerExtension)
        if !metaExt.isEmpty { return metaExt }
        switch source {
        case .localFile(let url), .remotePassthrough(let url, _):
            let ext = CastMimeTypes.normalizedExtension(from: url.pathExtension); return ext.isEmpty ? "mp4" : ext
        case .turboStream(let handle, _):
            let ext = CastMimeTypes.normalizedExtension(from: handle.streamURL.pathExtension); return ext.isEmpty ? "mp4" : ext
        }
    }
}
