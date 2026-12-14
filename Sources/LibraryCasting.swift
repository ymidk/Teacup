import AppKit
import OSLog
import SwiftUI

/// Network receiver discovery, volume control, dropout capture, system sleep/wake,
/// and thin DLNA effect execution for the playback state machine.
extension Library {
    func observeSystemSleep() {
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (Library) -> Void) {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            })
        }
        observe(NSWorkspace.willSleepNotification) { $0.systemWillSleep() }
        observe(NSWorkspace.didWakeNotification) {
            PlaybackDiagnostics.shared.record(.systemWake, stream: $0.dlna.relay?.traceID)
            $0.systemDidWake(displayAwake: CGDisplayIsAsleep(CGMainDisplayID()) == 0)
        }
        observe(NSWorkspace.screensDidWakeNotification) { $0.systemDidWake(displayAwake: true) }
    }

    func systemWillSleep() {
        PlaybackDiagnostics.shared.record(.systemSleep, stream: dlna.relay?.traceID)
        sleepResumeTask?.cancel(); sleepResumeTask = nil
        defer { dlna.wakeLock.releaseNow() }
        guard playback.canPauseForSystemSleep, let token = playback.activeToken,
              let renderer, dlna.relay != nil else { return }
        let paused = DispatchSemaphore(value: 0)
        Task.detached {
            if (try? await renderer.call("Pause", timeout: 2)) != nil { paused.signal() }
        }
        guard paused.wait(timeout: .now() + 2.5) == .success else {
            playbackLog.notice("Couldn’t pause the receiver before system sleep.")
            return
        }
        dispatch(.systemSlept(token: token))
        playbackLog.notice("Paused the receiver for system sleep.")
    }

    func systemDidWake(displayAwake: Bool) {
        dispatch(.systemWoke(displayAwake: displayAwake))
    }

    func scheduleSleepResume(token: PlaybackToken) {
        sleepResumeTask?.cancel()
        guard let device = renderer else { return }
        sleepResumeTask = Task { [weak self] in
            for _ in 0..<10 {
                if (try? await device.call("GetTransportInfo", timeout: 2)) != nil { break }
                guard let self else { return }
                try? await self.appClock.sleep(for: .seconds(2))
            }
            for _ in 0..<10 where self?.canStartPlayback == false {
                guard let self else { return }
                try? await self.appClock.sleep(for: .milliseconds(300))
            }
            guard let self, !Task.isCancelled, self.renderer == device, self.canStartPlayback else { return }
            self.dispatch(.sleepResumeReady(token: token))
        }
    }

    func restoreOutput() async {
        await scanOutputs(reuseRecent: true, discoverNew: true)
    }

    func scanOutputs(reuseRecent: Bool = false, discoverNew: Bool = false) async {
        guard !scanningOutputs, !preparingCast else { return }
        if reuseRecent, !outputs.isEmpty, let lastOutputScan,
           lastOutputScan.duration(to: appClock.now) < .seconds(6) { return }

        scanningOutputs = true; outputError = nil
        outputVerifiedAt.removeAll(keepingCapacity: true); verifiedOutputs = []
        defer { scanningOutputs = false; restoringOutput = false }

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
        activateOutput(destination, prewake: true)
    }

    func activateOutput(_ destination: DLNARenderer?, prewake: Bool) {
        guard canSelectOutput else { return }
        let descriptor: OutputDescriptor = destination.map(OutputDescriptor.dlna) ?? .mac
        if renderer == destination {
            dispatch(.selectOutput(descriptor, prewake: prewake, hasPendingCleanup: false, playedOnPrevious: false))
            return
        }
        let playedHere = dlna.relay != nil && !preparingCast
        let hasCleanup = dlna.hasPendingCleanup || preparingCast
        previousRendererForStop = renderer
        renderer = destination
        monitorVolume(destination)
        dispatch(.selectOutput(descriptor, prewake: prewake, hasPendingCleanup: hasCleanup, playedOnPrevious: playedHere))
    }

    func cancelCast() { dispatch(.cancelStart) }
    func clearNextCast() { dlna.clearUpcoming() }

    func stopRelay() {
        cancelAllPlaybackTimers()
        dlna.stopTransport()
    }

    func monitorVolume(_ device: DLNARenderer?) {
        volumeMonitor?.cancel(); volumeWriter?.cancel()
        volumeMonitor = nil; volumeWriter = nil
        receiverVolumeRange = nil; receiverVolume = nil
        confirmedReceiverVolume = nil; pendingReceiverVolume = nil; receiverVolumeSettlingUntil = nil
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
                if volumeWriter == nil, receiverVolumeSettlingUntil.map({ appClock.now >= $0 }) ?? true,
                   let value = try? await device.volume(), !Task.isCancelled,
                   volumeWriter == nil, confirmedReceiverVolume == lastConfirmed,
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

    func prepareNextCast(_ next: PlaybackQueue.Entry?) {
        guard let renderer, dlna.relay != nil else { return }
        guard let next, let resource = castResource(next.track) else {
            dlna.clearUpcoming()
            return
        }
        dlna.prepareUpcoming(next, resource: resource, device: renderer)
    }

    func updateReceiverQueue(_ device: DLNARenderer) async {
        guard dlna.hasQueueUpdate else { return }
        let cmdToken = playback.allocateToken()
        dispatch(.beginSyncNext(commandToken: cmdToken))
        await dlna.updateQueue(on: device)
        guard !Task.isCancelled else { return }
        dispatch(.finishSyncNext(commandToken: cmdToken))
    }

    func adoptReceiverTrack(_ armed: DLNAPlaybackSession.Upcoming, sample: DLNAPlaybackSample) -> Bool {
        guard dlna.upcoming === armed, armed.relay != nil,
              let token = playback.activeToken, let stream = armed.stream else { return false }
        dispatch(.outputSampled(token: token, sample: sample, armedEntry: armed.entry, armedStream: stream, hasQueueUpdate: false))
        return playback.queue.currentID == armed.entry.id
    }

    func startDLNAOutput(token: PlaybackToken, entry: PlaybackQueue.Entry, resumeAt: Double) {
        guard let device = renderer,
              let resource = castResource(entry.track, fallback: playableURL(for: entry.track)) else { return }
        lastObservedTransferFault = .distantPast
        dlna.start(entry, resource: resource, on: device, at: resumeAt) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let confirmed):
                self.dispatch(.startConfirmed(token: token, stream: confirmed.stream,
                                              sample: confirmed.sample, resumed: confirmed.resumed))
            case .failure(let error):
                self.dispatch(.startFailed(token: token, message: error.localizedDescription))
            }
        }
    }

    func sendDLNACommand(token: PlaybackToken, commandToken: PlaybackToken, action: OutputCommandAction) {
        guard let device = renderer else { return }
        let (name, fields): (String, [(String, String)]) = switch action {
        case .pause: ("Pause", [])
        case .play: ("Play", [("Speed", "1")])
        case .seek(let target): ("Seek", [("Unit", "REL_TIME"), ("Target", dlnaClock(target))])
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.dlna.control(name, fields: fields, on: device)
                self.dispatch(.commandSucceeded(token: token, commandToken: commandToken))
            } catch {
                self.dispatch(.commandFailed(token: token, commandToken: commandToken, message: error.localizedDescription))
            }
        }
    }

    func pollDLNAOutput(token: PlaybackToken) {
        guard let device = renderer else { return }
        Task { [weak self, appClock] in
            guard let self else { return }
            do {
                let sample = try await device.playbackSample(clock: appClock)
                let armed = self.dlna.armed
                self.dispatch(.outputSampled(
                    token: token, sample: sample, armedEntry: armed?.entry,
                    armedStream: armed?.stream, hasQueueUpdate: self.dlna.hasQueueUpdate
                ))
            } catch {
                self.dispatch(.outputPollFailed(token: token))
            }
        }
    }

    func checkDLNATransferFault() {
        guard let relay = dlna.relay,
              let fault = PlaybackDiagnostics.shared.recentTransferFault(stream: relay.traceID,
                                                                         since: lastObservedTransferFault) else { return }
        lastObservedTransferFault = fault.time
        captureDropout(fault.trigger, at: fault.time, covering: fault.span)
    }

    func dropoutMark(at time: Date = .now) -> PlaybackDiagnostics.Mark? {
        guard let current, let renderer else { return nil }
        return PlaybackDiagnostics.Mark(time: time, title: current.title, artist: current.artist,
            output: renderer.name, positionSeconds: PlaybackDiagnostics.validPosition(position),
            playing: playing, stream: dlna.relay?.traceID)
    }

    func captureDropout(_ trigger: PlaybackDiagnostics.Trigger, at time: Date = .now, covering span: TimeInterval = 0) {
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
}
