import Foundation
import DonbyCore
import DonbyKernelC

// MARK: - TurboStreamByteHandle Range Scheduling, Rescue & Delegate Callbacks

extension TurboStreamByteHandle {
    func markProtocolMultiplexed(_ multiplexed: Bool) {
        condition.lock()
        if isMultiplexedProtocol != multiplexed {
            isMultiplexedProtocol = multiplexed
        }
        condition.unlock()
    }

    func requestUrgentChunk(_ chunkIndex: Int, offsetInChunk: Int = 0) {
        var evictedTasks: [URLSessionDataTask] = []
        condition.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let currentChunk = Int(max(0, cursorOffset) / Int64(store.currentMeta().chunkSize))
        let nearbyStream = arrivingCoveringStreamLocked(targetChunk: chunkIndex, offsetInChunk: offsetInChunk, now: now)
        if nearbyStream == nil && !isAborted && !isClosed && (failedCount[chunkIndex] ?? 0) < maxFailureRetriesLocked(for: chunkIndex) && canSpawnUrgentWith429CheckLocked(now: now) {
            _ = spawnUrgentExactOffsetLocked(targetChunk: chunkIndex, offsetInChunk: offsetInChunk, currentChunk: currentChunk, now: now, tasksToCancel: &evictedTasks)
        } else if let nearbyStream, let task = nearbyStream.task {
            task.priority = URLSessionTask.highPriority
        }
        let shouldLaunchLookaheadNow = !inOpenProbePhase && chunkIndex > 0 && !isAborted && !isClosed
        condition.broadcast()
        condition.unlock()
        for t in evictedTasks { TurboStreamingSessionHub.shared.cancelTask(t, intentional: true) }
        if shouldLaunchLookaheadNow {
            _ = stepBulkPrefetchSchedule()
        }
    }

    func startCoordinatorLoop() {
        coordinatorTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let shouldStop = self.stepBulkPrefetchSchedule()
                if shouldStop { break }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
    }

    func stepBulkPrefetchSchedule() -> Bool {
        condition.lock()
        if isAborted || isClosed {
            condition.unlock()
            return true
        }
        if let rawBridge {
            let nativeCursor = dk_net_bridge_get_cursor(rawBridge)
            if nativeCursor > cursorOffset { cursorOffset = nativeCursor }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if inOpenProbePhase && (now - openedUptime > 6.0) {
            inOpenProbePhase = false
        }
        if now < last429BackoffUntil {
            condition.unlock()
            return false
        }

        let meta = store.currentMeta()
        let chunkSize = meta.chunkSize
        let currentChunk = Int(max(0, cursorOffset) / Int64(chunkSize))
        if inOpenProbePhase && currentChunk >= 3 && currentChunk < max(4, meta.totalChunks - 2) {
            inOpenProbePhase = false
        }

        let totalChunks = meta.totalChunks
        let ahead = prefetchAheadChunks

        var leadCachedChunks = 0
        while leadCachedChunks < 6 {
            let probeIdx = currentChunk + leadCachedChunks
            if totalChunks > 0 && probeIdx >= totalChunks {
                leadCachedChunks = 6
                break
            }
            if store.hasChunk(probeIdx) {
                leadCachedChunks += 1
            } else {
                break
            }
        }
        var companionLead = leadCachedChunks
        while companionLead < 64 && (totalChunks == 0 || currentChunk + companionLead < totalChunks) && store.hasChunk(currentChunk + companionLead) {
            companionLead += 1
        }
        let recentSeek = lastSeekUptime > 0 && (now - lastSeekUptime) < 3.0
        dk_net_update_playback_companion_state(
            0,
            Int32(companionLead),
            inOpenProbePhase,
            recentSeek,
            !rescueChunks.isEmpty,
            Int64(measuredWireSpeedMBs * 1_048_576.0),
            store.currentMeta().estimatedBitrateBps
        )
        if companionLead >= 64 && !inOpenProbePhase && !recentSeek && rescueChunks.isEmpty && dk_net_get_download_companion_rate_limit_bps() > 0 {
            Task { @MainActor in
                DonbyDownloadManager.shared.resumeCompanionDownloadsIfHealthy()
            }
        }

        let playheadAttempt = activeAttempts.values.first {
            $0.currentChunkIndex >= 0 && $0.covers(currentChunk) && (currentChunk - $0.currentChunkIndex <= 3)
        }
        let playheadReceivingBytes: Bool = {
            guard let rec = playheadAttempt else { return leadCachedChunks > 0 }
            let bufCount = attemptBufferedCount(rec.attemptId)
            return bufCount > 0 || rec.currentChunkIndex > rec.startChunkIndex
        }()

        let effectiveCap = effectiveStreamCapLocked(now: now, leadCachedChunks: leadCachedChunks, playheadReceivingBytes: playheadReceivingBytes)
        let attemptCeiling = attemptCeilingLocked(effectiveCap: effectiveCap)

        // Dynamically promote HTTP/2 stream priority well ahead of playhead consumption
        for rec in activeAttempts.values where rec.currentChunkIndex >= 0 && rec.currentChunkIndex < rec.endChunkExclusive {
            guard let task = rec.task else { continue }
            let dist = rec.currentChunkIndex - currentChunk
            let desiredPriority: Float
            if rec.isUrgent || rec.isRescue || dist <= 12 {
                desiredPriority = 1.0
            } else if dist <= 28 {
                desiredPriority = 0.75
            } else {
                desiredPriority = 0.35
            }
            if abs(task.priority - desiredPriority) > 0.05 {
                task.priority = desiredPriority
            }
        }

        var stalledTasksToCancel: [URLSessionDataTask] = []
        var stalledLanesToReport: [Int] = []
        // Work-Stealing Tail-Trim: if a stream holding >= 2 chunks near the playhead crawls below
        // min(2 MB/s, max(480 KB/s, 0.30 * fastestLaneSpeed)), trim its trailing chunks so fast lanes take over.
        if dynamicConcurrencyCap > 1 {
            let fastestLaneBps = max(
                TurboStreamingSessionHub.shared.fastestHealthyLaneSpeedBps(),
                measuredWireSpeedMBs * 1_048_576.0 * 0.55
            )
            let trimFloorBps = min(2_000_000.0, max(480_000.0, 0.30 * fastestLaneBps))
            let focusChunk = urgentWaitingChunk ?? currentChunk
            for aid in Array(activeAttempts.keys) {
                guard let rec = activeAttempts[aid],
                      !rec.trimmedEarly,
                      rec.currentChunkIndex >= 0,
                      (rec.endChunkExclusive - rec.currentChunkIndex) >= 2,
                      focusChunk >= rec.currentChunkIndex - 2 else { continue }
                let partialBytes = attemptBufferedCount(aid)
                let hasStartedBody = rec.responseHeadersReceived || partialBytes > 0 || rec.currentChunkIndex > rec.startChunkIndex
                let elapsed = now - rec.chunkStartTimestamp
                let minWindow: TimeInterval = (urgentWaitingChunk != nil && focusChunk == rec.currentChunkIndex) ? 0.45 : 0.65
                guard hasStartedBody && elapsed >= minWindow else { continue }
                if rec.currentChunkIndex > rec.startChunkIndex && elapsed < 1.0 && (now - rec.lastByteTimestamp) < 0.8 { continue }
                let rateBps = Double(partialBytes) / max(0.05, elapsed)
                if rateBps < trimFloorBps {
                    trimSlowAttemptTailLocked(attemptId: aid)
                    stalledLanesToReport.append(rec.laneIndex)
                }
            }
        }

        for aid in Array(activeAttempts.keys) {
            guard let rec = activeAttempts[aid], rec.trimmedEarly,
                  rec.currentChunkIndex >= rec.endChunkExclusive
                    || (now - rec.lastByteTimestamp) > 1.2
                    || (rec.trimmedAtUptime > 0 && (now - rec.trimmedAtUptime) > 1.8) else { continue }
            if let t = rec.task { stalledTasksToCancel.append(t) }
            activeAttempts.removeValue(forKey: aid)
            attemptBuffers.removeValue(forKey: aid)
            if let rawBridge { dk_net_bridge_remove_attempt(rawBridge, aid) }
            if rec.currentChunkIndex >= 0 && rec.currentChunkIndex < rec.endChunkExclusive {
                for relIdx in rec.currentChunkIndex..<rec.endChunkExclusive {
                    if activeDisplayAttempt[relIdx] == aid { activeDisplayAttempt.removeValue(forKey: relIdx) }
                    if !activeAttempts.values.contains(where: { $0.covers(relIdx) }) {
                        inFlightChunks.remove(relIdx); rescueChunks.remove(relIdx); chunkStartTime.removeValue(forKey: relIdx)
                    }
                }
            }
        }
        let adaptiveColdRescue: TimeInterval = max(2.2, min(4.5, smoothedResponseTTFB * 2.5))
        let crawlFloorBps: Double = measuredWireSpeedMBs >= 1.5 ? 480_000.0 : 360_000.0
        for rec in activeAttempts.values where rec.currentChunkIndex >= currentChunk && rec.currentChunkIndex <= currentChunk + 2 && rec.currentChunkIndex < rec.endChunkExclusive {
            let idx = rec.currentChunkIndex
            if !rescueChunks.contains(idx) {
                let byteIdle = now - rec.lastByteTimestamp
                let partialBytes = attemptBufferedCount(rec.attemptId)
                let hasReceivedAny = rec.responseHeadersReceived || (rec.currentChunkIndex > rec.startChunkIndex) || (partialBytes > 0)
                let isImmediatePlayhead = (idx <= currentChunk + 1)
                let isReaderBlockedHere = (urgentWaitingChunk == idx)
                let waitElapsed = isReaderBlockedHere ? max(0, now - urgentWaitStartUptime) : 0
                let chunkElapsed = now - rec.chunkStartTimestamp
                let rateBps = Double(partialBytes) / max(0.05, chunkElapsed)

                var shouldHedgeOrRescue = isReaderBlockedHere && shouldMicroHedgeBlockedReaderLocked(rec: rec, chunk: idx, partialBytes: partialBytes, blockedWait: waitElapsed, byteIdle: byteIdle, now: now)
                if !shouldHedgeOrRescue {
                    let threshold: TimeInterval = hasReceivedAny ? (isImmediatePlayhead ? 1.1 : 1.6) : adaptiveColdRescue
                    let isSlowPlayheadCrawl = (dynamicConcurrencyCap > 1) && hasReceivedAny && isImmediatePlayhead && chunkElapsed > 1.2 && (rateBps < crawlFloorBps)
                    shouldHedgeOrRescue = (byteIdle > threshold) || isSlowPlayheadCrawl
                }

                if shouldHedgeOrRescue {
                    if dynamicConcurrencyCap <= 1 {
                        if let t = rec.task { stalledTasksToCancel.append(t) }
                        activeAttempts.removeValue(forKey: rec.attemptId)
                        attemptBuffers.removeValue(forKey: rec.attemptId)
                        if let rawBridge { dk_net_bridge_remove_attempt(rawBridge, rec.attemptId) }
                        for relIdx in rec.currentChunkIndex..<rec.endChunkExclusive where relIdx > idx {
                            if activeDisplayAttempt[relIdx] == rec.attemptId { activeDisplayAttempt.removeValue(forKey: relIdx) }
                            if !activeAttempts.values.contains(where: { $0.covers(relIdx) }) {
                                inFlightChunks.remove(relIdx)
                                rescueChunks.remove(relIdx)
                                chunkStartTime.removeValue(forKey: relIdx)
                            }
                        }
                    } else {
                        guard freeStallRescueSlotLocked(chunk: idx, currentChunk: currentChunk, ceiling: attemptCeiling, byteIdle: isReaderBlockedHere ? byteIdle : 0, tasksToCancel: &stalledTasksToCancel) else { continue }
                        if !isReaderBlockedHere || byteIdle >= 1.0 { trimSlowAttemptTailLocked(attemptId: rec.attemptId) }  // keep progressing lookahead
                    }
                    rescueChunks.insert(idx)
                    chunkStartTime[idx] = now
                    if isReaderBlockedHere { microHedgedChunks.insert(idx) }
                    if byteIdle > 1.5 || !isReaderBlockedHere {
                        stalledLanesToReport.append(rec.laneIndex)
                    }
                    let rescueSkip = (idx == currentChunk) ? computeInitialByteSkipLocked(chunkIndex: idx, offsetInChunk: Int(max(0, cursorOffset) % Int64(chunkSize))) : 0
                    spawnChunkFetchLocked(
                        index: idx,
                        isUrgent: true,
                        isRescue: true,
                        initialByteSkip: rescueSkip,
                        excludeLane: rec.laneIndex,
                        singleChunkMicroHedge: isReaderBlockedHere
                    )
                }
            }
        }

        var totalStreamsInFlight = activeAttempts.count

        if totalStreamsInFlight < effectiveCap {
            let maxChunk = totalChunks > 0 ? min(totalChunks - 1, currentChunk + ahead) : (currentChunk + min(ahead, 16))
            if maxChunk >= currentChunk {
                var candidate = currentChunk
                while candidate <= maxChunk && totalStreamsInFlight < effectiveCap {
                    if inFlightChunks.contains(candidate) || store.hasChunk(candidate) {
                        candidate += 1
                        continue
                    }
                    if (failedCount[candidate] ?? 0) >= maxFailureRetriesLocked(for: candidate) || (chunk429Retries[candidate] ?? 0) >= 12 || now < (chunkNextRetryTime[candidate] ?? 0) {
                        candidate += 1
                        continue
                    }
                    let isPlayheadImmediate = (candidate == currentChunk)
                    inFlightChunks.insert(candidate)
                    totalStreamsInFlight += 1
                    chunkStartTime[candidate] = now
                    spawnChunkFetchLocked(index: candidate, isUrgent: isPlayheadImmediate, isRescue: false)
                    candidate += 1
                }
            }
        }
        condition.unlock()
        for t in stalledTasksToCancel {
            TurboStreamingSessionHub.shared.cancelTask(t, intentional: true)
        }
        for lane in stalledLanesToReport {
            TurboStreamingSessionHub.shared.reportLaneStall(laneIndex: lane)
        }
        return false
    }

    func trimSlowAttemptTailLocked(attemptId: UInt64) {
        guard var rec = activeAttempts[attemptId],
              !rec.trimmedEarly,
              rec.currentChunkIndex >= 0,
              rec.endChunkExclusive > rec.currentChunkIndex + 1 else { return }
        let keepEnd = rec.currentChunkIndex + 1
        for relIdx in keepEnd..<rec.endChunkExclusive {
            if activeDisplayAttempt[relIdx] == attemptId {
                activeDisplayAttempt.removeValue(forKey: relIdx)
            }
        }
        rec.endChunkExclusive = keepEnd
        rec.trimmedEarly = true
        rec.trimmedAtUptime = ProcessInfo.processInfo.systemUptime
        activeAttempts[attemptId] = rec
        if let rawBridge { dk_net_bridge_update_attempt_end(rawBridge, attemptId, Int32(keepEnd)) }
        for relIdx in keepEnd..<(keepEnd + 64) {
            if inFlightChunks.contains(relIdx) && !activeAttempts.values.contains(where: { $0.covers(relIdx) }) {
                inFlightChunks.remove(relIdx)
                rescueChunks.remove(relIdx)
                chunkStartTime.removeValue(forKey: relIdx)
            }
        }
    }

    func spawnDirectRangeFetchLocked(
        startOffset: Int64,
        totalSize: Int64,
        length: Int64 = 524_288,
        excludeLane: Int? = nil
    ) {
        let clampedLen = max(1, min(2_097_152, length))
        let endByte = min(totalSize - 1, startOffset + clampedLen - 1)
        guard endByte >= startOffset else { return }

        let usedRedirected = (effectiveStreamURL != nil)
        let targetURL = effectiveStreamURL ?? streamURL
        let req = TurboStreamingSessionHub.makeRangeRequest(url: targetURL, originHost: streamURL.host, headers: headers, startByte: startOffset, endByte: endByte, timeout: 10.0)

        let attemptId = nextAttemptId
        nextAttemptId &+= 1
        let now = ProcessInfo.processInfo.systemUptime

        let ctx = StreamingChunkContext(
            attemptId: attemptId,
            chunkIndex: -1,
            chunkSize: Int(endByte - startOffset + 1),
            startByte: startOffset,
            isUrgent: true,
            isRescue: false,
            isDirectRange: true,
            requestOriginURL: targetURL,
            usedRedirectedURL: usedRedirected,
            redirectEpoch: usedRedirected ? effectiveRedirectEpoch : 0,
            owner: self
        )

        var buf = Data()
        buf.reserveCapacity(Int(endByte - startOffset + 1))
        attemptBuffers[attemptId] = buf
        directInFlightStarts[startOffset] = attemptId
        directInFlightEndOffsets[startOffset] = endByte
        let (task, laneIdx) = TurboStreamingSessionHub.shared.startTask(
            request: req,
            context: ctx,
            priority: 1.0,
            excludeLane: excludeLane
        )
        activeAttempts[attemptId] = ActiveAttemptRecord(
            attemptId: attemptId,
            startChunkIndex: -1,
            currentChunkIndex: -1,
            endChunkExclusive: -1,
            initialByteSkip: 0,
            isUrgent: true,
            isRescue: false,
            laneIndex: laneIdx,
            task: task,
            lastByteTimestamp: now,
            chunkStartTimestamp: now
        )
    }

    func spawnChunkFetchLocked(
        index: Int,
        isUrgent: Bool,
        isRescue: Bool,
        initialByteSkip: Int = 0,
        excludeLane: Int? = nil,
        singleChunkMicroHedge: Bool = false
    ) {
        let meta = store.currentMeta()
        let chunkSize = meta.chunkSize
        let safeSkip = (index > 0 && meta.totalSize > 0 && initialByteSkip > 0 && initialByteSkip < chunkSize - 16_384) ? initialByteSkip : 0
        let startByte = Int64(index) * Int64(chunkSize) + Int64(safeSkip)
        if meta.totalSize > 0 && startByte >= meta.totalSize {
            if !isRescue { inFlightChunks.remove(index) } else { rescueChunks.remove(index) }
            condition.broadcast()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let cursorChunk = Int(max(0, cursorOffset) / Int64(chunkSize))
        let aheadFromCursor = max(0, index - cursorChunk)
        let singleStreamMode = !inOpenProbePhase && dynamicConcurrencyCap <= 1
        let inSingleClickSeekSprint = !singleStreamMode && aheadFromCursor < 8 && isSingleClickSeekSprintLocked(now: now)
        let maxSpanChunks: Int = {
            if singleChunkMicroHedge { return 1 }                             // 512 KiB exact blocked-reader micro-hedge
            if index == 0 && !chunk0HeadersReceived { return 2 }              // 1 MiB Chunk 0..1 head probe (commits Chunk 0 progressively at 512 KiB)
            if inOpenProbePhase && (index == 1 || index == 2) { return 2 }    // 1 MiB Chunk 2..3 parallel open head runway
            if inOpenProbePhase && index == resumeAnchorStartChunk { return 4 } // 2 MiB speculative resume window [estChunk - 1, estChunk + 2]
            if isRescue { return 2 }                                          // 1 MiB fast rescue span
            if singleStreamMode && index > 0 {
                let singleDesired = measuredWireSpeedMBs >= 5.0 ? 48 : (measuredWireSpeedMBs >= 2.0 ? 32 : 16)
                return min(singleDesired, min(64, max(2, prefetchAheadChunks)))
            }
            if inSingleClickSeekSprint {
                // Stream 1: 2-chunk (1 MiB) playhead sprint; idx+2.. striped 2 chunks wide across warm/EWMA-verified lanes.
                if aheadFromCursor == 0 { return 2 }
                if aheadFromCursor >= 6 { return 6 }
                let verifiedStripe = TurboStreamingSessionHub.shared.hasVerifiedFastAlternateLane(forHost: (effectiveStreamURL ?? streamURL).host, excludingLane: nil)
                return verifiedStripe ? 2 : 4
            }
            let shallowPlayhead = !(0..<4).allSatisfy { store.hasChunk(cursorChunk + $0) }
            var leadProbe = 0
            while leadProbe < 16 && store.hasChunk(cursorChunk + leadProbe) { leadProbe += 1 }
            let desired: Int
            if aheadFromCursor <= 1 {
                desired = safeSkip >= 262_144 ? 5 : 4  // >= 2.0 MiB usable playhead sprint
            } else if aheadFromCursor <= 6 {
                desired = (dynamicConcurrencyCap == 2 && !shallowPlayhead) ? 8 : 4
            } else if !shallowPlayhead && leadProbe >= 16 {
                desired = measuredWireSpeedMBs >= 10.0 ? 64 : (measuredWireSpeedMBs >= 4.0 ? 32 : 16)
            } else if aheadFromCursor <= 22 {
                desired = shallowPlayhead ? 4 : 8   // 4 MiB near lookahead (compact while playhead is cold)
            } else {
                desired = shallowPlayhead ? 4 : 12  // 6 MiB steady-state bulk lookahead
            }
            return min(desired, max(2, prefetchAheadChunks))
        }()

        var spanEnd = index + 1
        let allowSpeculativeOpenSpan = (inOpenProbePhase && (index == 1 || index == 2) && redirectResolved && dynamicConcurrencyCap >= 2)
        if meta.totalSize > 0 || allowSpeculativeOpenSpan {
            let totalChunks = meta.totalSize > 0 ? meta.totalChunks : max(4, index + maxSpanChunks)
            let horizonChunk = (index == 0 && !chunk0HeadersReceived)
                ? totalChunks
                : (Int(max(0, cursorOffset) / Int64(chunkSize)) + prefetchAheadChunks + 1)
            let spanBound = ((isUrgent && !singleStreamMode) || isRescue || index == 0 || allowSpeculativeOpenSpan) ? totalChunks : min(totalChunks, horizonChunk)
            let limit = min(spanBound, index + max(1, maxSpanChunks))
            while spanEnd < limit && !store.hasChunk(spanEnd) && !inFlightChunks.contains(spanEnd) {
                inFlightChunks.insert(spanEnd)
                chunkStartTime[spanEnd] = now
                spanEnd += 1
            }
        }

        let endByte: Int64 = {
            if meta.totalSize > 0 {
                return min(meta.totalSize - 1, Int64(spanEnd) * Int64(chunkSize) - 1)
            }
            return Int64(spanEnd) * Int64(chunkSize) - 1
        }()
        let requestByteLength = Int(max(1, endByte - startByte + 1))

        let usedRedirected = (effectiveStreamURL != nil)
        let targetURL = effectiveStreamURL ?? streamURL
        let req = TurboStreamingSessionHub.makeRangeRequest(url: targetURL, originHost: streamURL.host, headers: headers, startByte: startByte, endByte: endByte, timeout: isUrgent ? 14.0 : 20.0)

        let attemptId = nextAttemptId
        nextAttemptId &+= 1

        let ctx = StreamingChunkContext(
            attemptId: attemptId,
            chunkIndex: index,
            chunkSize: requestByteLength,
            startByte: startByte,
            isUrgent: isUrgent,
            isRescue: isRescue,
            requestOriginURL: targetURL,
            usedRedirectedURL: usedRedirected,
            redirectEpoch: usedRedirected ? effectiveRedirectEpoch : 0,
            owner: self
        )

        if rawBridge == nil {
            var buf = Data()
            buf.reserveCapacity(min(requestByteLength, chunkSize * 2))
            attemptBuffers[attemptId] = buf
        }
        if activeDisplayAttempt[index] == nil {
            activeDisplayAttempt[index] = attemptId
        }
        let taskPriority: Float = {
            if isUrgent || isRescue || aheadFromCursor <= 12 { return 1.0 }
            if aheadFromCursor <= 28 { return 0.75 }
            return 0.35
        }()
        let (task, laneIdx) = TurboStreamingSessionHub.shared.startTask(
            request: req,
            context: ctx,
            priority: taskPriority,
            excludeLane: excludeLane,
            activeLaneCap: max(4, dynamicConcurrencyCap)
        )
        if let rawBridge {
            dk_net_bridge_register_attempt(rawBridge, attemptId, Int32(index), Int32(spanEnd), Int32(safeSkip), isRescue)
        }
        activeAttempts[attemptId] = ActiveAttemptRecord(
            attemptId: attemptId,
            startChunkIndex: index,
            currentChunkIndex: index,
            endChunkExclusive: spanEnd,
            initialByteSkip: safeSkip,
            isUrgent: isUrgent,
            isRescue: isRescue,
            laneIndex: laneIdx,
            task: task,
            lastByteTimestamp: now,
            chunkStartTimestamp: now
        )
    }

    /// Launches parallel 1-RTT open fan-out across warm lanes once the direct/302 edge URL is known:
    /// Lane 1 -> Chunk 1..2 (1 MiB head runway), Lane 2 -> Exact EOF 512 KiB Cues, Lane 3 -> Resume Anchor (2 MiB).
    func launchOpenParallelFanOutLocked() {
        maybePrefetchOpenHeadRunwayLocked()
        maybePrefetchOpenProbeTailLocked()
        maybePrefetchResumeAnchorLocked()
    }

    func maybePrefetchOpenHeadRunwayLocked() {
        guard inOpenProbePhase,
              !didTriggerOpenHeadRunwayPrefetch,
              (redirectResolved || chunk0HeadersReceived),
              dynamicConcurrencyCap >= 2,
              !isAborted,
              !isClosed else { return }
        let meta = store.currentMeta()
        let runwayStart = (!store.hasChunk(1) && !inFlightChunks.contains(1)) ? 1 : 2
        if meta.totalSize > 0 && meta.totalChunks <= runwayStart + 1 { return }
        if dynamicConcurrencyCap == 2, meta.totalSize > Int64(meta.chunkSize * 4) {
            let eofStart = max(0, meta.totalSize - 524_288)
            let eofChunk = Int(eofStart / Int64(max(1, meta.chunkSize)))
            if !store.hasChunk(eofChunk) && !chunk0HeadersReceived {
                return
            }
        }
        didTriggerOpenHeadRunwayPrefetch = true
        guard !store.hasChunk(runwayStart) && !inFlightChunks.contains(runwayStart) else { return }
        let lane0ToExclude = activeAttempts.values.first(where: { $0.startChunkIndex == 0 })?.laneIndex
        let now = ProcessInfo.processInfo.systemUptime
        inFlightChunks.insert(runwayStart)
        chunkStartTime[runwayStart] = now
        spawnChunkFetchLocked(index: runwayStart, isUrgent: true, isRescue: false, excludeLane: lane0ToExclude)
    }

    func maybePrefetchOpenProbeTailLocked() {
        guard inOpenProbePhase, !didTriggerProbeTailPrefetch, dynamicConcurrencyCap >= 2, !isAborted, !isClosed else { return }
        let meta = store.currentMeta()
        let chunkSize = meta.chunkSize
        let totalChunks = meta.totalChunks
        guard totalChunks > 3, meta.totalSize > Int64(chunkSize * 3) else { return }
        // Tail-First Cues Sprint: fetch ONLY the exact final 512 KiB ([max(0, totalSize - 512 KiB), totalSize - 1])
        // so 95%+ MKV Cues / MP4 moov arrive in <120ms without crawling through 1.5+ MiB of preceding tail video clusters.
        let exactTailLength: Int64 = min(524_288, meta.totalSize)
        let tailStartOffset = max(Int64(chunkSize * 2), meta.totalSize - exactTailLength)
        let firstTailChunk = Int(tailStartOffset / Int64(chunkSize))
        let allExactTailCached = (tailStartOffset % Int64(chunkSize) == 0)
            && (firstTailChunk..<totalChunks).allSatisfy { store.hasChunk($0) }
        didTriggerProbeTailPrefetch = true
        if allExactTailCached {
            return
        }
        let fetchLen = meta.totalSize - tailStartOffset
        let alreadyCovered = directSlices.contains { $0.startOffset <= tailStartOffset && ($0.startOffset + Int64($0.data.count)) >= meta.totalSize }
            || directInFlightStarts.keys.contains { startOff in
                let endOff = directInFlightEndOffsets[startOff] ?? (startOff + fetchLen - 1)
                return startOff <= tailStartOffset && endOff >= meta.totalSize - 1
            }
        if !alreadyCovered && fetchLen > 0 {
            let lane0ToExclude = activeAttempts.values.first(where: { $0.startChunkIndex == 0 })?.laneIndex
            spawnDirectRangeFetchLocked(
                startOffset: tailStartOffset,
                totalSize: meta.totalSize,
                length: fetchLen,
                excludeLane: lane0ToExclude
            )
        }
    }

    /// Speculatively prefetches the estimated resume window in parallel with Chunk 0 & EOF Cues
    /// so cold resume playback collapses 3 serial RTTs (header -> Cues -> resume jump) into 1 RTT.
    func maybePrefetchResumeAnchorLocked() {
        guard inOpenProbePhase,
              !didTriggerResumeAnchorPrefetch,
              initialStartFraction > 0.005,
              dynamicConcurrencyCap >= 3,
              !isAborted,
              !isClosed else { return }
        let meta = store.currentMeta()
        let chunkSize = meta.chunkSize
        let totalChunks = meta.totalChunks
        guard meta.totalSize > 0, chunkSize > 0, totalChunks > 12 else { return }
        let estChunk = Int(Int64(initialStartFraction * Double(meta.totalSize)) / Int64(chunkSize))
        let tailGuard = Self.tailProbeChunkCount(for: meta.totalSize)
        guard estChunk > 6, estChunk < totalChunks - tailGuard else { return }
        let anchorChunk = max(4, estChunk - 1)  // window [estChunk - 1, estChunk + 2]; span clamped to totalChunks
        didTriggerResumeAnchorPrefetch = true
        resumeAnchorStartChunk = anchorChunk
        if store.hasChunk(anchorChunk) || inFlightChunks.contains(anchorChunk) {
            return
        }
        let lane0ToExclude = activeAttempts.values.first(where: { $0.startChunkIndex == 0 })?.laneIndex
        let now = ProcessInfo.processInfo.systemUptime
        inFlightChunks.insert(anchorChunk)
        chunkStartTime[anchorChunk] = now
        spawnChunkFetchLocked(index: anchorChunk, isUrgent: true, isRescue: false, excludeLane: lane0ToExclude)
    }

    private func recordResolvedRedirectLocked(finalURL: URL, originURL: URL) -> URL? {
        guard finalURL.absoluteString != originURL.absoluteString,
              finalURL.absoluteString != streamURL.absoluteString else {
            return nil
        }
        redirectResolved = true
        if effectiveStreamURL?.absoluteString != finalURL.absoluteString {
            effectiveStreamURL = finalURL
            effectiveRedirectEpoch &+= 1
        }
        guard !didNotifyRedirectCallback else { return nil }
        didNotifyRedirectCallback = true
        return finalURL
    }

    func handleEarlyRedirectResolved(chunkIndex: Int, finalURL: URL, originURL: URL) {
        let knownMultiplexed = TurboStreamingSessionHub.shared.isHostKnownMultiplexed(finalURL)
        condition.lock()
        if knownMultiplexed {
            isMultiplexedProtocol = true
        }
        let notifyRedirectURL = recordResolvedRedirectLocked(finalURL: finalURL, originURL: originURL)
        guard effectiveStreamURL?.absoluteString == finalURL.absoluteString else {
            condition.unlock()
            return
        }
        if chunkIndex == 0 {
            launchOpenParallelFanOutLocked()
        }
        let shouldStepNow = !inOpenProbePhase && !isAborted && !isClosed
        condition.broadcast()
        condition.unlock()

        if let notifyRedirectURL {
            onResolvedRedirectURL?(notifyRedirectURL)
        }
        if shouldStepNow {
            _ = stepBulkPrefetchSchedule()
        }
    }

    func handleChunkResponseHeaders(
        attemptId: UInt64,
        index: Int,
        statusCode: Int,
        parsedTotalSize: Int64?,
        finalURL: URL?,
        originURL: URL
    ) {
        if let parsedTotalSize, parsedTotalSize > 0 {
            store.setTotalSize(parsedTotalSize, sourceURL: streamURL.absoluteString)
        }
        let knownMultiplexed = TurboStreamingSessionHub.shared.isHostKnownMultiplexed(finalURL ?? originURL)
        let now = ProcessInfo.processInfo.systemUptime

        condition.lock()
        if knownMultiplexed {
            isMultiplexedProtocol = true
        }
        if var rec = activeAttempts[attemptId], rec.currentChunkIndex == rec.startChunkIndex {
            let ttfb = now - rec.chunkStartTimestamp
            if ttfb > 0.02 && ttfb < 8.0 {
                smoothedResponseTTFB = smoothedResponseTTFB * 0.65 + ttfb * 0.35
            }
            // Reset chunkStartTimestamp to response-header arrival so slow-crawl detection measures
            // post-TTFB body transfer rate rather than conflating cold TTFB.
            rec.chunkStartTimestamp = now
            rec.responseHeadersReceived = true
            activeAttempts[attemptId] = rec
        }
        if index == 0 {
            chunk0HeadersReceived = true
            redirectResolved = true
        }
        let notifyRedirectURL = finalURL.flatMap { recordResolvedRedirectLocked(finalURL: $0, originURL: originURL) }
        if index == 0 {
            launchOpenParallelFanOutLocked()
        }
        condition.broadcast()
        condition.unlock()

        if let notifyRedirectURL {
            onResolvedRedirectURL?(notifyRedirectURL)
        }
        if index == 0 {
            _ = stepBulkPrefetchSchedule()
        }
    }
}

extension TurboStreamByteHandle {  // MARK: Shared Seek-Streak, Cap & Hedge Helpers (ADR-004)
    /// Rapid scrub: >= 2 consecutive seeks (each within 450ms) and the last one < 0.35s ago.
    func isRapidScrubStreakLocked(now: TimeInterval) -> Bool {
        recentSeekStreakCount >= 2 && lastSeekUptime > 0 && (now - lastSeekUptime) < 0.35
    }

    /// Single-click uncached seek (streak <= 1, < 1.2s ago): 2-chunk playhead sprint + striped lookahead.
    func isSingleClickSeekSprintLocked(now: TimeInterval) -> Bool {
        recentSeekStreakCount <= 1 && lastSeekUptime > 0 && (now - lastSeekUptime) < 1.2
    }

    /// Single cap source for coordinator lookahead, read() micro-hedge and urgent spawns.
    func effectiveStreamCapLocked(now: TimeInterval, leadCachedChunks: Int, playheadReceivingBytes: Bool) -> Int {
        if inOpenProbePhase {
            return (redirectResolved || chunk0HeadersReceived) ? min(2, dynamicConcurrencyCap) : 0
        }
        if isRapidScrubStreakLocked(now: now) && !playheadReceivingBytes && leadCachedChunks == 0 {
            return min(2, dynamicConcurrencyCap)  // scrub burst gate: avoids h2 RST_STREAM storms
        }
        if isMultiplexedProtocol {
            let bitrateBps = max(12_000_000.0, Double(store.currentMeta().estimatedBitrateBps))
            let wireBps = measuredWireSpeedMBs * 8_388_608.0
            let needsMoreLanes = leadCachedChunks < 24 && (measuredWireSpeedMBs < 0.1 || wireBps < bitrateBps * 1.35)
            // targetLanes >= 4 keeps seek-sprint stripes on >= 2 streams on shaped h2 edges.
            let targetLanes = needsMoreLanes ? min(TurboStreamingSessionHub.maxStreamLaneCount, max(4, dynamicConcurrencyCap)) : 4
            return min(targetLanes, dynamicConcurrencyCap)
        }
        let inPostSeekRamp = lastSeekUptime > 0 && (now - lastSeekUptime) < 3.5 && leadCachedChunks < 6
        return inPostSeekRamp ? min(4, dynamicConcurrencyCap) : dynamicConcurrencyCap
    }

    /// `effectiveCap + 1` ceiling (floored at min(2, cap) so the open-probe gate never blocks one exact hedge).
    func attemptCeilingLocked(effectiveCap: Int) -> Int {
        max(min(2, dynamicConcurrencyCap), effectiveCap) + 1
    }

    func readerAttemptCeilingLocked(now: TimeInterval, currentChunk: Int) -> Int {
        var lead = 0
        while lead < 6 && store.hasChunk(currentChunk + lead) { lead += 1 }
        let receiving = lead > 0 || activeAttempts.values.contains {
            $0.currentChunkIndex >= 0 && $0.covers(currentChunk) && (currentChunk - $0.currentChunkIndex <= 3)
                && (attemptBufferedCount($0.attemptId) > 0 || $0.currentChunkIndex > $0.startChunkIndex)
        }
        return attemptCeilingLocked(effectiveCap: effectiveStreamCapLocked(now: now, leadCachedChunks: lead, playheadReceivingBytes: receiving))
    }

    /// Shared blocked-reader micro-hedge. Pre-header: cold rescue; body: 1/chunk if rem > max(0.75s, per-stream fresh ETA) after 0.45s.
    func shouldMicroHedgeBlockedReaderLocked(rec: ActiveAttemptRecord, chunk: Int, partialBytes: Int, blockedWait: TimeInterval, byteIdle: TimeInterval, now: TimeInterval) -> Bool {
        guard dynamicConcurrencyCap > 1 else { return false }
        let hasReceivedAny = rec.responseHeadersReceived || partialBytes > 0 || rec.currentChunkIndex > rec.startChunkIndex
        if !hasReceivedAny {
            let host = (effectiveStreamURL ?? streamURL).host
            let hasFastAlt = TurboStreamingSessionHub.shared.hasVerifiedFastAlternateLane(forHost: host, excludingLane: rec.laneIndex)
            let coldThreshold = hasFastAlt ? max(0.95, smoothedResponseTTFB * 1.4) : max(2.2, min(4.5, smoothedResponseTTFB * 2.5))
            return blockedWait > coldThreshold || byteIdle > coldThreshold
        }
        guard !microHedgedChunks.contains(chunk), rec.currentChunkIndex == chunk, blockedWait >= 0.45 else { return false }
        if byteIdle > 1.25 { return true }
        let elapsed = now - rec.chunkStartTimestamp
        guard elapsed >= 0.45, partialBytes > 0 else { return false }
        let remBytes = max(0, store.expectedChunkLength(for: chunk) - (chunk == rec.startChunkIndex ? rec.initialByteSkip : 0) - partialBytes)
        let freshFetchSec = smoothedResponseTTFB + Double(store.currentMeta().chunkSize) / max(0.5 * TurboStreamingSessionHub.shared.fastestHealthyLaneSpeedBps(), 256_000)
        return Double(remBytes) / max(1.0, Double(partialBytes) / elapsed) > max(0.75, freshFetchSec)
    }

    /// Estimated seconds for an existing covering stream to deliver byte (targetChunk, offsetInChunk).
    func estimatedArrivalSecLocked(_ rec: ActiveAttemptRecord, targetChunk: Int, offsetInChunk: Int, now: TimeInterval, fastestBps: Double) -> TimeInterval {
        let chunkSize = Int64(store.currentMeta().chunkSize)
        let partial = Int64(attemptBufferedCount(rec.attemptId))
        let streamPos = Int64(rec.currentChunkIndex) * chunkSize + Int64(rec.currentChunkIndex == rec.startChunkIndex ? rec.initialByteSkip : 0) + partial
        let bytesToTarget = Double(max(0, Int64(targetChunk) * chunkSize + Int64(offsetInChunk) - streamPos))
        let elapsed = now - rec.chunkStartTimestamp
        guard rec.responseHeadersReceived || partial > 0 || rec.currentChunkIndex > rec.startChunkIndex else {
            if elapsed > max(0.95, smoothedResponseTTFB * 1.4) { return .infinity }
            return max(0, smoothedResponseTTFB - elapsed) + bytesToTarget / fastestBps
        }
        if now - max(rec.lastByteTimestamp, rec.chunkStartTimestamp) > 1.5 { return .infinity }
        let observedBps = Double(partial) / max(0.05, elapsed)
        return bytesToTarget / max(1.0, elapsed >= 0.15 ? observedBps : max(observedBps, fastestBps * 0.5))
    }

    /// Covering stream progressing <= 3 chunks behind, or ETA < 1.3 * per-stream fresh fetch or < 0.35s; nil => urgent.
    func arrivingCoveringStreamLocked(targetChunk: Int, offsetInChunk: Int, now: TimeInterval) -> ActiveAttemptRecord? {
        let covering = activeAttempts.values.filter { $0.covers(targetChunk, offsetInChunk: offsetInChunk) }
        guard !covering.isEmpty else { return nil }
        if let sameChunk = covering.first(where: { $0.currentChunkIndex == targetChunk }) { return sameChunk }
        let fastestBps = max(262_144.0, TurboStreamingSessionHub.shared.fastestHealthyLaneSpeedBps())
        let freshBound = 1.3 * (smoothedResponseTTFB + Double(store.currentMeta().chunkSize) / max(262_144.0, 0.5 * fastestBps))
        return covering.first {
            if targetChunk - $0.currentChunkIndex <= 3 && isProgressingStreamLocked($0, now: now) { return true }
            let eta = estimatedArrivalSecLocked($0, targetChunk: targetChunk, offsetInChunk: offsetInChunk, now: now, fastestBps: fastestBps)
            return eta < 0.35 || eta < freshBound
        }
    }

    func isProgressingStreamLocked(_ r: ActiveAttemptRecord, now: TimeInterval) -> Bool {  // headered, last byte < 1.0s ago, >= 360 KB/s
        let partial = attemptBufferedCount(r.attemptId), elapsed = now - r.chunkStartTimestamp
        return (r.responseHeadersReceived || partial > 0 || r.currentChunkIndex > r.startChunkIndex) && now - r.lastByteTimestamp < 1.0 && (elapsed < 0.3 || Double(partial) / elapsed >= 360_000)
    }

    /// Urgent exact-offset fetch within `effectiveCap + 1`; trims only stalled/crawling lagging covering streams. False if no slot.
    func spawnUrgentExactOffsetLocked(targetChunk: Int, offsetInChunk: Int, currentChunk: Int, now: TimeInterval, tasksToCancel: inout [URLSessionDataTask]) -> Bool {
        let ceiling = readerAttemptCeilingLocked(now: now, currentChunk: currentChunk)
        guard prepareUrgentSlotLocked(targetChunk: targetChunk, currentChunk: currentChunk, cap: ceiling - 1, tasksToCancel: &tasksToCancel) else { return false }
        for slow in activeAttempts.values where slow.covers(targetChunk) && slow.currentChunkIndex < targetChunk && !isProgressingStreamLocked(slow, now: now) { trimSlowAttemptTailLocked(attemptId: slow.attemptId) }
        inFlightChunks.insert(targetChunk)
        chunkStartTime[targetChunk] = now
        spawnChunkFetchLocked(index: targetChunk, isUrgent: true, isRescue: false, initialByteSkip: computeInitialByteSkipLocked(chunkIndex: targetChunk, offsetInChunk: offsetInChunk))
        return true
    }
}
