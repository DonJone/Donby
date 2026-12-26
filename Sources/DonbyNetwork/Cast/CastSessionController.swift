import Foundation
import Combine
import AVFoundation
import DonbyCore

@MainActor
public final class DonbyCastController: ObservableObject {
    public static let shared = DonbyCastController()

    @Published public private(set) var discoveredDevices: [CastDevice] = []
    @Published public private(set) var isDiscovering: Bool = false
    @Published public private(set) var activeDevice: CastDevice? = nil
    @Published public private(set) var phase: CastSessionPhase = .idle
    @Published public var deliveryMode: CastDeliveryMode = .auto
    @Published public private(set) var activeDeliverySummary: String = ""
    @Published public private(set) var remoteStatus: CastRemoteStatus = .empty
    @Published public private(set) var lastError: String? = nil
    @Published public private(set) var activeMediaTitle: String? = nil
    @Published public private(set) var activeItemId: String? = nil
    @Published public private(set) var activeWireSpeedMBs: Double = 0.0

    public var airPlayV2Player: AVPlayer { airPlayV2Client.player }
    public var isCastingActive: Bool { phase.isActive && activeDevice != nil }
    public var onPlaybackEnded: (@MainActor () -> Void)?

    private let discovery = CastDeviceDiscovery()
    private let mediaServer = CastLocalMediaServer()
    private let airPlayV2Client = AirPlayV2BridgeClient()
    private var activeClient: (any CastTransportClient)?
    private var activeEndpoints: CastServedEndpoints?
    private var activeEffectiveMeta: CastMediaDescriptor?
    private var activeSubtitleURL: URL?
    private var activeStreamTimeOffset: Double = 0
    private var activeFMP4LastClockUptime: TimeInterval = 0
    private var isReloadingForSeek: Bool = false
    private var cancellables: Set<AnyCancellable> = []
    private var pollingTask: Task<Void, Never>?

    private var sessionGeneration: UInt64 = 0
    private var lastSeekSentUptime: TimeInterval = 0
    private var lastSeekTargetSeconds: Double = 0
    private var lastPauseCommandUptime: TimeInterval = 0
    private var optimisticPausedState: Bool? = nil
    private var lastKnownPositionSeconds: Double = 0
    private var didEmitPlaybackEnded: Bool = false
    private var consecutivePollFailures: Int = 0

    private static let seekSettlingWindow: TimeInterval = 1.5
    private static let playPauseSettlingWindow: TimeInterval = 1.5
    private static let stopTimeoutNanoseconds: UInt64 = 2_000_000_000
    private static let pollIntervalNanoseconds: UInt64 = 1_000_000_000
    private static let maxConsecutivePollFailures = 10

    private init() {
        discovery.$devices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] devices in
                self?.discoveredDevices = devices
            }
            .store(in: &cancellables)

        discovery.$isScanning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] scanning in
                self?.isDiscovering = scanning
            }
            .store(in: &cancellables)
    }

    // MARK: - Device Discovery

    public func startDiscovery() {
        discovery.startDiscovery()
    }

    public func refreshDiscovery() {
        discovery.refreshNow()
    }

    public func stopDiscovery() {
        discovery.stopDiscovery()
    }

    // MARK: - Cast Session Lifecycle

    public func startCasting(
        device: CastDevice,
        media: CastMediaDescriptor,
        source: CastMediaSource,
        subtitle: CastSubtitleAsset? = nil,
        deliveryMode requestedMode: CastDeliveryMode? = nil
    ) async {
        let effectiveMode = requestedMode ?? self.deliveryMode
        self.deliveryMode = effectiveMode

        sessionGeneration &+= 1
        let myGeneration = sessionGeneration

        await tearDownActiveSessionPreservingMode()
        guard sessionGeneration == myGeneration else { return }

        lastError = nil
        activeDevice = device
        activeMediaTitle = media.title
        activeItemId = media.itemId
        activeDeliverySummary = ""
        activeWireSpeedMBs = 0.0
        didEmitPlaybackEnded = false
        consecutivePollFailures = 0
        lastKnownPositionSeconds = max(0, media.startPositionSeconds)
        lastSeekSentUptime = media.startPositionSeconds > 1.0 ? ProcessInfo.processInfo.systemUptime : 0
        lastSeekTargetSeconds = max(0, media.startPositionSeconds)
        lastPauseCommandUptime = 0
        optimisticPausedState = nil
        remoteStatus = CastRemoteStatus(
            isPlaying: false,
            isBuffering: true,
            isEnded: false,
            positionSeconds: max(0, media.startPositionSeconds),
            durationSeconds: max(0, media.durationSeconds),
            volume: remoteStatus.volume,
            rate: 0
        )
        phase = .connecting(deviceName: device.name)

        let lanIP: String?
        if device.protocolKind == .airPlayV2 {
            if !device.host.isEmpty {
                lanIP = CastNetworkUtilities.resolveLocalLANIPv4(forRemoteHost: device.host, port: device.port)
                    ?? CastNetworkUtilities.fallbackLANIPv4()
                    ?? "127.0.0.1"
            } else {
                lanIP = CastNetworkUtilities.fallbackLANIPv4() ?? "127.0.0.1"
            }
        } else {
            lanIP = CastNetworkUtilities.resolveLocalLANIPv4(forRemoteHost: device.host, port: device.port)
                ?? CastNetworkUtilities.fallbackLANIPv4()
        }

        guard let resolvedLANIP = lanIP, !resolvedLANIP.isEmpty else {
            let errMsg = CastServerError.noLANAddress.localizedDescription
            lastError = errMsg
            phase = .failed(message: errMsg)
            activeDevice = nil
            return
        }

        let isLiveOrPlaylist: Bool = {
            if CastMimeTypes.normalizedExtension(from: media.containerExtension) == "m3u8" {
                return true
            }
            if case .remotePassthrough(let url, _) = source,
               CastMimeTypes.normalizedExtension(from: url.pathExtension) == "m3u8" {
                return true
            }
            return false
        }()

        let server = mediaServer
        let resolvedPair = await configureAndLoad(
            device: device,
            lanIP: resolvedLANIP,
            media: media,
            source: source,
            subtitle: subtitle,
            deliveryMode: effectiveMode,
            isLiveOrPlaylist: isLiveOrPlaylist,
            myGeneration: myGeneration,
            server: server
        )

        var finalDevice = device
        var finalEndpoints: CastServedEndpoints
        var finalMeta: CastMediaDescriptor
        var finalClient: any CastTransportClient
        var finalSubURL: URL?
        var autoFallbackTag = ""

        switch resolvedPair {
        case .success(let ok):
            finalEndpoints = ok.endpoints
            finalMeta = ok.meta
            finalClient = ok.client
            finalSubURL = ok.subtitleURL
        case .failure(let primaryError):
            guard sessionGeneration == myGeneration else { return }
            if device.protocolKind == .airPlayV1,
               let siblingDLNA = findSameHostDLNAFallback(for: device) {
                DonbyLogger.shared.log(
                    "AirPlay 1 推送超时/拒绝 (\(device.name))，自动切换至同设备无损 DLNA 通道: \(siblingDLNA.name)",
                    level: .warning,
                    subsystem: "Cast"
                )
                activeDevice = siblingDLNA
                phase = .connecting(deviceName: siblingDLNA.name)
                let fallbackRes = await configureAndLoad(
                    device: siblingDLNA,
                    lanIP: resolvedLANIP,
                    media: media,
                    source: source,
                    subtitle: subtitle,
                    deliveryMode: effectiveMode,
                    isLiveOrPlaylist: isLiveOrPlaylist,
                    myGeneration: myGeneration,
                    server: server
                )
                switch fallbackRes {
                case .success(let ok):
                    finalDevice = siblingDLNA
                    finalEndpoints = ok.endpoints
                    finalMeta = ok.meta
                    finalClient = ok.client
                    finalSubURL = ok.subtitleURL
                    autoFallbackTag = " · 自动切换同机 DLNA"
                case .failure(let fbErr):
                    guard sessionGeneration == myGeneration else { return }
                    let message = fbErr.localizedDescription
                    lastError = message
                    phase = .failed(message: message)
                    activeDevice = nil
                    activeClient = nil
                    return
                }
            } else {
                let message = primaryError.localizedDescription
                lastError = message
                phase = .failed(message: message)
                activeDevice = nil
                activeClient = nil
                DonbyLogger.shared.log(
                    "投屏推送加载失败 (\(device.name)): \(PlaybackDiagnosticsRedactor.redact(message))",
                    level: .error,
                    subsystem: "Cast"
                )
                return
            }
        }

        guard sessionGeneration == myGeneration else {
            await stopClientWithTimeout(finalClient)
            await Task.detached { server.clearSession() }.value
            return
        }

        activeDevice = finalDevice
        activeClient = finalClient
        activeEndpoints = finalEndpoints
        activeEffectiveMeta = finalMeta
        activeSubtitleURL = finalSubURL
        if finalEndpoints.routeDecision.isContinuousRemuxStream {
            activeStreamTimeOffset = max(0, media.startPositionSeconds)
            activeFMP4LastClockUptime = ProcessInfo.processInfo.systemUptime
        } else {
            activeStreamTimeOffset = 0
            activeFMP4LastClockUptime = 0
        }
        activeDeliverySummary = formatDeliverySummary(endpoints: finalEndpoints) + autoFallbackTag
        remoteStatus.durationSeconds = max(remoteStatus.durationSeconds, finalMeta.durationSeconds)
        remoteStatus.isPlaying = true
        remoteStatus.isBuffering = false
        remoteStatus.rate = 1.0
        phase = .playing(deviceName: finalDevice.name)

        DonbyLogger.shared.log(
            "投屏已启动 -> \(finalDevice.name) [\(finalDevice.protocolBadge)] \(activeDeliverySummary)",
            level: .info,
            subsystem: "Cast"
        )
        startPollingLoop(generation: myGeneration, device: finalDevice, client: finalClient)
    }

    private struct LoadedCastPipeline {
        let endpoints: CastServedEndpoints
        let meta: CastMediaDescriptor
        let client: any CastTransportClient
        let subtitleURL: URL?
    }

    private func configureAndLoad(
        device: CastDevice,
        lanIP: String,
        media: CastMediaDescriptor,
        source: CastMediaSource,
        subtitle: CastSubtitleAsset?,
        deliveryMode: CastDeliveryMode,
        isLiveOrPlaylist: Bool,
        myGeneration: UInt64,
        server: CastLocalMediaServer
    ) async -> Result<LoadedCastPipeline, Error> {
        let plannedRoute = CastRoutePlanner.plan(
            protocolKind: device.protocolKind,
            containerExtension: media.containerExtension,
            videoCodec: media.videoCodec,
            audioCodec: media.audioCodec,
            deliveryMode: deliveryMode,
            hasSubtitle: subtitle != nil,
            isLiveOrPlaylistSource: isLiveOrPlaylist
        )
        let endpoints: CastServedEndpoints
        do {
            endpoints = try await Task.detached(priority: .userInitiated) {
                if server.listeningPort == 0 { _ = try server.start() }
                return try server.configureSession(
                    lanIP: lanIP, source: source, metadata: media, routeDecision: plannedRoute, subtitle: subtitle
                )
            }.value
        } catch {
            return .failure(error)
        }
        guard sessionGeneration == myGeneration else {
            await Task.detached { server.clearSession() }.value
            return .failure(CancellationError())
        }

        let effectiveDuration = endpoints.probedDuration > 0.5 ? endpoints.probedDuration : media.durationSeconds
        let effectiveContainerExt: String
        switch endpoints.routeDecision {
        case .losslessHLS: effectiveContainerExt = "m3u8"
        case .losslessFragmentedMP4: effectiveContainerExt = "mp4"
        case .burnedInSubtitleTS: effectiveContainerExt = "ts"
        case .directRange(_, let ext): effectiveContainerExt = ext.isEmpty ? media.containerExtension : ext
        }

        let effectiveMeta = CastMediaDescriptor(
            itemId: media.itemId, title: media.title, subtitle: media.subtitle, artworkURL: media.artworkURL,
            durationSeconds: effectiveDuration, containerExtension: effectiveContainerExt,
            videoCodec: media.videoCodec, audioCodec: media.audioCodec,
            startPositionSeconds: media.startPositionSeconds, preferredAudioStreamIndex: media.preferredAudioStreamIndex
        )
        let client = makeClient(for: device)
        let subtitleURL: URL? = {
            if case .burnedInSubtitleTS = endpoints.routeDecision { return nil }
            return device.protocolKind == .dlna ? endpoints.subtitleSRTURL : endpoints.subtitleVTTURL
        }()
        do {
            try await client.load(mediaURL: endpoints.mediaURL, metadata: effectiveMeta, subtitleURL: subtitleURL, startPosition: media.startPositionSeconds)
            return .success(LoadedCastPipeline(endpoints: endpoints, meta: effectiveMeta, client: client, subtitleURL: subtitleURL))
        } catch {
            await stopClientWithTimeout(client)
            await Task.detached { server.clearSession() }.value
            return .failure(error)
        }
    }

    private func findSameHostDLNAFallback(for device: CastDevice) -> CastDevice? {
        let sameHost = discoveredDevices.filter { $0.protocolKind == .dlna && $0.host == device.host }
        guard !sameHost.isEmpty else { return nil }
        if let exactName = sameHost.first(where: { $0.name.caseInsensitiveCompare(device.name) == .orderedSame }) {
            return exactName
        }
        return sameHost.first(where: { !$0.name.contains("奇异果") }) ?? sameHost.first
    }

    // MARK: - Transport Controls

    public func togglePlayPause() {
        let currentlyPaused: Bool
        switch phase {
        case .paused:
            currentlyPaused = true
        case .playing:
            currentlyPaused = false
        default:
            currentlyPaused = !remoteStatus.isPlaying
        }
        setPaused(!currentlyPaused)
    }

    public func setPaused(_ paused: Bool) {
        guard let client = activeClient, let device = activeDevice else { return }
        let generation = sessionGeneration

        optimisticPausedState = paused
        lastPauseCommandUptime = ProcessInfo.processInfo.systemUptime
        remoteStatus.isPlaying = !paused
        remoteStatus.isBuffering = false
        remoteStatus.rate = paused ? 0.0 : 1.0
        phase = paused ? .paused(deviceName: device.name) : .playing(deviceName: device.name)

        Task { @MainActor [weak self] in
            do {
                if paused {
                    try await client.pause()
                } else {
                    try await client.play()
                }
            } catch {
                guard let self, self.sessionGeneration == generation else { return }
                self.lastError = error.localizedDescription
                DonbyLogger.shared.log(
                    "投屏播放状态切换失败 (paused=\(paused)): \(PlaybackDiagnosticsRedactor.redact(error.localizedDescription))",
                    level: .warning,
                    subsystem: "Cast"
                )
            }
        }
    }

    public func seek(to seconds: Double) {
        guard let client = activeClient else { return }
        let generation = sessionGeneration
        let duration = remoteStatus.durationSeconds
        let clamped = duration > 1.0 ? min(max(0, seconds), duration) : max(0, seconds)

        lastSeekSentUptime = ProcessInfo.processInfo.systemUptime
        lastSeekTargetSeconds = clamped
        lastKnownPositionSeconds = clamped
        remoteStatus.positionSeconds = clamped

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let endpoints = self.activeEndpoints,
                   endpoints.routeDecision.isContinuousRemuxStream,
                   let meta = self.activeEffectiveMeta {
                    var comps = URLComponents(url: endpoints.mediaURL, resolvingAgainstBaseURL: false)
                    comps?.queryItems = [URLQueryItem(name: "t", value: String(format: "%.3f", clamped))]
                    if let seekURL = comps?.url {
                        self.isReloadingForSeek = true
                        self.activeStreamTimeOffset = clamped
                        self.activeFMP4LastClockUptime = ProcessInfo.processInfo.systemUptime
                        defer { self.isReloadingForSeek = false; self.lastSeekSentUptime = ProcessInfo.processInfo.systemUptime }
                        try await client.load(mediaURL: seekURL, metadata: meta, subtitleURL: self.activeSubtitleURL, startPosition: clamped)
                        return
                    }
                }
                try await client.seek(to: clamped)
            } catch {
                guard self.sessionGeneration == generation else { return }
                self.lastError = error.localizedDescription
                DonbyLogger.shared.log(
                    "投屏跳转失败 (target=\(String(format: "%.1f", clamped))s): \(PlaybackDiagnosticsRedactor.redact(error.localizedDescription))",
                    level: .warning,
                    subsystem: "Cast"
                )
            }
        }
    }

    public func setVolume(_ volume: Float) {
        guard let client = activeClient else { return }
        let generation = sessionGeneration
        let clamped = max(0.0, min(1.0, volume))
        remoteStatus.volume = clamped

        Task { @MainActor [weak self] in
            do {
                try await client.setVolume(clamped)
            } catch {
                guard let self, self.sessionGeneration == generation else { return }
                DonbyLogger.shared.log(
                    "投屏音量设置失败: \(PlaybackDiagnosticsRedactor.redact(error.localizedDescription))",
                    level: .debug,
                    subsystem: "Cast"
                )
            }
        }
    }

    public func switchDeliveryMode(
        _ mode: CastDeliveryMode,
        media: CastMediaDescriptor,
        source: CastMediaSource,
        subtitle: CastSubtitleAsset? = nil
    ) async {
        deliveryMode = mode
        guard let device = activeDevice else { return }

        let resumePos = max(remoteStatus.positionSeconds, lastKnownPositionSeconds)
        let resumedMedia = CastMediaDescriptor(
            itemId: media.itemId,
            title: media.title,
            subtitle: media.subtitle,
            artworkURL: media.artworkURL,
            durationSeconds: media.durationSeconds,
            containerExtension: media.containerExtension,
            videoCodec: media.videoCodec,
            audioCodec: media.audioCodec,
            startPositionSeconds: resumePos > 0.5 ? resumePos : media.startPositionSeconds,
            preferredAudioStreamIndex: media.preferredAudioStreamIndex
        )
        await startCasting(
            device: device,
            media: resumedMedia,
            source: source,
            subtitle: subtitle,
            deliveryMode: mode
        )
    }

    @discardableResult
    public func stopCasting() async -> Double {
        sessionGeneration &+= 1
        let finalPosition = max(remoteStatus.positionSeconds, lastKnownPositionSeconds)

        await tearDownActiveSessionPreservingMode()

        phase = .idle
        activeDevice = nil
        activeEndpoints = nil
        activeEffectiveMeta = nil
        activeSubtitleURL = nil
        activeStreamTimeOffset = 0
        activeFMP4LastClockUptime = 0
        isReloadingForSeek = false
        activeDeliverySummary = ""
        remoteStatus = .empty
        activeMediaTitle = nil
        activeItemId = nil
        activeWireSpeedMBs = 0.0
        lastError = nil
        didEmitPlaybackEnded = false
        lastKnownPositionSeconds = 0
        consecutivePollFailures = 0
        lastSeekSentUptime = 0
        lastPauseCommandUptime = 0
        optimisticPausedState = nil

        return finalPosition
    }

    // MARK: - Private Polling & Teardown Helpers

    private func makeClient(for device: CastDevice) -> any CastTransportClient {
        switch device.protocolKind {
        case .airPlayV1:
            return AirPlayV1CastClient(device: device)
        case .dlna:
            return DLNACastClient(device: device)
        case .airPlayV2:
            return airPlayV2Client
        }
    }

    private func formatDeliverySummary(endpoints: CastServedEndpoints) -> String {
        switch endpoints.routeDecision {
        case .directRange(_, let ext):
            let tag = ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).uppercased()
            return tag.isEmpty ? endpoints.routeDecision.displaySummary : "\(endpoints.routeDecision.displaySummary) (\(tag))"
        case .losslessFragmentedMP4(let transcodeAudio):
            if transcodeAudio || endpoints.probedAudioNeedsTranscode {
                return CastRouteDecision.losslessFragmentedMP4(transcodeAudioToAAC: true).displaySummary
            }
            return CastRouteDecision.losslessFragmentedMP4(transcodeAudioToAAC: false).displaySummary
        case .losslessHLS(let transcodeAudio):
            if transcodeAudio || endpoints.probedAudioNeedsTranscode {
                return CastRouteDecision.losslessHLS(transcodeAudioToAAC: true).displaySummary
            }
            return CastRouteDecision.losslessHLS(transcodeAudioToAAC: false).displaySummary
        case .burnedInSubtitleTS:
            return endpoints.routeDecision.displaySummary
        }
    }

    private func startPollingLoop(generation: UInt64, device: CastDevice, client: any CastTransportClient) {
        pollingTask?.cancel()
        pollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds)
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { break }

                self.activeWireSpeedMBs = self.mediaServer.activeTurboWireSpeedMBs

                do {
                    let polled = try await client.fetchStatus()
                    guard !Task.isCancelled, self.sessionGeneration == generation else { break }
                    self.applyPolledStatus(polled, device: device)
                    if self.phase == .stopped {
                        break
                    }
                } catch {
                    guard !Task.isCancelled, self.sessionGeneration == generation else { break }
                    self.consecutivePollFailures += 1
                    DonbyLogger.shared.log(
                        "投屏状态轮询失败 (\(self.consecutivePollFailures)/\(Self.maxConsecutivePollFailures)): \(PlaybackDiagnosticsRedactor.redact(error.localizedDescription))",
                        level: .debug,
                        subsystem: "Cast"
                    )
                    if self.consecutivePollFailures >= Self.maxConsecutivePollFailures {
                        let msg = "投屏设备连接中断：\(device.name)"
                        self.lastError = msg
                        self.phase = .failed(message: msg)
                        break
                    }
                }
            }
        }
    }

    private func applyPolledStatus(_ polled: CastRemoteStatus, device: CastDevice) {
        consecutivePollFailures = 0
        let now = ProcessInfo.processInfo.systemUptime
        var merged = polled
        let isFMP4Stream: Bool = activeEndpoints?.routeDecision.isContinuousRemuxStream ?? false
        if isFMP4Stream {
            if merged.positionSeconds > 0.05 {
                merged.positionSeconds += activeStreamTimeOffset
                activeFMP4LastClockUptime = now
            } else if merged.isPlaying && !merged.isBuffering {
                let dt = activeFMP4LastClockUptime > 0 ? min(3.0, max(0, now - activeFMP4LastClockUptime)) : 0
                activeFMP4LastClockUptime = now
                let advanced = max(lastKnownPositionSeconds, activeStreamTimeOffset) + dt
                let capDur = max(activeEffectiveMeta?.durationSeconds ?? 0, remoteStatus.durationSeconds)
                merged.positionSeconds = capDur > 1.0 ? min(capDur, advanced) : advanced
            } else {
                activeFMP4LastClockUptime = now
                merged.positionSeconds = max(lastKnownPositionSeconds, activeStreamTimeOffset)
            }
        } else if activeStreamTimeOffset > 0.01 && merged.positionSeconds >= 0 {
            merged.positionSeconds += activeStreamTimeOffset
        }

        let settleWindow: TimeInterval = isFMP4Stream ? 4.0 : Self.seekSettlingWindow
        if isReloadingForSeek || (now - lastSeekSentUptime < settleWindow) {
            if isReloadingForSeek || (!merged.isPlaying && merged.isEnded) {
                merged.isEnded = false
                merged.isBuffering = !merged.isPlaying
            }
            if !merged.isPlaying || merged.positionSeconds < lastSeekTargetSeconds - 0.5 {
                merged.positionSeconds = lastSeekTargetSeconds
            }
        } else if merged.positionSeconds > 0.1 || (!merged.isEnded && merged.durationSeconds > 0) {
            lastKnownPositionSeconds = max(0, merged.positionSeconds)
        }

        let probedDur = activeEffectiveMeta?.durationSeconds ?? 0
        if max(probedDur, remoteStatus.durationSeconds) > merged.durationSeconds + 2.0 {
            merged.durationSeconds = max(probedDur, remoteStatus.durationSeconds)
        }
        if merged.volume == nil {
            merged.volume = remoteStatus.volume
        }

        if let expectedPaused = optimisticPausedState,
           now - lastPauseCommandUptime < Self.playPauseSettlingWindow {
            merged.isPlaying = !expectedPaused
            merged.rate = expectedPaused ? 0.0 : max(1.0, merged.rate)
        } else {
            optimisticPausedState = nil
        }

        remoteStatus = merged

        if merged.isEnded {
            if !didEmitPlaybackEnded {
                didEmitPlaybackEnded = true
                let genBefore = sessionGeneration
                onPlaybackEnded?()
                if sessionGeneration != genBefore {
                    return
                }
            }
            phase = .stopped
            return
        }

        if merged.isBuffering {
            phase = .buffering(deviceName: device.name)
        } else if merged.isPlaying {
            phase = .playing(deviceName: device.name)
        } else {
            phase = .paused(deviceName: device.name)
        }
    }

    private func tearDownActiveSessionPreservingMode() async {
        pollingTask?.cancel()
        pollingTask = nil

        let oldClient = activeClient
        activeClient = nil
        if let oldClient {
            await stopClientWithTimeout(oldClient)
        }

        let server = mediaServer
        await Task.detached(priority: .userInitiated) {
            server.clearSession()
        }.value
    }

    private func stopClientWithTimeout(_ client: any CastTransportClient) async {
        let timeoutNs = Self.stopTimeoutNanoseconds
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try? await client.stop()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNs)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }
}
