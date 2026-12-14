import Foundation

/// Genuine capability differences between audio outputs (local Mac vs network DLNA receivers).
struct OutputCapabilities: Equatable, Hashable, Sendable {
    var standbyWake: Bool
    var nativeHandoff: Bool
    var relay: Bool
    var needsPolling: Bool
    var volume: Bool

    static let mac = OutputCapabilities(standbyWake: false, nativeHandoff: false, relay: false, needsPolling: false, volume: false)
    static func dlna(_ device: DLNARenderer) -> OutputCapabilities {
        OutputCapabilities(standbyWake: device.supportsDenonWake, nativeHandoff: true, relay: true, needsPolling: true, volume: device.supportsVolume)
    }
}

struct OutputDescriptor: Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let capabilities: OutputCapabilities

    static let mac = OutputDescriptor(id: "mac", name: "This Mac", capabilities: .mac)
    static func dlna(_ device: DLNARenderer) -> OutputDescriptor {
        OutputDescriptor(id: device.rememberedID, name: device.name, capabilities: .dlna(device))
    }
}

/// Monotonic token rejecting stale async adapter completions and timers inside the reducer.
struct PlaybackToken: Equatable, Hashable, Sendable {
    let rawValue: UInt64
    static let initial = PlaybackToken(rawValue: 0)
    func next() -> PlaybackToken { PlaybackToken(rawValue: rawValue &+ 1) }
}

enum PlaybackTimerID: Equatable, Hashable, Sendable { case poll(PlaybackToken) }

enum PlaybackRequest: Sendable {
    case catalog([Track], index: Int, openQueue: Bool)
    case current(UUID, pause: Bool)
    case next(skipping: Int)
    case history(Track)
    case queued(UUID)
    case autoplay(PlaybackQueue.Entry)
}

enum OutputCommandAction: Equatable, Sendable { case pause, play, seek(Double) }

/// Pure, illegal-state-free representation of playback lifecycle.
enum PlaybackPhase: Sendable {
    struct ReadyState: Sendable {
        let entry: PlaybackQueue.Entry
        var position: Double
        var length: Double
        var waitingForAutoplay: Bool
    }

    struct SwitchingState: Sendable {
        struct Resume: Sendable {
            let entry: PlaybackQueue.Entry
            let position, length: Double
            let autoplay, waitingForAutoplay: Bool
        }
        let token: PlaybackToken
        let resume: Resume?
    }

    struct StartingState: Sendable {
        let token: PlaybackToken
        let entry: PlaybackQueue.Entry
        let resumeAt: Double
        var length: Double
        var waking: Bool
    }

    struct ActiveSession: Sendable {
        enum Transport: Equatable, Sendable {
            case playing, paused
            case handingOff(to: UUID, since: ContinuousClock.Instant, pausedAtStart: Bool)
            case sleepPaused(began: ContinuousClock.Instant)
            case interrupted(at: Double)

            var isPlaying: Bool { switch self { case .playing, .handingOff: true; default: false } }
            var isHandingOff: Bool { if case .handingOff = self { true } else { false } }
            var handoffSince: ContinuousClock.Instant? { if case .handingOff(_, let s, _) = self { s } else { nil } }
            var sleepBegan: ContinuousClock.Instant? { if case .sleepPaused(let b) = self { b } else { nil } }
            var interruptedPosition: Double? { if case .interrupted(let p) = self { p } else { nil } }
        }

        struct TransportIntent: Equatable, Sendable {
            let playing: Bool
            let at, until: ContinuousClock.Instant
        }

        struct SeekIntent: Equatable, Sendable {
            let target: Double
            let at, until: ContinuousClock.Instant
        }

        struct InFlightCommand: Sendable {
            enum Kind: Sendable {
                case pause(prior: Transport, intent: TransportIntent?, intentAt: ContinuousClock.Instant?)
                case play(prior: Transport, intent: TransportIntent?, intentAt: ContinuousClock.Instant?)
                case seek(target: Double, priorPos: Double, priorInterrupted: Double?, intent: SeekIntent?, intentAt: ContinuousClock.Instant?)
                case syncNext

                var isQuiet: Bool { if case .syncNext = self { false } else { true } }
            }
            let token: PlaybackToken
            let kind: Kind
            var deferred: PlaybackRequest?
        }

        struct PollingState: Sendable {
            var stream: URL
            var missedPolls = 0, stoppedSamples = 0, cruiseTicks = 0
            var lastPositionSample: ContinuousClock.Instant
            var lastRawPosition, cruisedFrom: Double?
            var clockPhase: ReceiverClockPhase
            var wasAdvancing = true, recordedAdvance = false, loggedPositionReset = false
            var cruising = false, showingControlWarning = false
        }

        let token: PlaybackToken
        let entry: PlaybackQueue.Entry
        var transport: Transport
        var position, length: Double
        var pendingCommand: InFlightCommand?
        var transportIntent: TransportIntent?
        var lastTransportIntentAt: ContinuousClock.Instant?
        var seekIntent: SeekIntent?
        var lastSeekIntentAt: ContinuousClock.Instant?
        var polling: PollingState?
        var listenTracker = ListenTracker()
        var recordedListen = false
        var localSeekToken: PlaybackToken?
    }

    case idle
    case ready(ReadyState)
    case switchingOutput(SwitchingState)
    case starting(StartingState)
    case active(ActiveSession)
}

struct PlaybackEnvironment {
    var canPlay: (Track) -> Bool = { _ in true }
    var hasServer = true
    var restoringOutput = false
}

struct PlaybackState: Sendable {
    var queue = PlaybackQueue()
    var output: OutputDescriptor = .mac
    var phase: PlaybackPhase = .idle
    var repeatMode: PlaybackQueue.RepeatMode = .off
    var shuffleEnabled = false
    var autoplayEnabled = true
    var autoplayTracks: [RelatedTrack] = []
    var sleepResumeLimit: Duration = .seconds(300)
    private(set) var lastToken: PlaybackToken = .initial

    mutating func allocateToken() -> PlaybackToken {
        lastToken = lastToken.next()
        return lastToken
    }

    var current: Track? { queue.current?.track }
    var firstUpcoming: Int { queue.firstUpcoming }
    var capabilities: OutputCapabilities { output.capabilities }
    var isPlaying: Bool { if case .active(let s) = phase { s.transport.isPlaying } else { false } }
    var isPreparingCast: Bool { if case .starting = phase { capabilities.relay } else { false } }
    var isOutputBusy: Bool {
        switch phase {
        case .idle, .ready: false
        case .switchingOutput, .starting: true
        case .active(let s): s.pendingCommand != nil
        }
    }
    var isOutputCommandQuiet: Bool { if case .active(let s) = phase { s.pendingCommand?.kind.isQuiet == true } else { false } }
    var isDeferringPlaybackRequests: Bool { if case .active(let s) = phase { s.pendingCommand != nil } else { false } }
    var pendingPlaybackRequest: PlaybackRequest? { if case .active(let s) = phase { s.pendingCommand?.deferred } else { nil } }
    var pendingSkipCount: Int { if case .next(let skipping) = pendingPlaybackRequest { skipping + 1 } else { 0 } }
    var position: Double {
        switch phase {
        case .idle: 0
        case .ready(let r): r.position
        case .switchingOutput(let s): s.resume?.position ?? 0
        case .starting(let s): s.resumeAt
        case .active(let s): s.position
        }
    }
    var length: Double {
        switch phase {
        case .idle: 0
        case .ready(let r): r.length
        case .switchingOutput(let s): s.resume?.length ?? 0
        case .starting(let s): s.length
        case .active(let s): s.length
        }
    }
    var activeToken: PlaybackToken? {
        switch phase {
        case .idle, .ready: nil
        case .switchingOutput(let s): s.token
        case .starting(let s): s.token
        case .active(let s): s.token
        }
    }
    var isWaitingForAutoplay: Bool { if case .ready(let r) = phase { r.waitingForAutoplay } else { false } }
    var expectedTransportState: (playing: Bool, until: ContinuousClock.Instant)? {
        if case .active(let s) = phase, let i = s.transportIntent { (i.playing, i.until) } else { nil }
    }
    var expectedSeekPosition: (target: Double, until: ContinuousClock.Instant)? {
        if case .active(let s) = phase, let i = s.seekIntent { (i.target, i.until) } else { nil }
    }
    var sleepPause: (entry: UUID, began: ContinuousClock.Instant)? {
        if case .active(let s) = phase, let b = s.transport.sleepBegan { (s.entry.id, b) } else { nil }
    }
    var interruptedPosition: Double? { if case .active(let s) = phase { s.transport.interruptedPosition } else { nil } }
    var isLocalSeeking: Bool { if case .active(let s) = phase { s.localSeekToken != nil } else { false } }
    var holdsWakeLock: Bool { capabilities.relay && (isPlaying || isPreparingCast) }
    var canPauseForSystemSleep: Bool {
        capabilities.relay && { if case .active(let s) = phase { s.transport.isPlaying && s.pendingCommand == nil } else { false } }()
    }
    var canSelectOutput: Bool { !isOutputBusy || isPreparingCast }
    func canStartPlayback(restoringOutput: Bool = false) -> Bool { (!isOutputBusy || isPreparingCast) && !restoringOutput }
    func canRequestPlayback(restoringOutput: Bool = false) -> Bool { canStartPlayback(restoringOutput: restoringOutput) || isDeferringPlaybackRequests }
    func nextEntry(automatic: Bool, skipping offset: Int = 0) -> PlaybackQueue.Entry? {
        queue.next(repeatMode: repeatMode, automatic: automatic, skipping: offset, autoplay: autoplayTracks.map(\.entry))
    }
    func canAdvance(restoringOutput: Bool = false) -> Bool {
        canRequestPlayback(restoringOutput: restoringOutput) && nextEntry(automatic: false, skipping: pendingSkipCount) != nil
    }
    static func sanitize(_ value: Double?) -> Double { value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0 }
    func controlWarningMessage() -> String { "Playback controls couldn’t reach \(output.name). Teacup is still serving the track." }
}

enum PlaybackEvent: Sendable {
    case request(PlaybackRequest)
    case toggle(relayNeedsRestart: Bool = false)
    case seek(Double)
    case previous, next, clearUpcoming, cycleRepeat, toggleShuffle, cancelStart, clearRemotePlayback
    case enqueue([Track], next: Bool)
    case changeUpcoming(UUID, by: Int?)
    case moveUpcoming(UUID, before: UUID)
    case setRepeatMode(PlaybackQueue.RepeatMode)
    case setAutoplayEnabled(Bool)
    case selectOutput(OutputDescriptor, prewake: Bool, hasPendingCleanup: Bool, playedOnPrevious: Bool)
    case restoreCheckpoint(PlaybackCheckpoint)
    case outputStopCompleted(token: PlaybackToken)
    case startConfirmed(token: PlaybackToken, stream: URL?, sample: DLNAPlaybackSample, resumed: Bool)
    case startFailed(token: PlaybackToken, message: String)
    case commandSucceeded(token: PlaybackToken, commandToken: PlaybackToken)
    case commandFailed(token: PlaybackToken, commandToken: PlaybackToken, message: String)
    case beginSyncNext(commandToken: PlaybackToken)
    case finishSyncNext(commandToken: PlaybackToken)
    case outputSampled(token: PlaybackToken, sample: DLNAPlaybackSample,
                       armedEntry: PlaybackQueue.Entry?, armedStream: URL?, hasQueueUpdate: Bool)
    case outputPollFailed(token: PlaybackToken)
    case localTimeObserved(token: PlaybackToken, position: Double, duration: Double?)
    case localTimeControlChanged(token: PlaybackToken, isPlaying: Bool, isActivelyPlaying: Bool)
    case localSeekCompleted(token: PlaybackToken, seekToken: PlaybackToken, position: Double)
    case localItemFailed(token: PlaybackToken)
    case localTrackAdopted(token: PlaybackToken, entry: PlaybackQueue.Entry, position: Double, isPlaying: Bool)
    case trackEnded(token: PlaybackToken)
    case timerFired(PlaybackTimerID)
    case systemSlept(token: PlaybackToken)
    case systemWoke(displayAwake: Bool)
    case sleepResumeReady(token: PlaybackToken)
    case autoplayLoaded(tracks: [RelatedTrack], stillLoading: Bool)
    case autoplayFailed(message: String)
    case autoplayPruned([RelatedTrack])
}

enum PlaybackEffect: Sendable {
    case startOutput(token: PlaybackToken, entry: PlaybackQueue.Entry, resumeAt: Double, autoplay: Bool, seekToken: PlaybackToken?)
    case cancelStart, stopOutput, pauseLocal, resumeLocal, clearNext, noteRelayProgress, prewakeReceiver, resetWake
    case cancelSleepResume, recordPollFailedDiagnostic, openQueue, prepareAutoplay, resetAutoplay
    case awaitOutputStop(token: PlaybackToken, stopPreviousDevice: Bool)
    case sendOutputCommand(token: PlaybackToken, commandToken: PlaybackToken, action: OutputCommandAction)
    case seekLocal(token: PlaybackToken, seekToken: PlaybackToken, target: Double)
    case bindLocalToken(PlaybackToken)
    case pollOutput(token: PlaybackToken)
    case checkTransferFault(token: PlaybackToken)
    case syncNextIfNeeded(token: PlaybackToken)
    case prepareNext(PlaybackQueue.Entry?)
    case syncNextOnOutput(token: PlaybackToken, commandToken: PlaybackToken)
    case adoptRelayHandoff(entryID: UUID)
    case setRelayPaused(Bool)
    case scheduleTimer(PlaybackTimerID, after: Duration)
    case cancelTimer(PlaybackTimerID)
    case scheduleSleepResume(token: PlaybackToken)
    case updateWakeLock(held: Bool)
    case syncIndicator(position: Double, at: ContinuousClock.Instant, advancing: Bool, easing: Bool)
    case saveCheckpoint(force: Bool)
    case recordListening(Track)
    case scrobbleListen(Track)
    case recordSampleDiagnostic(sample: DLNAPlaybackSample, expectedStream: URL, onArmed: Bool)
    case captureDropout(PlaybackDiagnostics.Trigger)
    case setNotice(String?)
    case clearNoticeIfMatching(String)
}

func reduce(
    _ state: inout PlaybackState,
    _ event: PlaybackEvent,
    now: ContinuousClock.Instant,
    env: PlaybackEnvironment = PlaybackEnvironment()
) -> [PlaybackEffect] {
    let hadWakeLock = state.holdsWakeLock
    let suppressWakeLock: Bool = switch event { case .systemSlept, .systemWoke: true; default: false }
    var reducer = PlaybackReducer(state: state, now: now, env: env)
    reducer.step(event)
    state = reducer.state
    if !suppressWakeLock && state.holdsWakeLock != hadWakeLock {
        reducer.effects.append(.updateWakeLock(held: state.holdsWakeLock))
    }
    return reducer.effects
}

private struct PlaybackReducer {
    var state: PlaybackState
    let now: ContinuousClock.Instant
    let env: PlaybackEnvironment
    var effects: [PlaybackEffect] = []

    mutating func step(_ event: PlaybackEvent) {
        switch event {
        case .request(let choice): handleRequest(choice)
        case .toggle(let restart): handleToggle(relayNeedsRestart: restart)
        case .seek(let seconds): handleSeek(to: seconds)
        case .previous:
            guard let index = state.queue.currentIndex else { return }
            if state.position > 3 || index == 0 { handleSeek(to: 0) }
            else if state.canStartPlayback(restoringOutput: env.restoringOutput) {
                beginEntry(state.queue.entries[index - 1], resumeAt: 0, autoplay: true)
            }
        case .next:
            guard state.canAdvance(restoringOutput: env.restoringOutput) else { return }
            handleRequest(.next(skipping: state.pendingSkipCount))
        case .enqueue(let tracks, let next):
            guard !tracks.isEmpty else { return }
            let shouldStart = state.isWaitingForAutoplay
            clearAutoplay()
            state.queue.insert(tracks.map { PlaybackQueue.Entry(track: $0) }, next: next)
            effects += [.saveCheckpoint(force: true), .openQueue]
            if shouldStart { advanceQueue(automatic: false, skipping: 0) }
            else { effects.append(.prepareAutoplay); emitPrepareNext() }
        case .changeUpcoming(let id, let offset):
            if state.queue.changeUpcoming(id, by: offset) { onUpcomingMutated() }
        case .moveUpcoming(let id, let targetID):
            if state.queue.moveUpcoming(id, before: targetID) { onUpcomingMutated() }
        case .clearUpcoming:
            if state.queue.clearUpcoming() { onUpcomingMutated() }
        case .setRepeatMode(let mode):
            guard state.repeatMode != mode else { return }
            state.repeatMode = mode
            effects.append(.prepareAutoplay)
            emitPrepareNext()
            effects.append(.saveCheckpoint(force: true))
        case .cycleRepeat:
            step(.setRepeatMode(state.repeatMode == .off ? .all : state.repeatMode == .all ? .one : .off))
        case .toggleShuffle:
            state.shuffleEnabled.toggle()
            if state.shuffleEnabled { state.queue.shuffleUpcoming() }
            effects.append(.saveCheckpoint(force: true))
            if state.shuffleEnabled { clearAutoplay(); effects.append(.prepareAutoplay); emitPrepareNext() }
        case .setAutoplayEnabled(let enabled):
            guard state.autoplayEnabled != enabled else { return }
            state.autoplayEnabled = enabled
            if enabled { effects.append(.prepareAutoplay) } else { clearAutoplay() }
            emitPrepareNext()
        case .selectOutput(let dest, let prewake, let cleanup, let played):
            handleSelectOutput(dest, prewake: prewake, hasPendingCleanup: cleanup, playedOnPrevious: played)
        case .cancelStart:
            guard case .starting(let s) = state.phase else { return }
            state.phase = .ready(.init(entry: s.entry, position: s.resumeAt, length: s.length, waitingForAutoplay: false))
            effects.append(.cancelStart)
        case .clearRemotePlayback:
            guard state.queue.entries.contains(where: { $0.track.localURL == nil }) else { return }
            let hadRelay = state.capabilities.relay
            teardownTimersAndSleep()
            clearAutoplay()
            effects += [.clearNext, .stopOutput, .syncIndicator(position: 0, at: now, advancing: false, easing: false)]
            state.queue = PlaybackQueue()
            if hadRelay {
                let token = state.allocateToken()
                state.phase = .switchingOutput(.init(token: token, resume: nil))
                effects.append(.awaitOutputStop(token: token, stopPreviousDevice: true))
            } else {
                state.phase = .idle
            }
            effects.append(.saveCheckpoint(force: true))
        case .restoreCheckpoint(let snap):
            guard state.queue.entries.isEmpty else { return }
            state.queue = snap.queue
            state.repeatMode = snap.repeatMode
            state.shuffleEnabled = snap.shuffle
            if let entry = state.queue.current {
                let len = PlaybackState.sanitize(entry.track.duration)
                let raw = PlaybackState.sanitize(snap.position)
                let pos = len > 0 ? min(len, raw) : raw
                state.phase = .ready(.init(entry: entry, position: pos, length: len, waitingForAutoplay: false))
                effects.append(.syncIndicator(position: pos, at: now, advancing: false, easing: false))
            } else {
                state.phase = .idle
                effects.append(.syncIndicator(position: 0, at: now, advancing: false, easing: false))
            }
        case .outputStopCompleted(let token):
            guard case .switchingOutput(let sw) = state.phase, sw.token == token else { return }
            applyOutputSelection(resume: sw.resume)
        case .startConfirmed(let token, let stream, let sample, let resumed):
            handleStartConfirmed(token: token, stream: stream, sample: sample, resumed: resumed)
        case .startFailed(let token, let message):
            guard case .starting(let s) = state.phase, s.token == token else { return }
            state.phase = .ready(.init(entry: s.entry, position: s.resumeAt, length: s.length, waitingForAutoplay: false))
            effects.append(.setNotice(message))
        case .commandSucceeded(let token, let cmdToken):
            handleCommandFinished(token: token, commandToken: cmdToken, errorMessage: nil)
        case .commandFailed(let token, let cmdToken, let msg):
            handleCommandFinished(token: token, commandToken: cmdToken, errorMessage: msg)
        case .beginSyncNext(let cmdToken):
            guard case .active(var s) = state.phase, s.pendingCommand == nil else { return }
            s.pendingCommand = .init(token: cmdToken, kind: .syncNext, deferred: nil)
            state.phase = .active(s)
        case .finishSyncNext(let cmdToken):
            guard case .active(let s) = state.phase, s.pendingCommand?.token == cmdToken else { return }
            handleCommandFinished(token: s.token, commandToken: cmdToken, errorMessage: nil)
        case .outputSampled(let token, let sample, let armedEntry, let armedStream, let hasQueueUpdate):
            handleOutputSampled(token: token, sample: sample, armedEntry: armedEntry, armedStream: armedStream, hasQueueUpdate: hasQueueUpdate)
        case .outputPollFailed(let token):
            guard case .active(var s) = state.phase, s.token == token, var poll = s.polling else { return }
            poll.missedPolls += 1
            effects.append(.recordPollFailedDiagnostic)
            if poll.missedPolls == 3 {
                poll.showingControlWarning = true
                effects.append(.setNotice(state.controlWarningMessage()))
            }
            s.polling = poll
            state.phase = .active(s)
            effects.append(.scheduleTimer(.poll(token), after: nextPollDelay(session: s, hasArmedNext: false)))
        case .localTimeObserved(let token, let rawPos, let rawDur):
            guard case .active(var s) = state.phase, s.token == token, !state.capabilities.needsPolling,
                  s.pendingCommand == nil, s.localSeekToken == nil else { return }
            if rawPos.isFinite { updateActivePosition(max(0, rawPos), on: &s) }
            if let rawDur, rawDur.isFinite, rawDur > 0, rawDur != s.length { s.length = rawDur }
            state.phase = .active(s)
        case .localTimeControlChanged(let token, let isPlaying, let isActive):
            guard case .active(var s) = state.phase, s.token == token, !state.capabilities.needsPolling,
                  s.pendingCommand == nil else { return }
            s.transport = isPlaying ? .playing : .paused
            if isActive { recordListeningIfNeeded(on: &s) }
            state.phase = .active(s)
        case .localSeekCompleted(let token, let seekToken, let rawPos):
            guard case .active(var s) = state.phase, s.token == token, s.localSeekToken == seekToken else { return }
            s.localSeekToken = nil
            if rawPos.isFinite { updateActivePosition(max(0, rawPos), on: &s) }
            state.phase = .active(s)
        case .localItemFailed(let token):
            guard case .active(let s) = state.phase, s.token == token, !state.capabilities.needsPolling else { return }
            state.phase = .ready(.init(entry: s.entry, position: s.position, length: s.length, waitingForAutoplay: false))
            effects += [.pauseLocal, .setNotice("Couldn’t play this track. Check the file format or server connection.")]
        case .localTrackAdopted(let token, let entry, let rawPos, let isPlaying):
            guard case .active(let s) = state.phase, s.token == token, !state.capabilities.needsPolling else { return }
            guard adoptUpcomingEntry(entry) else { finishTrack(); return }
            let newToken = state.allocateToken()
            let pos = PlaybackState.sanitize(rawPos), len = PlaybackState.sanitize(entry.track.duration)
            var next = PlaybackPhase.ActiveSession(token: newToken, entry: entry, transport: isPlaying ? .playing : .paused, position: pos, length: len)
            _ = next.listenTracker.advance(to: pos, length: len, playing: isPlaying)
            if isPlaying { recordListeningIfNeeded(on: &next) }
            state.phase = .active(next)
            effects += [.bindLocalToken(newToken), .saveCheckpoint(force: true)]
            emitPrepareNext()
            effects.append(.prepareAutoplay)
        case .trackEnded(let token):
            guard case .active(let s) = state.phase, s.token == token else { return }
            finishTrack()
        case .timerFired(.poll(let token)):
            handlePollTimer(token: token)
        case .systemSlept(let token):
            guard state.capabilities.relay, case .active(var s) = state.phase, s.token == token,
                  s.transport.isPlaying, s.pendingCommand == nil else { return }
            s.transport = .sleepPaused(began: now)
            s.transportIntent = nil
            state.phase = .active(s)
            effects += [.setRelayPaused(true), .syncIndicator(position: s.position, at: now, advancing: false, easing: false)]
        case .systemWoke(let displayAwake):
            guard displayAwake else { return }
            effects.append(.updateWakeLock(held: state.holdsWakeLock))
            guard case .active(var s) = state.phase, let began = s.transport.sleepBegan else { return }
            s.transport = .paused
            state.phase = .active(s)
            if began.duration(to: now) < state.sleepResumeLimit { effects.append(.scheduleSleepResume(token: s.token)) }
        case .sleepResumeReady(let token):
            guard case .active(let s) = state.phase, s.token == token, s.transport == .paused, s.pendingCommand == nil else { return }
            handleToggle(relayNeedsRestart: false)
        case .autoplayLoaded(let tracks, let stillLoading):
            state.autoplayTracks.append(contentsOf: tracks)
            emitPrepareNext()
            if !stillLoading { advanceWaitingAutoplay() }
        case .autoplayFailed(let message):
            if case .ready(var r) = state.phase, r.waitingForAutoplay {
                r.waitingForAutoplay = false
                state.phase = .ready(r)
                effects.append(.setNotice(message))
            }
        case .autoplayPruned(let valid):
            state.autoplayTracks = valid
        }
    }

    private mutating func handleRequest(_ choice: PlaybackRequest) {
        if case .active(var s) = state.phase, var cmd = s.pendingCommand {
            cmd.deferred = choice
            s.pendingCommand = cmd
            state.phase = .active(s)
            return
        }
        guard state.canStartPlayback(restoringOutput: env.restoringOutput) else { return }
        switch choice {
        case .catalog(let tracks, let index, let openQueue):
            guard tracks.indices.contains(index), checkPlayable(tracks[index]) else { return }
            clearAutoplay()
            guard state.queue.replace(with: tracks, startingAt: index, shuffle: state.shuffleEnabled) else { return }
            beginEntry(state.queue.entries[index], resumeAt: 0, autoplay: true)
            if openQueue { effects.append(.openQueue) }
        case .current(let id, let pause):
            guard state.queue.currentID == id, (state.isPlaying || state.isPreparingCast) != pause else { return }
            handleToggle(relayNeedsRestart: false)
        case .next(let offset):
            advanceQueue(automatic: false, skipping: offset)
        case .history(let track):
            guard checkPlayable(track) else { return }
            clearAutoplay()
            let entry = PlaybackQueue.Entry(track: track)
            state.queue.insert([entry], next: true)
            beginEntry(entry, resumeAt: 0, autoplay: true)
        case .queued(let id):
            guard let target = state.queue.index(of: id) else { return }
            if id != state.queue.currentID { beginEntry(state.queue.entries[target], resumeAt: 0, autoplay: true) }
            else if !state.isPlaying && !state.isPreparingCast { handleToggle(relayNeedsRestart: false) }
        case .autoplay(let entry):
            if let offset = state.autoplayTracks.firstIndex(where: { $0.entry.id == entry.id }) {
                playAutoplayTrack(at: offset)
            } else if state.queue.index(of: entry.id) != nil {
                handleRequest(.queued(entry.id))
            } else {
                handleRequest(.history(entry.track))
            }
        }
    }

    private mutating func handleToggle(relayNeedsRestart: Bool) {
        effects.append(.cancelSleepResume)
        if case .starting(let s) = state.phase {
            state.phase = .ready(.init(entry: s.entry, position: s.resumeAt, length: s.length, waitingForAutoplay: false))
            effects.append(.cancelStart)
            return
        }
        guard state.canStartPlayback(restoringOutput: env.restoringOutput) else { return }
        switch state.phase {
        case .idle:
            advanceQueue(automatic: false, skipping: 0)
        case .ready(let r):
            if r.waitingForAutoplay { clearAutoplay() }
            beginEntry(r.entry, resumeAt: r.position, autoplay: true)
        case .switchingOutput, .starting:
            return
        case .active(var s):
            guard s.pendingCommand == nil else { return }
            if state.capabilities.needsPolling {
                let restartAt = s.transport.interruptedPosition ?? (relayNeedsRestart ? s.position : nil)
                if s.transport.isPlaying {
                    let cmd = state.allocateToken()
                    let kind = PlaybackPhase.ActiveSession.InFlightCommand.Kind.pause(
                        prior: s.transport, intent: s.transportIntent, intentAt: s.lastTransportIntentAt
                    )
                    s.transport = .paused
                    s.transportIntent = .init(playing: false, at: now, until: now.advanced(by: .seconds(3)))
                    s.lastTransportIntentAt = now
                    s.pendingCommand = .init(token: cmd, kind: kind, deferred: nil)
                    state.phase = .active(s)
                    effects += [
                        .syncIndicator(position: s.position, at: now, advancing: false, easing: false),
                        .setRelayPaused(true),
                        .sendOutputCommand(token: s.token, commandToken: cmd, action: .pause)
                    ]
                } else if let restartAt {
                    beginEntry(s.entry, resumeAt: restartAt, autoplay: true)
                } else {
                    let cmd = state.allocateToken()
                    let kind = PlaybackPhase.ActiveSession.InFlightCommand.Kind.play(
                        prior: s.transport, intent: s.transportIntent, intentAt: s.lastTransportIntentAt
                    )
                    s.transport = .playing
                    s.transportIntent = .init(playing: true, at: now, until: now.advanced(by: .seconds(3)))
                    s.lastTransportIntentAt = now
                    s.pendingCommand = .init(token: cmd, kind: kind, deferred: nil)
                    state.phase = .active(s)
                    effects += [
                        .scheduleTimer(.poll(s.token), after: .seconds(1)),
                        .syncIndicator(position: s.position, at: now, advancing: false, easing: false),
                        .setRelayPaused(false),
                        .sendOutputCommand(token: s.token, commandToken: cmd, action: .play)
                    ]
                }
            } else {
                let playing = !s.transport.isPlaying
                s.transport = playing ? .playing : .paused
                state.phase = .active(s)
                effects.append(playing ? .resumeLocal : .pauseLocal)
            }
        }
    }

    private mutating func handleSeek(to seconds: Double) {
        guard state.current != nil, state.length.isFinite, state.length > 0, seconds.isFinite, !state.isOutputBusy else { return }
        let target = min(max(0, seconds), state.length)
        switch state.phase {
        case .ready(var r):
            r.position = target
            state.phase = .ready(r)
            effects += [.syncIndicator(position: target, at: now, advancing: false, easing: false), .saveCheckpoint(force: true)]
        case .active(var s):
            if state.capabilities.needsPolling {
                let priorPos = s.position, priorInt = s.transport.interruptedPosition
                let cmd = state.allocateToken()
                let kind = PlaybackPhase.ActiveSession.InFlightCommand.Kind.seek(
                    target: target, priorPos: priorPos, priorInterrupted: priorInt,
                    intent: s.seekIntent, intentAt: s.lastSeekIntentAt
                )
                updateActivePosition(target, on: &s)
                if priorInt != nil { s.transport = .interrupted(at: target) }
                s.seekIntent = .init(target: target, at: now, until: now.advanced(by: .seconds(3)))
                s.lastSeekIntentAt = now
                s.pendingCommand = .init(token: cmd, kind: kind, deferred: nil)
                state.phase = .active(s)
                effects += [
                    .syncIndicator(position: target, at: now, advancing: false, easing: false),
                    .sendOutputCommand(token: s.token, commandToken: cmd, action: .seek(target))
                ]
            } else {
                let seekTok = state.allocateToken()
                updateActivePosition(target, on: &s)
                s.localSeekToken = seekTok
                state.phase = .active(s)
                effects += [.seekLocal(token: s.token, seekToken: seekTok, target: target), .saveCheckpoint(force: true)]
            }
        case .idle, .switchingOutput, .starting: return
        }
    }

    private mutating func handleSelectOutput(_ dest: OutputDescriptor, prewake: Bool, hasPendingCleanup: Bool, playedOnPrevious: Bool) {
        guard state.canSelectOutput else { return }
        if state.output == dest {
            if prewake && dest.capabilities.standbyWake { effects.append(.prewakeReceiver) }
            return
        }
        let wasPlaying = state.isPlaying, resumeAt = state.position, len = state.length, waiting = state.isWaitingForAutoplay
        let currentEntry = state.queue.current
        teardownTimersAndSleep()
        if case .starting = state.phase { effects.append(.cancelStart) }
        effects += [.resetWake, .clearNext, .stopOutput]
        state.output = dest
        if prewake && dest.capabilities.standbyWake { effects.append(.prewakeReceiver) }
        effects.append(.syncIndicator(position: resumeAt, at: now, advancing: false, easing: false))
        let resume = currentEntry.map {
            PlaybackPhase.SwitchingState.Resume(entry: $0, position: resumeAt, length: len, autoplay: wasPlaying, waitingForAutoplay: waiting)
        }
        if hasPendingCleanup || playedOnPrevious {
            let token = state.allocateToken()
            state.phase = .switchingOutput(.init(token: token, resume: resume))
            effects.append(.awaitOutputStop(token: token, stopPreviousDevice: playedOnPrevious))
        } else {
            applyOutputSelection(resume: resume)
        }
    }

    private mutating func applyOutputSelection(resume: PlaybackPhase.SwitchingState.Resume?) {
        guard let resume else { state.phase = .idle; return }
        if resume.waitingForAutoplay {
            state.phase = .ready(.init(entry: resume.entry, position: resume.position, length: resume.length, waitingForAutoplay: true))
            advanceWaitingAutoplay()
            return
        }
        guard env.canPlay(resume.entry.track) else {
            state.phase = .ready(.init(entry: resume.entry, position: resume.position, length: resume.length, waitingForAutoplay: false))
            return
        }
        if state.capabilities.relay {
            if resume.autoplay { beginEntry(resume.entry, resumeAt: resume.position, autoplay: true) }
            else { state.phase = .ready(.init(entry: resume.entry, position: resume.position, length: resume.length, waitingForAutoplay: false)) }
        } else {
            beginEntry(resume.entry, resumeAt: resume.position, autoplay: resume.autoplay)
        }
    }

    private mutating func beginEntry(_ entry: PlaybackQueue.Entry, resumeAt: Double, autoplay: Bool) {
        guard checkPlayable(entry.track), state.queue.select(entry.id) else { return }
        teardownTimersAndSleep()
        let len = PlaybackState.sanitize(entry.track.duration)
        let clamped = PlaybackState.sanitize(resumeAt)
        let token = state.allocateToken()
        effects += [
            .setNotice(nil),
            .syncIndicator(position: clamped, at: now, advancing: false, easing: false),
            .saveCheckpoint(force: true)
        ]
        if state.capabilities.relay {
            state.phase = .starting(.init(token: token, entry: entry, resumeAt: clamped, length: len, waking: state.capabilities.standbyWake))
            effects.append(.startOutput(token: token, entry: entry, resumeAt: clamped, autoplay: autoplay, seekToken: nil))
        } else {
            var session = PlaybackPhase.ActiveSession(token: token, entry: entry, transport: autoplay ? .playing : .paused, position: clamped, length: len)
            _ = session.listenTracker.advance(to: clamped, length: len, playing: autoplay)
            let seekTok: PlaybackToken? = clamped > 0 ? state.allocateToken() : nil
            session.localSeekToken = seekTok
            state.phase = .active(session)
            effects.append(.startOutput(token: token, entry: entry, resumeAt: clamped, autoplay: autoplay, seekToken: seekTok))
            emitPrepareNext()
        }
        effects.append(.prepareAutoplay)
    }

    private mutating func handleStartConfirmed(token: PlaybackToken, stream: URL?, sample: DLNAPlaybackSample, resumed: Bool) {
        guard case .starting(let starting) = state.phase, starting.token == token else { return }
        let pos = PlaybackState.sanitize(sample.position)
        let len = sample.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? starting.length
        if !resumed {
            effects.append(.setNotice("\(state.output.name) is playing, but couldn’t resume at \(clock(starting.resumeAt))."))
        }
        var clockPhase = ReceiverClockPhase()
        if let p = sample.priorPosition {
            _ = clockPhase.observe(position: p.position, at: p.sampledAt, uncertainty: p.uncertainty, quantized: p.quantized)
        }
        if let seconds = sample.position {
            let obs = clockPhase.observe(position: seconds, at: sample.sampledAt, uncertainty: sample.sampleUncertainty, quantized: sample.positionQuantized)
            effects.append(.syncIndicator(position: len > 0 ? min(len, obs.position) : obs.position, at: sample.sampledAt, advancing: obs.advancing, easing: false))
        } else {
            effects.append(.syncIndicator(position: pos, at: sample.sampledAt, advancing: true, easing: false))
        }
        let polling: PlaybackPhase.ActiveSession.PollingState? = state.capabilities.needsPolling
            ? stream.map { .init(stream: $0, lastPositionSample: sample.sampledAt, lastRawPosition: sample.position, clockPhase: clockPhase) }
            : nil
        var session = PlaybackPhase.ActiveSession(token: token, entry: starting.entry, transport: .playing, position: pos, length: len, polling: polling)
        _ = session.listenTracker.advance(to: pos, length: len, playing: true)
        recordListeningIfNeeded(on: &session)
        state.phase = .active(session)
        if state.capabilities.relay { effects.append(.noteRelayProgress) }
        effects.append(.saveCheckpoint(force: true))
        emitPrepareNext()
        effects.append(.prepareAutoplay)
        if state.capabilities.needsPolling { effects.append(.scheduleTimer(.poll(token), after: .seconds(1))) }
    }

    private mutating func handleCommandFinished(token: PlaybackToken, commandToken: PlaybackToken, errorMessage: String?) {
        guard case .active(var s) = state.phase, s.token == token, let cmd = s.pendingCommand, cmd.token == commandToken else { return }
        s.pendingCommand = nil
        if let errorMessage {
            switch cmd.kind {
            case .pause(let prior, let intent, let intentAt):
                s.transportIntent = intent; s.lastTransportIntentAt = intentAt; s.transport = prior
                effects += [.syncIndicator(position: s.position, at: now, advancing: prior.isPlaying, easing: false), .setRelayPaused(false), .setNotice(errorMessage)]
            case .play(let prior, let intent, let intentAt):
                s.transportIntent = intent; s.lastTransportIntentAt = intentAt; s.transport = prior
                effects += [.syncIndicator(position: s.position, at: now, advancing: false, easing: false), .setRelayPaused(true), .setNotice(errorMessage)]
            case .seek(_, let priorPos, let priorInt, let intent, let intentAt):
                s.seekIntent = intent; s.lastSeekIntentAt = intentAt; s.position = priorPos
                if let priorInt { s.transport = .interrupted(at: priorInt) }
                effects += [.syncIndicator(position: priorPos, at: now, advancing: s.transport.isPlaying, easing: false), .setNotice(errorMessage)]
            case .syncNext: break
            }
        } else {
            switch cmd.kind {
            case .pause:
                s.lastTransportIntentAt = now
                s.transportIntent = .init(playing: false, at: now, until: now.advanced(by: .seconds(3)))
            case .play:
                s.lastTransportIntentAt = now
                s.transportIntent = .init(playing: true, at: now, until: now.advanced(by: .seconds(3)))
                effects.append(.syncIndicator(position: s.position, at: now, advancing: true, easing: false))
            case .seek(let target, _, _, _, _):
                s.lastSeekIntentAt = now
                s.seekIntent = .init(target: target, at: now, until: now.advanced(by: .seconds(3)))
                effects += [.syncIndicator(position: target, at: now, advancing: s.transport.isPlaying, easing: false), .saveCheckpoint(force: true)]
            case .syncNext: break
            }
        }
        state.phase = .active(s)
        if let deferred = cmd.deferred { handleRequest(deferred) }
    }

    private mutating func handlePollTimer(token: PlaybackToken) {
        guard state.capabilities.needsPolling, case .active(var s) = state.phase, s.token == token, var poll = s.polling else { return }
        if s.pendingCommand != nil { effects.append(.scheduleTimer(.poll(token), after: .seconds(1))); return }
        if s.transport.isPlaying && state.capabilities.relay { effects.append(.checkTransferFault(token: token)) }
        if poll.cruising, s.transport.isPlaying, poll.cruiseTicks < 2, s.seekIntent == nil {
            poll.cruiseTicks += 1
            let sampled = poll.cruisedFrom ?? s.position
            poll.cruisedFrom = sampled
            let cruised = sampled + Double(poll.lastPositionSample.duration(to: now).components.seconds)
            updateActivePosition(s.length > 0 ? min(s.length, cruised) : cruised, on: &s)
            let elapsed = max(0, durationSeconds(poll.lastPositionSample.duration(to: now)))
            let estimated = poll.clockPhase.position(at: now) ?? (sampled + elapsed)
            effects.append(.syncIndicator(position: s.length > 0 ? min(s.length, estimated) : estimated, at: now, advancing: true, easing: false))
            s.polling = poll
            state.phase = .active(s)
            if state.capabilities.nativeHandoff { effects.append(.syncNextIfNeeded(token: token)) }
            effects.append(.scheduleTimer(.poll(token), after: .seconds(1)))
            return
        }
        s.polling = poll
        state.phase = .active(s)
        effects.append(.pollOutput(token: token))
    }

    private mutating func handleOutputSampled(
        token: PlaybackToken, sample: DLNAPlaybackSample, armedEntry: PlaybackQueue.Entry?, armedStream: URL?, hasQueueUpdate: Bool
    ) {
        guard state.capabilities.needsPolling, case .active(var s) = state.phase, s.token == token, var poll = s.polling else { return }
        if s.pendingCommand != nil { effects.append(.scheduleTimer(.poll(token), after: .seconds(1))); return }

        poll.missedPolls = 0
        let sampledPos = poll.lastRawPosition ?? poll.cruisedFrom ?? s.position
        poll.cruising = false; poll.cruiseTicks = 0; poll.cruisedFrom = nil

        let matchesArmed = state.capabilities.nativeHandoff && armedEntry != nil && armedStream.map { sample.belongs(to: $0) } == true
        effects.append(.recordSampleDiagnostic(sample: sample, expectedStream: (matchesArmed ? armedStream : nil) ?? poll.stream, onArmed: matchesArmed))
        if poll.showingControlWarning {
            poll.showingControlWarning = false
            effects.append(.clearNoticeIfMatching(state.controlWarningMessage()))
        }

        // 1. Native handoff to armed next stream
        if matchesArmed, let armedEntry, let nextStream = armedStream {
            let pausedAtStart = s.transport.isPlaying && sample.pausedBeforeProgress
            if pausedAtStart {
                let began = s.transport.handoffSince ?? now
                s.transport = .handingOff(to: armedEntry.id, since: began, pausedAtStart: true)
                if began.duration(to: now) < .seconds(2) {
                    s.polling = poll; state.phase = .active(s)
                    effects.append(.scheduleTimer(.poll(token), after: .seconds(1)))
                    return
                }
            }
            if sample.confirmsNativeHandoff(to: nextStream) {
                guard adoptUpcomingEntry(armedEntry) else { s.polling = poll; state.phase = .active(s); finishTrack(); return }
                effects += [.cancelTimer(.poll(token)), .adoptRelayHandoff(entryID: armedEntry.id)]
                let newToken = state.allocateToken()
                let newLen = sample.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? PlaybackState.sanitize(armedEntry.track.duration)
                let newPos = PlaybackState.sanitize(sample.position)
                let newPlaying = sample.state == "PLAYING"
                var next = PlaybackPhase.ActiveSession(
                    token: newToken, entry: armedEntry,
                    transport: newPlaying ? .playing : (pausedAtStart ? .interrupted(at: 0) : .paused),
                    position: newPos, length: newLen,
                    polling: .init(stream: nextStream, lastPositionSample: sample.sampledAt, clockPhase: ReceiverClockPhase(), wasAdvancing: false)
                )
                _ = next.listenTracker.advance(to: newPos, length: newLen, playing: newPlaying)
                if newPlaying || newPos > 0 { recordListeningIfNeeded(on: &next) }
                state.phase = .active(next)
                effects += [
                    .syncIndicator(position: newPos, at: sample.sampledAt, advancing: newPlaying, easing: false),
                    .saveCheckpoint(force: true), .prepareAutoplay
                ]
                emitPrepareNext()
                if pausedAtStart {
                    effects += [.captureDropout(.receiverPaused), .setNotice("\(state.output.name) paused before starting this track. Press Play to retry.")]
                }
                effects.append(.scheduleTimer(.poll(newToken), after: nextPollDelay(session: next, hasArmedNext: false)))
                return
            } else if sample.state == "PLAYING" {
                let began = s.transport.handoffSince ?? now
                s.transport = .handingOff(to: armedEntry.id, since: began, pausedAtStart: false)
                s.polling = poll; state.phase = .active(s)
                if began.duration(to: now) >= .seconds(5) { finishTrack() }
                else { effects.append(.scheduleTimer(.poll(token), after: .seconds(1))) }
                return
            }
        } else if case .handingOff = s.transport {
            s.transport = .playing
        }

        // Ignore transport samples older than the user's last transport intent (fixes Wave 1.1 stale PAUSED_PLAYBACK race).
        let staleTransport = s.lastTransportIntentAt.map { sample.sampledAt < $0 } ?? false

        // 2. Receiver stopped / no media present
        if !staleTransport && (sample.state == "STOPPED" || sample.state == "NO_MEDIA_PRESENT") {
            let nearEnd = s.length > 0 && s.position >= max(0.5, s.length - 3)
            let stoppedOnNext = state.capabilities.nativeHandoff
                && sample.confirmsStoppedHandoff(to: armedStream, nearEnd: nearEnd || s.transport.isHandingOff)
            if sample.belongs(to: poll.stream) || sample.state == "NO_MEDIA_PRESENT" || stoppedOnNext {
                poll.stoppedSamples += 1
                if !(nearEnd && armedStream != nil && poll.stoppedSamples < 3) && (nearEnd || poll.stoppedSamples >= 2) {
                    let wasPlaying = s.transport.isPlaying
                    poll.clockPhase.reset(); poll.wasAdvancing = false
                    if wasPlaying {
                        let lastKnown = sample.belongs(to: poll.stream)
                            ? sample.stoppedPosition(lastKnown: s.position, elapsed: poll.lastPositionSample.duration(to: now))
                            : s.position
                        if stoppedOnNext || (s.length > 0 && lastKnown >= max(0.5, s.length - 3)) {
                            s.transport = .paused; s.polling = poll; state.phase = .active(s)
                            effects.append(.syncIndicator(position: s.position, at: now, advancing: false, easing: false))
                            finishTrack()
                            return
                        }
                        s.transport = .interrupted(at: lastKnown); s.position = lastKnown
                        s.polling = poll; state.phase = .active(s)
                        effects += [
                            .syncIndicator(position: lastKnown, at: now, advancing: false, easing: false),
                            .captureDropout(.receiverStopped),
                            .setNotice("\(state.output.name) stopped at \(clock(lastKnown)). Press Play to resume."),
                            .scheduleTimer(.poll(token), after: nextPollDelay(session: s, hasArmedNext: armedStream != nil))
                        ]
                        return
                    }
                    effects.append(.syncIndicator(position: s.position, at: now, advancing: false, easing: false))
                }
            }
            s.polling = poll; state.phase = .active(s)
            effects.append(.scheduleTimer(.poll(token), after: nextPollDelay(session: s, hasArmedNext: armedStream != nil)))
            return
        }

        // 3. Current stream sample
        if sample.belongs(to: poll.stream) {
            poll.stoppedSamples = 0
            var settlingTransport = staleTransport, transportJustResumed = false
            if !staleTransport, let expected = s.transportIntent {
                let confirmed = expected.playing ? sample.state == "PLAYING" : sample.state == "PAUSED_PLAYBACK"
                if confirmed || now >= expected.until {
                    if confirmed && expected.playing { transportJustResumed = true }
                    s.transportIntent = nil
                } else if sample.state == "PLAYING" || sample.state == "PAUSED_PLAYBACK" || sample.state == "TRANSITIONING" {
                    settlingTransport = true
                }
            }
            if !settlingTransport { effects.append(.setRelayPaused(sample.state == "PAUSED_PLAYBACK")) }

            if let seconds = sample.position {
                if seconds == 0, s.position >= 3 {
                    poll.loggedPositionReset = true
                } else {
                    poll.loggedPositionReset = false
                    if sample.state == "PLAYING", seconds > sampledPos {
                        effects.append(.noteRelayProgress); poll.recordedAdvance = true
                    }
                    poll.lastRawPosition = seconds
                    let staleSeek = s.lastSeekIntentAt.map { sample.sampledAt < $0 } ?? false
                    var settlingSeek = staleSeek, seekJustSettled = false
                    if !staleSeek, let expectedSeek = s.seekIntent {
                        if abs(seconds - expectedSeek.target) <= 3 || now >= expectedSeek.until {
                            s.seekIntent = nil; seekJustSettled = true
                        } else {
                            settlingSeek = true
                        }
                    }
                    if !settlingSeek {
                        updateActivePosition(seconds, on: &s)
                        poll.lastPositionSample = sample.sampledAt
                        if sample.state == "PLAYING", !settlingTransport {
                            if seekJustSettled || transportJustResumed { poll.clockPhase.reset() }
                            let obs = poll.clockPhase.observe(position: seconds, at: sample.sampledAt, uncertainty: sample.sampleUncertainty, quantized: sample.positionQuantized)
                            effects.append(.syncIndicator(
                                position: s.length > 0 ? min(s.length, obs.position) : obs.position,
                                at: sample.sampledAt, advancing: obs.advancing,
                                easing: !seekJustSettled && !transportJustResumed && poll.wasAdvancing && !obs.discontinuity
                            ))
                            poll.wasAdvancing = obs.advancing
                        } else if !settlingTransport {
                            poll.clockPhase.reset(); poll.wasAdvancing = false
                            effects.append(.syncIndicator(position: seconds, at: sample.sampledAt, advancing: false, easing: false))
                        }
                    }
                }
            }
            if let dur = sample.duration, dur.isFinite, dur > 0, dur != s.length { s.length = dur }
            if !settlingTransport {
                if sample.state == "PLAYING" {
                    if s.transport != .playing { s.transport = .playing }
                    poll.cruising = !poll.loggedPositionReset && !s.transport.isHandingOff && poll.wasAdvancing
                        && sample.position.map { $0 >= 5 && s.length - $0 > 15 } ?? false
                } else if sample.state == "PAUSED_PLAYBACK", s.transport.isPlaying {
                    poll.clockPhase.reset(); poll.wasAdvancing = false
                    s.transport = .paused
                    effects += [
                        .syncIndicator(position: s.position, at: sample.sampledAt, advancing: false, easing: false),
                        .captureDropout(.receiverPaused)
                    ]
                }
            }
            s.polling = poll
            if state.capabilities.nativeHandoff && hasQueueUpdate && s.pendingCommand == nil {
                let cmd = state.allocateToken()
                s.pendingCommand = .init(token: cmd, kind: .syncNext, deferred: nil)
                effects.append(.syncNextOnOutput(token: token, commandToken: cmd))
            }
            state.phase = .active(s)
            effects.append(.scheduleTimer(.poll(token), after: nextPollDelay(session: s, hasArmedNext: armedStream != nil)))
            return
        }

        s.polling = poll; state.phase = .active(s)
        effects.append(.scheduleTimer(.poll(token), after: nextPollDelay(session: s, hasArmedNext: armedStream != nil)))
    }

    private func nextPollDelay(session: PlaybackPhase.ActiveSession, hasArmedNext: Bool) -> Duration {
        if (session.polling?.missedPolls ?? 0) >= 3 { return .seconds(3) }
        return (session.transport.isPlaying || hasArmedNext || session.transportIntent != nil) ? .seconds(1) : .seconds(3)
    }

    private mutating func finishTrack() {
        guard let entry = state.queue.current else { return }
        teardownTimersAndSleep()
        if state.canStartPlayback(restoringOutput: env.restoringOutput), state.nextEntry(automatic: true) != nil {
            advanceQueue(automatic: true, skipping: 0); return
        }
        let len = state.length
        let waitAutoplay = entry.track.localURL == nil && env.hasServer
        state.phase = .ready(.init(entry: entry, position: 0, length: len, waitingForAutoplay: waitAutoplay))
        effects += [.stopOutput, .syncIndicator(position: 0, at: now, advancing: false, easing: false), .saveCheckpoint(force: true)]
        if waitAutoplay { effects.append(.prepareAutoplay) }
    }

    private mutating func advanceQueue(automatic: Bool, skipping offset: Int) {
        guard (!automatic || !state.isOutputBusy), state.canStartPlayback(restoringOutput: env.restoringOutput),
              let next = state.nextEntry(automatic: automatic, skipping: offset) else { return }
        if state.queue.index(of: next.id) != nil { beginEntry(next, resumeAt: 0, autoplay: true) }
        else if let idx = state.autoplayTracks.firstIndex(where: { $0.entry.id == next.id }) { playAutoplayTrack(at: idx) }
    }

    private mutating func playAutoplayTrack(at offset: Int) {
        guard state.canStartPlayback(restoringOutput: env.restoringOutput), state.repeatMode == .off,
              state.autoplayTracks.indices.contains(offset), checkPlayable(state.autoplayTracks[offset].track) else { return }
        let chosen = state.autoplayTracks.remove(at: offset).entry
        state.queue.insert([chosen], next: true)
        beginEntry(chosen, resumeAt: 0, autoplay: true)
    }

    private mutating func advanceWaitingAutoplay() {
        guard case .ready(var r) = state.phase, r.waitingForAutoplay, !state.isOutputBusy else { return }
        if state.repeatMode == .off, !state.autoplayTracks.isEmpty, checkPlayable(state.autoplayTracks[0].track) {
            playAutoplayTrack(at: 0)
        } else {
            r.waitingForAutoplay = false
            state.phase = .ready(r)
            effects.append(.setNotice("There are no more related tracks in your library."))
        }
    }

    private mutating func adoptUpcomingEntry(_ entry: PlaybackQueue.Entry) -> Bool {
        guard state.nextEntry(automatic: true)?.id == entry.id else { return false }
        if let offset = state.autoplayTracks.firstIndex(where: { $0.entry.id == entry.id }) {
            state.autoplayTracks.remove(at: offset)
            state.queue.insert([entry], next: true)
        }
        return state.queue.select(entry.id)
    }

    private mutating func updateActivePosition(_ rawPos: Double, on session: inout PlaybackPhase.ActiveSession) {
        let pos = PlaybackState.sanitize(rawPos)
        guard pos != session.position else { return }
        session.position = pos
        effects.append(.saveCheckpoint(force: false))
        if session.listenTracker.advance(to: pos, length: session.length, playing: session.transport.isPlaying) {
            effects.append(.scrobbleListen(session.entry.track))
        }
    }

    private mutating func recordListeningIfNeeded(on session: inout PlaybackPhase.ActiveSession) {
        guard !session.recordedListen else { return }
        session.recordedListen = true
        effects.append(.recordListening(session.entry.track))
    }

    private mutating func onUpcomingMutated() {
        effects.append(.saveCheckpoint(force: true))
        clearAutoplay()
        effects.append(.prepareAutoplay)
        emitPrepareNext()
    }

    private mutating func clearAutoplay() {
        state.autoplayTracks = []
        if case .ready(var r) = state.phase, r.waitingForAutoplay {
            r.waitingForAutoplay = false
            state.phase = .ready(r)
        }
        effects.append(.resetAutoplay)
        if state.firstUpcoming >= state.queue.entries.count && state.repeatMode != .all { effects.append(.clearNext) }
    }

    private mutating func emitPrepareNext() {
        guard case .active = state.phase else { return }
        effects.append(.prepareNext(state.nextEntry(automatic: true)))
    }

    private mutating func teardownTimersAndSleep() {
        effects.append(.cancelSleepResume)
        if case .active(let s) = state.phase, s.polling != nil { effects.append(.cancelTimer(.poll(s.token))) }
    }

    private mutating func checkPlayable(_ track: Track) -> Bool {
        if env.canPlay(track) { return true }
        if track.localURL != nil { effects.append(.setNotice("This audio file is no longer available.")) }
        return false
    }
}
