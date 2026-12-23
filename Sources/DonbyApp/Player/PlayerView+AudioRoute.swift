import SwiftUI
import DonbyCore
import DonbyKernelC

extension PlayerView {
    /// Builds the current Now Playing metadata snapshot for macOS Control Center and AirPods routing context.
    func makeNowPlayingMetadata(
        isPlaying: Bool,
        isStopped: Bool = false,
        elapsedOverride: Double? = nil
    ) -> NowPlayingTrackMetadata {
        let elapsed = max(0, elapsedOverride ?? autoHideBox.liveCurrentTime)
        let dur = telemetryBox.duration > 1 ? telemetryBox.duration : max(0, currentItem.durationSeconds)
        let subtitle: String? = {
            if let sName = currentItem.seriesName, !sName.isEmpty {
                return sName
            }
            return nil
        }()
        return NowPlayingTrackMetadata(
            title: topBarTitleString,
            subtitle: subtitle,
            durationSeconds: dur,
            elapsedSeconds: elapsed,
            playbackRate: playbackSpeed,
            isPlaying: isPlaying,
            isStopped: isStopped
        )
    }

    /// Registers CoreAudio default output monitoring and macOS `MPRemoteCommandCenter` handlers for this player session.
    func configureAudioRouteCoordinator() {
        autoHideBox.audioRouteCoordinator.activateSession(
            onDefaultOutputDeviceChanged: { descriptor in
                handleAudioOutputRouteChanged(descriptor: descriptor)
            },
            onRemotePlay: {
                guard guardLocalPlaybackControlAllowed() else { return }
                guard playerHandle != nil, !isPlaying else { return }
                togglePlayPause()
            },
            onRemotePause: {
                guard guardLocalPlaybackControlAllowed() else { return }
                guard playerHandle != nil, isPlaying else { return }
                togglePlayPause()
            },
            onRemoteTogglePlayPause: {
                togglePlayPause()
            }
        )
    }

    func syncNowPlayingState(isPlaying: Bool, isStopped: Bool = false, elapsedOverride: Double? = nil) {
        autoHideBox.audioRouteCoordinator.updateNowPlaying(
            makeNowPlayingMetadata(isPlaying: isPlaying, isStopped: isStopped, elapsedOverride: elapsedOverride)
        )
    }

    /// Runs `AVAudioRoutingArbiter.begin(.playback)` in parallel with media open so startup latency stays 0ms,
    /// while still rebinding `AudioQueue` if AirPods finish switching back from iPhone during or after open.
    func beginInitialPlaybackRouteArbitration(generation: Int) {
        autoHideBox.pendingRouteRebuildOnOpenGeneration = nil
        autoHideBox.audioRouteCoordinator.beginPlaybackArbitration(isResume: false) { outcome in
            guard self.activePlaybackGeneration == generation else { return }
            if let err = outcome.errorDescription {
                DonbyLogger.shared.log("音频路由仲裁返回异常（继续播放）: \(err)", level: .warning, subsystem: "Player")
            }
            if outcome.defaultDeviceChanged {
                DonbyLogger.shared.log("音频路由仲裁已切换默认输出设备（开播阶段）", level: .info, subsystem: "Player")
                if let handle = self.playerHandle {
                    dk_player_notify_audio_route_change(handle)
                } else {
                    self.autoHideBox.pendingRouteRebuildOnOpenGeneration = generation
                }
            }
        }
    }

    /// Reclaims Bluetooth audio output (e.g., AirPods previously taken by iPhone) before starting `AudioQueue` on resume.
    func resumePlaybackWithAudioRouteArbitration(expectedGeneration: Int, didSeekFromEnded: Bool) {
        syncNowPlayingState(isPlaying: true, elapsedOverride: didSeekFromEnded ? 0 : autoHideBox.liveCurrentTime)
        autoHideBox.audioRouteCoordinator.beginPlaybackArbitration(isResume: true) { outcome in
            guard self.activePlaybackGeneration == expectedGeneration,
                  self.isPlaying,
                  let handle = self.playerHandle else { return }
            if let err = outcome.errorDescription {
                DonbyLogger.shared.log("恢复播放音频路由仲裁异常（继续恢复）: \(err)", level: .warning, subsystem: "Player")
            } else if outcome.timedOut {
                DonbyLogger.shared.log("恢复播放音频路由仲裁超时，先行启动播放并等待设备切换热重载", level: .warning, subsystem: "Player")
            } else if outcome.defaultDeviceChanged {
                DonbyLogger.shared.log("音频路由仲裁已将默认输出切回当前 Mac，重建 AudioQueue", level: .info, subsystem: "Player")
                dk_player_notify_audio_route_change(handle)
            }
            self.autoHideBox.lastObservedPos = didSeekFromEnded ? 0 : dk_player_get_position(handle)
            self.autoHideBox.lastObservedPosUptime = ProcessInfo.processInfo.systemUptime
            dk_player_play(handle)
            self.syncNowPlayingState(isPlaying: true)
        }
    }

    func handlePauseAudioRoute(elapsedOverride: Double? = nil) {
        autoHideBox.audioRouteCoordinator.didPause(
            metadata: makeNowPlayingMetadata(isPlaying: false, elapsedOverride: elapsedOverride)
        )
    }

    func handleAudioOutputRouteChanged(descriptor: AudioOutputDeviceDescriptor) {
        DonbyLogger.shared.log(
            "检测到系统默认音频输出切换: \(descriptor.displaySummary)",
            level: .info,
            subsystem: "Player"
        )
        if let handle = playerHandle {
            dk_player_notify_audio_route_change(handle)
        } else if isOpeningMedia {
            autoHideBox.pendingRouteRebuildOnOpenGeneration = activePlaybackGeneration
        }
    }

    func deactivateAudioRouteSession() {
        autoHideBox.pendingRouteRebuildOnOpenGeneration = nil
        autoHideBox.audioRouteCoordinator.deactivateSession()
    }
}
