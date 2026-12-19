import Foundation

/// Genuine capability differences between audio outputs (local Mac vs network DLNA receivers).
struct OutputCapabilities: Equatable, Hashable, Sendable {
    var standbyWake, nativeHandoff, relay, needsPolling, volume: Bool

    static let mac = OutputCapabilities(standbyWake: false, nativeHandoff: false, relay: false, needsPolling: false, volume: false)
    static func dlna(_ device: DLNARenderer) -> OutputCapabilities {
        OutputCapabilities(standbyWake: device.supportsDenonWake, nativeHandoff: true, relay: true, needsPolling: true, volume: device.supportsVolume)
    }
}

struct OutputDescriptor: Equatable, Hashable, Sendable {
    let id, name: String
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
enum OutputCommandAction: Equatable, Sendable { case pause, play, seek(Double) }

enum PlaybackRequest: Sendable {
    case catalog([Track], index: Int, openQueue: Bool)
    case current(UUID, pause: Bool)
    case next(skipping: Int)
    case history(Track)
    case queued(UUID)
    case autoplay(PlaybackQueue.Entry)
}

/// Pure, illegal-state-free representation of playback lifecycle.
enum PlaybackPhase: Sendable {
    struct ReadyState: Sendable {
        let entry: PlaybackQueue.Entry
        var position, length: Double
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
            case handingOff(since: ContinuousClock.Instant)
            case sleepPaused(began: ContinuousClock.Instant)
            case interrupted(at: Double)

            var isPlaying: Bool { switch self { case .playing, .handingOff: true; default: false } }
            var isHandingOff: Bool { if case .handingOff = self { true } else { false } }
            var handoffSince: ContinuousClock.Instant? { if case .handingOff(let s) = self { s } else { nil } }
            var sleepBegan: ContinuousClock.Instant? { if case .sleepPaused(let b) = self { b } else { nil } }
            var interruptedPosition: Double? { if case .interrupted(let p) = self { p } else { nil } }
        }

        struct TransportIntent: Equatable, Sendable { let playing: Bool; let until: ContinuousClock.Instant }
        struct SeekIntent: Equatable, Sendable { let target: Double; let until: ContinuousClock.Instant }

        struct InFlightCommand: Sendable {
            enum Kind: Sendable {
                case transport(playing: Bool, prior: Transport, intent: TransportIntent?, intentAt: ContinuousClock.Instant?)
                case seek(target: Double, priorPos: Double, priorInterrupted: Double?, intent: SeekIntent?, intentAt: ContinuousClock.Instant?)
                case syncNext

                var isQuiet: Bool { if case .syncNext = self { false } else { true } }
            }
            let token: PlaybackToken
            let kind: Kind
            var deferred: PlaybackRequest?
        }

        struct PollingState: Sendable {
            static let stallSampleLimit = 5
            var stream: URL
            var streamOffset: Double = 0
            var missedPolls = 0, stoppedSamples = 0, stalledSamples = 0, cruiseTicks = 0
            var lastPositionSample: ContinuousClock.Instant
            var lastRawPosition, cruisedFrom: Double?
            var clockPhase: ReceiverClockPhase
            var wasAdvancing = true, loggedPositionReset = false
            var cruising = false, showingControlWarning = false
        }

        static let relayNextStartDelay: Duration = .seconds(15)
        static let relayNextRemainingWindow: Double = 45
        static let relayNextImmediateRemaining: Double = 15
        static let relayNextUnknownLengthDelay: Duration = .seconds(30)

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
        var startedAt: ContinuousClock.Instant
        var preparedNextForRelay = false

        func shouldArmNextRelay(at now: ContinuousClock.Instant) -> Bool {
            let elapsed = startedAt.duration(to: now)
            if length > 0 {
                let remaining = max(0, length - position)
                if remaining <= Self.relayNextImmediateRemaining { return true }
                return elapsed >= Self.relayNextStartDelay && remaining <= Self.relayNextRemainingWindow
            }
            return elapsed >= Self.relayNextUnknownLengthDelay
        }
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
    struct UIState: Equatable {
        let queueIDs: [UUID]
        let currentID: UUID?
        let playing, preparingCast, outputBusy, outputCommandQuiet: Bool
        let length: Double
        let repeatMode: PlaybackQueue.RepeatMode
        let shuffleEnabled, autoplayEnabled, canAdvance: Bool
        let autoplayIDs: [UUID]
        let outputID: String
    }

    var queue = PlaybackQueue()
    var output: OutputDescriptor = .mac
    var phase: PlaybackPhase = .idle
    var repeatMode: PlaybackQueue.RepeatMode = .off
    var shuffleEnabled = false
    var autoplayEnabled = true
    var autoplayTracks: [RelatedTrack] = []
    var sleepResumeLimit: Duration = .seconds(300)
    private(set) var lastToken: PlaybackToken = .initial

    mutating func allocateToken() -> PlaybackToken { lastToken = lastToken.next(); return lastToken }

    var current: Track? { queue.current?.track }
    var firstUpcoming: Int { queue.firstUpcoming }
    var capabilities: OutputCapabilities { output.capabilities }
    var isPlaying: Bool { if case .active(let s) = phase { s.transport.isPlaying } else { false } }
    var isPreparingCast: Bool { if case .starting = phase { capabilities.relay } else { false } }
    var isPausable: Bool { isPlaying || isPreparingCast }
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
    var holdsWakeLock: Bool { capabilities.relay && isPausable }
    var canSelectOutput: Bool { !isOutputBusy || isPreparingCast }
    var canPauseForSystemSleep: Bool {
        capabilities.relay && { if case .active(let s) = phase { s.transport.isPlaying && s.pendingCommand == nil } else { false } }()
    }
    func canStartPlayback(restoringOutput: Bool = false) -> Bool { (!isOutputBusy || isPreparingCast) && !restoringOutput }
    func canRequestPlayback(restoringOutput: Bool = false) -> Bool { canStartPlayback(restoringOutput: restoringOutput) || isDeferringPlaybackRequests }
    func nextEntry(automatic: Bool, skipping offset: Int = 0) -> PlaybackQueue.Entry? {
        queue.next(repeatMode: repeatMode, automatic: automatic, skipping: offset, autoplay: autoplayTracks.map(\.entry))
    }
    func canAdvance(restoringOutput: Bool = false) -> Bool {
        canRequestPlayback(restoringOutput: restoringOutput) && nextEntry(automatic: false, skipping: pendingSkipCount) != nil
    }
    func uiState(restoringOutput: Bool) -> UIState {
        UIState(queueIDs: queue.entries.map(\.id), currentID: queue.currentID, playing: isPlaying,
                preparingCast: isPreparingCast, outputBusy: isOutputBusy, outputCommandQuiet: isOutputCommandQuiet,
                length: length, repeatMode: repeatMode, shuffleEnabled: shuffleEnabled, autoplayEnabled: autoplayEnabled,
                canAdvance: canAdvance(restoringOutput: restoringOutput), autoplayIDs: autoplayTracks.map(\.entry.id), outputID: output.id)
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
    case startConfirmed(token: PlaybackToken, stream: URL?, sample: DLNAPlaybackSample, resumed: Bool, streamOffset: Double = 0)
    case startFailed(token: PlaybackToken, message: String)
    case commandSucceeded(token: PlaybackToken, commandToken: PlaybackToken)
    case commandFailed(token: PlaybackToken, commandToken: PlaybackToken, message: String)
    case beginSyncNext(commandToken: PlaybackToken)
    case finishSyncNext(commandToken: PlaybackToken)
    case outputSampled(token: PlaybackToken, sample: DLNAPlaybackSample,
                       armedEntry: PlaybackQueue.Entry?, armedStream: URL?, hasQueueUpdate: Bool)
    case outputPollFailed(token: PlaybackToken)
    case outputTransferFailed(token: PlaybackToken)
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
    case autoplayLoaded([RelatedTrack])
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
    case recordListening(Track), scrobbleListen(Track)
    case recordSampleDiagnostic(sample: DLNAPlaybackSample, expectedStream: URL, onArmed: Bool)
    case captureDropout(PlaybackDiagnostics.Trigger)
    case setNotice(String?), clearNoticeIfMatching(String)
}

func reduce(
    _ state: inout PlaybackState, _ event: PlaybackEvent,
    now: ContinuousClock.Instant, env: PlaybackEnvironment = PlaybackEnvironment()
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
            effects.append(.prepareAutoplay); emitPrepareNext(); effects.append(.saveCheckpoint(force: true))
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
            guard state.queue.entries.contains(where: { $0.track.isRemote }) else { return }
            let hadRelay = state.capabilities.relay
            teardownTimersAndSleep(); clearAutoplay()
            effects += [.clearNext, .stopOutput, .syncIndicator(position: 0, at: now, advancing: false, easing: false)]
            state.queue = PlaybackQueue()
            if hadRelay {
                let token = state.allocateToken()
                state.phase = .switchingOutput(.init(token: token, resume: nil))
                effects.append(.awaitOutputStop(token: token, stopPreviousDevice: true))
            } else { state.phase = .idle }
            effects.append(.saveCheckpoint(force: true))
        case .restoreCheckpoint(let snap):
            guard state.queue.entries.isEmpty else { return }
            state.queue = snap.queue; state.repeatMode = snap.repeatMode; state.shuffleEnabled = snap.shuffle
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
        case .startConfirmed(let token, let stream, let sample, let resumed, let streamOffset):
            handleStartConfirmed(token: token, stream: stream, sample: sample, resumed: resumed, streamOffset: streamOffset)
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
            guard case .active(let s) = state.phase, s.token == token, var poll = s.polling else { return }
            poll.missedPolls += 1
            effects.append(.recordPollFailedDiagnostic)
            if poll.missedPolls == 3 {
                poll.showingControlWarning = true
                effects.append(.setNotice(state.controlWarningMessage()))
            }
            keepPolling(s, poll: poll, hasArmed: false)
        case .outputTransferFailed(let token):
            guard state.capabilities.relay, case .active(var s) = state.phase, s.token == token,
                  s.transport == .playing, s.pendingCommand == nil, var poll = s.polling else { return }
            let lastKnown = poll.lastRawPosition ?? poll.cruisedFrom ?? s.position
            interruptSession(&s, poll: &poll, at: lastKnown, captureDropout: nil)
            keepPolling(s, poll: poll, hasArmed: false)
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
            activateSession(token: newToken, entry: entry, transport: isPlaying ? .playing : .paused,
                            position: PlaybackState.sanitize(rawPos), length: PlaybackState.sanitize(entry.track.duration),
                            polling: nil, recordIf: isPlaying)
            effects.append(.bindLocalToken(newToken))
        case .trackEnded(let token):
            guard case .active(let s) = state.phase, s.token == token else { return }
            finishTrack()
        case .timerFired(.poll(let token)): handlePollTimer(token: token)
        case .systemSlept(let token):
            guard state.capabilities.relay, case .active(var s) = state.phase, s.token == token,
                  s.transport.isPlaying, s.pendingCommand == nil else { return }
            s.transport = .sleepPaused(began: now); s.transportIntent = nil
            state.phase = .active(s)
            effects += [.setRelayPaused(true), .syncIndicator(position: s.position, at: now, advancing: false, easing: false)]
        case .systemWoke(let displayAwake):
            guard displayAwake else { return }
            effects.append(.updateWakeLock(held: state.holdsWakeLock))
            guard case .active(var s) = state.phase, let began = s.transport.sleepBegan else { return }
            s.transport = .paused; state.phase = .active(s)
            if began.duration(to: now) < state.sleepResumeLimit { effects.append(.scheduleSleepResume(token: s.token)) }
        case .sleepResumeReady(let token):
            guard case .active(let s) = state.phase, s.token == token, s.transport == .paused, s.pendingCommand == nil else { return }
            handleToggle(relayNeedsRestart: false)
        case .autoplayLoaded(let tracks):
            state.autoplayTracks.append(contentsOf: tracks)
            emitPrepareNext()
            advanceWaitingAutoplay()
        case .autoplayFailed(let message):
            if case .ready(var r) = state.phase, r.waitingForAutoplay {
                r.waitingForAutoplay = false; state.phase = .ready(r); effects.append(.setNotice(message))
            }
        case .autoplayPruned(let valid): state.autoplayTracks = valid
        }
    }

    private mutating func handleRequest(_ choice: PlaybackRequest) {
        if case .active(var s) = state.phase, var cmd = s.pendingCommand {
            cmd.deferred = choice; s.pendingCommand = cmd; state.phase = .active(s); return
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
            guard state.queue.currentID == id, state.isPausable != pause else { return }
            handleToggle(relayNeedsRestart: false)
        case .next(let offset): advanceQueue(automatic: false, skipping: offset)
        case .history(let track):
            guard checkPlayable(track) else { return }
            clearAutoplay()
            let entry = PlaybackQueue.Entry(track: track)
            state.queue.insert([entry], next: true)
            beginEntry(entry, resumeAt: 0, autoplay: true)
        case .queued(let id):
            guard let target = state.queue.index(of: id) else { return }
            if id != state.queue.currentID { beginEntry(state.queue.entries[target], resumeAt: 0, autoplay: true) }
            else if !state.isPausable { handleToggle(relayNeedsRestart: false) }
        case .autoplay(let entry):
            if let offset = state.autoplayTracks.firstIndex(where: { $0.entry.id == entry.id }) { playAutoplayTrack(at: offset) }
            else if state.queue.index(of: entry.id) != nil { handleRequest(.queued(entry.id)) }
            else { handleRequest(.history(entry.track)) }
        }
    }

    private mutating func handleToggle(relayNeedsRestart: Bool) {
        effects.append(.cancelSleepResume)
        if case .starting(let s) = state.phase {
            state.phase = .ready(.init(entry: s.entry, position: s.resumeAt, length: s.length, waitingForAutoplay: false))
            effects.append(.cancelStart); return
        }
        guard state.canStartPlayback(restoringOutput: env.restoringOutput) else { return }
        switch state.phase {
        case .idle: advanceQueue(automatic: false, skipping: 0)
        case .ready(let r):
            if r.waitingForAutoplay { clearAutoplay() }
            beginEntry(r.entry, resumeAt: r.position, autoplay: true)
        case .switchingOutput, .starting: return
        case .active(var s):
            guard s.pendingCommand == nil else { return }
            let targetPlaying = !s.transport.isPlaying
            if state.capabilities.needsPolling {
                if targetPlaying, let restartAt = s.transport.interruptedPosition ?? (relayNeedsRestart ? s.position : nil) {
                    beginEntry(s.entry, resumeAt: restartAt, autoplay: true); return
                }
                let cmd = state.allocateToken()
                let kind = PlaybackPhase.ActiveSession.InFlightCommand.Kind.transport(
                    playing: targetPlaying, prior: s.transport, intent: s.transportIntent, intentAt: s.lastTransportIntentAt
                )
                s.transport = targetPlaying ? .playing : .paused
                s.transportIntent = .init(playing: targetPlaying, until: now.advanced(by: .seconds(3)))
                s.lastTransportIntentAt = now
                s.pendingCommand = .init(token: cmd, kind: kind, deferred: nil)
                state.phase = .active(s)
                if targetPlaying { effects.append(.scheduleTimer(.poll(s.token), after: .seconds(1))) }
                effects += [
                    .syncIndicator(position: s.position, at: now, advancing: false, easing: false),
                    .setRelayPaused(!targetPlaying),
                    .sendOutputCommand(token: s.token, commandToken: cmd, action: targetPlaying ? .play : .pause)
                ]
            } else {
                s.transport = targetPlaying ? .playing : .paused
                state.phase = .active(s)
                effects.append(targetPlaying ? .resumeLocal : .pauseLocal)
            }
        }
    }

    private mutating func handleSeek(to seconds: Double) {
        guard state.current != nil, state.length.isFinite, state.length > 0, seconds.isFinite, !state.isOutputBusy else { return }
        let target = min(max(0, seconds), state.length)
        switch state.phase {
        case .ready(var r):
            r.position = target; state.phase = .ready(r)
            effects += [.syncIndicator(position: target, at: now, advancing: false, easing: false), .saveCheckpoint(force: true)]
        case .active(var s):
            if state.capabilities.needsPolling {
                let streamOffset = s.polling?.streamOffset ?? 0
                if streamOffset > 0 && target < streamOffset {
                    if s.transport.isPlaying {
                        beginEntry(s.entry, resumeAt: target, autoplay: true)
                    } else {
                        updateActivePosition(target, on: &s)
                        s.transport = .interrupted(at: target)
                        s.polling?.lastRawPosition = target
                        s.polling?.stalledSamples = 0
                        state.phase = .active(s)
                        effects += [
                            .syncIndicator(position: target, at: now, advancing: false, easing: false),
                            .saveCheckpoint(force: true)
                        ]
                    }
                    return
                }
                let priorPos = s.position, priorInt = s.transport.interruptedPosition, cmd = state.allocateToken()
                let kind = PlaybackPhase.ActiveSession.InFlightCommand.Kind.seek(
                    target: target, priorPos: priorPos, priorInterrupted: priorInt, intent: s.seekIntent, intentAt: s.lastSeekIntentAt
                )
                updateActivePosition(target, on: &s)
                if priorInt != nil { s.transport = .interrupted(at: target) }
                s.seekIntent = .init(target: target, until: now.advanced(by: .seconds(3)))
                s.lastSeekIntentAt = now
                s.pendingCommand = .init(token: cmd, kind: kind, deferred: nil)
                s.polling?.stalledSamples = 0
                state.phase = .active(s)
                effects += [
                    .syncIndicator(position: target, at: now, advancing: false, easing: false),
                    .sendOutputCommand(token: s.token, commandToken: cmd, action: .seek(max(0, target - streamOffset)))
                ]
            } else {
                let seekTok = state.allocateToken()
                updateActivePosition(target, on: &s); s.localSeekToken = seekTok; state.phase = .active(s)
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
        let resume = state.queue.current.map {
            PlaybackPhase.SwitchingState.Resume(entry: $0, position: state.position, length: state.length,
                                                autoplay: state.isPausable, waitingForAutoplay: state.isWaitingForAutoplay)
        }
        teardownTimersAndSleep()
        if case .starting = state.phase { effects.append(.cancelStart) }
        effects += [.resetWake, .clearNext, .stopOutput]
        state.output = dest
        if prewake && dest.capabilities.standbyWake { effects.append(.prewakeReceiver) }
        effects.append(.syncIndicator(position: resume?.position ?? 0, at: now, advancing: false, easing: false))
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
            advanceWaitingAutoplay(); return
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
        let len = PlaybackState.sanitize(entry.track.duration), clamped = PlaybackState.sanitize(resumeAt)
        let token = state.allocateToken()
        effects += [.setNotice(nil), .syncIndicator(position: clamped, at: now, advancing: false, easing: false), .saveCheckpoint(force: true)]
        if state.capabilities.relay {
            state.phase = .starting(.init(token: token, entry: entry, resumeAt: clamped, length: len, waking: state.capabilities.standbyWake))
            effects.append(.startOutput(token: token, entry: entry, resumeAt: clamped, autoplay: autoplay, seekToken: nil))
            effects.append(.prepareAutoplay)
        } else {
            let seekTok: PlaybackToken? = clamped > 0 ? state.allocateToken() : nil
            var s = PlaybackPhase.ActiveSession(token: token, entry: entry, transport: autoplay ? .playing : .paused,
                                                position: clamped, length: len, startedAt: now)
            _ = s.listenTracker.advance(to: clamped, length: len, playing: autoplay)
            s.localSeekToken = seekTok
            state.phase = .active(s)
            effects.append(.startOutput(token: token, entry: entry, resumeAt: clamped, autoplay: autoplay, seekToken: seekTok))
            emitPrepareNext(); effects.append(.prepareAutoplay)
        }
    }

    private mutating func activateSession(
        token: PlaybackToken, entry: PlaybackQueue.Entry, transport: PlaybackPhase.ActiveSession.Transport,
        position: Double, length: Double, polling: PlaybackPhase.ActiveSession.PollingState?, recordIf: Bool
    ) {
        var session = PlaybackPhase.ActiveSession(token: token, entry: entry, transport: transport,
                                                  position: position, length: length, polling: polling, startedAt: now)
        _ = session.listenTracker.advance(to: position, length: length, playing: transport.isPlaying)
        if recordIf { recordListeningIfNeeded(on: &session) }
        state.phase = .active(session)
        effects.append(.saveCheckpoint(force: true))
        emitPrepareNext()
        effects.append(.prepareAutoplay)
    }

    private static func mappedDuration(_ rawDuration: Double?, knownLength: Double, streamOffset: Double) -> Double? {
        guard let rawDuration, rawDuration.isFinite, rawDuration > 0 else { return nil }
        guard streamOffset > 0 else { return rawDuration }
        let shifted = rawDuration + streamOffset
        if knownLength > 0 && abs(rawDuration - knownLength) < abs(shifted - knownLength) {
            return rawDuration
        }
        return shifted
    }

    private mutating func handleStartConfirmed(token: PlaybackToken, stream: URL?, sample: DLNAPlaybackSample,
                                               resumed: Bool, streamOffset: Double) {
        guard case .starting(let starting) = state.phase, starting.token == token else { return }
        let safeOffset = PlaybackState.sanitize(streamOffset)
        let mappedPos = sample.position.map { PlaybackState.sanitize($0) + safeOffset }
        let pos = PlaybackState.sanitize(mappedPos ?? safeOffset)
        let len = Self.mappedDuration(sample.duration, knownLength: starting.length, streamOffset: safeOffset) ?? starting.length
        if !resumed { effects.append(.setNotice("\(state.output.name) is playing, but couldn’t resume at \(clock(starting.resumeAt)).")) }
        var clockPhase = ReceiverClockPhase()
        if let p = sample.priorPosition {
            _ = clockPhase.observe(position: p.position + safeOffset, at: p.sampledAt, uncertainty: p.uncertainty, quantized: p.quantized)
        }
        if let seconds = mappedPos {
            let obs = clockPhase.observe(position: seconds, at: sample.sampledAt, uncertainty: sample.sampleUncertainty, quantized: sample.positionQuantized)
            effects.append(.syncIndicator(position: len > 0 ? min(len, obs.position) : obs.position, at: sample.sampledAt, advancing: obs.advancing, easing: false))
        } else {
            effects.append(.syncIndicator(position: pos, at: sample.sampledAt, advancing: true, easing: false))
        }
        let polling: PlaybackPhase.ActiveSession.PollingState? = state.capabilities.needsPolling
            ? stream.map {
                .init(stream: $0, streamOffset: safeOffset, lastPositionSample: sample.sampledAt,
                      lastRawPosition: mappedPos, clockPhase: clockPhase)
            }
            : nil
        activateSession(token: token, entry: starting.entry, transport: .playing, position: pos, length: len, polling: polling, recordIf: true)
        if state.capabilities.relay { effects.append(.noteRelayProgress) }
        if state.capabilities.needsPolling { effects.append(.scheduleTimer(.poll(token), after: .seconds(1))) }
    }

    private mutating func handleCommandFinished(token: PlaybackToken, commandToken: PlaybackToken, errorMessage: String?) {
        guard case .active(var s) = state.phase, s.token == token, let cmd = s.pendingCommand, cmd.token == commandToken else { return }
        s.pendingCommand = nil
        if let errorMessage {
            switch cmd.kind {
            case .transport(let targetPlaying, let prior, let intent, let intentAt):
                s.transportIntent = intent; s.lastTransportIntentAt = intentAt; s.transport = prior
                effects += [
                    .syncIndicator(position: s.position, at: now, advancing: targetPlaying ? false : prior.isPlaying, easing: false),
                    .setRelayPaused(targetPlaying), .setNotice(errorMessage)
                ]
            case .seek(_, let priorPos, let priorInt, let intent, let intentAt):
                s.seekIntent = intent; s.lastSeekIntentAt = intentAt; s.position = priorPos
                if let priorInt { s.transport = .interrupted(at: priorInt) }
                effects += [.syncIndicator(position: priorPos, at: now, advancing: s.transport.isPlaying, easing: false), .setNotice(errorMessage)]
            case .syncNext: break
            }
        } else {
            switch cmd.kind {
            case .transport(let playing, _, _, _):
                s.lastTransportIntentAt = now
                s.transportIntent = .init(playing: playing, until: now.advanced(by: .seconds(3)))
                s.polling?.stalledSamples = 0
                if playing { effects.append(.syncIndicator(position: s.position, at: now, advancing: true, easing: false)) }
            case .seek(let target, _, _, _, _):
                s.lastSeekIntentAt = now
                s.seekIntent = .init(target: target, until: now.advanced(by: .seconds(3)))
                s.polling?.lastRawPosition = target
                s.polling?.stalledSamples = 0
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
        let checkFault = s.transport.isPlaying && state.capabilities.relay
        if poll.cruising, s.transport.isPlaying, poll.cruiseTicks < 2, s.seekIntent == nil {
            poll.cruiseTicks += 1
            let sampled = poll.cruisedFrom ?? s.position; poll.cruisedFrom = sampled
            let cruised = sampled + Double(poll.lastPositionSample.duration(to: now).components.seconds)
            updateActivePosition(s.length > 0 ? min(s.length, cruised) : cruised, on: &s)
            let elapsed = max(0, durationSeconds(poll.lastPositionSample.duration(to: now)))
            let estimated = poll.clockPhase.position(at: now) ?? (sampled + elapsed)
            effects.append(.syncIndicator(position: s.length > 0 ? min(s.length, estimated) : estimated, at: now, advancing: true, easing: false))
            let readyToArm = s.shouldArmNextRelay(at: now)
            if state.capabilities.relay && readyToArm && !s.preparedNextForRelay {
                s.preparedNextForRelay = true
                effects.append(.prepareNext(state.nextEntry(automatic: true)))
            }
            s.polling = poll; state.phase = .active(s)
            if state.capabilities.nativeHandoff && readyToArm { effects.append(.syncNextIfNeeded(token: token)) }
            effects.append(.scheduleTimer(.poll(token), after: .seconds(1)))
            if checkFault { effects.append(.checkTransferFault(token: token)) }
            return
        }
        s.polling = poll; state.phase = .active(s)
        effects.append(.pollOutput(token: token))
        if checkFault { effects.append(.checkTransferFault(token: token)) }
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
                s.transport = .handingOff(since: began)
                if began.duration(to: now) < .seconds(2) { keepPolling(s, poll: poll, hasArmed: true); return }
            }
            if sample.confirmsNativeHandoff(to: nextStream) {
                guard adoptUpcomingEntry(armedEntry) else { s.polling = poll; state.phase = .active(s); finishTrack(); return }
                effects += [.cancelTimer(.poll(token)), .adoptRelayHandoff(entryID: armedEntry.id)]
                let newToken = state.allocateToken()
                let newLen = sample.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? PlaybackState.sanitize(armedEntry.track.duration)
                let newPos = PlaybackState.sanitize(sample.position), newPlaying = sample.transportState == .playing
                let newPoll = PlaybackPhase.ActiveSession.PollingState(
                    stream: nextStream, lastPositionSample: sample.sampledAt, lastRawPosition: sample.position,
                    clockPhase: ReceiverClockPhase(), wasAdvancing: false
                )
                activateSession(token: newToken, entry: armedEntry,
                                transport: newPlaying ? .playing : (pausedAtStart ? .interrupted(at: 0) : .paused),
                                position: newPos, length: newLen, polling: newPoll, recordIf: newPlaying || newPos > 0)
                effects.append(.syncIndicator(position: newPos, at: sample.sampledAt, advancing: newPlaying, easing: false))
                if pausedAtStart {
                    effects += [.captureDropout(.receiverPaused), .setNotice("\(state.output.name) paused before starting this track. Press Play to retry.")]
                }
                if case .active(let next) = state.phase {
                    effects.append(.scheduleTimer(.poll(newToken), after: nextPollDelay(session: next, hasArmed: false)))
                }
                return
            } else if sample.transportState == .playing {
                let began = s.transport.handoffSince ?? now
                s.transport = .handingOff(since: began)
                if began.duration(to: now) >= .seconds(5) { s.polling = poll; state.phase = .active(s); finishTrack() }
                else { keepPolling(s, poll: poll, hasArmed: true) }
                return
            }
        } else if case .handingOff = s.transport {
            s.transport = .playing
        }

        // Ignore transport samples older than the user's last transport intent (fixes Wave 1.1 stale PAUSED_PLAYBACK race).
        let staleTransport = s.lastTransportIntentAt.map { sample.sampledAt < $0 } ?? false

        // 2. Receiver stopped / no media present
        if !staleTransport && (sample.transportState == .stopped || sample.transportState == .noMedia) {
            let nearEnd = s.length > 0 && sampledPos >= max(0.5, s.length - 3)
            let stoppedOnNext = state.capabilities.nativeHandoff
                && sample.confirmsStoppedHandoff(to: armedStream, nearEnd: nearEnd || s.transport.isHandingOff)
            let onCurrent = sample.belongs(to: poll.stream)
            let onArmed = armedStream.map { sample.belongs(to: $0) } ?? false
            let unrelatedStopped = !onCurrent && !onArmed && sample.transportState == .stopped
            if onCurrent || sample.transportState == .noMedia || stoppedOnNext || unrelatedStopped {
                poll.stoppedSamples += 1
                let readyToAct = unrelatedStopped
                    ? poll.stoppedSamples >= 2
                    : !(nearEnd && armedStream != nil && poll.stoppedSamples < 3) && (nearEnd || poll.stoppedSamples >= 2)
                if readyToAct {
                    let wasPlaying = s.transport.isPlaying
                    poll.clockPhase.reset(); poll.wasAdvancing = false
                    if wasPlaying {
                        let mappedSample = poll.streamOffset > 0 ? sample.offsettingPosition(by: poll.streamOffset) : sample
                        let lastKnown = onCurrent
                            ? mappedSample.stoppedPosition(lastKnown: sampledPos, elapsed: poll.lastPositionSample.duration(to: now))
                            : sampledPos
                        if stoppedOnNext || (s.length > 0 && lastKnown >= max(0.5, s.length - 3)) {
                            s.transport = .paused; s.polling = poll; state.phase = .active(s)
                            effects.append(.syncIndicator(position: s.position, at: now, advancing: false, easing: false))
                            finishTrack(); return
                        }
                        interruptSession(&s, poll: &poll, at: lastKnown, captureDropout: .receiverStopped)
                        keepPolling(s, poll: poll, hasArmed: armedStream != nil); return
                    }
                    effects.append(.syncIndicator(position: s.position, at: now, advancing: false, easing: false))
                }
            }
            keepPolling(s, poll: poll, hasArmed: armedStream != nil); return
        }

        // 3. Current stream sample
        if sample.belongs(to: poll.stream) {
            poll.stoppedSamples = 0
            var settlingTransport = staleTransport, transportJustResumed = false
            if !staleTransport, let expected = s.transportIntent {
                let confirmed = expected.playing ? sample.transportState == .playing : sample.transportState == .paused
                if confirmed || now >= expected.until {
                    if confirmed && expected.playing { transportJustResumed = true }
                    s.transportIntent = nil
                } else if sample.transportState == .playing || sample.transportState == .paused || sample.transportState == .transitioning {
                    settlingTransport = true
                }
            }
            if !settlingTransport { effects.append(.setRelayPaused(sample.transportState == .paused)) }

            let wasInterrupted: Bool = if case .interrupted = s.transport { true } else { false }
            let wasPaused = s.transport == .paused
            var madeProgress = false
            var settlingSeek = false
            var seekJustSettled = false
            var observedSeconds: Double?

            if let rawSeconds = sample.position {
                if rawSeconds == 0, s.position >= poll.streamOffset + 3 {
                    poll.loggedPositionReset = true
                } else {
                    poll.loggedPositionReset = false
                    let seconds = rawSeconds + poll.streamOffset
                    if sample.transportState == .playing, seconds > sampledPos {
                        madeProgress = true
                        effects.append(.noteRelayProgress)
                    }
                    let staleSeek = s.lastSeekIntentAt.map { sample.sampledAt < $0 } ?? false
                    settlingSeek = staleSeek
                    if !staleSeek, let expectedSeek = s.seekIntent {
                        if abs(seconds - expectedSeek.target) <= 3 || now >= expectedSeek.until { s.seekIntent = nil; seekJustSettled = true }
                        else { settlingSeek = true }
                    }
                    if !wasInterrupted || madeProgress {
                        poll.lastRawPosition = seconds
                        if !settlingSeek {
                            updateActivePosition(seconds, on: &s)
                            poll.lastPositionSample = sample.sampledAt
                            observedSeconds = seconds
                        }
                    }
                }
            }
            if let dur = Self.mappedDuration(sample.duration, knownLength: s.length, streamOffset: poll.streamOffset), dur != s.length {
                s.length = dur
            }
            var transitionedToPaused = false
            if !settlingTransport {
                if sample.transportState == .playing {
                    if wasInterrupted {
                        if madeProgress {
                            s.transport = .playing
                            poll.stalledSamples = 0
                            effects.append(.setNotice(nil))
                        }
                    } else {
                        if s.transport != .playing { s.transport = .playing }
                        if madeProgress || wasPaused || transportJustResumed || seekJustSettled || settlingSeek || s.transportIntent != nil || s.seekIntent != nil {
                            poll.stalledSamples = 0
                        } else {
                            poll.stalledSamples += 1
                        }
                        if poll.stalledSamples >= PlaybackPhase.ActiveSession.PollingState.stallSampleLimit {
                            let lastKnown = poll.lastRawPosition ?? poll.cruisedFrom ?? s.position
                            if s.length > 0 && lastKnown >= max(0.5, s.length - 3) {
                                poll.clockPhase.reset(); poll.wasAdvancing = false
                                s.transport = .paused; s.polling = poll; state.phase = .active(s)
                                effects.append(.syncIndicator(position: lastKnown, at: now, advancing: false, easing: false))
                                finishTrack(); return
                            }
                            interruptSession(&s, poll: &poll, at: lastKnown, captureDropout: .receiverStall)
                            keepPolling(s, poll: poll, hasArmed: armedStream != nil); return
                        }
                    }
                } else if sample.transportState == .transitioning, s.transport == .playing {
                    if settlingSeek || s.transportIntent != nil || s.seekIntent != nil {
                        poll.stalledSamples = 0
                    } else {
                        poll.stalledSamples += 1
                        if poll.stalledSamples >= PlaybackPhase.ActiveSession.PollingState.stallSampleLimit {
                            let lastKnown = poll.lastRawPosition ?? poll.cruisedFrom ?? s.position
                            interruptSession(&s, poll: &poll, at: lastKnown, captureDropout: .receiverStall)
                            keepPolling(s, poll: poll, hasArmed: armedStream != nil); return
                        }
                    }
                } else if sample.transportState == .paused, s.transport.isPlaying {
                    poll.stalledSamples = 0
                    poll.clockPhase.reset(); poll.wasAdvancing = false; s.transport = .paused
                    transitionedToPaused = true
                    effects += [.syncIndicator(position: s.position, at: sample.sampledAt, advancing: false, easing: false), .captureDropout(.receiverPaused)]
                }
            }
            if let seconds = observedSeconds, !settlingTransport {
                if sample.transportState == .playing, s.transport.isPlaying {
                    if seekJustSettled || transportJustResumed { poll.clockPhase.reset() }
                    let obs = poll.clockPhase.observe(position: seconds, at: sample.sampledAt, uncertainty: sample.sampleUncertainty, quantized: sample.positionQuantized)
                    effects.append(.syncIndicator(
                        position: s.length > 0 ? min(s.length, obs.position) : obs.position,
                        at: sample.sampledAt, advancing: obs.advancing,
                        easing: !seekJustSettled && !transportJustResumed && poll.wasAdvancing && !obs.discontinuity
                    ))
                    poll.wasAdvancing = obs.advancing
                } else if !transitionedToPaused {
                    poll.clockPhase.reset(); poll.wasAdvancing = false
                    effects.append(.syncIndicator(position: seconds, at: sample.sampledAt, advancing: false, easing: false))
                }
            }
            if !settlingTransport && sample.transportState == .playing && s.transport.isPlaying {
                poll.cruising = !poll.loggedPositionReset && !s.transport.isHandingOff && poll.wasAdvancing
                    && poll.stalledSamples == 0
                    && sample.position.map { $0 >= 5 && s.length - ($0 + poll.streamOffset) > 15 } ?? false
            }
            let readyToArm = s.shouldArmNextRelay(at: now)
            if state.capabilities.relay && s.transport.isPlaying && readyToArm && !s.preparedNextForRelay {
                s.preparedNextForRelay = true
                effects.append(.prepareNext(state.nextEntry(automatic: true)))
            }
            let canSyncNext = readyToArm || armedStream != nil
            if state.capabilities.nativeHandoff && hasQueueUpdate && canSyncNext && s.pendingCommand == nil {
                let cmd = state.allocateToken()
                s.pendingCommand = .init(token: cmd, kind: .syncNext, deferred: nil)
                effects.append(.syncNextOnOutput(token: token, commandToken: cmd))
            }
        } else if !staleTransport, s.transport == .playing, s.transportIntent == nil, s.seekIntent == nil,
                  sample.transportState == .playing || sample.transportState == .transitioning {
            poll.stalledSamples += 1
            if poll.stalledSamples >= PlaybackPhase.ActiveSession.PollingState.stallSampleLimit {
                interruptSession(&s, poll: &poll, at: sampledPos, captureDropout: .receiverStall)
                keepPolling(s, poll: poll, hasArmed: armedStream != nil); return
            }
        }
        keepPolling(s, poll: poll, hasArmed: armedStream != nil)
    }

    private mutating func interruptSession(
        _ s: inout PlaybackPhase.ActiveSession,
        poll: inout PlaybackPhase.ActiveSession.PollingState,
        at position: Double,
        captureDropout trigger: PlaybackDiagnostics.Trigger?
    ) {
        let clamped = PlaybackState.sanitize(position)
        poll.clockPhase.reset()
        poll.wasAdvancing = false
        poll.cruising = false
        poll.cruiseTicks = 0
        poll.cruisedFrom = nil
        poll.stalledSamples = 0
        poll.stoppedSamples = 0
        s.transport = .interrupted(at: clamped)
        s.transportIntent = nil
        s.seekIntent = nil
        s.position = clamped
        effects.append(.syncIndicator(position: clamped, at: now, advancing: false, easing: false))
        if let trigger { effects.append(.captureDropout(trigger)) }
        effects.append(.setNotice("\(state.output.name) stopped at \(clock(clamped)). Press Play to resume."))
    }

    private mutating func keepPolling(_ session: PlaybackPhase.ActiveSession, poll: PlaybackPhase.ActiveSession.PollingState, hasArmed: Bool) {
        var updated = session; updated.polling = poll; state.phase = .active(updated)
        effects.append(.scheduleTimer(.poll(updated.token), after: nextPollDelay(session: updated, hasArmed: hasArmed)))
    }

    private func nextPollDelay(session: PlaybackPhase.ActiveSession, hasArmed: Bool) -> Duration {
        if (session.polling?.missedPolls ?? 0) >= 3 { return .seconds(3) }
        return (session.transport.isPlaying || hasArmed || session.transportIntent != nil) ? .seconds(1) : .seconds(3)
    }

    private mutating func finishTrack() {
        guard let entry = state.queue.current else { return }
        teardownTimersAndSleep()
        if state.canStartPlayback(restoringOutput: env.restoringOutput), state.nextEntry(automatic: true) != nil {
            advanceQueue(automatic: true, skipping: 0); return
        }
        let waitAutoplay = entry.track.isRemote && env.hasServer
        state.phase = .ready(.init(entry: entry, position: 0, length: state.length, waitingForAutoplay: waitAutoplay))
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
            r.waitingForAutoplay = false; state.phase = .ready(r)
            effects.append(.setNotice("There are no more related tracks in your library."))
        }
    }

    private mutating func adoptUpcomingEntry(_ entry: PlaybackQueue.Entry) -> Bool {
        guard state.nextEntry(automatic: true)?.id == entry.id else { return false }
        if let offset = state.autoplayTracks.firstIndex(where: { $0.entry.id == entry.id }) {
            state.autoplayTracks.remove(at: offset); state.queue.insert([entry], next: true)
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
        effects.append(.saveCheckpoint(force: true)); clearAutoplay(); effects.append(.prepareAutoplay); emitPrepareNext()
    }

    private mutating func clearAutoplay() {
        state.autoplayTracks = []
        if case .ready(var r) = state.phase, r.waitingForAutoplay { r.waitingForAutoplay = false; state.phase = .ready(r) }
        effects.append(.resetAutoplay)
        if state.firstUpcoming >= state.queue.entries.count && state.repeatMode != .all { effects.append(.clearNext) }
    }

    private mutating func emitPrepareNext() {
        guard case .active(var s) = state.phase else { return }
        if state.capabilities.relay {
            guard s.shouldArmNextRelay(at: now) else {
                if s.preparedNextForRelay {
                    s.preparedNextForRelay = false
                    state.phase = .active(s)
                }
                effects.append(.clearNext)
                return
            }
            s.preparedNextForRelay = true
            state.phase = .active(s)
        }
        effects.append(.prepareNext(state.nextEntry(automatic: true)))
    }

    private mutating func teardownTimersAndSleep() {
        effects.append(.cancelSleepResume)
        if case .active(let s) = state.phase, s.polling != nil { effects.append(.cancelTimer(.poll(s.token))) }
    }

    private mutating func checkPlayable(_ track: Track) -> Bool {
        if env.canPlay(track) { return true }
        if track.isLocal { effects.append(.setNotice("This audio file is no longer available.")) }
        return false
    }
}
