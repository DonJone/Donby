import Foundation
import Testing
@testable import DonbyCore
import DonbyKernelC

private final class MockArbiterBackend: AudioRoutingArbiterBackend, @unchecked Sendable {
    var beginCount = 0
    var leaveCount = 0
    var events: [String] = []
    var autoComplete: (Bool, Error?)? = (false, nil)
    var pendingCompletions: [@Sendable (Bool, Error?) -> Void] = []

    func beginPlayback(completion: @escaping @Sendable (Bool, Error?) -> Void) {
        beginCount += 1
        events.append("begin")
        if let auto = autoComplete {
            completion(auto.0, auto.1)
        } else {
            pendingCompletions.append(completion)
        }
    }

    func leave() {
        leaveCount += 1
        events.append("leave")
    }

    func completeNext(deviceChanged: Bool, error: Error? = nil) {
        guard !pendingCompletions.isEmpty else { return }
        let cb = pendingCompletions.removeFirst()
        cb(deviceChanged, error)
    }
}

private final class MockDeviceMonitorBackend: AudioOutputDeviceMonitorBackend, @unchecked Sendable {
    var startCount = 0
    var stopCount = 0
    var handler: (@Sendable (AudioOutputDeviceDescriptor) -> Void)? = nil

    func start(onDeviceChanged: @escaping @Sendable (AudioOutputDeviceDescriptor) -> Void) {
        startCount += 1
        handler = onDeviceChanged
    }

    func stop() {
        stopCount += 1
        handler = nil
    }

    func emitChange(_ descriptor: AudioOutputDeviceDescriptor) {
        handler?(descriptor)
    }
}

private final class MockNowPlayingBackend: NowPlayingSessionBackend, @unchecked Sendable {
    var registered = false
    var clearCount = 0
    var updates: [NowPlayingTrackMetadata] = []
    var handlers: NowPlayingCommandHandlers? = nil

    func registerCommands(_ handlers: NowPlayingCommandHandlers) {
        registered = true
        self.handlers = handlers
    }

    func unregisterCommands() {
        registered = false
        handlers = nil
    }

    func update(metadata: NowPlayingTrackMetadata) {
        updates.append(metadata)
    }

    func clear() {
        clearCount += 1
    }
}

@Suite(.serialized)
struct PlaybackAudioRouteCoordinatorTests {
    @Test @MainActor
    func reclaimAirPodsAfterPauseSignalsRouteRebuild() async throws {
        let arbiter = MockArbiterBackend()
        let monitor = MockDeviceMonitorBackend()
        let nowPlaying = MockNowPlayingBackend()
        let coordinator = PlaybackAudioRouteCoordinator(
            arbiter: arbiter,
            deviceMonitor: monitor,
            nowPlaying: nowPlaying,
            pauseLeaveDelayNanoseconds: 5_000_000_000,
            defaultArbitrationTimeoutNanoseconds: 1_000_000_000
        )

        var routeChanges: [AudioOutputDeviceDescriptor] = []
        coordinator.activateSession(
            onDefaultOutputDeviceChanged: { routeChanges.append($0) },
            onRemotePlay: {},
            onRemotePause: {},
            onRemoteTogglePlayPause: {}
        )

        // 1. Initial playback starts arbitration.
        var initialOutcome: AudioRouteArbitrationOutcome?
        coordinator.beginPlaybackArbitration(isResume: false) { initialOutcome = $0 }
        try await Task.sleep(nanoseconds: 25_000_000)
        #expect(initialOutcome == AudioRouteArbitrationOutcome(defaultDeviceChanged: false, timedOut: false, errorDescription: nil))
        #expect(arbiter.beginCount == 1)
        #expect(arbiter.leaveCount == 0)

        // 2. User pauses; within 5s grace period, iPhone steals AirPods -> default device switches to Speakers.
        coordinator.didPause(metadata: NowPlayingTrackMetadata(
            title: "Demo", durationSeconds: 120, elapsedSeconds: 30, playbackRate: 1.0, isPlaying: false
        ))
        #expect(arbiter.leaveCount == 0)

        let speakers = AudioOutputDeviceDescriptor(deviceID: 42, name: "MacBook Pro Speakers", isBluetooth: false)
        monitor.emitChange(speakers)
        try await Task.sleep(nanoseconds: 25_000_000)
        #expect(routeChanges == [speakers])
        #expect(arbiter.leaveCount == 1)

        // 3. User clicks Play -> AVAudioRoutingArbiter pulls AirPods back -> defaultDeviceChanged == true.
        arbiter.autoComplete = (true, nil)
        var resumeOutcome: AudioRouteArbitrationOutcome?
        coordinator.beginPlaybackArbitration(isResume: true) { resumeOutcome = $0 }
        try await Task.sleep(nanoseconds: 25_000_000)
        #expect(arbiter.beginCount == 2)
        #expect(resumeOutcome == AudioRouteArbitrationOutcome(defaultDeviceChanged: true, timedOut: false, errorDescription: nil))
        #expect(coordinator.isArbitratingResume == false)

        coordinator.deactivateSession()
    }

    @Test @MainActor
    func rapidPlayPauseBeforeArbitrationCompletesDropsStaleCompletion() async throws {
        let arbiter = MockArbiterBackend()
        arbiter.autoComplete = nil
        let monitor = MockDeviceMonitorBackend()
        let nowPlaying = MockNowPlayingBackend()
        let coordinator = PlaybackAudioRouteCoordinator(
            arbiter: arbiter,
            deviceMonitor: monitor,
            nowPlaying: nowPlaying,
            pauseLeaveDelayNanoseconds: 5_000_000_000,
            defaultArbitrationTimeoutNanoseconds: 1_000_000_000
        )

        var delivered = 0
        coordinator.beginPlaybackArbitration(isResume: true) { _ in delivered += 1 }
        #expect(coordinator.isArbitratingResume == true)

        coordinator.didPause(metadata: nil)
        #expect(coordinator.isArbitratingResume == false)

        arbiter.completeNext(deviceChanged: true)
        try await Task.sleep(nanoseconds: 25_000_000)
        #expect(delivered == 0)

        coordinator.deactivateSession()
    }

    @Test @MainActor
    func arbitrationTimeoutStartsPlaybackAndLateDeviceSwitchStillRebinds() async throws {
        let arbiter = MockArbiterBackend()
        arbiter.autoComplete = nil
        let monitor = MockDeviceMonitorBackend()
        let nowPlaying = MockNowPlayingBackend()
        let coordinator = PlaybackAudioRouteCoordinator(
            arbiter: arbiter,
            deviceMonitor: monitor,
            nowPlaying: nowPlaying,
            pauseLeaveDelayNanoseconds: 5_000_000_000,
            defaultArbitrationTimeoutNanoseconds: 40_000_000
        )

        var routeChanges: [AudioOutputDeviceDescriptor] = []
        coordinator.activateSession(
            onDefaultOutputDeviceChanged: { routeChanges.append($0) },
            onRemotePlay: {},
            onRemotePause: {},
            onRemoteTogglePlayPause: {}
        )

        var outcomes: [AudioRouteArbitrationOutcome] = []
        coordinator.beginPlaybackArbitration(isResume: true) { outcomes.append($0) }
        try await Task.sleep(nanoseconds: 90_000_000)

        #expect(outcomes == [AudioRouteArbitrationOutcome(defaultDeviceChanged: false, timedOut: true, errorDescription: nil)])
        #expect(coordinator.isArbitratingResume == false)

        // Late completion after timeout still triggers live route hot-swap.
        arbiter.completeNext(deviceChanged: true)
        try await Task.sleep(nanoseconds: 25_000_000)
        #expect(outcomes.count == 1)
        #expect(routeChanges == [.arbitratedRouteChange])

        coordinator.deactivateSession()
    }

    @Test @MainActor
    func momentaryPauseAvoidsLeaveChurnWhileSustainedPauseLeaves() async throws {
        let arbiter = MockArbiterBackend()
        let monitor = MockDeviceMonitorBackend()
        let nowPlaying = MockNowPlayingBackend()
        let coordinator = PlaybackAudioRouteCoordinator(
            arbiter: arbiter,
            deviceMonitor: monitor,
            nowPlaying: nowPlaying,
            pauseLeaveDelayNanoseconds: 80_000_000,
            defaultArbitrationTimeoutNanoseconds: 500_000_000
        )

        coordinator.beginPlaybackArbitration(isResume: false) { _ in }
        try await Task.sleep(nanoseconds: 15_000_000)
        coordinator.didPause(metadata: nil)
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(arbiter.leaveCount == 0)

        // Resume before delay expires -> no leave churn.
        coordinator.beginPlaybackArbitration(isResume: true) { _ in }
        try await Task.sleep(nanoseconds: 90_000_000)
        #expect(arbiter.leaveCount == 0)

        // Sustained pause -> leaves arbitration so iPhone/other devices arbitrate cleanly.
        coordinator.didPause(metadata: nil)
        try await Task.sleep(nanoseconds: 130_000_000)
        #expect(arbiter.leaveCount == 1)

        coordinator.deactivateSession()
    }

    @Test @MainActor
    func deviceSwitchWhilePlayingForcesFreshLeaveBeforeNextBegin() async throws {
        let arbiter = MockArbiterBackend()
        let monitor = MockDeviceMonitorBackend()
        let nowPlaying = MockNowPlayingBackend()
        let coordinator = PlaybackAudioRouteCoordinator(
            arbiter: arbiter,
            deviceMonitor: monitor,
            nowPlaying: nowPlaying,
            pauseLeaveDelayNanoseconds: 5_000_000_000,
            defaultArbitrationTimeoutNanoseconds: 500_000_000
        )

        var changes = 0
        coordinator.activateSession(
            onDefaultOutputDeviceChanged: { _ in changes += 1 },
            onRemotePlay: {},
            onRemotePause: {},
            onRemoteTogglePlayPause: {}
        )

        coordinator.beginPlaybackArbitration(isResume: false) { _ in }
        try await Task.sleep(nanoseconds: 20_000_000)

        // iPhone steals AirPods while video is still playing on Mac.
        monitor.emitChange(AudioOutputDeviceDescriptor(deviceID: 99, name: "MacBook Pro Speakers", isBluetooth: false))
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(changes == 1)

        // User briefly pauses and immediately clicks Play (< 5s).
        coordinator.didPause(metadata: nil)
        arbiter.autoComplete = (true, nil)
        var outcome: AudioRouteArbitrationOutcome?
        coordinator.beginPlaybackArbitration(isResume: true) { outcome = $0 }
        try await Task.sleep(nanoseconds: 20_000_000)

        #expect(arbiter.events == ["begin", "leave", "begin"])
        #expect(outcome?.defaultDeviceChanged == true)

        coordinator.deactivateSession()
    }

    @Test @MainActor
    func remoteCommandsAndDeactivateCleanup() async throws {
        let arbiter = MockArbiterBackend()
        let monitor = MockDeviceMonitorBackend()
        let nowPlaying = MockNowPlayingBackend()
        let coordinator = PlaybackAudioRouteCoordinator(
            arbiter: arbiter,
            deviceMonitor: monitor,
            nowPlaying: nowPlaying
        )

        var playCalls = 0
        var pauseCalls = 0
        var toggleCalls = 0
        var stopCalls = 0
        var prevCalls = 0
        var nextCalls = 0
        var seekTargets: [Double] = []
        coordinator.activateSession(
            onDefaultOutputDeviceChanged: { _ in },
            onRemotePlay: { playCalls += 1 },
            onRemotePause: { pauseCalls += 1 },
            onRemoteTogglePlayPause: { toggleCalls += 1 },
            onRemoteStop: { stopCalls += 1 },
            onRemotePreviousTrack: { prevCalls += 1 },
            onRemoteNextTrack: { nextCalls += 1 },
            onRemoteSeekToPosition: { seekTargets.append($0) }
        )
        #expect(monitor.startCount == 1)
        #expect(nowPlaying.registered == true)

        nowPlaying.handlers?.onPlay()
        nowPlaying.handlers?.onPause()
        nowPlaying.handlers?.onTogglePlayPause()
        nowPlaying.handlers?.onStop?()
        nowPlaying.handlers?.onPreviousTrack?()
        nowPlaying.handlers?.onNextTrack?()
        nowPlaying.handlers?.onSeekToPosition?(123.5)
        #expect(playCalls == 1)
        #expect(pauseCalls == 1)
        #expect(toggleCalls == 1)
        #expect(stopCalls == 1)
        #expect(prevCalls == 1)
        #expect(nextCalls == 1)
        #expect(seekTargets == [123.5])

        coordinator.beginPlaybackArbitration(isResume: false) { _ in }
        coordinator.updateNowPlaying(NowPlayingTrackMetadata(
            title: "Episode 2",
            subtitle: "Show",
            durationSeconds: 2400,
            elapsedSeconds: 12,
            playbackRate: 1.25,
            isPlaying: true,
            queueIndex: 1,
            queueCount: 10,
            canPreviousTrack: true,
            canNextTrack: true
        ))
        #expect(nowPlaying.updates.last?.isPlaying == true)
        #expect(nowPlaying.updates.last?.playbackRate == 1.25)
        #expect(nowPlaying.updates.last?.canPreviousTrack == true)
        #expect(nowPlaying.updates.last?.canNextTrack == true)
        #expect(nowPlaying.updates.last?.queueIndex == 1)
        #expect(nowPlaying.updates.last?.queueCount == 10)

        coordinator.deactivateSession()
        #expect(monitor.stopCount == 1)
        #expect(nowPlaying.registered == false)
        #expect(nowPlaying.clearCount == 1)
        #expect(arbiter.leaveCount == 1)
    }

    @Test
    func nowPlayingOwnershipGatePreventsStaleSessionClobber() {
        let gate = NowPlayingOwnershipGate()
        let ownerA = UUID()
        let ownerB = UUID()

        gate.claim(ownerID: ownerA)
        #expect(gate.isCommandOwner(ownerA) == true)
        #expect(gate.beginNowPlayingUpdate(ownerID: ownerA) == true)

        // New PlayerView B appears before old PlayerView A disappears/deinits.
        gate.claim(ownerID: ownerB)
        #expect(gate.isCommandOwner(ownerA) == false)
        #expect(gate.isCommandOwner(ownerB) == true)

        // Stale A teardown cannot disable B's commands or wipe B's Now Playing info.
        #expect(gate.beginNowPlayingUpdate(ownerID: ownerA) == false)
        #expect(gate.releaseCommands(ownerID: ownerA) == false)
        #expect(gate.releaseNowPlaying(ownerID: ownerA) == false)
        #expect(gate.isNowPlayingOwnerOrVacant(ownerA) == false)
        #expect(gate.isCommandOwner(ownerB) == true)

        // Mid-session clear (e.g. stream error) clears metadata while keeping command ownership for retry.
        #expect(gate.releaseNowPlaying(ownerID: ownerB) == true)
        #expect(gate.isCommandOwner(ownerB) == true)
        #expect(gate.beginNowPlayingUpdate(ownerID: ownerB) == true)

        // Normal full teardown of active session B: unregisterCommands then clear.
        #expect(gate.releaseCommands(ownerID: ownerB) == true)
        #expect(gate.hasNoActiveCommandOwner() == true)
        #expect(gate.releaseNowPlaying(ownerID: ownerB) == true)
        #expect(gate.isNowPlayingOwnerOrVacant(ownerB) == true)
    }

    @Test
    func kernelNotifyAudioRouteChangeCAbiSmoke() {
        guard let player = dk_player_create() else {
            Issue.record("dk_player_create returned nil")
            return
        }
        dk_player_notify_audio_route_change(player)
        dk_player_pause(player)
        dk_player_play(player)
        dk_player_close(player)
        dk_player_destroy(player)
    }
}
