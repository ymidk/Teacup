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
            release?.cancel()
            release = nil
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: .userInitiated, reason: "Casting audio to a network receiver")
            }
        } else if activity != nil, release == nil {
            // Playback state drops briefly between tracks; an idle Mac may sleep the moment the hold ends.
            release = Task { [weak self, grace, clock] in
                try? await clock.sleep(for: grace)
                guard !Task.isCancelled, let self else { return }
                release = nil
                if let activity { ProcessInfo.processInfo.endActivity(activity) }
                activity = nil
            }
        }
    }

    /// Ends the hold at once: the system is going to sleep and nothing should keep a later wake alive.
    func releaseNow() {
        release?.cancel()
        release = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
}

/// Owns the receiver transport and the relays it is allowed to play.
@MainActor final class DLNAPlaybackSession {
    let clock: any AppClock
    let wakeLock: CastWakeLock

    init(clock: any AppClock = ContinuousClock()) {
        self.clock = clock
        self.wakeLock = CastWakeLock(clock: clock)
    }

    struct Started {
        let sample: DLNAPlaybackSample
        let resumed: Bool
        let stream: URL
    }

    @MainActor final class Upcoming {
        let entry: PlaybackQueue.Entry
        let device: DLNARenderer
        let resource: DLNAResource
        fileprivate var task: Task<DLNARelay?, Never>?
        fileprivate(set) var relay: DLNARelay?
        fileprivate(set) var stream: URL?
        fileprivate var attempted = false

        init(entry: PlaybackQueue.Entry, device: DLNARenderer, resource: DLNAResource, clock: any AppClock = ContinuousClock()) {
            self.entry = entry
            self.device = device
            self.resource = resource
            task = Task { [weak self] in
                guard let relay = try? await DLNARelay.prepare(resource: resource, peer: device.address, fullyBuffered: true, clock: clock) else {
                    return nil
                }
                guard !Task.isCancelled, let self else {
                    relay.stop()
                    return nil
                }
                self.relay = relay
                return relay
            }
        }
    }

    private var startTask: Task<Void, Never>?
    private var startToken = 0
    private var cleanup: Task<Void, Never>?
    private var cleanupToken = 0
    private var wakeTask: Task<ContinuousClock.Instant?, Never>?
    private var wakeToken = 0
    private var wakeStarted: ContinuousClock.Instant?
    private var lastConfirmedAwake: ContinuousClock.Instant?
    private var pollTask: Task<Void, Never>?
    private(set) var relay: DLNARelay?
    private(set) var upcoming: Upcoming?
    private(set) var armed: Upcoming?
    var interruptedPosition: Double?

    func scheduleWake(_ device: DLNARenderer) {
        guard device.supportsDenonWake, wakeTask == nil else { return }
        wakeToken += 1
        let token = wakeToken
        wakeTask = Task { [weak self, clock] in
            let started = await device.wakeDenonIfInStandby(clock: clock)
            guard !Task.isCancelled, let self, self.wakeToken == token else { return started }
            self.wakeTask = nil
            self.wakeStarted = started
            if started == nil { self.lastConfirmedAwake = clock.now }
            return started
        }
    }

    func resetWake() {
        wakeToken += 1
        wakeTask?.cancel()
        wakeTask = nil
        wakeStarted = nil
        lastConfirmedAwake = nil
    }

    @discardableResult
    func cancelStart() -> Bool {
        guard let task = startTask else { return false }
        let token = startToken
        startToken += 1
        task.cancel()
        startTask = nil
        cleanup = task
        cleanupToken = token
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
        let previous = cleanup
        let previousCleanupToken = cleanupToken
        startToken += 1
        let token = startToken
        startTask = Task {
            var submitted = false
            // Prepare audio & bind the local relay concurrently with previous cleanup and Denon wake probe.
            let prepareAudio = Task { () async throws -> (DLNARelay, URL) in
                let audio: DLNARelay
                if let prepared, let prefetched = await prepared.task?.value {
                    if prepared.stream != nil {
                        // Keep the buffered file, but make an explicit Play open its own connection.
                        defer { prefetched.stop() }
                        audio = try prefetched.freshListener()
                    } else {
                        audio = prefetched
                    }
                } else {
                    audio = try await DLNARelay.prepare(resource: resource, peer: device.address, clock: self.clock)
                }
                if Task.isCancelled {
                    audio.stop()
                    throw CancellationError()
                }
                do {
                    let stream = try await audio.start()
                    if Task.isCancelled {
                        audio.stop()
                        throw CancellationError()
                    }
                    return (audio, stream)
                } catch {
                    audio.stop()
                    throw error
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
                            wakeTask = nil
                            wakeStarted = started
                            if started == nil { lastConfirmedAwake = clock.now }
                        }
                    }
                }
                let (audio, stream) = try await prepareAudio.value
                if Task.isCancelled {
                    audio.stop()
                    throw CancellationError()
                }
                relay = audio

                let result: Started
                if let wakeStarted, wakeStarted.duration(to: clock.now) < .seconds(25) {
                    let started = try await device.startAfterDenonWake(stream, mime: resource.mime, title: entry.track.title,
                        artist: entry.track.artist, relay: audio, wokeAt: wakeStarted, clock: clock) { submitted = true }
                    let (sample, resumed) = try await device.resumePlayback(stream, from: started, at: resumeAt, clock: clock)
                    result = Started(sample: sample, resumed: resumed, stream: stream)
                } else {
                    submitted = true
                    let confirmed = try await device.startPlayback(stream, mime: resource.mime, title: entry.track.title,
                        artist: entry.track.artist, resumeAt: resumeAt, relay: audio, clock: clock)
                    if Task.isCancelled {
                        if confirmed.relay !== audio { confirmed.relay.stop() }
                        throw CancellationError()
                    }
                    if confirmed.relay !== audio {
                        audio.stop()
                        relay = confirmed.relay
                    }
                    result = Started(sample: confirmed.sample, resumed: confirmed.resumed, stream: confirmed.stream)
                }
                try Task.checkCancellation()
                lastConfirmedAwake = clock.now
                completion(.success(result))
            } catch {
                if Task.isCancelled {
                    if submitted {
                        await Task.detached { _ = try? await device.call("Stop", timeout: 2.5) }.value
                    }
                    return
                }
                stopTransport()
                if let failure = error as? DLNAStartTimeout, let stream = failure.stream,
                   let sample = failure.sample, sample.belongs(to: stream), sample.state != "PAUSED_PLAYBACK" {
                    _ = try? await device.call("Stop", timeout: 1)
                }
                if !Task.isCancelled { completion(.failure(error)) }
            }
        }
    }

    func control(_ action: String, fields: [(String, String)], on device: DLNARenderer) async throws {
        await whenIdle()
        try Task.checkCancellation()
        _ = try await device.call(action, fields)
    }

    func observe(_ operation: @escaping () async -> Void) {
        pollTask?.cancel()
        pollTask = Task { await operation() }
    }

    func stopTransport() {
        interruptedPosition = nil
        pollTask?.cancel()
        pollTask = nil
        relay?.stop()
        relay = nil
        if let armed {
            if upcoming === armed {
                upcoming?.task?.cancel()
                upcoming = nil
            }
            armed.relay?.stop()
            self.armed = nil
        }
    }

    func clearUpcoming() {
        upcoming?.task?.cancel()
        if let currentUpcoming = upcoming, currentUpcoming !== armed {
            currentUpcoming.relay?.stop()
        }
        upcoming = nil
    }

    func prepareUpcoming(_ entry: PlaybackQueue.Entry, resource: DLNAResource, device: DLNARenderer) {
        if upcoming?.entry.id == entry.id && upcoming?.device == device { return }
        clearUpcoming()
        upcoming = Upcoming(entry: entry, device: device, resource: resource, clock: clock)
    }

    private func takeUpcoming(for entry: PlaybackQueue.Entry, on device: DLNARenderer) -> Upcoming? {
        guard let item = upcoming, item.entry.id == entry.id, item.device == device,
              item.relay != nil, !item.attempted || item.stream != nil else {
            clearUpcoming()
            return nil
        }
        upcoming = nil
        if armed === item { armed = nil }
        return item
    }

    var hasQueueUpdate: Bool {
        armed !== upcoming && (armed != nil || (relay != nil && upcoming?.relay != nil && upcoming?.attempted == false))
    }

    func updateQueue(on device: DLNARenderer) async {
        guard hasQueueUpdate else { return }
        if relay != nil, let next = upcoming, !next.attempted, let prepared = next.relay {
            next.attempted = true
            prepared.setAwaitingHandoff(true)
            do {
                let stream = try await prepared.start()
                next.stream = stream
                try Task.checkCancellation()
                guard upcoming === next, relay != nil else {
                    prepared.stop()
                    next.relay = nil
                    next.stream = nil
                    if upcoming === next { upcoming = nil }
                    return
                }
                try await device.setNext(stream, mime: next.resource.mime, title: next.entry.track.title, artist: next.entry.track.artist)
                try Task.checkCancellation()
                guard upcoming === next, relay != nil else {
                    prepared.stop()
                    next.relay = nil
                    next.stream = nil
                    if upcoming === next { upcoming = nil }
                    return
                }
                armed?.relay?.stop()
                armed = next
                return
            } catch {
                prepared.stop()
                next.relay = nil
                next.stream = nil
                guard !Task.isCancelled else { return }
            }
        }
        if let armed {
            do {
                try await device.clearNext()
                try Task.checkCancellation()
                guard self.armed === armed else { return }
                armed.relay?.stop()
                self.armed = nil
            } catch {
                // Keep the old URI available until the receiver accepts a replacement or is stopped.
            }
        }
    }

    func adopt(_ item: Upcoming) -> Bool {
        guard armed === item, upcoming === item, let prepared = item.relay else { return false }
        upcoming = nil
        armed = nil
        relay?.stop()
        prepared.setAwaitingHandoff(false)
        relay = prepared
        lastConfirmedAwake = clock.now
        return true
    }
}
