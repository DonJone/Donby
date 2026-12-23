import Foundation
#if canImport(MediaPlayer)
import MediaPlayer
#endif

/// Track metadata published to macOS `MPNowPlayingInfoCenter`.
public struct NowPlayingTrackMetadata: Equatable, Sendable {
    public let title: String
    public let subtitle: String?
    public let durationSeconds: Double
    public let elapsedSeconds: Double
    public let playbackRate: Float
    public let isPlaying: Bool
    public let isStopped: Bool
    public let queueIndex: Int?
    public let queueCount: Int?
    public let canPreviousTrack: Bool
    public let canNextTrack: Bool

    public init(
        title: String,
        subtitle: String? = nil,
        durationSeconds: Double,
        elapsedSeconds: Double,
        playbackRate: Float,
        isPlaying: Bool,
        isStopped: Bool = false,
        queueIndex: Int? = nil,
        queueCount: Int? = nil,
        canPreviousTrack: Bool = false,
        canNextTrack: Bool = false
    ) {
        self.title = title
        self.subtitle = subtitle
        self.durationSeconds = durationSeconds
        self.elapsedSeconds = elapsedSeconds
        self.playbackRate = playbackRate
        self.isPlaying = isPlaying
        self.isStopped = isStopped
        self.queueIndex = queueIndex
        self.queueCount = queueCount
        self.canPreviousTrack = canPreviousTrack
        self.canNextTrack = canNextTrack
    }
}

/// Remote media command callbacks routed from macOS `MPRemoteCommandCenter`
/// (MacBook media keys, Control Center, AirPods, and external keyboards).
public struct NowPlayingCommandHandlers: Sendable {
    public let onPlay: @MainActor @Sendable () -> Void
    public let onPause: @MainActor @Sendable () -> Void
    public let onTogglePlayPause: @MainActor @Sendable () -> Void
    public let onStop: (@MainActor @Sendable () -> Void)?
    public let onPreviousTrack: (@MainActor @Sendable () -> Void)?
    public let onNextTrack: (@MainActor @Sendable () -> Void)?
    public let onSeekToPosition: (@MainActor @Sendable (Double) -> Void)?

    public init(
        onPlay: @escaping @MainActor @Sendable () -> Void,
        onPause: @escaping @MainActor @Sendable () -> Void,
        onTogglePlayPause: @escaping @MainActor @Sendable () -> Void,
        onStop: (@MainActor @Sendable () -> Void)? = nil,
        onPreviousTrack: (@MainActor @Sendable () -> Void)? = nil,
        onNextTrack: (@MainActor @Sendable () -> Void)? = nil,
        onSeekToPosition: (@MainActor @Sendable (Double) -> Void)? = nil
    ) {
        self.onPlay = onPlay
        self.onPause = onPause
        self.onTogglePlayPause = onTogglePlayPause
        self.onStop = onStop
        self.onPreviousTrack = onPreviousTrack
        self.onNextTrack = onNextTrack
        self.onSeekToPosition = onSeekToPosition
    }
}

/// Thread-safe ownership gate preventing a tearing-down player session from disabling commands or
/// clearing `MPNowPlayingInfoCenter` after a newer player session has already claimed ownership.
public final class NowPlayingOwnershipGate: @unchecked Sendable {
    private let lock = NSLock()
    private var commandOwnerID: UUID? = nil
    private var nowPlayingOwnerID: UUID? = nil

    public init() {}

    public func claim(ownerID: UUID) {
        lock.lock()
        commandOwnerID = ownerID
        nowPlayingOwnerID = ownerID
        lock.unlock()
    }

    public func isCommandOwner(_ ownerID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return commandOwnerID == ownerID
    }

    public func hasNoActiveCommandOwner() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return commandOwnerID == nil
    }

    /// Marks `nowPlayingOwnerID` active for `ownerID` if it currently owns commands.
    public func beginNowPlayingUpdate(ownerID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard commandOwnerID == ownerID else { return false }
        nowPlayingOwnerID = ownerID
        return true
    }

    /// Releases command ownership only if `ownerID` is still the active command owner.
    public func releaseCommands(ownerID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard commandOwnerID == ownerID else { return false }
        commandOwnerID = nil
        return true
    }

    /// Releases Now Playing metadata ownership only if `ownerID` still owns it.
    public func releaseNowPlaying(ownerID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard nowPlayingOwnerID == ownerID else { return false }
        nowPlayingOwnerID = nil
        return true
    }

    public func isNowPlayingOwnerOrVacant(_ ownerID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return nowPlayingOwnerID == nil || nowPlayingOwnerID == ownerID
    }
}

/// Abstract backend for `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`.
public protocol NowPlayingSessionBackend: AnyObject, Sendable {
    func registerCommands(_ handlers: NowPlayingCommandHandlers)
    func unregisterCommands()
    func update(metadata: NowPlayingTrackMetadata)
    func clear()
}

/// Production macOS backend integrating `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`.
/// Coordinates across overlapping `PlayerView` lifecycles via a shared process-wide ownership gate
/// so a tearing-down session can never disable commands or wipe metadata owned by a newer session.
public final class SystemNowPlayingSessionBackend: NowPlayingSessionBackend, @unchecked Sendable {
    private static let ownershipGate = NowPlayingOwnershipGate()
    private static let tokensLock = NSLock()
    private static var playToken: Any? = nil
    private static var pauseToken: Any? = nil
    private static var toggleToken: Any? = nil
    private static var stopToken: Any? = nil
    private static var previousTrackToken: Any? = nil
    private static var nextTrackToken: Any? = nil
    private static var seekPositionToken: Any? = nil
    private static var hasPreviousTrackHandler: Bool = false
    private static var hasNextTrackHandler: Bool = false
    private static var hasSeekPositionHandler: Bool = false

    private let ownerID = UUID()

    public init() {}

    deinit {
        unregisterCommands()
        clear()
    }

    private static func runOnMain(_ work: @escaping @Sendable () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    #if canImport(MediaPlayer) && os(macOS)
    private static func removeAllStoredTargetsOnMain(disableCommands: Bool) {
        tokensLock.lock()
        let pTok = playToken; playToken = nil
        let paTok = pauseToken; pauseToken = nil
        let tTok = toggleToken; toggleToken = nil
        let stTok = stopToken; stopToken = nil
        let prevTok = previousTrackToken; previousTrackToken = nil
        let nextTok = nextTrackToken; nextTrackToken = nil
        let seekTok = seekPositionToken; seekPositionToken = nil
        hasPreviousTrackHandler = false
        hasNextTrackHandler = false
        hasSeekPositionHandler = false
        tokensLock.unlock()

        let center = MPRemoteCommandCenter.shared()
        if let pTok { center.playCommand.removeTarget(pTok) }
        if let paTok { center.pauseCommand.removeTarget(paTok) }
        if let tTok { center.togglePlayPauseCommand.removeTarget(tTok) }
        if let stTok { center.stopCommand.removeTarget(stTok) }
        if let prevTok { center.previousTrackCommand.removeTarget(prevTok) }
        if let nextTok { center.nextTrackCommand.removeTarget(nextTok) }
        if let seekTok { center.changePlaybackPositionCommand.removeTarget(seekTok) }

        if disableCommands {
            center.playCommand.isEnabled = false
            center.pauseCommand.isEnabled = false
            center.togglePlayPauseCommand.isEnabled = false
            center.stopCommand.isEnabled = false
            center.previousTrackCommand.isEnabled = false
            center.nextTrackCommand.isEnabled = false
            center.changePlaybackPositionCommand.isEnabled = false
        }
    }
    #endif

    public func registerCommands(_ handlers: NowPlayingCommandHandlers) {
        if AudioRouteTestEnvironment.isMutedTestHarness { return }
        let owner = ownerID
        Self.ownershipGate.claim(ownerID: owner)
        #if canImport(MediaPlayer) && os(macOS)
        Self.runOnMain {
            guard Self.ownershipGate.isCommandOwner(owner) else { return }
            Self.removeAllStoredTargetsOnMain(disableCommands: false)
            let center = MPRemoteCommandCenter.shared()

            // Keep skip/seek-hold commands disabled so Control Center renders Previous/Next Track
            // and MacBook F7/F9 short taps dispatch previousTrackCommand/nextTrackCommand immediately.
            center.skipBackwardCommand.isEnabled = false
            center.skipForwardCommand.isEnabled = false
            center.seekBackwardCommand.isEnabled = false
            center.seekForwardCommand.isEnabled = false

            center.playCommand.isEnabled = true
            center.pauseCommand.isEnabled = true
            center.togglePlayPauseCommand.isEnabled = true
            center.stopCommand.isEnabled = (handlers.onStop != nil)
            center.previousTrackCommand.isEnabled = false
            center.nextTrackCommand.isEnabled = false
            center.changePlaybackPositionCommand.isEnabled = false

            let pTok = center.playCommand.addTarget { _ in
                guard Self.ownershipGate.isCommandOwner(owner) else { return .noActionableNowPlayingItem }
                Task { @MainActor in handlers.onPlay() }
                return .success
            }
            let paTok = center.pauseCommand.addTarget { _ in
                guard Self.ownershipGate.isCommandOwner(owner) else { return .noActionableNowPlayingItem }
                Task { @MainActor in handlers.onPause() }
                return .success
            }
            let tTok = center.togglePlayPauseCommand.addTarget { _ in
                guard Self.ownershipGate.isCommandOwner(owner) else { return .noActionableNowPlayingItem }
                Task { @MainActor in handlers.onTogglePlayPause() }
                return .success
            }
            let stTok: Any? = handlers.onStop.map { onStop in
                center.stopCommand.addTarget { _ in
                    guard Self.ownershipGate.isCommandOwner(owner) else { return .noActionableNowPlayingItem }
                    Task { @MainActor in onStop() }
                    return .success
                }
            }
            let prevTok: Any? = handlers.onPreviousTrack.map { onPrev in
                center.previousTrackCommand.addTarget { _ in
                    guard Self.ownershipGate.isCommandOwner(owner) else { return .noActionableNowPlayingItem }
                    Task { @MainActor in onPrev() }
                    return .success
                }
            }
            let nextTok: Any? = handlers.onNextTrack.map { onNext in
                center.nextTrackCommand.addTarget { _ in
                    guard Self.ownershipGate.isCommandOwner(owner) else { return .noActionableNowPlayingItem }
                    Task { @MainActor in onNext() }
                    return .success
                }
            }
            let seekTok: Any? = handlers.onSeekToPosition.map { onSeek in
                center.changePlaybackPositionCommand.addTarget { event in
                    guard Self.ownershipGate.isCommandOwner(owner) else { return .noActionableNowPlayingItem }
                    guard let posEvent = event as? MPChangePlaybackPositionCommandEvent,
                          posEvent.positionTime.isFinite else {
                        return .commandFailed
                    }
                    let target = max(0, posEvent.positionTime)
                    Task { @MainActor in onSeek(target) }
                    return .success
                }
            }

            Self.tokensLock.lock()
            Self.playToken = pTok
            Self.pauseToken = paTok
            Self.toggleToken = tTok
            Self.stopToken = stTok
            Self.previousTrackToken = prevTok
            Self.nextTrackToken = nextTok
            Self.seekPositionToken = seekTok
            Self.hasPreviousTrackHandler = (prevTok != nil)
            Self.hasNextTrackHandler = (nextTok != nil)
            Self.hasSeekPositionHandler = (seekTok != nil)
            Self.tokensLock.unlock()
        }
        #endif
    }

    public func unregisterCommands() {
        if AudioRouteTestEnvironment.isMutedTestHarness { return }
        let owner = ownerID
        guard Self.ownershipGate.releaseCommands(ownerID: owner) else { return }
        #if canImport(MediaPlayer) && os(macOS)
        Self.runOnMain {
            guard Self.ownershipGate.hasNoActiveCommandOwner() else { return }
            Self.removeAllStoredTargetsOnMain(disableCommands: true)
        }
        #endif
    }

    public func update(metadata: NowPlayingTrackMetadata) {
        if AudioRouteTestEnvironment.isMutedTestHarness { return }
        let owner = ownerID
        guard Self.ownershipGate.beginNowPlayingUpdate(ownerID: owner) else { return }
        #if canImport(MediaPlayer) && os(macOS)
        Self.runOnMain {
            guard Self.ownershipGate.isCommandOwner(owner) else { return }
            let center = MPNowPlayingInfoCenter.default()
            let hasValidDuration = metadata.durationSeconds.isFinite && metadata.durationSeconds > 0
            var info: [String: Any] = [
                MPMediaItemPropertyTitle: metadata.title,
                MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
                MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(metadata.playbackRate),
                MPNowPlayingInfoPropertyPlaybackRate: metadata.isPlaying ? Double(metadata.playbackRate) : 0.0,
                MPNowPlayingInfoPropertyIsLiveStream: !hasValidDuration
            ]
            if let subtitle = metadata.subtitle, !subtitle.isEmpty {
                info[MPMediaItemPropertyArtist] = subtitle
            }
            if hasValidDuration {
                info[MPMediaItemPropertyPlaybackDuration] = metadata.durationSeconds
            }
            if metadata.elapsedSeconds.isFinite && metadata.elapsedSeconds >= 0 {
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = metadata.elapsedSeconds
            }
            if let queueIndex = metadata.queueIndex, let queueCount = metadata.queueCount, queueCount > 1 {
                info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = queueIndex
                info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queueCount
            }
            center.nowPlayingInfo = info
            if metadata.isStopped {
                center.playbackState = .stopped
            } else {
                center.playbackState = metadata.isPlaying ? .playing : .paused
            }

            Self.tokensLock.lock()
            let hasPrev = Self.hasPreviousTrackHandler
            let hasNext = Self.hasNextTrackHandler
            let hasSeek = Self.hasSeekPositionHandler
            Self.tokensLock.unlock()

            let cmd = MPRemoteCommandCenter.shared()
            cmd.previousTrackCommand.isEnabled = hasPrev && metadata.canPreviousTrack
            cmd.nextTrackCommand.isEnabled = hasNext && metadata.canNextTrack
            cmd.changePlaybackPositionCommand.isEnabled = hasSeek && metadata.durationSeconds.isFinite && metadata.durationSeconds > 1
        }
        #endif
    }

    public func clear() {
        if AudioRouteTestEnvironment.isMutedTestHarness { return }
        let owner = ownerID
        guard Self.ownershipGate.releaseNowPlaying(ownerID: owner) else { return }
        #if canImport(MediaPlayer) && os(macOS)
        Self.runOnMain {
            guard Self.ownershipGate.isNowPlayingOwnerOrVacant(owner) else { return }
            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
        }
        #endif
    }
}
