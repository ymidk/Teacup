import Foundation
import OSLog

/// Keeps the Mac awake while it serves audio to a receiver. Local playback holds the system awake
/// through Core Audio; a cast plays nothing locally, so an idle Mac would sleep and cut the stream.
@MainActor final class CastWakeLock {
    private let grace: Duration
    private let clock: any AppClock
    private var activity: NSObjectProtocol?
    private var release: Task<Void, Never>?
    var isHeld: Bool { activity != nil }

    init(grace: Duration = .seconds(30), clock: any AppClock = ContinuousClock()) {
        self.grace = grace
        self.clock = clock
    }

    func update(casting: Bool) {
        if casting {
            release?.cancel(); release = nil
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiated, reason: "Casting audio to a network receiver")
            }
        } else if activity != nil, release == nil {
            release = Task { [weak self, grace, clock] in
                try? await clock.sleep(for: grace)
                guard !Task.isCancelled, let self else { return }
                release = nil
                if let activity { ProcessInfo.processInfo.endActivity(activity) }
                activity = nil
            }
        }
    }

    func releaseNow() {
        release?.cancel(); release = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
}

/// Thin DLNA transport & relay adapter executing effects for the playback state machine.
@MainActor final class DLNAPlaybackSession {
    let clock: any AppClock
    let wakeLock: CastWakeLock
    var relayStallLimit: Duration

    init(clock: any AppClock = ContinuousClock(), relayStallLimit: Duration = .seconds(10)) {
        self.clock = clock
        self.wakeLock = CastWakeLock(clock: clock)
        self.relayStallLimit = relayStallLimit
    }

    struct Started {
        let sample: DLNAPlaybackSample
        let resumed: Bool
        let stream: URL
        var streamOffset: Double = 0
    }

    @MainActor final class Upcoming {
        enum Stage {
            case preparing(Task<DLNARelay?, Never>)
            case ready(DLNARelay)
            case arming(DLNARelay)
            case armed(DLNARelay, stream: URL)
            case stopped
        }

        let entry: PlaybackQueue.Entry
        let device: DLNARenderer
        let resource: DLNAResource
        fileprivate var stage: Stage = .stopped

        var relay: DLNARelay? {
            switch stage {
            case .ready(let r), .arming(let r), .armed(let r, _): r
            case .preparing, .stopped: nil
            }
        }

        var stream: URL? {
            if case .armed(_, let url) = stage { url } else { nil }
        }

        fileprivate var isReadyToArm: Bool {
            if case .ready = stage { true } else { false }
        }

        init(entry: PlaybackQueue.Entry, device: DLNARenderer, resource: DLNAResource, clock: any AppClock = ContinuousClock()) {
            self.entry = entry
            self.device = device
            self.resource = resource
            let prepareTask = Task<DLNARelay?, Never> { [weak self] in
                guard let relay = try? await DLNARelay.prepare(resource: resource, peer: device.address, fullyBuffered: true, clock: clock) else {
                    return nil
                }
                guard !Task.isCancelled, let self, case .preparing = self.stage else {
                    relay.stop()
                    return nil
                }
                self.stage = .ready(relay)
                return relay
            }
            self.stage = .preparing(prepareTask)
        }

        fileprivate func cancelOrStop() {
            switch stage {
            case .preparing(let task):
                stage = .stopped
                task.cancel()
            case .ready(let relay), .arming(let relay), .armed(let relay, _):
                stage = .stopped
                relay.stop()
            case .stopped:
                break
            }
        }

        fileprivate func detachRelay() -> (relay: DLNARelay, hadStream: Bool)? {
            switch stage {
            case .ready(let relay):
                stage = .stopped
                return (relay, false)
            case .armed(let relay, _):
                stage = .stopped
                return (relay, true)
            case .preparing, .arming, .stopped:
                return nil
            }
        }

        fileprivate func markAdopted() {
            stage = .stopped
        }
    }

    private struct ArmedNext {
        let upcoming: Upcoming
        let relay: DLNARelay
        let stream: URL
    }

    /// Type-enforced transport lifecycle: `armed` and `interruptedPosition` can only exist while an active `relay` exists,
    /// and every `ArmedNext` carries both a live `DLNARelay` and a bound stream `URL`.
    private enum TransportState {
        case idle
        case active(relay: DLNARelay, armed: ArmedNext?, interruptedPosition: Double?)
    }

    private var startTask: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private var wakeTask: Task<ContinuousClock.Instant?, Never>?
    private var startToken = 0, cleanupToken = 0, wakeToken = 0
    private var wakeStarted, lastConfirmedAwake: ContinuousClock.Instant?
    private var transport: TransportState = .idle
    private(set) var upcoming: Upcoming?

    var relay: DLNARelay? {
        if case .active(let relay, _, _) = transport { relay } else { nil }
    }

    var armed: Upcoming? {
        if case .active(_, let armedNext?, _) = transport { armedNext.upcoming } else { nil }
    }

    var interruptedPosition: Double? {
        get {
            if case .active(_, _, let pos) = transport { pos } else { nil }
        }
        set {
            guard case .active(let activeRelay, let armedNext, _) = transport else { return }
            transport = .active(relay: activeRelay, armed: armedNext, interruptedPosition: newValue)
        }
    }

    private func replaceActiveRelay(_ newRelay: DLNARelay) {
        switch transport {
        case .idle:
            transport = .active(relay: newRelay, armed: nil, interruptedPosition: nil)
        case .active(let previousRelay, let armedNext, let interrupted):
            if previousRelay !== newRelay { previousRelay.stop() }
            transport = .active(relay: newRelay, armed: armedNext, interruptedPosition: interrupted)
        }
    }

    func scheduleWake(_ device: DLNARenderer) {
        guard device.supportsDenonWake, wakeTask == nil else { return }
        wakeToken += 1
        let token = wakeToken
        wakeTask = Task { [weak self, clock] in
            let started = await device.wakeDenonIfInStandby(clock: clock)
            guard !Task.isCancelled, let self, self.wakeToken == token else { return started }
            self.wakeTask = nil; self.wakeStarted = started
            if started == nil { self.lastConfirmedAwake = clock.now }
            return started
        }
    }

    func resetWake() {
        wakeToken += 1; wakeTask?.cancel(); wakeTask = nil; wakeStarted = nil; lastConfirmedAwake = nil
    }

    @discardableResult
    func cancelStart() -> Bool {
        guard let task = startTask else { return false }
        let token = startToken; startToken += 1
        task.cancel(); startTask = nil; cleanup = task; cleanupToken = token
        stopTransport()
        playbackLog.notice("Cancelled pending DLNA playback.")
        return true
    }

    var hasPendingCleanup: Bool { cleanup != nil }

    func whenIdle() async {
        guard let pending = cleanup else { return }
        let token = cleanupToken
        await pending.value
        if cleanupToken == token { cleanup = nil }
    }

    func start(_ entry: PlaybackQueue.Entry, resource: DLNAResource, on device: DLNARenderer, at resumeAt: Double,
               completion: @escaping (Result<Started, Error>) -> Void) {
        cancelStart()
        let prepared = takeUpcoming(for: entry, on: device)
        stopTransport()
        let previous = cleanup, previousCleanupToken = cleanupToken
        startToken += 1
        let token = startToken
        startTask = Task {
            var submitted = false
            let prepareAudio = Task { () async throws -> (DLNARelay, URL) in
                if Task.isCancelled {
                    prepared?.relay.stop()
                    throw CancellationError()
                }
                let audio: DLNARelay
                if let prepared {
                    if prepared.hadStream || resumeAt >= 1 {
                        defer { prepared.relay.stop() }
                        audio = try await prepared.relay.freshListener(resumeAt: resumeAt)
                    } else {
                        audio = prepared.relay
                    }
                } else {
                    audio = try await DLNARelay.prepare(resource: resource, peer: device.address,
                                                        resumeAt: resumeAt,
                                                        stallLimit: self.relayStallLimit, clock: self.clock)
                }
                if Task.isCancelled { audio.stop(); throw CancellationError() }
                do {
                    let stream = try await audio.start()
                    if Task.isCancelled { audio.stop(); throw CancellationError() }
                    return (audio, stream)
                } catch {
                    audio.stop(); throw error
                }
            }
            defer {
                prepareAudio.cancel()
                if startToken == token { startTask = nil }
                if cleanupToken == token { cleanup = nil }
            }
            do {
                await previous?.value
                try Task.checkCancellation()
                if cleanupToken == previousCleanupToken { cleanup = nil }
                let recentlyAwake = lastConfirmedAwake.map { $0.duration(to: clock.now) < .seconds(60) } ?? false
                if !recentlyAwake, wakeStarted.map({ $0.duration(to: clock.now) >= .seconds(25) }) != false {
                    scheduleWake(device)
                    if let task = wakeTask {
                        let expectedWake = wakeToken
                        let started = await task.value
                        try Task.checkCancellation()
                        if wakeTask != nil, wakeToken == expectedWake {
                            wakeTask = nil; wakeStarted = started
                            if started == nil { lastConfirmedAwake = clock.now }
                        }
                    }
                }
                let (audio, stream) = try await prepareAudio.value
                if Task.isCancelled { audio.stop(); throw CancellationError() }
                replaceActiveRelay(audio)

                let result: Started
                if let wakeStarted, wakeStarted.duration(to: clock.now) < .seconds(25) {
                    do {
                        let started = try await device.startAfterDenonWake(
                            stream, mime: resource.mime, title: entry.track.title,
                            artist: entry.track.artist, relay: audio, wokeAt: wakeStarted, clock: clock
                        ) { submitted = true }
                        if audio.startOffset > 0 {
                            let effectiveOffset = (started.position ?? 0) < max(1, audio.startOffset - 2)
                                ? audio.startOffset : 0
                            result = Started(sample: started, resumed: true, stream: stream, streamOffset: effectiveOffset)
                        } else {
                            let (sample, resumed) = try await device.resumePlayback(stream, from: started, at: resumeAt, clock: clock)
                            result = Started(sample: sample, resumed: resumed, stream: stream)
                        }
                    } catch is DLNAStartTimeout where audio.startOffset > 0 {
                        playbackLog.notice("Denon cold start with sliced FLAC timed out; retrying with full unsliced audio.")
                        let fallbackRelay = try await audio.freshListener(resumeAt: 0)
                        let fallbackStream = try await fallbackRelay.start()
                        replaceActiveRelay(fallbackRelay)
                        let confirmed = try await device.startPlayback(
                            fallbackStream, mime: resource.mime, title: entry.track.title,
                            artist: entry.track.artist, resumeAt: resumeAt, relay: fallbackRelay, clock: clock
                        )
                        if Task.isCancelled {
                            if confirmed.relay !== fallbackRelay { confirmed.relay.stop() }
                            throw CancellationError()
                        }
                        if confirmed.relay !== fallbackRelay { replaceActiveRelay(confirmed.relay) }
                        result = Started(sample: confirmed.sample, resumed: confirmed.resumed,
                                         stream: confirmed.stream, streamOffset: confirmed.streamOffset)
                    }
                } else {
                    submitted = true
                    let confirmed = try await device.startPlayback(
                        stream, mime: resource.mime, title: entry.track.title,
                        artist: entry.track.artist, resumeAt: resumeAt, relay: audio, clock: clock
                    )
                    if Task.isCancelled {
                        if confirmed.relay !== audio { confirmed.relay.stop() }
                        throw CancellationError()
                    }
                    if confirmed.relay !== audio { replaceActiveRelay(confirmed.relay) }
                    result = Started(sample: confirmed.sample, resumed: confirmed.resumed,
                                     stream: confirmed.stream, streamOffset: confirmed.streamOffset)
                }
                try Task.checkCancellation()
                lastConfirmedAwake = clock.now
                completion(.success(result))
            } catch {
                if Task.isCancelled {
                    if submitted { await Task.detached { _ = try? await device.call(.stop, timeout: 2.5) }.value }
                    return
                }
                stopTransport()
                if let failure = error as? DLNAStartTimeout, let stream = failure.stream,
                   let sample = failure.sample, sample.belongs(to: stream), sample.transportState != .paused {
                    _ = try? await device.call(.stop, timeout: 1)
                }
                if !Task.isCancelled { completion(.failure(error)) }
            }
        }
    }

    func control(_ action: DLNAAction, fields: [(String, String)], on device: DLNARenderer) async throws {
        await whenIdle()
        try Task.checkCancellation()
        _ = try await device.call(action, fields)
    }

    func stopTransport() {
        switch transport {
        case .idle:
            return
        case .active(let activeRelay, let armedNext, _):
            transport = .idle
            activeRelay.stop()
            if let armedNext {
                if upcoming === armedNext.upcoming { upcoming = nil }
                armedNext.upcoming.cancelOrStop()
                armedNext.relay.stop()
            }
        }
    }

    func clearUpcoming() {
        guard let currentUpcoming = upcoming else { return }
        upcoming = nil
        if armed !== currentUpcoming { currentUpcoming.cancelOrStop() }
    }

    func prepareUpcoming(_ entry: PlaybackQueue.Entry, resource: DLNAResource, device: DLNARenderer) {
        if upcoming?.entry.id == entry.id && upcoming?.device == device { return }
        clearUpcoming()
        upcoming = Upcoming(entry: entry, device: device, resource: resource, clock: clock)
    }

    private func takeUpcoming(for entry: PlaybackQueue.Entry, on device: DLNARenderer) -> (relay: DLNARelay, hadStream: Bool)? {
        guard let item = upcoming, item.entry.id == entry.id, item.device == device,
              let detached = item.detachRelay() else {
            clearUpcoming()
            return nil
        }
        upcoming = nil
        if case .active(let activeRelay, let armedNext?, let interrupted) = transport,
           armedNext.upcoming === item {
            transport = .active(relay: activeRelay, armed: nil, interruptedPosition: interrupted)
        }
        return detached
    }

    var hasQueueUpdate: Bool {
        switch transport {
        case .idle:
            false
        case .active(_, let armedNext, _):
            armedNext?.upcoming !== upcoming && (armedNext != nil || (upcoming?.isReadyToArm == true))
        }
    }

    func updateQueue(on device: DLNARenderer) async {
        guard hasQueueUpdate else { return }
        if case .active = transport, let next = upcoming, case .ready(let prepared) = next.stage {
            next.stage = .arming(prepared)
            prepared.setAwaitingHandoff(true)
            func discardNext() {
                next.stage = .stopped
                prepared.stop()
                if upcoming === next { upcoming = nil }
            }
            do {
                let stream = try await prepared.start()
                try Task.checkCancellation()
                guard upcoming === next, case .active = transport else { discardNext(); return }
                try await device.setNext(stream, mime: next.resource.mime, title: next.entry.track.title, artist: next.entry.track.artist)
                try Task.checkCancellation()
                guard upcoming === next, case .active(let activeRelay, let previousArmed, let interrupted) = transport else {
                    discardNext()
                    return
                }
                if let previousArmed {
                    previousArmed.upcoming.cancelOrStop()
                    previousArmed.relay.stop()
                }
                next.stage = .armed(prepared, stream: stream)
                let newArmed = ArmedNext(upcoming: next, relay: prepared, stream: stream)
                transport = .active(relay: activeRelay, armed: newArmed, interruptedPosition: interrupted)
                return
            } catch {
                next.stage = .stopped
                prepared.stop()
                guard !Task.isCancelled else { return }
            }
        }
        if case .active(_, let armedNext?, _) = transport {
            do {
                try await device.clearNext()
                try Task.checkCancellation()
                guard case .active(let activeRelay, let currentArmed?, let interrupted) = transport,
                      currentArmed.upcoming === armedNext.upcoming else { return }
                currentArmed.upcoming.cancelOrStop()
                currentArmed.relay.stop()
                transport = .active(relay: activeRelay, armed: nil, interruptedPosition: interrupted)
            } catch {}
        }
    }

    func adopt(_ item: Upcoming) -> Bool {
        guard case .active(let currentRelay, let armedNext?, _) = transport,
              armedNext.upcoming === item, upcoming === item else { return false }
        upcoming = nil
        item.markAdopted()
        currentRelay.stop()
        armedNext.relay.setAwaitingHandoff(false)
        transport = .active(relay: armedNext.relay, armed: nil, interruptedPosition: nil)
        lastConfirmedAwake = clock.now
        return true
    }
}
