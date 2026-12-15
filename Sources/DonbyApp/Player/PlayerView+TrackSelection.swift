import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork
import DonbyKernelC
import DonbyMetalRenderer

extension PlayerView {
    // MARK: - Deterministic FFmpeg AVStream <-> Emby MediaSource Track Resolution

    var embyAudioStreams: [MediaStream] {
        let sourceStreams = currentResource.mediaSource.mediaStreams ?? currentItem.allStreams
        return sourceStreams.filter { $0.type?.lowercased() == "audio" }
    }

    var embySubtitleStreams: [MediaStream] {
        let sourceStreams = currentResource.mediaSource.mediaStreams ?? currentItem.allStreams
        return sourceStreams.filter { $0.type?.lowercased() == "subtitle" }
    }

    var resolvedAudioOptions: [PlayerAudioTrackOption] {
        let embyAudios = embyAudioStreams
        if !kernelAudioTracks.isEmpty {
            return kernelAudioTracks.enumerated().map { ord, kStream in
                let avIdx = kStream.index ?? ord
                let matchedEmby = embyAudios.first(where: { $0.index == avIdx })
                    ?? (embyAudios.indices.contains(ord) ? embyAudios[ord] : nil)
                let label = matchedEmby?.readableLabel ?? kStream.readableLabel
                return PlayerAudioTrackOption(
                    avStreamIndex: avIdx,
                    embyIndex: matchedEmby?.index,
                    label: label
                )
            }
        }
        return embyAudios.compactMap { eStream in
            guard let idx = eStream.index else { return nil }
            return PlayerAudioTrackOption(avStreamIndex: idx, embyIndex: idx, label: eStream.readableLabel)
        }
    }

    var resolvedSubtitleOptions: [PlayerSubtitleTrackOption] {
        var options: [PlayerSubtitleTrackOption] = []
        let embyEmbeddedSubs = embySubtitleStreams.filter { $0.isExternal != true }

        // 1. Embedded subtitle tracks backed by real FFmpeg AVStream indices
        for (ord, kStream) in kernelSubtitleTracks.enumerated() {
            guard let avIdx = kStream.index else { continue }
            let matchedEmby = embyEmbeddedSubs.first(where: { $0.index == avIdx })
                ?? (embyEmbeddedSubs.indices.contains(ord) ? embyEmbeddedSubs[ord] : nil)
            let label = matchedEmby?.readableLabel ?? kStream.readableLabel
            let codecTag = (kStream.codec ?? matchedEmby?.codec)?.uppercased()
            options.append(PlayerSubtitleTrackOption(
                id: "emb-\(avIdx)",
                selection: .embedded(avStreamIndex: avIdx),
                embyIndex: matchedEmby?.index,
                label: label,
                badge: codecTag,
                externalItem: nil,
                language: matchedEmby?.language ?? kStream.language,
                codec: matchedEmby?.codec ?? kStream.codec,
                isDefault: (matchedEmby?.isDefault ?? kStream.isDefault) == true
            ))
        }

        // 2. External text subtitle tracks (or fallback remote tracks when container has no embedded subs)
        let extCandidates = kernelSubtitleTracks.isEmpty
            ? currentResource.subtitleURLs
            : currentResource.subtitleURLs.filter(\.isExternal)
        var seenURLs = Set<String>()
        for ext in extCandidates {
            guard seenURLs.insert(ext.url.absoluteString).inserted else { continue }
            options.append(PlayerSubtitleTrackOption(
                id: "ext-\(ext.id)",
                selection: .remoteExternal(url: ext.url),
                embyIndex: ext.streamIndex,
                label: ext.name,
                badge: L10n.t("subtitle.badge.external", "外挂"),
                externalItem: ext,
                language: ext.language,
                codec: ext.codec,
                isDefault: false
            ))
        }

        // 3. Currently loaded local subtitle file (if any)
        if case .localExternal(let localURL) = activeSubtitleSelection {
            options.append(PlayerSubtitleTrackOption(
                id: "local-\(localURL.absoluteString)",
                selection: .localExternal(url: localURL),
                embyIndex: nil,
                label: localExternalSubtitleName ?? localURL.lastPathComponent,
                badge: L10n.t("subtitle.badge.local", "本地"),
                externalItem: nil,
                language: nil,
                codec: localURL.pathExtension.lowercased(),
                isDefault: true
            ))
        }

        return options
    }


    static func queryKernelTracks(handle: OpaquePointer) -> (
        audio: [MediaStream],
        subtitles: [MediaStream],
        selectedAudioIndex: Int?,
        selectedSubIndex: Int?
    ) {
        var audios: [MediaStream] = []
        var selAudio: Int? = nil
        let aCount = dk_player_get_track_count(handle, 1)
        for ord in 0..<aCount {
            var info = DKTrackInfo()
            guard dk_player_get_track_info(handle, 1, ord, &info) else { continue }
            let idx = Int(info.stream_index)
            let codec = cString(from: info.codec)
            let lang = cString(from: info.language)
            let title = cString(from: info.title)
            let chLayout: String? = info.channels >= 8 ? "7.1" : (info.channels == 6 ? "5.1" : (info.channels > 0 ? "\(info.channels).0" : nil))
            if info.is_selected { selAudio = idx }
            audios.append(MediaStream(
                index: idx,
                type: "Audio",
                codec: codec.isEmpty ? nil : codec,
                language: lang.isEmpty ? nil : lang,
                title: title.isEmpty ? nil : title,
                isDefault: info.is_default,
                channels: Int(info.channels),
                channelLayout: chLayout
            ))
        }

        var subs: [MediaStream] = []
        var selSub: Int? = nil
        let sCount = dk_player_get_track_count(handle, 2)
        for ord in 0..<sCount {
            var info = DKTrackInfo()
            guard dk_player_get_track_info(handle, 2, ord, &info) else { continue }
            let idx = Int(info.stream_index)
            let codec = cString(from: info.codec)
                .replacingOccurrences(of: "hdmv_pgs_subtitle", with: "PGS")
                .replacingOccurrences(of: "subrip", with: "SRT")
            let lang = cString(from: info.language)
            let title = cString(from: info.title)
            if info.is_selected { selSub = idx }
            subs.append(MediaStream(
                index: idx,
                type: "Subtitle",
                codec: codec.isEmpty ? nil : codec,
                language: lang.isEmpty ? nil : lang,
                title: title.isEmpty ? nil : title,
                isDefault: info.is_default,
                isForced: info.is_forced
            ))
        }

        return (audios, subs, selAudio, selSub)
    }

    func selectAudioOption(_ option: PlayerAudioTrackOption) {
        activeAudioAVIndex = option.avStreamIndex
        selectedAudioIdx = option.embyIndex ?? option.avStreamIndex
        if let handle = playerHandle {
            dk_player_select_track(handle, 1, Int32(option.avStreamIndex))
            maybeAutoEnableSecondarySubtitleAfterAudioSwitch(handle: handle)
            applyKernelSubtitleStyle()
            activeTurboHandle?.wakeWaitingReads()
            appState.showToast(L10n.f("player.tracks.toast.audio_switched", "已切换音轨: %@", String(describing: option.label)), icon: "speaker.wave.2.fill")
        }
    }

    private func maybeAutoEnableSecondarySubtitleAfterAudioSwitch(handle: OpaquePointer) {
        guard activeSubtitleSelection != .off,
              appState.resolvedScopedSecondarySubtitleMemory(serverId: session.server.id, item: currentItem) == nil else {
            return
        }
        let subOpts = cachedSubtitleOptions
        guard let priIdx = subOpts.firstIndex(where: { $0.selection == activeSubtitleSelection }) else { return }
        let priOpt = subOpts[priIdx]
        guard !SubtitleTrackMatcher.isBilingualTrack(language: priOpt.language, title: priOpt.label) else { return }
        let origin = resolvedMediaOriginContext()
        let candidates = subOpts.map(\.trackCandidate)
        guard let secIdx = SubtitleTrackMatcher.defaultSecondaryIndex(in: candidates, primaryIndex: priIdx, origin: origin),
              subOpts[secIdx].selection != activeSubtitleSelection else {
            if activeSecondarySubtitleSelection != .off {
                secondaryLocalSubtitleName = nil
                activeSecondarySubtitleSelection = .off
                dk_player_select_secondary_subtitle_track(handle, -1)
            }
            return
        }
        let secOpt = subOpts[secIdx]
        guard secOpt.selection != activeSecondarySubtitleSelection else { return }
        switch secOpt.selection {
        case .embedded(let avIdx):
            secondaryLocalSubtitleName = nil
            activeSecondarySubtitleSelection = .embedded(avStreamIndex: avIdx)
            dk_player_select_secondary_subtitle_track(handle, Int32(avIdx))
        case .remoteExternal:
            if let ext = secOpt.externalItem {
                loadRemoteExternalSubtitle(item: ext, embyStreamIndex: secOpt.embyIndex, silentToast: true, asSecondary: true)
            }
        case .off, .localExternal:
            break
        }
    }

    func disableSubtitles(showFeedback: Bool, persist: Bool = true) {
        cancelActiveSubtitleAlignment(showToast: false)
        explicitSubtitleOff = true
        selectedSubIdx = nil
        activeSubtitleSelection = .off
        localExternalSubtitleName = nil
        if persist {
            appState.recordPrimarySubtitleChoice(
                serverId: session.server.id,
                item: currentItem,
                preference: .disabled,
                updateGlobal: false
            )
        }
        if let handle = playerHandle {
            dk_player_select_track(handle, 2, -1)
            if showFeedback {
                appState.showToast(L10n.t("subtitle.toast.disabled", "已关闭字幕"), icon: "captions.bubble")
            }
        }
    }

    func applySubtitleOptionOnStartup(
        _ option: PlayerSubtitleTrackOption,
        handle: OpaquePointer,
        defaultSelectedAV: Int?,
        generation: Int,
        prefetchedExternalTask: Task<(url: URL, text: String, isAss: Bool)?, Never>? = nil
    ) {
        explicitSubtitleOff = false
        switch option.selection {
        case .off:
            activeSubtitleSelection = .off
            dk_player_select_track(handle, 2, -1)
        case .embedded(let avIdx):
            activeSubtitleSelection = .embedded(avStreamIndex: avIdx)
            selectedSubIdx = option.embyIndex ?? avIdx
            if defaultSelectedAV != avIdx {
                dk_player_select_track(handle, 2, Int32(avIdx))
            }
            applyKernelSubtitleStyle()
        case .remoteExternal(let extURL):
            if defaultSelectedAV != nil {
                dk_player_select_track(handle, 2, -1)
            }
            if let preTask = prefetchedExternalTask {
                selectedSubIdx = option.embyIndex
                activeSubtitleSelection = .remoteExternal(url: extURL)
                let fallbackItem = option.externalItem
                let fallbackEmbyIdx = option.embyIndex
                Task { @MainActor in
                    let pre = await preTask.value
                    guard self.activePlaybackGeneration == generation,
                          let currentHandle = self.playerHandle,
                          case .remoteExternal(let curURL) = self.activeSubtitleSelection,
                          curURL == extURL else { return }
                    if let pre, pre.url == extURL {
                        dk_player_load_external_subtitle(currentHandle, pre.text, pre.isAss)
                        self.applyKernelSubtitleStyle()
                    } else if let fallbackItem {
                        self.loadRemoteExternalSubtitle(item: fallbackItem, embyStreamIndex: fallbackEmbyIdx, silentToast: true)
                    }
                }
            } else if let ext = option.externalItem {
                loadRemoteExternalSubtitle(item: ext, embyStreamIndex: option.embyIndex, silentToast: true)
            }
        case .localExternal:
            break
        }
    }

    func selectSubtitleOption(_ option: PlayerSubtitleTrackOption) {
        cancelActiveSubtitleAlignment(showToast: false)
        explicitSubtitleOff = false
        selectedSubIdx = option.embyIndex
        if option.selection != .off && activeSecondarySubtitleSelection == option.selection {
            disableSecondarySubtitle(showFeedback: false)
        }
        switch option.selection {
        case .off:
            disableSubtitles(showFeedback: true)
        case .embedded(let avIdx):
            localExternalSubtitleName = nil
            activeSubtitleSelection = .embedded(avStreamIndex: avIdx)
            appState.recordPrimarySubtitleChoice(
                serverId: session.server.id,
                item: currentItem,
                preference: option.toPreference()
            )
            if let handle = playerHandle {
                dk_player_select_track(handle, 2, Int32(avIdx))
                applyKernelSubtitleStyle()
                appState.showToast(L10n.f("subtitle.toast.switched", "已切换字幕: %@", String(describing: option.label)), icon: "captions.bubble.fill")
            }
        case .remoteExternal:
            if let ext = option.externalItem {
                localExternalSubtitleName = nil
                appState.recordPrimarySubtitleChoice(
                    serverId: session.server.id,
                    item: currentItem,
                    preference: option.toPreference()
                )
                loadRemoteExternalSubtitle(item: ext, embyStreamIndex: option.embyIndex, silentToast: false)
            }
        case .localExternal:
            break
        }
    }

    func subtitleTrackSummary(
        for selection: PlayerSubtitleSelection,
        localName: String?,
        options: [PlayerSubtitleTrackOption]
    ) -> ActiveSubtitleTrackSummary? {
        switch selection {
        case .off:
            return nil
        case .localExternal(let url):
            let name = localName ?? url.lastPathComponent
            return ActiveSubtitleTrackSummary(
                label: name,
                badge: L10n.t("subtitle.badge.local", "本地"),
                isBilingual: SubtitleTrackMatcher.isBilingualTrack(language: nil, title: name)
            )
        case .embedded(let avIdx):
            if let matched = options.first(where: { $0.selection == selection }) {
                return ActiveSubtitleTrackSummary(
                    label: matched.label,
                    badge: matched.badge,
                    isBilingual: SubtitleTrackMatcher.isBilingualTrack(language: matched.language, title: matched.label)
                )
            }
            return ActiveSubtitleTrackSummary(label: L10n.f("subtitle.embedded_track_label", "内封字幕 #%lld", Int(avIdx)))
        case .remoteExternal(let url):
            if let matched = options.first(where: { $0.selection == selection }) {
                return ActiveSubtitleTrackSummary(
                    label: matched.label,
                    badge: matched.badge,
                    isBilingual: SubtitleTrackMatcher.isBilingualTrack(language: matched.language, title: matched.label)
                )
            }
            let fallbackName = url.lastPathComponent.isEmpty ? L10n.t("subtitle.fallback.external_name", "外挂字幕") : url.lastPathComponent
            return ActiveSubtitleTrackSummary(label: fallbackName, badge: L10n.t("subtitle.badge.external", "外挂"))
        }
    }

    func activeSubtitleStatus(options: [PlayerSubtitleTrackOption]) -> ActiveSubtitleStatus {
        let primary = subtitleTrackSummary(
            for: activeSubtitleSelection,
            localName: localExternalSubtitleName,
            options: options
        )
        let secondary = subtitleTrackSummary(
            for: activeSecondarySubtitleSelection,
            localName: secondaryLocalSubtitleName,
            options: options
        )
        return ActiveSubtitleStatus.resolve(
            primary: primary,
            secondary: secondary,
            dualLayoutMode: appState.subtitleStyle.dualLayoutMode,
            primaryOnTop: appState.subtitleStyle.primaryOnTop
        )
    }

    func secondarySubtitleStatusTitle(options: [PlayerSubtitleTrackOption]) -> String {
        switch activeSecondarySubtitleSelection {
        case .off:
            return L10n.t("subtitle.secondary.off", "关闭副字幕")
        case .localExternal(let url):
            return L10n.f("subtitle.secondary.summary", "副: %@", String(describing: secondaryLocalSubtitleName ?? url.lastPathComponent))
        default:
            if let matched = options.first(where: { $0.selection == activeSecondarySubtitleSelection }) {
                return L10n.f("subtitle.secondary.summary", "副: %@", String(describing: matched.label))
            }
            return L10n.t("subtitle.secondary.off", "关闭副字幕")
        }
    }

    func disableSecondarySubtitle(showFeedback: Bool = true) {
        cancelActiveSubtitleAlignment(showToast: false)
        activeSecondarySubtitleSelection = .off
        secondaryLocalSubtitleName = nil
        secondarySubtitleTimeScale = 1.0
        isSecondaryAlignedToPrimary = false
        if appState.subtitleStyle.secondaryDelaySeconds != 0 {
            appState.subtitleStyle.secondaryDelaySeconds = 0
        }
        appState.recordSecondarySubtitleChoice(
            serverId: session.server.id,
            item: currentItem,
            preference: .disabled
        )
        if let handle = playerHandle {
            dk_player_select_secondary_subtitle_track(handle, -1)
        }
        if showFeedback {
            appState.showToast(L10n.t("subtitle.toast.secondary_disabled", "已关闭副字幕"), icon: "captions.bubble")
        }
    }

    func selectSecondarySubtitleOption(_ option: PlayerSubtitleTrackOption) {
        guard option.selection == .off || option.selection != activeSubtitleSelection else { return }
        cancelActiveSubtitleAlignment(showToast: false)
        switch option.selection {
        case .off:
            disableSecondarySubtitle()
        case .embedded(let avIdx):
            secondaryLocalSubtitleName = nil
            secondarySubtitleTimeScale = 1.0
            isSecondaryAlignedToPrimary = false
            if appState.subtitleStyle.secondaryDelaySeconds != 0 {
                appState.subtitleStyle.secondaryDelaySeconds = 0
            }
            activeSecondarySubtitleSelection = .embedded(avStreamIndex: avIdx)
            appState.recordSecondarySubtitleChoice(
                serverId: session.server.id,
                item: currentItem,
                preference: option.toPreference()
            )
            if let handle = playerHandle {
                dk_player_select_secondary_subtitle_track(handle, Int32(avIdx))
                applyKernelSubtitleStyle()
                appState.showToast(L10n.f("subtitle.toast.secondary_enabled", "已开启双语副字幕: %@", String(describing: option.label)), icon: "captions.bubble.fill")
            }
        case .remoteExternal:
            if let ext = option.externalItem {
                appState.recordSecondarySubtitleChoice(
                    serverId: session.server.id,
                    item: currentItem,
                    preference: option.toPreference()
                )
                loadRemoteExternalSubtitle(item: ext, embyStreamIndex: option.embyIndex, silentToast: false, asSecondary: true)
            }
        case .localExternal:
            break
        }
    }
}
