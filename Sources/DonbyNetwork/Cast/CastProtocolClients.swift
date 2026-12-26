import Foundation
import AVFoundation
import DonbyCore

// MARK: - Transport Error & Protocol

public enum CastClientError: LocalizedError, Sendable {
    case invalidEndpoint
    case httpError(status: Int, detail: String)
    case soapFault(String)
    case notSupported(String)
    case connectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "投屏设备地址无效"
        case .httpError(let status, let detail):
            return detail.isEmpty ? "投屏设备返回 HTTP \(status)" : "投屏设备返回 HTTP \(status): \(detail)"
        case .soapFault(let fault):
            return "DLNA 设备执行失败: \(fault)"
        case .notSupported(let reason):
            return "当前投屏设备不支持该操作: \(reason)"
        case .connectionFailed(let reason):
            return "无法连接投屏设备: \(reason)"
        }
    }
}

public protocol CastTransportClient: Sendable {
    func load(mediaURL: URL, metadata: CastMediaDescriptor, subtitleURL: URL?, startPosition: Double) async throws
    func play() async throws
    func pause() async throws
    func seek(to seconds: Double) async throws
    func stop() async throws
    func setVolume(_ volume: Float) async throws
    func fetchStatus() async throws -> CastRemoteStatus
}

// MARK: - AirPlay V1 Client (HTTP /play, /rate, /scrub, /playback-info)

public actor AirPlayV1CastClient: CastTransportClient {

    public let device: CastDevice

    private let session: URLSession
    private let ownsSession: Bool
    private let sessionId: String
    private var pendingInitialSeekSeconds: Double?
    private var hasLoadedMedia: Bool = false
    private var hasObservedActivePlayback: Bool = false
    private var loadTimestamp: Date?

    public init(device: CastDevice, session: URLSession? = nil) {
        self.device = device
        self.sessionId = UUID().uuidString
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            self.session = CastNetworkUtilities.makeEphemeralSession(
                requestTimeout: 4, resourceTimeout: 6, maxConnectionsPerHost: 2
            )
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession { session.invalidateAndCancel() }
    }

    public func load(
        mediaURL: URL,
        metadata: CastMediaDescriptor,
        subtitleURL: URL?,
        startPosition: Double
    ) async throws {
        _ = subtitleURL
        let clampedStart = max(0, startPosition)
        let startFraction = metadata.durationSeconds > 1.0
            ? min(0.99, max(0.0, clampedStart / metadata.durationSeconds))
            : 0.0

        let bodyText = "Content-Location: \(mediaURL.absoluteString)\n"
            + "Start-Position: \(String(format: "%.6f", startFraction))\n"
        guard let bodyData = bodyText.data(using: .utf8) else { throw CastClientError.invalidEndpoint }

        let (data, http) = try await sendRequest(
            method: "POST", path: "/play", contentType: "text/parameters", body: bodyData
        )
        try ensureSuccess(http: http, data: data)

        pendingInitialSeekSeconds = clampedStart > 3.0 ? clampedStart : nil
        hasLoadedMedia = true
        hasObservedActivePlayback = false
        loadTimestamp = Date()

        let safeURL = PlaybackDiagnosticsRedactor.redact(mediaURL.absoluteString)
        DonbyLogger.shared.log(
            "AirPlayV1 load succeeded on \(device.name) (\(device.host):\(device.port)), start=\(String(format: "%.1f", clampedStart))s, url=\(safeURL)",
            level: .info,
            subsystem: "Cast"
        )
    }

    public func play() async throws {
        let (data, http) = try await sendRequest(
            method: "POST", path: "/rate", queryItems: [URLQueryItem(name: "value", value: "1.000000")]
        )
        try ensureSuccess(http: http, data: data)
    }

    public func pause() async throws {
        let (data, http) = try await sendRequest(
            method: "POST", path: "/rate", queryItems: [URLQueryItem(name: "value", value: "0.000000")]
        )
        try ensureSuccess(http: http, data: data)
    }

    public func seek(to seconds: Double) async throws {
        pendingInitialSeekSeconds = nil
        let target = String(format: "%.3f", max(0, seconds))
        let (data, http) = try await sendRequest(
            method: "POST", path: "/scrub", queryItems: [URLQueryItem(name: "position", value: target)]
        )
        try ensureSuccess(http: http, data: data)
    }

    public func stop() async throws {
        pendingInitialSeekSeconds = nil
        hasLoadedMedia = false
        hasObservedActivePlayback = false
        loadTimestamp = nil
        do {
            _ = try await sendRequest(method: "POST", path: "/stop")
        } catch {
            DonbyLogger.shared.log(
                "AirPlayV1 stop ignored teardown error on \(device.name): \(error.localizedDescription)",
                level: .debug,
                subsystem: "Cast"
            )
        }
    }

    public func setVolume(_ volume: Float) async throws {
        let value = String(format: "%.3f", min(1.0, max(0.0, volume)))
        let (data, http) = try await sendRequest(
            method: "POST", path: "/volume", queryItems: [URLQueryItem(name: "value", value: value)]
        )
        if http.statusCode == 404 || http.statusCode == 501 {
            DonbyLogger.shared.log(
                "AirPlayV1 receiver \(device.name) does not expose /volume (HTTP \(http.statusCode))",
                level: .debug,
                subsystem: "Cast"
            )
            return
        }
        try ensureSuccess(http: http, data: data)
    }

    public func fetchStatus() async throws -> CastRemoteStatus {
        let (data, http) = try await sendRequest(method: "GET", path: "/playback-info")

        if (200..<300).contains(http.statusCode),
           var status = CastNetworkUtilities.parseAirPlayPlaybackInfo(data) {
            if status.isPlaying || status.durationSeconds > 0 || status.positionSeconds > 0 {
                hasObservedActivePlayback = true
            } else if hasLoadedMedia, !hasObservedActivePlayback, status.isEnded,
                      let loadedAt = loadTimestamp, Date().timeIntervalSince(loadedAt) < 8.0 {
                status = CastRemoteStatus(
                    isPlaying: false, isBuffering: true, isEnded: false,
                    positionSeconds: 0, durationSeconds: 0, volume: nil, rate: 0
                )
            }

            if let targetSeek = pendingInitialSeekSeconds,
               !status.isBuffering, (status.isPlaying || status.durationSeconds > 1.0) {
                pendingInitialSeekSeconds = nil
                if status.positionSeconds < 2.0 && targetSeek > 3.0 {
                    DonbyLogger.shared.log(
                        "AirPlayV1 receiver \(device.name) ignored Start-Position; applying fallback /scrub to \(String(format: "%.1f", targetSeek))s",
                        level: .info,
                        subsystem: "Cast"
                    )
                    try? await seek(to: targetSeek)
                }
            }
            return status
        }

        if http.statusCode == 404 || http.statusCode == 501 {
            return try await fetchScrubFallbackStatus()
        }

        try ensureSuccess(http: http, data: data)
        return try await fetchScrubFallbackStatus()
    }

    private func fetchScrubFallbackStatus() async throws -> CastRemoteStatus {
        let (data, http) = try await sendRequest(method: "GET", path: "/scrub")
        try ensureSuccess(http: http, data: data)

        let text = String(data: data, encoding: .utf8) ?? ""
        var duration: Double = 0
        var position: Double = 0
        for rawLine in text.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = Double(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) ?? 0
            if key == "duration", val.isFinite { duration = max(0, val) }
            else if key == "position", val.isFinite { position = max(0, val) }
        }

        let isPlaying = duration > 0
        if isPlaying { hasObservedActivePlayback = true }
        return CastRemoteStatus(
            isPlaying: isPlaying,
            isBuffering: !isPlaying,
            isEnded: false,
            positionSeconds: position,
            durationSeconds: duration,
            volume: nil,
            rate: isPlaying ? 1.0 : 0.0
        )
    }

    private func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard !device.host.isEmpty, device.port > 0 else { throw CastClientError.invalidEndpoint }
        var components = URLComponents()
        components.scheme = "http"
        components.host = device.host
        components.port = device.port
        components.path = path
        if !queryItems.isEmpty { components.queryItems = queryItems }
        guard let url = components.url else { throw CastClientError.invalidEndpoint }
        return url
    }

    private func sendRequest(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        contentType: String? = nil,
        body: Data? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let url = try makeURL(path: path, queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("MediaControl/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue(sessionId, forHTTPHeaderField: "X-Apple-Session-ID")
        request.setValue("close", forHTTPHeaderField: "Connection")
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.httpBody = body

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw CastClientError.connectionFailed("非 HTTP 响应")
            }
            return (data, http)
        } catch let error as CastClientError {
            throw error
        } catch {
            throw CastClientError.connectionFailed(error.localizedDescription)
        }
    }

    private func ensureSuccess(http: HTTPURLResponse, data: Data) throws {
        guard (200..<300).contains(http.statusCode) else {
            let rawDetail = String(data: data.prefix(200), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw CastClientError.httpError(
                status: http.statusCode,
                detail: PlaybackDiagnosticsRedactor.redact(rawDetail)
            )
        }
    }
}

// MARK: - DLNA / UPnP SOAP Client

public actor DLNACastClient: CastTransportClient {

    public let device: CastDevice

    private let session: URLSession
    private let ownsSession: Bool

    private static let avTransportService = "urn:schemas-upnp-org:service:AVTransport:1"
    private static let renderingControlService = "urn:schemas-upnp-org:service:RenderingControl:1"

    public init(device: CastDevice, session: URLSession? = nil) {
        self.device = device
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            self.session = CastNetworkUtilities.makeEphemeralSession(
                requestTimeout: 4, resourceTimeout: 6, maxConnectionsPerHost: 2
            )
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession { session.invalidateAndCancel() }
    }

    public func load(
        mediaURL: URL,
        metadata: CastMediaDescriptor,
        subtitleURL: URL?,
        startPosition: Double
    ) async throws {
        let controlURL = try requireAVTransportURL()

        _ = try? await sendSOAP(
            url: controlURL, service: Self.avTransportService, action: "Stop",
            bodyXML: "<InstanceID>0</InstanceID>"
        )

        let didlLite = CastNetworkUtilities.buildDIDLLiteMetadata(
            mediaURL: mediaURL, metadata: metadata, subtitleURL: subtitleURL, mimeType: metadata.mimeType
        )
        let setURIBody = "<InstanceID>0</InstanceID>"
            + "<CurrentURI>\(CastNetworkUtilities.xmlEscape(mediaURL.absoluteString))</CurrentURI>"
            + "<CurrentURIMetaData>\(CastNetworkUtilities.xmlEscape(didlLite))</CurrentURIMetaData>"

        _ = try await sendSOAP(
            url: controlURL, service: Self.avTransportService, action: "SetAVTransportURI", bodyXML: setURIBody
        )
        _ = try await sendSOAP(
            url: controlURL, service: Self.avTransportService, action: "Play",
            bodyXML: "<InstanceID>0</InstanceID><Speed>1</Speed>"
        )

        let safeURL = PlaybackDiagnosticsRedactor.redact(mediaURL.absoluteString)
        DonbyLogger.shared.log(
            "DLNA load succeeded on \(device.name) (\(device.host):\(device.port)), start=\(String(format: "%.1f", max(0, startPosition)))s, url=\(safeURL)",
            level: .info,
            subsystem: "Cast"
        )

        if startPosition > 2.0 && mediaURL.lastPathComponent != "stream.mp4" && mediaURL.lastPathComponent != "burnin.ts" {
            for attempt in 0..<3 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if let infoXML = try? await sendSOAP(
                    url: controlURL, service: Self.avTransportService, action: "GetTransportInfo",
                    bodyXML: "<InstanceID>0</InstanceID>"
                ) {
                    let state = CastNetworkUtilities.extractXMLTag("CurrentTransportState", from: infoXML)?.uppercased()
                    if state == "PLAYING" || attempt == 2 { break }
                }
            }
            do {
                try await seek(to: startPosition)
            } catch {
                DonbyLogger.shared.log(
                    "DLNA initial seek to \(String(format: "%.1f", startPosition))s failed on \(device.name): \(error.localizedDescription)",
                    level: .warning,
                    subsystem: "Cast"
                )
            }
        }
    }

    public func play() async throws {
        let controlURL = try requireAVTransportURL()
        _ = try await sendSOAP(
            url: controlURL, service: Self.avTransportService, action: "Play",
            bodyXML: "<InstanceID>0</InstanceID><Speed>1</Speed>"
        )
    }

    public func pause() async throws {
        let controlURL = try requireAVTransportURL()
        _ = try await sendSOAP(
            url: controlURL, service: Self.avTransportService, action: "Pause",
            bodyXML: "<InstanceID>0</InstanceID>"
        )
    }

    public func seek(to seconds: Double) async throws {
        let controlURL = try requireAVTransportURL()
        let target = CastNetworkUtilities.formatDLNATime(seconds)
        _ = try await sendSOAP(
            url: controlURL, service: Self.avTransportService, action: "Seek",
            bodyXML: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(target)</Target>"
        )
    }

    public func stop() async throws {
        guard let controlURL = device.dlnaControlURL else { return }
        do {
            _ = try await sendSOAP(
                url: controlURL, service: Self.avTransportService, action: "Stop",
                bodyXML: "<InstanceID>0</InstanceID>"
            )
        } catch {
            DonbyLogger.shared.log(
                "DLNA stop ignored teardown error on \(device.name): \(error.localizedDescription)",
                level: .debug,
                subsystem: "Cast"
            )
        }
    }

    public func setVolume(_ volume: Float) async throws {
        guard let renderingURL = device.dlnaRenderingControlURL else {
            DonbyLogger.shared.log(
                "DLNA receiver \(device.name) does not expose RenderingControl URL",
                level: .debug,
                subsystem: "Cast"
            )
            return
        }
        let desired = Int((min(1.0, max(0.0, volume)) * 100.0).rounded())
        _ = try await sendSOAP(
            url: renderingURL, service: Self.renderingControlService, action: "SetVolume",
            bodyXML: "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>\(desired)</DesiredVolume>"
        )
    }

    public func fetchStatus() async throws -> CastRemoteStatus {
        let controlURL = try requireAVTransportURL()

        let transportXML = try await sendSOAP(
            url: controlURL, service: Self.avTransportService, action: "GetTransportInfo",
            bodyXML: "<InstanceID>0</InstanceID>"
        )
        let positionXML = try await sendSOAP(
            url: controlURL, service: Self.avTransportService, action: "GetPositionInfo",
            bodyXML: "<InstanceID>0</InstanceID>"
        )

        let transportState = CastNetworkUtilities.extractXMLTag("CurrentTransportState", from: transportXML)?.uppercased() ?? "STOPPED"
        let speedText = CastNetworkUtilities.extractXMLTag("CurrentSpeed", from: transportXML) ?? "1"
        let positionSeconds = CastNetworkUtilities.parseDLNATime(
            CastNetworkUtilities.extractXMLTag("RelTime", from: positionXML) ?? "00:00:00"
        )
        let durationSeconds = CastNetworkUtilities.parseDLNATime(
            CastNetworkUtilities.extractXMLTag("TrackDuration", from: positionXML) ?? "00:00:00"
        )

        var volume: Float?
        if let renderingURL = device.dlnaRenderingControlURL,
           let volXML = try? await sendSOAP(
                url: renderingURL, service: Self.renderingControlService, action: "GetVolume",
                bodyXML: "<InstanceID>0</InstanceID><Channel>Master</Channel>"
           ),
           let volText = CastNetworkUtilities.extractXMLTag("CurrentVolume", from: volXML),
           let volInt = Int(volText) {
            volume = min(1.0, max(0.0, Float(volInt) / 100.0))
        }

        let isPlaying = transportState == "PLAYING"
        let isBuffering = transportState == "TRANSITIONING"
        let isEnded = transportState == "STOPPED" || transportState == "NO_MEDIA_PRESENT"
        let parsedSpeed = Double(speedText) ?? 1.0
        let rate: Double = isPlaying ? (parsedSpeed > 0 ? parsedSpeed : 1.0) : 0.0

        return CastRemoteStatus(
            isPlaying: isPlaying,
            isBuffering: isBuffering,
            isEnded: isEnded,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            volume: volume,
            rate: rate
        )
    }

    public func sendSOAP(url: URL, service: String, action: String, bodyXML: String) async throws -> String {
        let envelope = "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
            + "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
            + "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
            + "<s:Body><u:\(action) xmlns:u=\"\(service)\">\(bodyXML)</u:\(action)></s:Body></s:Envelope>"

        guard let payload = envelope.data(using: .utf8) else { throw CastClientError.invalidEndpoint }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.setValue("Donby/1.0 UPnP/1.1", forHTTPHeaderField: "User-Agent")
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpBody = payload

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw CastClientError.connectionFailed(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw CastClientError.connectionFailed("非 HTTP 响应")
        }

        let responseXML = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        if http.statusCode == 500
            || responseXML.localizedCaseInsensitiveContains("UPnPError")
            || responseXML.localizedCaseInsensitiveContains("<faultstring") {
            let summary = [
                CastNetworkUtilities.extractXMLTag("errorCode", from: responseXML),
                CastNetworkUtilities.extractXMLTag("errorDescription", from: responseXML),
                CastNetworkUtilities.extractXMLTag("faultstring", from: responseXML)
            ].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " - ")
            throw CastClientError.soapFault(summary.isEmpty ? "HTTP \(http.statusCode)" : summary)
        }

        guard (200..<300).contains(http.statusCode) else {
            throw CastClientError.httpError(
                status: http.statusCode,
                detail: PlaybackDiagnosticsRedactor.redact(String(responseXML.prefix(200)))
            )
        }
        return responseXML
    }

    private func requireAVTransportURL() throws -> URL {
        guard let url = device.dlnaControlURL else { throw CastClientError.invalidEndpoint }
        return url
    }
}

// MARK: - AirPlay V2 Bridge Client (AVPlayer External Playback)

@MainActor
public final class AirPlayV2BridgeClient: ObservableObject, CastTransportClient {

    public let device: CastDevice?
    public let player: AVPlayer

    private var lastKnownDuration: Double = 0
    private var didPlayToEnd: Bool = false
    private nonisolated(unsafe) var endObserver: NSObjectProtocol?

    public init(device: CastDevice? = nil) {
        self.device = device
        let avPlayer = AVPlayer()
        avPlayer.allowsExternalPlayback = true
        avPlayer.automaticallyWaitsToMinimizeStalling = true
        avPlayer.preventsDisplaySleepDuringVideoPlayback = true
        #if os(iOS) || os(tvOS)
        avPlayer.usesExternalPlaybackWhileExternalScreenIsActive = true
        #endif
        self.player = avPlayer
    }

    deinit {
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func load(
        mediaURL: URL,
        metadata: CastMediaDescriptor,
        subtitleURL: URL?,
        startPosition: Double
    ) async throws {
        _ = subtitleURL
        clearEndObserver()
        didPlayToEnd = false
        lastKnownDuration = max(0, metadata.durationSeconds)

        let item = AVPlayerItem(url: mediaURL)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.didPlayToEnd = true }
        }

        player.replaceCurrentItem(with: item)

        let clampedStart = max(0, startPosition)
        if clampedStart > 0.5 {
            let targetTime = CMTime(seconds: clampedStart, preferredTimescale: 600)
            await withCheckedContinuation { continuation in
                player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                    continuation.resume()
                }
            }
        }

        player.play()
        let safeURL = PlaybackDiagnosticsRedactor.redact(mediaURL.absoluteString)
        DonbyLogger.shared.log(
            "AirPlayV2Bridge load started (\(device?.name ?? "AVRoutePicker")), start=\(String(format: "%.1f", clampedStart))s, url=\(safeURL)",
            level: .info,
            subsystem: "Cast"
        )
    }

    public func play() async throws {
        didPlayToEnd = false
        player.play()
    }

    public func pause() async throws {
        player.pause()
    }

    public func seek(to seconds: Double) async throws {
        didPlayToEnd = false
        let targetTime = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        await withCheckedContinuation { continuation in
            player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                continuation.resume()
            }
        }
    }

    public func stop() async throws {
        clearEndObserver()
        didPlayToEnd = false
        lastKnownDuration = 0
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    public func setVolume(_ volume: Float) async throws {
        let clamped = min(1.0, max(0.0, volume))
        player.isMuted = clamped <= 0.001
        player.volume = clamped
    }

    public func fetchStatus() async throws -> CastRemoteStatus {
        let currentRaw = player.currentTime().seconds
        let positionSeconds = currentRaw.isFinite ? max(0, currentRaw) : 0

        let itemDurationRaw = player.currentItem?.duration.seconds ?? 0
        let durationSeconds: Double
        if itemDurationRaw.isFinite && itemDurationRaw > 0 {
            durationSeconds = itemDurationRaw
            lastKnownDuration = itemDurationRaw
        } else {
            durationSeconds = lastKnownDuration
        }

        let rate = Double(player.rate)
        let isPlaying = player.timeControlStatus == .playing || rate > 0.01
        let isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        let isEnded = didPlayToEnd || (durationSeconds > 2.0 && positionSeconds >= durationSeconds - 0.5 && !isPlaying && !isBuffering)
        let volume: Float = player.isMuted ? 0.0 : player.volume

        return CastRemoteStatus(
            isPlaying: isPlaying,
            isBuffering: isBuffering,
            isEnded: isEnded,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            volume: volume,
            rate: rate
        )
    }

    private func clearEndObserver() {
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
    }
}
