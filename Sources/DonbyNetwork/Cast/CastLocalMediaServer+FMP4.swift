import Foundation
import Network
import DonbyCore
import DonbyKernelC

private final class CastFMP4StreamContext: @unchecked Sendable {
    let connection: NWConnection
    let session: CastActiveSession
    let cancellation: CastFMP4StreamCancellation
    private let lock = NSLock()
    private var _failed = false

    init(connection: NWConnection, session: CastActiveSession, cancellation: CastFMP4StreamCancellation) {
        self.connection = connection
        self.session = session
        self.cancellation = cancellation
    }

    var shouldStop: Bool {
        if cancellation.isCancelled || session.isInvalidated { return true }
        return lock.withLock { _failed }
    }

    func markFailed() {
        lock.withLock { _failed = true }
    }

    func writeSynchronously(_ bytes: UnsafePointer<UInt8>, count: Int) -> Int32 {
        guard !shouldStop, count > 0 else { return -1 }
        let payload = Data(bytes: bytes, count: count)
        let sem = DispatchSemaphore(value: 0)
        let errLock = NSLock()
        var sendErr: NWError?
        connection.send(content: payload, isComplete: false, completion: .contentProcessed { error in
            errLock.withLock { sendErr = error }
            sem.signal()
        })
        let waited = sem.wait(timeout: .now() + 15.0)
        let failed = waited != .success || errLock.withLock({ sendErr != nil }) || shouldStop
        if failed {
            markFailed()
            return -1
        }
        return Int32(count)
    }
}

private func dkCastFMP4WriteCB(
    _ opaque: UnsafeMutableRawPointer?,
    _ data: UnsafePointer<UInt8>?,
    _ len: Int32
) -> Int32 {
    guard let opaque, let data, len > 0 else { return -1 }
    let ctx = Unmanaged<CastFMP4StreamContext>.fromOpaque(opaque).takeUnretainedValue()
    return ctx.writeSynchronously(data, count: Int(len))
}

extension CastLocalMediaServer {
    func serveFMP4Stream(
        request: ParsedHTTPRequest,
        session: CastActiveSession,
        on connection: NWConnection
    ) {
        let header = Data([
            "HTTP/1.1 200 OK",
            "Server: DonbyCast/1.0",
            "Access-Control-Allow-Origin: *",
            "Connection: close",
            "Content-Type: video/mp4",
            "transferMode.dlna.org: Streaming",
            "contentFeatures.dlna.org: \(CastHTTPHelper.dlnaStreamingFeatures)",
            "Cache-Control: no-cache",
            "",
            ""
        ].joined(separator: "\r\n").utf8)

        if request.method == "HEAD" {
            sendAndClose(header, on: connection)
            return
        }

        let startSec = max(0.0, Double(request.queryItems["t"] ?? "") ?? 0.0)
        let cancellation = session.beginFMP4StreamCancellation(for: connection)

        connection.send(content: header, isComplete: false, completion: .contentProcessed { [weak self] err in
            guard let self, err == nil, !cancellation.isCancelled, !session.isInvalidated else {
                cancellation.cancel()
                connection.cancel()
                return
            }
            self.remuxQueue.async { [weak self] in
                guard let self else { connection.cancel(); return }
                guard !cancellation.isCancelled, !session.isInvalidated,
                      let remuxer = session.activeRemuxerPointer() else {
                    connection.cancel()
                    return
                }
                let ctx = CastFMP4StreamContext(connection: connection, session: session, cancellation: cancellation)
                let opaque = Unmanaged.passUnretained(ctx).toOpaque()
                let rc = dk_cast_remux_stream_fmp4(remuxer, startSec, dkCastFMP4WriteCB, opaque)
                if rc == 0 && !ctx.shouldStop {
                    connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                } else {
                    connection.cancel()
                }
                _ = self
            }
        })
    }

    func serveBurnInTSStream(
        request: ParsedHTTPRequest,
        session: CastActiveSession,
        on connection: NWConnection
    ) {
        let header = Data([
            "HTTP/1.1 200 OK",
            "Server: DonbyCast/1.0",
            "Access-Control-Allow-Origin: *",
            "Connection: close",
            "Content-Type: video/mp2t",
            "transferMode.dlna.org: Streaming",
            "contentFeatures.dlna.org: \(CastHTTPHelper.dlnaStreamingFeatures)",
            "Cache-Control: no-cache",
            "",
            ""
        ].joined(separator: "\r\n").utf8)

        if request.method == "HEAD" {
            sendAndClose(header, on: connection)
            return
        }

        let startSec = max(0.0, Double(request.queryItems["t"] ?? "") ?? 0.0)
        let maxHeight: Int32 = {
            if case .burnedInSubtitleTS(let h) = session.routeDecision { return Int32(h) }
            return 1080
        }()
        let assData = session.subtitle?.assData
        let cancellation = session.beginFMP4StreamCancellation(for: connection)

        DonbyLogger.shared.log(
            "投屏硬压字幕流启动 (/burnin.ts, start=\(String(format: "%.1f", startSec))s, maxH=\(maxHeight), assBytes=\(assData?.count ?? 0))",
            level: .info,
            subsystem: "CastServer"
        )

        connection.send(content: header, isComplete: false, completion: .contentProcessed { [weak self] err in
            guard let self, err == nil, !cancellation.isCancelled, !session.isInvalidated else {
                cancellation.cancel()
                connection.cancel()
                return
            }
            self.remuxQueue.async { [weak self] in
                guard let self else { connection.cancel(); return }
                guard !cancellation.isCancelled, !session.isInvalidated,
                      let remuxer = session.activeRemuxerPointer() else {
                    connection.cancel()
                    return
                }
                let ctx = CastFMP4StreamContext(connection: connection, session: session, cancellation: cancellation)
                let opaque = Unmanaged.passUnretained(ctx).toOpaque()
                let rc: Int32
                if let assData, !assData.isEmpty {
                    rc = assData.withUnsafeBytes { rawBuf in
                        let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
                        return dk_cast_remux_stream_burnin_ts(
                            remuxer, startSec, ptr, Int32(assData.count), maxHeight, dkCastFMP4WriteCB, opaque
                        )
                    }
                } else {
                    rc = dk_cast_remux_stream_burnin_ts(
                        remuxer, startSec, nil, 0, maxHeight, dkCastFMP4WriteCB, opaque
                    )
                }
                if rc == 0 && !ctx.shouldStop {
                    connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                } else {
                    connection.cancel()
                }
                _ = self
            }
        })
    }
}
