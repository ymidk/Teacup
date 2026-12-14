import AppKit
import AVFoundation
import AVKit
import CoreAudio
import CryptoKit
import Darwin
import ImageIO
import OSLog
import Security
import SwiftUI
import UniformTypeIdentifiers

// Everything the player does with a network receiver: finding and selecting one, casting to it,
// following its transport, and pausing around system sleep.
extension Library {
    func observeSystemSleep() {
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (Library) -> Void) {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self { action(self) }
                }
            })
        }
        observe(NSWorkspace.willSleepNotification) { $0.systemWillSleep() }
        observe(NSWorkspace.didWakeNotification) {
            PlaybackDiagnostics.shared.record(.systemWake, stream: $0.dlna.relay?.traceID)
            $0.systemDidWake(displayAwake: CGDisplayIsAsleep(CGMainDisplayID()) == 0)
        }
        // A wake that arrives before the display is on is finished here.
        observe(NSWorkspace.screensDidWakeNotification) { $0.systemDidWake(displayAwake: true) }
    }

    func clearSleepPause() {
        sleepResume?.cancel()
        sleepResume = nil
        sleepPause = nil
    }

    func systemWillSleep() {
        PlaybackDiagnostics.shared.record(.systemSleep, stream: dlna.relay?.traceID)
        sleepResume?.cancel()
        sleepResume = nil
        defer { dlna.wakeLock.releaseNow() }
        guard let renderer, playing, !outputBusy, let relay = dlna.relay,
              let entry = playbackQueue.currentID else { return }
        // The system holds sleep until this returns, so the receiver pauses cleanly instead of running dry.
        let paused = DispatchSemaphore(value: 0)
        Task.detached {
            if (try? await renderer.call("Pause", timeout: 2)) != nil { paused.signal() }
        }
        guard paused.wait(timeout: .now() + 2.5) == .success else {
            playbackLog.notice("Couldn’t pause the receiver before system sleep.")
            return
        }
        relay.setPaused(true)
        playing = false
        playbackPosition.syncIndicator(to: position, advancing: false, easing: false)
        sleepPause = (entry, appClock.now)
        playbackLog.notice("Paused the receiver for system sleep.")
    }

    func systemDidWake(displayAwake: Bool) {
        // Maintenance wakes leave the display off, and the Mac is about to sleep again.
        guard displayAwake else { return }
        updateCastWakeLock()
        guard let pause = sleepPause else { return }
        sleepPause = nil
        let slept = pause.began.duration(to: appClock.now).components.seconds
        guard let device = renderer, !playing, playbackQueue.currentID == pause.entry else { return }
        guard pause.began.duration(to: appClock.now) < sleepResumeLimit else {
            playbackLog.notice("Left the receiver paused after \(slept, privacy: .public)s of system sleep.")
            return
        }
        sleepResume = Task { [weak self] in
            // The network returns a moment after the Mac does.
            for _ in 0..<10 {
                if (try? await device.call("GetTransportInfo", timeout: 2)) != nil { break }
                guard let self else { return }
                try? await self.appClock.sleep(for: .seconds(2))
            }
            for _ in 0..<10 where self?.canStartPlayback == false {
                guard let self else { return }
                try? await self.appClock.sleep(for: .milliseconds(300))
            }
            guard let self, !Task.isCancelled, renderer == device, !playing, !preparingCast,
                  playbackQueue.currentID == pause.entry, canStartPlayback else { return }
            playbackLog.notice("Resuming the receiver after \(slept, privacy: .public)s of system sleep.")
            toggle()
        }
    }

    func restoreOutput() async {
        await scanOutputs(reuseRecent: true, discoverNew: true)
    }

    func scanOutputs(reuseRecent: Bool = false, discoverNew: Bool = false) async {
        guard !scanningOutputs, !preparingCast else { return }
        if reuseRecent, !outputs.isEmpty, let lastOutputScan,
           lastOutputScan.duration(to: appClock.now) < .seconds(6) { return }

        scanningOutputs = true
        outputError = nil
        outputVerifiedAt.removeAll(keepingCapacity: true)
        verifiedOutputs = []
        defer {
            scanningOutputs = false
            restoringOutput = false
        }

        let defaults = UserDefaults.standard
        var known = defaults.dictionary(forKey: Self.knownOutputKey) as? [String: String] ?? [:]
        if let preferredOutput, let address = defaults.url(forKey: Self.selectedOutputAddressKey) {
            known[preferredOutput] = address.absoluteString
        }
        if let renderer { known[renderer.rememberedID] = renderer.descriptionURL.absoluteString }
        let started = appClock.now
        await withTaskGroup(of: DLNARenderer?.self) { group in
            for (id, address) in known {
                guard let url = URL(string: address) else { continue }
                group.addTask {
                    guard let device = await DLNARenderer.reconnect(url, expectedID: id),
                          await device.isSelectable() else { return nil }
                    return device
                }
            }
            for await device in group {
                if let device {
                    addDiscoveredOutput(device)
                    let elapsed = String(describing: started.duration(to: appClock.now))
                    playbackLog.notice("Verified saved DLNA output by address in \(elapsed, privacy: .public).")
                }
            }
        }

        guard !Task.isCancelled, !preparingCast else { return }
        lastOutputScan = appClock.now
        if reuseRecent && !discoverNew && !outputs.isEmpty { return }
        do {
            _ = try await DLNARenderer.discover { [weak self] device in
                await self?.verifyDiscoveredOutput(device)
            }
            if !Task.isCancelled { lastOutputScan = appClock.now }
        } catch {
            if !Task.isCancelled { outputError = error.localizedDescription }
        }
    }

    func verifyDiscoveredOutput(_ device: DLNARenderer) async {
        guard !preparingCast, !outputs.contains(where: { $0.rememberedID == device.rememberedID }),
              await device.isSelectable() else { return }
        addDiscoveredOutput(device)
    }

    func addDiscoveredOutput(_ device: DLNARenderer) {
        guard !Task.isCancelled else { return }
        outputVerifiedAt[device.rememberedID] = appClock.now
        var currentOutputs = verifiedOutputs.filter { $0.rememberedID != device.rememberedID }
        currentOutputs.append(device)
        verifiedOutputs = currentOutputs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if renderer == nil, !playing, !preparingCast, !outputBusy, preferredOutput == device.rememberedID {
            restoringOutput = false
            activateOutput(device, prewake: false)
        }
    }

    func selectOutput(_ destination: DLNARenderer?) {
        guard canSelectOutput else { return }
        if let destination {
            guard outputs.contains(destination) else { return }
            var known = UserDefaults.standard.dictionary(forKey: Self.knownOutputKey) as? [String: String] ?? [:]
            if known.count >= 8, known[destination.rememberedID] == nil, let cachedID = known.keys.sorted().first {
                known.removeValue(forKey: cachedID)
            }
            known[destination.rememberedID] = destination.descriptionURL.absoluteString
            UserDefaults.standard.set(known, forKey: Self.knownOutputKey)
        }
        preferredOutput = destination?.rememberedID
        UserDefaults.standard.set(preferredOutput, forKey: Self.selectedOutputKey)
        UserDefaults.standard.set(destination?.descriptionURL, forKey: Self.selectedOutputAddressKey)
        restoringOutput = false
        if renderer != destination { activateOutput(destination, prewake: true) }
        else if let destination { dlna.scheduleWake(destination) }
    }

    func activateOutput(_ destination: DLNARenderer?, prewake: Bool) {
        clearSleepPause()
        let wasPreparing = preparingCast
        cancelCast()
        dlna.resetWake()
        let wasPlaying = playing
        let resumeAt = position
        let previous = renderer
        let playedHere = dlna.relay != nil && !wasPreparing
        renderer = destination
        if prewake, let destination { dlna.scheduleWake(destination) }
        monitorVolume(destination)
        clearNextCast()
        outputBusy = true
        outputCommandQuiet = false
        expectedTransportState = nil
        expectedSeekPosition = nil
        clearMacUpcoming()
        macSeekToken += 1
        macSeeking = false
        player.pause()
        playing = false
        playbackPosition.syncIndicator(to: position, advancing: false, easing: false)
        stopRelay()
        func applySelection() {
            outputBusy = false
            if waitingForAutoplay {
                advanceWaitingAutoplay()
                return
            }
            guard let current, let url = playableURL(for: current) else { return }
            if let destination {
                if wasPlaying { cast(current, origin: url, to: destination, at: resumeAt) }
            } else {
                startMac(url, at: resumeAt, autoplay: wasPlaying)
            }
        }
        if dlna.hasPendingCleanup || playedHere {
            Task {
                await dlna.whenIdle()
                if playedHere, let previous { _ = try? await previous.call("Stop") }
                applySelection()
            }
        } else {
            applySelection()
        }
    }

    func cancelCast() {
        guard dlna.cancelStart() else { return }
        preparingCast = false
        outputBusy = false
        outputCommandQuiet = false
    }

    func monitorVolume(_ device: DLNARenderer?) {
        volumeMonitor?.cancel()
        volumeWriter?.cancel()
        volumeMonitor = nil
        volumeWriter = nil
        receiverVolumeRange = nil
        receiverVolume = nil
        confirmedReceiverVolume = nil
        pendingReceiverVolume = nil
        receiverVolumeSettlingUntil = nil
        guard let device, device.supportsVolume else { return }
        volumeMonitor = Task {
            async let firstVolume = try? device.volume()
            guard let range = try? await device.volumeRange(), !Task.isCancelled else { return }
            receiverVolumeRange = range
            if let first = await firstVolume, !Task.isCancelled {
                confirmedReceiverVolume = first
                receiverVolume = range.fraction(for: first)
            }
            while !Task.isCancelled {
                do { try await appClock.sleep(for: .seconds(playing ? 3 : 8)) }
                catch { return }
                let lastConfirmed = confirmedReceiverVolume
                if volumeWriter == nil,
                   receiverVolumeSettlingUntil.map({ appClock.now >= $0 }) ?? true,
                   let value = try? await device.volume(),
                   !Task.isCancelled, volumeWriter == nil, confirmedReceiverVolume == lastConfirmed,
                   receiverVolumeSettlingUntil.map({ appClock.now >= $0 }) ?? true {
                    confirmedReceiverVolume = value
                    let nextFraction = range.fraction(for: value)
                    if receiverVolume != nextFraction { receiverVolume = nextFraction }
                }
            }
        }
    }

    func changeReceiverVolume(_ fraction: Double) {
        guard let device = renderer, let range = receiverVolumeRange, confirmedReceiverVolume != nil,
              fraction.isFinite else { return }
        let value = range.value(at: fraction)
        guard receiverVolume != range.fraction(for: value) else { return }
        receiverVolume = range.fraction(for: value)
        pendingReceiverVolume = value
        receiverVolumeSettlingUntil = appClock.now.advanced(by: .seconds(2))
        guard volumeWriter == nil else { return }

        volumeWriter = Task {
            defer { if !Task.isCancelled { volumeWriter = nil } }
            while !Task.isCancelled {
                do { try await appClock.sleep(for: .milliseconds(110)) }
                catch { return }
                guard let next = pendingReceiverVolume else { return }
                pendingReceiverVolume = nil
                do {
                    try await device.setVolume(next)
                    guard !Task.isCancelled else { return }
                    confirmedReceiverVolume = next
                    receiverVolumeSettlingUntil = appClock.now.advanced(by: .seconds(2))
                } catch {
                    guard !Task.isCancelled else { return }
                    if pendingReceiverVolume == nil {
                        receiverVolume = confirmedReceiverVolume.map { range.fraction(for: $0) }
                        notice = "Couldn’t change volume on \(device.name). \(error.localizedDescription)"
                    }
                }
                guard pendingReceiverVolume != nil else { return }
            }
        }
    }

    func clearNextCast() {
        dlna.clearUpcoming()
    }

    func castResource(_ song: Track, fallback: URL? = nil) -> DLNAResource? {
        let source: URL?
        if let local = song.localURL {
            guard files.contains(where: { $0.id == song.id }) else { return nil }
            source = local
        } else {
            source = server?.url("stream", ["id": song.id, "format": "raw"]) ?? fallback
        }
        guard let source else { return nil }
        return DLNAResource(source: source, contentType: song.contentType, suffix: song.suffix)
    }

    func prepareNextCast() {
        guard let renderer, dlna.relay != nil else { return }
        guard let next = nextPlaybackEntry(automatic: true), let resource = castResource(next.track) else {
            clearNextCast()
            return
        }
        dlna.prepareUpcoming(next, resource: resource, device: renderer)
    }

    func updateReceiverQueue(_ device: DLNARenderer) async {
        guard dlna.hasQueueUpdate else { return }
        deferringPlaybackRequests = true
        outputBusy = true
        await dlna.updateQueue(on: device)
        finishDeferredReceiverCommand()
    }

    func finishDeferredReceiverCommand() {
        deferringPlaybackRequests = false
        let choice = pendingPlaybackRequest
        pendingPlaybackRequest = nil
        guard !Task.isCancelled else { return }
        outputBusy = false
        outputCommandQuiet = false
        if let choice { requestPlayback(choice) }
    }

    func adoptReceiverTrack(_ armed: DLNAPlaybackSession.Upcoming, sample: DLNAPlaybackSample) -> Bool {
        guard dlna.upcoming === armed, armed.relay != nil,
              adoptUpcomingEntry(armed.entry), dlna.adopt(armed) else { return false }
        recordedCurrentTrack = false
        listenTracker = ListenTracker()
        waitingForAutoplay = false
        expectedTransportState = nil
        expectedSeekPosition = nil
        dlna.interruptedPosition = nil
        length = sample.duration.flatMap { $0 > 0 ? $0 : nil } ?? armed.entry.track.duration ?? 0
        playing = sample.state == "PLAYING"
        position = max(0, sample.position ?? 0)
        playbackPosition.syncIndicator(to: position, at: sample.sampledAt, advancing: playing, easing: false)
        savePlaybackCheckpoint()
        if playing || position > 0 { recordListening() }
        prepareAutoplay()
        prepareNextCast()
        return true
    }

    func cast(_ track: Track, origin: URL, to device: DLNARenderer, at resumeAt: Double = 0) {
        guard let entry = playbackQueue.current, entry.track.id == track.id,
              let resource = castResource(track, fallback: origin) else { return }
        outputBusy = true
        outputCommandQuiet = false
        preparingCast = true
        playing = false
        expectedTransportState = nil
        expectedSeekPosition = nil
        notice = nil
        dlna.start(entry, resource: resource, on: device, at: resumeAt) { [weak self] result in
            guard let self else { return }
            outputBusy = false
            preparingCast = false
            switch result {
            case let .success(confirmed):
                position = confirmed.sample.position ?? 0
                if let duration = confirmed.sample.duration, duration > 0 { length = duration }
                if !confirmed.resumed {
                    notice = "\(device.name) is playing, but couldn’t resume at \(clock(resumeAt))."
                }
                playing = true
                var initialClock = ReceiverClockPhase()
                if let prior = confirmed.sample.priorPosition {
                    initialClock.observe(position: prior.position, at: prior.sampledAt,
                                         uncertainty: prior.uncertainty, quantized: prior.quantized)
                }
                if let seconds = confirmed.sample.position {
                    let observed = initialClock.observe(
                        position: seconds,
                        at: confirmed.sample.sampledAt,
                        uncertainty: confirmed.sample.sampleUncertainty,
                        quantized: confirmed.sample.positionQuantized
                    )
                    let indicatorPos = length > 0 ? min(length, observed.position) : observed.position
                    playbackPosition.syncIndicator(to: indicatorPos, at: confirmed.sample.sampledAt,
                                                   advancing: observed.advancing, easing: false)
                } else {
                    playbackPosition.syncIndicator(to: position, at: confirmed.sample.sampledAt,
                                                   advancing: true, easing: false)
                }
                dlna.relay?.noteReceiverProgress()
                recordListening()
                beginPolling(device, stream: confirmed.stream, initialClock: initialClock,
                             initialRawPosition: confirmed.sample.position,
                             initialSampleAt: confirmed.sample.sampledAt)
                savePlaybackCheckpoint()
                prepareNextCast()
                prepareAutoplay()
            case let .failure(error):
                notice = error.localizedDescription
            }
        }
    }

    func stopRelay() {
        expectedTransportState = nil
        expectedSeekPosition = nil
        dlna.stopTransport()
    }

    func updateCastWakeLock() {
        dlna.wakeLock.update(casting: renderer != nil && (playing || preparingCast))
    }

    func dropoutMark(at time: Date = .now) -> PlaybackDiagnostics.Mark? {
        guard let current, let renderer else { return nil }
        return PlaybackDiagnostics.Mark(time: time, title: current.title, artist: current.artist,
            output: renderer.name, positionSeconds: PlaybackDiagnostics.validPosition(position),
            playing: playing, stream: dlna.relay?.traceID)
    }

    func captureDropout(_ trigger: PlaybackDiagnostics.Trigger, at time: Date = .now,
                                covering span: TimeInterval = 0) {
        guard let mark = dropoutMark(at: time), pendingDropoutReports.insert(trigger).inserted else { return }
        Task { [weak self, appClock] in
            defer { self?.pendingDropoutReports.remove(trigger) }
            do {
                try await appClock.sleep(for: .seconds(3))
                let report = PlaybackDiagnostics.shared.report(for: mark, trigger: trigger, covering: span)
                _ = try await Task.detached(priority: .utility) { try PlaybackDiagnostics.save(report) }.value
            } catch {
                playbackLog.error("Couldn’t save automatic dropout report. Error \((error as NSError).code).")
            }
        }
    }

    func markDropout(directory: URL? = nil) async {
        guard canMarkDropout, let mark = dropoutMark() else { return }
        capturingDropout = true
        defer { capturingDropout = false }
        do {
            try await appClock.sleep(for: .seconds(3))
            let report = PlaybackDiagnostics.shared.report(for: mark)
            let file = try await Task.detached(priority: .utility) {
                try PlaybackDiagnostics.save(report, to: directory)
            }.value
            dropoutCapture = .success(file)
        } catch is CancellationError {
            return
        } catch {
            dropoutCapture = .failure(error)
        }
    }

    func beginPolling(_ device: DLNARenderer, stream: URL,
                      initialClock: ReceiverClockPhase = ReceiverClockPhase(),
                      initialRawPosition: Double? = nil,
                      initialSampleAt: ContinuousClock.Instant? = nil) {
        let receiverName = device.name
        let initialSampleAt = initialSampleAt ?? appClock.now
        dlna.observe { [weak self] in
            var stream = stream
            var missed = 0
            var stoppedSamples = 0
            var lastPositionSample = initialSampleAt
            var lastRawPosition = initialRawPosition
            var receiverClock = initialClock
            var wasAdvancing = true
            var recordedAdvance = false
            var lastObservedTransferFault = Date.distantPast
            var loggedPositionReset = false
            var unconfirmedHandoffSince: ContinuousClock.Instant?
            // Mid-track, a receiver confirmed playing is asked every third second; the clock runs on between.
            var cruising = false
            var cruiseTicks = 0
            var cruisedFrom: Double?
            let controlWarning = "Playback controls couldn’t reach \(receiverName). Teacup is still serving the track."
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await appClock.sleep(for: .seconds(missed >= 3 ? 3 : (playing || dlna.armed != nil ? 1 : 3)))
                    guard !outputBusy else { continue }
                    if playing, let relay = dlna.relay,
                       let fault = PlaybackDiagnostics.shared.recentTransferFault(stream: relay.traceID,
                                                                                since: lastObservedTransferFault) {
                        lastObservedTransferFault = fault.time
                        captureDropout(fault.trigger, at: fault.time, covering: fault.span)
                    }
                    if cruising, playing, cruiseTicks < 2, expectedSeekPosition == nil {
                        cruiseTicks += 1
                        let now = appClock.now
                        let sampled = cruisedFrom ?? position
                        cruisedFrom = sampled
                        let cruised = sampled + Double(lastPositionSample.duration(to: now).components.seconds)
                        position = length > 0 ? min(length, cruised) : cruised
                        let elapsed = max(0, durationSeconds(lastPositionSample.duration(to: now)))
                        let estimated = receiverClock.position(at: now) ?? (sampled + elapsed)
                        let indicatorPos = length > 0 ? min(length, estimated) : estimated
                        playbackPosition.syncIndicator(to: indicatorPos, at: now, advancing: true, easing: false)
                        await updateReceiverQueue(device)
                        continue
                    }
                    let sample = try await device.playbackSample(clock: appClock)
                    guard !Task.isCancelled else { return }
                    guard !outputBusy else { continue }
                    missed = 0
                    let sampledPosition = lastRawPosition ?? cruisedFrom ?? position
                    cruising = false
                    cruiseTicks = 0
                    cruisedFrom = nil
                    let queued = dlna.armed.flatMap { item in
                        item.stream.flatMap { sample.belongs(to: $0) ? item : nil }
                    }
                    PlaybackDiagnostics.shared.record(.receiverSample, stream: queued?.relay?.traceID ?? dlna.relay?.traceID,
                        sample: sample, expected: queued?.stream ?? stream)
                    if notice == controlWarning { notice = nil }
                    if let armedCast = dlna.armed, let nextStream = armedCast.stream, sample.belongs(to: nextStream) {
                        let pausedAtStart = playing && sample.pausedBeforeProgress
                        if pausedAtStart {
                            let began = unconfirmedHandoffSince ?? appClock.now
                            unconfirmedHandoffSince = began
                            if began.duration(to: appClock.now) < .seconds(2) { continue }
                        }
                        if sample.confirmsNativeHandoff(to: nextStream) {
                            guard adoptReceiverTrack(armedCast, sample: sample) else {
                                finishTrack()
                                return
                            }
                            stream = nextStream
                            stoppedSamples = 0
                            lastPositionSample = sample.sampledAt
                            lastRawPosition = nil
                            receiverClock.reset()
                            wasAdvancing = false
                            recordedAdvance = false
                            loggedPositionReset = false
                            unconfirmedHandoffSince = nil
                            if pausedAtStart {
                                captureDropout(.receiverPaused)
                                dlna.interruptedPosition = 0
                                notice = "\(receiverName) paused before starting this track. Press Play to retry."
                                playbackLog.notice("Receiver paused before the queued track advanced.")
                            }
                        } else if sample.state == "PLAYING" {
                            let began = unconfirmedHandoffSince ?? appClock.now
                            unconfirmedHandoffSince = began
                            if playing, began.duration(to: appClock.now) >= .seconds(5) {
                                playbackLog.notice("Receiver reported the queued stream playing without progress. Starting it explicitly.")
                                finishTrack()
                                return
                            }
                            continue
                        }
                    } else {
                        unconfirmedHandoffSince = nil
                    }
                    if sample.state == "STOPPED" || sample.state == "NO_MEDIA_PRESENT" {
                        let nearEnd = length > 0 && position >= max(0.5, length - 3)
                        let stoppedOnNext = sample.confirmsStoppedHandoff(to: dlna.armed?.stream,
                            nearEnd: nearEnd || unconfirmedHandoffSince != nil)
                        guard sample.belongs(to: stream) || sample.state == "NO_MEDIA_PRESENT" || stoppedOnNext else { continue }
                        stoppedSamples += 1
                        if nearEnd && dlna.armed != nil && stoppedSamples < 3 { continue }
                        guard nearEnd || stoppedSamples >= 2 else { continue }
                        let wasPlaying = playing
                        playing = false
                        receiverClock.reset()
                        wasAdvancing = false
                        playbackPosition.syncIndicator(to: position, advancing: false, easing: false)
                        if wasPlaying {
                            let lastKnown = sample.belongs(to: stream)
                                ? sample.stoppedPosition(lastKnown: position, elapsed: lastPositionSample.duration(to: appClock.now))
                                : position
                            if stoppedOnNext || (length > 0 && lastKnown >= max(0.5, length - 3)) {
                                if stoppedOnNext {
                                    playbackLog.notice("Receiver loaded the queued stream but stayed stopped. Starting it explicitly.")
                                }
                                finishTrack()
                                return
                            }
                            let traceID = dlna.relay?.traceID ?? "unknown"
                            let reportedPosition = sample.position.map { clock($0) } ?? "missing"
                            let trackMatch = sample.belongs(to: stream)
                            playbackLog.notice("Stream \(traceID, privacy: .public) interrupted: state=\(sample.state ?? "missing", privacy: .public), position=\(reportedPosition, privacy: .public), expected URI matches=\(trackMatch, privacy: .public), resume position=\(clock(lastKnown), privacy: .public).")
                            dlna.interruptedPosition = lastKnown
                            position = lastKnown
                            captureDropout(.receiverStopped)
                            notice = "\(device.name) stopped at \(clock(lastKnown)). Press Play to resume."
                        }
                    } else if sample.belongs(to: stream) {
                        stoppedSamples = 0
                        var settlingTransport = false
                        var transportJustResumed = false
                        if let expected = expectedTransportState {
                            let confirmed = expected.playing ? sample.state == "PLAYING" : sample.state == "PAUSED_PLAYBACK"
                            if confirmed || appClock.now >= expected.until {
                                if confirmed && expected.playing { transportJustResumed = true }
                                expectedTransportState = nil
                            } else if sample.state == "PLAYING" || sample.state == "PAUSED_PLAYBACK" || sample.state == "TRANSITIONING" {
                                settlingTransport = true
                            }
                        }
                        if !settlingTransport {
                            dlna.relay?.setPaused(sample.state == "PAUSED_PLAYBACK")
                        }
                        if let seconds = sample.position {
                            if seconds == 0, position >= 3 {
                                // The Denon can clear the clock before reporting that the current stream stopped.
                                if !loggedPositionReset {
                                    let priorPosition = clock(position)
                                    playbackLog.notice("Receiver reset its clock to zero on the same stream at \(priorPosition, privacy: .public). Holding the last position.")
                                    loggedPositionReset = true
                                }
                            } else {
                                loggedPositionReset = false
                                if sample.state == "PLAYING", seconds > sampledPosition, let relay = dlna.relay {
                                    relay.noteReceiverProgress()
                                    if !recordedAdvance {
                                        playbackLog.notice("Stream \(relay.traceID, privacy: .public) playback advanced to \(seconds, privacy: .public)s.")
                                        recordedAdvance = true
                                    }
                                }
                                lastRawPosition = seconds
                                var settlingSeek = false
                                var seekJustSettled = false
                                if let expectedSeek = expectedSeekPosition {
                                    if abs(seconds - expectedSeek.target) <= 3 || appClock.now >= expectedSeek.until {
                                        expectedSeekPosition = nil
                                        seekJustSettled = true
                                    } else {
                                        settlingSeek = true
                                    }
                                }
                                if !settlingSeek {
                                    position = seconds
                                    lastPositionSample = sample.sampledAt
                                    if sample.state == "PLAYING", !settlingTransport {
                                        if seekJustSettled || transportJustResumed {
                                            receiverClock.reset()
                                        }
                                        let observed = receiverClock.observe(
                                            position: seconds,
                                            at: sample.sampledAt,
                                            uncertainty: sample.sampleUncertainty,
                                            quantized: sample.positionQuantized
                                        )
                                        let indicatorPos = length > 0 ? min(length, observed.position) : observed.position
                                        playbackPosition.syncIndicator(
                                            to: indicatorPos,
                                            at: sample.sampledAt,
                                            advancing: observed.advancing,
                                            easing: !seekJustSettled && !transportJustResumed && wasAdvancing && !observed.discontinuity
                                        )
                                        wasAdvancing = observed.advancing
                                    } else if !settlingTransport {
                                        receiverClock.reset()
                                        playbackPosition.syncIndicator(to: seconds, at: sample.sampledAt,
                                                                       advancing: false, easing: false)
                                        wasAdvancing = false
                                    }
                                }
                            }
                        }
                        if let duration = sample.duration, duration > 0, duration != length { length = duration }
                        if !settlingTransport {
                            if sample.state == "PLAYING" {
                                dlna.interruptedPosition = nil
                                if !playing { playing = true }
                                // Starts and endings are watched every second, where handoffs and stalls show.
                                cruising = !loggedPositionReset && unconfirmedHandoffSince == nil && wasAdvancing
                                    && sample.position.map { $0 >= 5 && length - $0 > 15 } ?? false
                            } else if sample.state == "PAUSED_PLAYBACK", playing {
                                receiverClock.reset()
                                wasAdvancing = false
                                playbackPosition.syncIndicator(to: position, at: sample.sampledAt,
                                                               advancing: false, easing: false)
                                captureDropout(.receiverPaused)
                                playing = false
                            }
                        }
                        await updateReceiverQueue(device)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    missed += 1
                    PlaybackDiagnostics.shared.record(.receiverPollFailed, stream: dlna.relay?.traceID)
                    if missed == 3 { notice = controlWarning }
                }
            }
        }
    }

    func sendOutput(_ action: String, fields: [(String, String)] = [], quiet: Bool = false,
                    update: @escaping @MainActor () -> Void = {},
                    revert: (@MainActor () -> Void)? = nil) {
        guard let renderer, !outputBusy else { return }
        deferringPlaybackRequests = true
        outputCommandQuiet = quiet
        outputBusy = true
        Task {
            defer { finishDeferredReceiverCommand() }
            do {
                try await dlna.control(action, fields: fields, on: renderer)
                update()
            } catch {
                revert?()
                notice = error.localizedDescription
            }
        }
    }
}
