import Foundation
#if canImport(AVFAudio)
import AVFAudio
#endif
#if canImport(CoreAudio)
import CoreAudio
#endif
#if canImport(MediaPlayer)
import MediaPlayer
#endif

// MARK: - Audio Route Models & Injectable Backends

/// Snapshot of the active macOS default audio output device.
public struct AudioOutputDeviceDescriptor: Equatable, Sendable {
    public let deviceID: UInt32
    public let name: String
    public let isBluetooth: Bool

    public init(deviceID: UInt32, name: String, isBluetooth: Bool = false) {
        self.deviceID = deviceID
        self.name = name
        self.isBluetooth = isBluetooth
    }

    public static let arbitratedRouteChange = AudioOutputDeviceDescriptor(
        deviceID: 0,
        name: "Arbitrated Audio Route",
        isBluetooth: true
    )

    public var displaySummary: String {
        isBluetooth ? "\(name) [Bluetooth]" : name
    }
}

/// Result of a bounded `AVAudioRoutingArbiter.begin(category: .playback)` request.
public struct AudioRouteArbitrationOutcome: Equatable, Sendable {
    public let defaultDeviceChanged: Bool
    public let timedOut: Bool
    public let errorDescription: String?

    public init(defaultDeviceChanged: Bool, timedOut: Bool, errorDescription: String?) {
        self.defaultDeviceChanged = defaultDeviceChanged
        self.timedOut = timedOut
        self.errorDescription = errorDescription
    }
}

/// Track metadata published to macOS `MPNowPlayingInfoCenter`.
public struct NowPlayingTrackMetadata: Equatable, Sendable {
    public let title: String
    public let subtitle: String?
    public let durationSeconds: Double
    public let elapsedSeconds: Double
    public let playbackRate: Float
    public let isPlaying: Bool
    public let isStopped: Bool

    public init(
        title: String,
        subtitle: String? = nil,
        durationSeconds: Double,
        elapsedSeconds: Double,
        playbackRate: Float,
        isPlaying: Bool,
        isStopped: Bool = false
    ) {
        self.title = title
        self.subtitle = subtitle
        self.durationSeconds = durationSeconds
        self.elapsedSeconds = elapsedSeconds
        self.playbackRate = playbackRate
        self.isPlaying = isPlaying
        self.isStopped = isStopped
    }
}

/// Abstract backend for macOS AirPods / Beats automatic routing arbitration (`AVAudioRoutingArbiter`).
public protocol AudioRoutingArbiterBackend: AnyObject, Sendable {
    func beginPlayback(completion: @escaping @Sendable (Bool, Error?) -> Void)
    func leave()
}

/// Abstract backend monitoring system default audio output device transitions (`CoreAudio`).
public protocol AudioOutputDeviceMonitorBackend: AnyObject, Sendable {
    func start(onDeviceChanged: @escaping @Sendable (AudioOutputDeviceDescriptor) -> Void)
    func stop()
}

/// Abstract backend for `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`.
public protocol NowPlayingSessionBackend: AnyObject, Sendable {
    func registerCommands(
        onPlay: @escaping @MainActor () -> Void,
        onPause: @escaping @MainActor () -> Void,
        onTogglePlayPause: @escaping @MainActor () -> Void
    )
    func unregisterCommands()
    func update(metadata: NowPlayingTrackMetadata)
    func clear()
}

private enum AudioRouteTestEnvironment {
    static var isMutedTestHarness: Bool {
        ProcessInfo.processInfo.environment["DONBY_TEST_MUTED"] == "1"
    }
}

/// Production macOS backend wrapping `AVAudioRoutingArbiter.shared`.
public final class SystemAudioRoutingArbiterBackend: AudioRoutingArbiterBackend, @unchecked Sendable {
    public init() {}

    public func beginPlayback(completion: @escaping @Sendable (Bool, Error?) -> Void) {
        if AudioRouteTestEnvironment.isMutedTestHarness {
            completion(false, nil)
            return
        }
        #if canImport(AVFAudio) && os(macOS)
        AVAudioRoutingArbiter.shared.begin(category: .playback) { defaultDeviceChanged, error in
            completion(defaultDeviceChanged, error)
        }
        #else
        completion(false, nil)
        #endif
    }

    public func leave() {
        if AudioRouteTestEnvironment.isMutedTestHarness { return }
        #if canImport(AVFAudio) && os(macOS)
        AVAudioRoutingArbiter.shared.leave()
        #endif
    }
}

/// Production macOS backend observing `kAudioHardwarePropertyDefaultOutputDevice`.
public final class SystemCoreAudioOutputDeviceMonitor: AudioOutputDeviceMonitorBackend, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.don.Donby.audio-route-monitor")
    private let stateLock = NSLock()
    private var lastDeviceID: UInt32 = 0
    #if canImport(CoreAudio) && os(macOS)
    private var listenerBlock: AudioObjectPropertyListenerBlock? = nil
    #endif

    public init() {}

    deinit {
        stop()
    }

    public func start(onDeviceChanged: @escaping @Sendable (AudioOutputDeviceDescriptor) -> Void) {
        if AudioRouteTestEnvironment.isMutedTestHarness { return }
        #if canImport(CoreAudio) && os(macOS)
        stop()
        let initial = Self.queryDefaultOutputDevice()
        stateLock.lock()
        lastDeviceID = initial.deviceID
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let current = Self.queryDefaultOutputDevice()
            guard current.deviceID != 0 else { return }
            self.stateLock.lock()
            let changed = current.deviceID != self.lastDeviceID
            if changed {
                self.lastDeviceID = current.deviceID
            }
            self.stateLock.unlock()
            if changed {
                onDeviceChanged(current)
            }
        }
        listenerBlock = block
        stateLock.unlock()
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            block
        )
        #endif
    }

    public func stop() {
        #if canImport(CoreAudio) && os(macOS)
        stateLock.lock()
        let block = listenerBlock
        listenerBlock = nil
        stateLock.unlock()
        if let block {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                queue,
                block
            )
        }
        #endif
    }

    #if canImport(CoreAudio) && os(macOS)
    private static func queryDefaultOutputDevice() -> AudioOutputDeviceDescriptor {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let st = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard st == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return AudioOutputDeviceDescriptor(deviceID: 0, name: "Unknown", isBluetooth: false)
        }

        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let name: String
        if AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &nameRef) == noErr,
           let cfName = nameRef?.takeRetainedValue() {
            name = cfName as String
        } else {
            name = "Device \(deviceID)"
        }

        var transport: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isBT = false
        if AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transport) == noErr {
            isBT = (transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
        }
        return AudioOutputDeviceDescriptor(deviceID: deviceID, name: name, isBluetooth: isBT)
    }
    #endif
}

/// Production macOS backend integrating `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`.
public final class SystemNowPlayingSessionBackend: NowPlayingSessionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var playToken: Any? = nil
    private var pauseToken: Any? = nil
    private var toggleToken: Any? = nil

    public init() {}

    deinit {
        unregisterCommands()
    }

    public func registerCommands(
        onPlay: @escaping @MainActor () -> Void,
        onPause: @escaping @MainActor () -> Void,
        onTogglePlayPause: @escaping @MainActor () -> Void
    ) {
        if AudioRouteTestEnvironment.isMutedTestHarness { return }
        #if canImport(MediaPlayer) && os(macOS)
        unregisterCommands()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true

        let pTok = center.playCommand.addTarget { _ in
            Task { @MainActor in onPlay() }
            return .success
        }
        let paTok = center.pauseCommand.addTarget { _ in
            Task { @MainActor in onPause() }
            return .success
        }
        let tTok = center.togglePlayPauseCommand.addTarget { _ in
            Task { @MainActor in onTogglePlayPause() }
            return .success
        }
        lock.lock()
        playToken = pTok
        pauseToken = paTok
        toggleToken = tTok
        lock.unlock()
        #endif
    }

    public func unregisterCommands() {
        #if canImport(MediaPlayer) && os(macOS)
        lock.lock()
        let pTok = playToken
        let paTok = pauseToken
        let tTok = toggleToken
        playToken = nil
        pauseToken = nil
        toggleToken = nil
        lock.unlock()

        guard pTok != nil || paTok != nil || tTok != nil else { return }
        let center = MPRemoteCommandCenter.shared()
        if let pTok { center.playCommand.removeTarget(pTok) }
        if let paTok { center.pauseCommand.removeTarget(paTok) }
        if let tTok { center.togglePlayPauseCommand.removeTarget(tTok) }
        center.playCommand.isEnabled = false
        center.pauseCommand.isEnabled = false
        center.togglePlayPauseCommand.isEnabled = false
        #endif
    }

    public func update(metadata: NowPlayingTrackMetadata) {
        if AudioRouteTestEnvironment.isMutedTestHarness { return }
        #if canImport(MediaPlayer) && os(macOS)
        let center = MPNowPlayingInfoCenter.default()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: metadata.title,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(metadata.playbackRate),
            MPNowPlayingInfoPropertyPlaybackRate: metadata.isPlaying ? Double(metadata.playbackRate) : 0.0
        ]
        if let subtitle = metadata.subtitle, !subtitle.isEmpty {
            info[MPMediaItemPropertyArtist] = subtitle
        }
        if metadata.durationSeconds.isFinite && metadata.durationSeconds > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = metadata.durationSeconds
        }
        if metadata.elapsedSeconds.isFinite && metadata.elapsedSeconds >= 0 {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = metadata.elapsedSeconds
        }
        center.nowPlayingInfo = info
        if metadata.isStopped {
            center.playbackState = .stopped
        } else {
            center.playbackState = metadata.isPlaying ? .playing : .paused
        }
        #endif
    }

    public func clear() {
        if AudioRouteTestEnvironment.isMutedTestHarness { return }
        #if canImport(MediaPlayer) && os(macOS)
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        #endif
    }
}

// MARK: - PlaybackAudioRouteCoordinator

/// Per-session coordinator participating in macOS AirPods Automatic Switching (`AVAudioRoutingArbiter`),
/// system media presence (`MPNowPlayingInfoCenter` / `MPRemoteCommandCenter`), and CoreAudio default
/// output device change observation.
@MainActor
public final class PlaybackAudioRouteCoordinator {
    private nonisolated let arbiter: AudioRoutingArbiterBackend
    private nonisolated let deviceMonitor: AudioOutputDeviceMonitorBackend
    private nonisolated let nowPlaying: NowPlayingSessionBackend
    private nonisolated let pauseLeaveDelayNanoseconds: UInt64
    private nonisolated let defaultArbitrationTimeoutNanoseconds: UInt64

    public private(set) var isArbitratingResume: Bool = false
    private var isSessionActive: Bool = false
    private var isArbitrationActive: Bool = false
    private var isCurrentlyPlaying: Bool = false
    private var needsFreshLeaveBeforeBegin: Bool = false
    private var arbitrationGeneration: UInt64 = 0
    private var pendingLeaveTask: Task<Void, Never>? = nil
    private var pendingTimeoutTask: Task<Void, Never>? = nil

    private var onDefaultOutputDeviceChanged: (@MainActor (AudioOutputDeviceDescriptor) -> Void)? = nil

    public nonisolated init(
        arbiter: AudioRoutingArbiterBackend = SystemAudioRoutingArbiterBackend(),
        deviceMonitor: AudioOutputDeviceMonitorBackend = SystemCoreAudioOutputDeviceMonitor(),
        nowPlaying: NowPlayingSessionBackend = SystemNowPlayingSessionBackend(),
        pauseLeaveDelayNanoseconds: UInt64 = 3_000_000_000,
        defaultArbitrationTimeoutNanoseconds: UInt64 = 1_500_000_000
    ) {
        self.arbiter = arbiter
        self.deviceMonitor = deviceMonitor
        self.nowPlaying = nowPlaying
        self.pauseLeaveDelayNanoseconds = pauseLeaveDelayNanoseconds
        self.defaultArbitrationTimeoutNanoseconds = defaultArbitrationTimeoutNanoseconds
    }

    deinit {
        pendingLeaveTask?.cancel()
        pendingTimeoutTask?.cancel()
        deviceMonitor.stop()
        nowPlaying.unregisterCommands()
        nowPlaying.clear()
        if isArbitrationActive {
            arbiter.leave()
        }
    }

    public func activateSession(
        onDefaultOutputDeviceChanged: @escaping @MainActor (AudioOutputDeviceDescriptor) -> Void,
        onRemotePlay: @escaping @MainActor () -> Void,
        onRemotePause: @escaping @MainActor () -> Void,
        onRemoteTogglePlayPause: @escaping @MainActor () -> Void
    ) {
        self.onDefaultOutputDeviceChanged = onDefaultOutputDeviceChanged
        let wasActive = isSessionActive
        isSessionActive = true
        nowPlaying.registerCommands(
            onPlay: onRemotePlay,
            onPause: onRemotePause,
            onTogglePlayPause: onRemoteTogglePlayPause
        )
        if !wasActive {
            deviceMonitor.start { [weak self] descriptor in
                Task { @MainActor [weak self] in
                    self?.handleSystemDefaultOutputDeviceChanged(descriptor)
                }
            }
        }
    }

    /// Requests macOS Bluetooth audio routing arbitration (e.g., reclaiming AirPods from iPhone)
    /// with a bounded safety timeout so playback never stalls if arbitration is slow.
    public func beginPlaybackArbitration(
        isResume: Bool,
        timeoutNanoseconds: UInt64? = nil,
        completion: @escaping @MainActor (AudioRouteArbitrationOutcome) -> Void
    ) {
        pendingLeaveTask?.cancel()
        pendingLeaveTask = nil
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil

        arbitrationGeneration &+= 1
        let expectedGen = arbitrationGeneration
        isCurrentlyPlaying = true
        isArbitratingResume = isResume

        if isArbitrationActive && needsFreshLeaveBeforeBegin {
            arbiter.leave()
            isArbitrationActive = false
            needsFreshLeaveBeforeBegin = false
        }
        isArbitrationActive = true

        final class DeliveryState: @unchecked Sendable {
            var delivered = false
        }
        let delivery = DeliveryState()

        let timeoutNs = timeoutNanoseconds ?? defaultArbitrationTimeoutNanoseconds
        if timeoutNs > 0 {
            pendingTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled,
                      let self,
                      self.arbitrationGeneration == expectedGen,
                      self.isCurrentlyPlaying,
                      !delivery.delivered else { return }
                delivery.delivered = true
                self.pendingTimeoutTask = nil
                self.isArbitratingResume = false
                completion(AudioRouteArbitrationOutcome(
                    defaultDeviceChanged: false,
                    timedOut: true,
                    errorDescription: nil
                ))
            }
        }

        arbiter.beginPlayback { [weak self] defaultDeviceChanged, error in
            let errDesc = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.arbitrationGeneration == expectedGen, self.isCurrentlyPlaying else {
                    // Playback was paused or stopped before arbitration finished.
                    if !self.isSessionActive && self.isArbitrationActive {
                        self.arbiter.leave()
                        self.isArbitrationActive = false
                        self.needsFreshLeaveBeforeBegin = false
                    }
                    return
                }
                if delivery.delivered {
                    // Timeout already started playback; if AirPods finished switching right after,
                    // hot-swap the active AudioQueue onto the newly claimed route.
                    if defaultDeviceChanged {
                        self.onDefaultOutputDeviceChanged?(.arbitratedRouteChange)
                    }
                    return
                }
                delivery.delivered = true
                self.pendingTimeoutTask?.cancel()
                self.pendingTimeoutTask = nil
                self.isArbitratingResume = false
                self.needsFreshLeaveBeforeBegin = false
                completion(AudioRouteArbitrationOutcome(
                    defaultDeviceChanged: defaultDeviceChanged,
                    timedOut: false,
                    errorDescription: errDesc
                ))
            }
        }
    }

    public func didPause(metadata: NowPlayingTrackMetadata?) {
        arbitrationGeneration &+= 1
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil
        isArbitratingResume = false
        isCurrentlyPlaying = false

        if let metadata {
            nowPlaying.update(metadata: metadata)
        }

        // Apple recommends not calling leave() on momentary pauses; release after a short grace period
        // so other Apple devices (e.g. iPhone) and subsequent Mac resumes arbitrate cleanly.
        pendingLeaveTask?.cancel()
        let delayNs = pauseLeaveDelayNanoseconds
        pendingLeaveTask = Task { @MainActor [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self, !self.isCurrentlyPlaying else { return }
            self.pendingLeaveTask = nil
            if self.isArbitrationActive {
                self.arbiter.leave()
                self.isArbitrationActive = false
                self.needsFreshLeaveBeforeBegin = false
            }
        }
    }

    public func didStopOrEnd(clearNowPlaying: Bool, metadata: NowPlayingTrackMetadata? = nil) {
        arbitrationGeneration &+= 1
        pendingLeaveTask?.cancel()
        pendingLeaveTask = nil
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil
        isArbitratingResume = false
        isCurrentlyPlaying = false

        if isArbitrationActive {
            arbiter.leave()
            isArbitrationActive = false
            needsFreshLeaveBeforeBegin = false
        }
        if clearNowPlaying {
            nowPlaying.clear()
        } else if let metadata {
            nowPlaying.update(metadata: metadata)
        }
    }

    public func updateNowPlaying(_ metadata: NowPlayingTrackMetadata) {
        nowPlaying.update(metadata: metadata)
    }

    public func deactivateSession() {
        arbitrationGeneration &+= 1
        pendingLeaveTask?.cancel()
        pendingLeaveTask = nil
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil
        isArbitratingResume = false
        isCurrentlyPlaying = false
        isSessionActive = false
        onDefaultOutputDeviceChanged = nil
        deviceMonitor.stop()
        nowPlaying.unregisterCommands()
        nowPlaying.clear()
        if isArbitrationActive {
            arbiter.leave()
            isArbitrationActive = false
            needsFreshLeaveBeforeBegin = false
        }
    }

    private func handleSystemDefaultOutputDeviceChanged(_ descriptor: AudioOutputDeviceDescriptor) {
        guard isSessionActive else { return }
        if !isCurrentlyPlaying {
            // Audio output left while paused (e.g., AirPods moved to iPhone). Leave arbitration right away
            // so the next Play action is guaranteed a fresh AVAudioRoutingArbiter round.
            pendingLeaveTask?.cancel()
            pendingLeaveTask = nil
            if isArbitrationActive {
                arbiter.leave()
                isArbitrationActive = false
                needsFreshLeaveBeforeBegin = false
            }
        } else {
            // Output switched while playing; force leave + begin on the next resume even after a brief pause.
            needsFreshLeaveBeforeBegin = true
        }
        onDefaultOutputDeviceChanged?(descriptor)
    }
}
