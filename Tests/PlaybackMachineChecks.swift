import Foundation

enum PlaybackMachineChecks {
    static let all: [CheckCase] = [
        CheckCase(parallel: "playbackMachineModelCheck") { try modelProperty() },
        CheckCase(parallel: "playbackMachineStalePausedSampleProperty") { try stalePausedSampleProperty() },
        CheckCase(parallel: "playbackMachineCapabilitiesProperty") { try capabilitiesProperty() },
        CheckCase(parallel: "playbackMachineFinalIntentProperty") { try finalIntentProperty() },
        CheckCase(parallel: "playbackMachineOutputSwitchProperty") { try outputSwitchSequenceProperty() },
        CheckCase(parallel: "playbackMachineMacTrackEndProperty") { try macNaturalEndProperty() },
        CheckCase(parallel: "playbackMachineStalledPlayingProperty") { try stalledPlayingProperty() },
        CheckCase(parallel: "playbackMachineNextArmTimingProperty") { try nextArmTimingProperty() },
        CheckCase(parallel: "playbackMachineOffsetStreamProperty") { try offsetStreamProperty() },
    ]

    // MARK: - Shared Helpers & Invariant Oracle

    private static let catalog: [Track] = (0..<6).map {
        Track(id: "pm-track-\($0)", title: "Track \($0)", artist: "Artist", duration: Double(120 + $0 * 30))
    }

    private static let macOutput = OutputDescriptor.mac
    private static let genericDLNA = OutputDescriptor(
        id: "generic-dlna", name: "Generic Receiver",
        capabilities: OutputCapabilities(standbyWake: false, nativeHandoff: true, relay: true, needsPolling: true, volume: true)
    )
    private static let denonDLNA = OutputDescriptor(
        id: "denon-avr", name: "Denon AVR",
        capabilities: OutputCapabilities(standbyWake: true, nativeHandoff: true, relay: true, needsPolling: true, volume: true)
    )

    private static let streamA = URL(string: "http://127.0.0.1:9100/a.flac")!
    private static let streamB = URL(string: "http://127.0.0.1:9100/b.flac")!
    private static let streamOther = URL(string: "http://127.0.0.1:9100/other.flac")!

    private struct StateDigest: Equatable {
        let output: OutputDescriptor
        let queueIDs: [UUID]
        let currentID: UUID?
        let isPlaying: Bool
        let isPreparingCast: Bool
        let isOutputBusy: Bool
        let isOutputCommandQuiet: Bool
        let isDeferring: Bool
        let position: Double
        let length: Double
        let activeToken: PlaybackToken?
        let hasTransportIntent: Bool
        let hasSeekIntent: Bool
        let sleepEntry: UUID?
        let phaseTag: Int

        init(_ state: PlaybackState) {
            output = state.output
            queueIDs = state.queue.entries.map(\.id)
            currentID = state.queue.currentID
            isPlaying = state.isPlaying
            isPreparingCast = state.isPreparingCast
            isOutputBusy = state.isOutputBusy
            isOutputCommandQuiet = state.isOutputCommandQuiet
            isDeferring = state.isDeferringPlaybackRequests
            position = state.position
            length = state.length
            activeToken = state.activeToken
            hasTransportIntent = state.expectedTransportState != nil
            hasSeekIntent = state.expectedSeekPosition != nil
            sleepEntry = state.sleepPause?.entry
            phaseTag = switch state.phase {
            case .idle: 0
            case .ready: 1
            case .switchingOutput: 2
            case .starting: 3
            case .active: 4
            }
        }
    }

    private static func assertInvariants(
        _ state: PlaybackState,
        effects: [PlaybackEffect],
        context: String
    ) throws {
        try InvariantChecks.assertQueueInvariants(state.queue, context: "\(context) [queue]")

        // 1. Playing implies current != nil.
        if state.isPlaying {
            try require(state.current != nil, "\(context): isPlaying without current entry.")
        }

        // 2. preparingCast implies outputBusy && !playing && relay output && current != nil.
        if state.isPreparingCast {
            try require(state.isOutputBusy && !state.isPlaying && state.capabilities.relay && state.current != nil,
                        "\(context): preparingCast invariant violated.")
        }

        // 3. outputCommandQuiet implies outputBusy.
        if state.isOutputCommandQuiet {
            try require(state.isOutputBusy, "\(context): outputCommandQuiet while not outputBusy.")
        }

        // 4. pendingPlaybackRequest implies deferringPlaybackRequests implies outputBusy && !preparingCast.
        if state.pendingPlaybackRequest != nil {
            try require(state.isDeferringPlaybackRequests, "\(context): pendingPlaybackRequest without deferring.")
        }
        if state.isDeferringPlaybackRequests {
            try require(state.isOutputBusy && !state.isPreparingCast,
                        "\(context): deferringPlaybackRequests requires outputBusy && !preparingCast.")
        }

        // 5. Non-polling outputs never carry polling-only intents; non-relay outputs never prepare cast or sleepPause.
        if !state.capabilities.needsPolling {
            try require(state.expectedTransportState == nil && state.expectedSeekPosition == nil,
                        "\(context): non-polling output has transport/seek intent.")
        }
        if !state.capabilities.relay {
            try require(!state.isPreparingCast && state.sleepPause == nil && !state.holdsWakeLock,
                        "\(context): non-relay output has relay-only state.")
        }

        // 6. Position and length are always finite and >= 0; empty current zeroes both and is not playing.
        try require(state.position.isFinite && state.position >= 0, "\(context): invalid position \(state.position).")
        try require(state.length.isFinite && state.length >= 0, "\(context): invalid length \(state.length).")
        if state.current == nil {
            try require(state.position == 0 && state.length == 0 && !state.isPlaying,
                        "\(context): current == nil must imply position=0, length=0, !playing.")
        }

        // 7. Phase entry always agrees with queue.current.
        switch state.phase {
        case .idle:
            try require(state.queue.current == nil, "\(context): .idle must have queue.current == nil.")
        case .ready(let r):
            try require(state.queue.currentID == r.entry.id, "\(context): .ready entry disagrees with queue.currentID.")
        case .switchingOutput(let s):
            if let resume = s.resume {
                try require(state.queue.currentID == resume.entry.id, "\(context): .switchingOutput resume disagrees with queue.")
            } else {
                try require(state.queue.current == nil, "\(context): .switchingOutput(resume: nil) must have empty current.")
            }
        case .starting(let s):
            try require(state.queue.currentID == s.entry.id, "\(context): .starting entry disagrees with queue.currentID.")
            try require(state.capabilities.relay, "\(context): .starting entered for non-relay output.")
            try require(s.waking == state.capabilities.standbyWake, "\(context): waking flag disagrees with standbyWake capability.")
        case .active(let a):
            try require(state.queue.currentID == a.entry.id, "\(context): .active entry disagrees with queue.currentID.")
            if !state.capabilities.needsPolling {
                try require(a.polling == nil, "\(context): non-polling output must not have PollingState.")
            }
            if !state.capabilities.nativeHandoff {
                try require(!a.transport.isHandingOff, "\(context): non-nativeHandoff output must not enter .handingOff.")
            }
        }

        // 8. Never two outputs active & all targeted effects must reference only the current output token.
        var sawLocalControl = false
        var sawRemoteControl = false
        let currentToken = state.activeToken
        for effect in effects {
            switch effect {
            case .startOutput(let token, _, _, _, _):
                try require(token == currentToken, "\(context): startOutput targeted stale token \(token) != \(String(describing: currentToken)).")
                if state.capabilities.relay { sawRemoteControl = true } else { sawLocalControl = true }
            case .awaitOutputStop(let token, _):
                try require(token == currentToken, "\(context): awaitOutputStop targeted stale token.")
            case .sendOutputCommand(let token, _, _):
                try require(token == currentToken, "\(context): sendOutputCommand targeted stale token.")
                try require(state.capabilities.needsPolling, "\(context): sendOutputCommand on non-polling output.")
                sawRemoteControl = true
            case .pauseLocal, .resumeLocal:
                try require(state.output == .mac && !state.capabilities.relay,
                            "\(context): local transport effect \(effect) emitted while output is \(state.output.id).")
                sawLocalControl = true
            case .seekLocal(let token, _, _), .bindLocalToken(let token):
                try require(state.output == .mac && !state.capabilities.relay,
                            "\(context): local effect \(effect) emitted while output is \(state.output.id).")
                try require(token == currentToken, "\(context): local effect targeted stale token.")
                try require(!state.capabilities.needsPolling, "\(context): local effect on polling output.")
                sawLocalControl = true
            case .pollOutput(let token), .checkTransferFault(let token), .syncNextIfNeeded(let token):
                try require(token == currentToken, "\(context): polling effect targeted stale token.")
                try require(state.capabilities.needsPolling, "\(context): polling effect on non-polling output.")
                sawRemoteControl = true
            case .syncNextOnOutput(let token, _):
                try require(token == currentToken, "\(context): syncNextOnOutput targeted stale token.")
                try require(state.capabilities.nativeHandoff, "\(context): syncNextOnOutput without nativeHandoff.")
                sawRemoteControl = true
            case .adoptRelayHandoff:
                try require(state.capabilities.nativeHandoff, "\(context): adoptRelayHandoff without nativeHandoff.")
                sawRemoteControl = true
            case .scheduleTimer(.poll(let token), _):
                try require(token == currentToken, "\(context): scheduleTimer targeted stale token.")
                try require(state.capabilities.needsPolling, "\(context): poll timer on non-polling output.")
            case .scheduleSleepResume(let token):
                try require(token == currentToken, "\(context): scheduleSleepResume targeted stale token.")
                try require(state.capabilities.relay, "\(context): sleepResume on non-relay output.")
            case .prewakeReceiver:
                try require(state.capabilities.standbyWake, "\(context): prewakeReceiver without standbyWake.")
            default:
                break
            }
        }
        try require(!(sawLocalControl && sawRemoteControl),
                    "\(context): single step emitted both local and remote active output effects.")
    }

    // MARK: - 1. Model-Based Randomized Event-Sequence Property

    private enum ModelAction: Sendable, CustomStringConvertible {
        case playCatalog(startIndex: Int, count: Int)
        case toggle(relayNeedsRestart: Bool)
        case seek(Double)
        case next
        case previous
        case selectQueued(Int)
        case enqueue(Int, next: Bool)
        case clearUpcoming
        case cycleRepeat
        case toggleShuffle
        case selectOutput(Int, hasPendingCleanup: Bool, playedOnPrevious: Bool)
        case cancelStart
        case clearRemotePlayback
        case startResult(stale: Bool, succeeded: Bool, resumed: Bool)
        case commandResult(staleToken: Bool, staleCmd: Bool, succeeded: Bool)
        case outputStopCompleted(stale: Bool)
        case sample(staleToken: Bool, stateIdx: Int, streamIdx: Int, position: Double, sampleAgeMs: Int, hasQueueUpdate: Bool)
        case pollFailed(stale: Bool)
        case transferFailed(stale: Bool)
        case localTick(stale: Bool, position: Double)
        case localControl(stale: Bool, playing: Bool)
        case localFailed(stale: Bool)
        case trackEnded(stale: Bool)
        case pollTimer(stale: Bool)
        case systemSleep(stale: Bool)
        case systemWake(displayAwake: Bool)
        case sleepResume(stale: Bool)
        case advanceTimeMs(Int)
        case repeatLastAdapterEvent

        var description: String {
            switch self {
            case .playCatalog(let s, let c): "playCatalog(start:\(s), n:\(c))"
            case .toggle(let r): "toggle(restart:\(r))"
            case .seek(let t): "seek(\(Int(t)))"
            case .next: "next"
            case .previous: "prev"
            case .selectQueued(let i): "selectQueued(\(i))"
            case .enqueue(let i, let n): "enqueue(\(i), next:\(n))"
            case .clearUpcoming: "clearUpcoming"
            case .cycleRepeat: "cycleRepeat"
            case .toggleShuffle: "toggleShuffle"
            case .selectOutput(let o, let c, let p): "selectOutput(\(o), clean:\(c), played:\(p))"
            case .cancelStart: "cancelStart"
            case .clearRemotePlayback: "clearRemote"
            case .startResult(let st, let ok, let res): "startResult(stale:\(st), ok:\(ok), res:\(res))"
            case .commandResult(let st, let sc, let ok): "cmdResult(staleT:\(st), staleC:\(sc), ok:\(ok))"
            case .outputStopCompleted(let st): "stopDone(stale:\(st))"
            case .sample(let st, let si, let uri, let pos, let age, let q):
                "sample(stale:\(st), st:\(si), uri:\(uri), pos:\(Int(pos)), age:\(age)ms, q:\(q))"
            case .pollFailed(let st): "pollFail(stale:\(st))"
            case .transferFailed(let st): "transferFail(stale:\(st))"
            case .localTick(let st, let pos): "localTick(stale:\(st), pos:\(Int(pos)))"
            case .localControl(let st, let p): "localCtrl(stale:\(st), playing:\(p))"
            case .localFailed(let st): "localFail(stale:\(st))"
            case .trackEnded(let st): "ended(stale:\(st))"
            case .pollTimer(let st): "pollTimer(stale:\(st))"
            case .systemSleep(let st): "sleep(stale:\(st))"
            case .systemWake(let d): "wake(display:\(d))"
            case .sleepResume(let st): "sleepResume(stale:\(st))"
            case .advanceTimeMs(let ms): "advance(\(ms)ms)"
            case .repeatLastAdapterEvent: "dupAdapterEvent"
            }
        }
    }

    static func modelProperty() throws {
        let actionGen: Gen<ModelAction> = Gen.frequency([
            (8, Gen.zip(Gen.int(in: 0...4), Gen.int(in: 1...5)).map { .playCatalog(startIndex: $0, count: $1) }),
            (8, Gen.bool(trueProbability: 0.2).map { .toggle(relayNeedsRestart: $0) }),
            (6, Gen.double(in: -5...220).map { .seek($0) }),
            (7, Gen.constant(.next)),
            (4, Gen.constant(.previous)),
            (4, Gen.int(in: 0...5).map { .selectQueued($0) }),
            (3, Gen.zip(Gen.int(in: 0...5), Gen.bool()).map { .enqueue($0, next: $1) }),
            (2, Gen.constant(.clearUpcoming)),
            (3, Gen.constant(.cycleRepeat)),
            (2, Gen.constant(.toggleShuffle)),
            (6, Gen.zip(Gen.int(in: 0...2), Gen.bool(), Gen.bool()).map { .selectOutput($0, hasPendingCleanup: $1, playedOnPrevious: $2) }),
            (3, Gen.constant(.cancelStart)),
            (2, Gen.constant(.clearRemotePlayback)),
            (8, Gen.zip(Gen.bool(trueProbability: 0.35), Gen.bool(trueProbability: 0.75), Gen.bool(trueProbability: 0.85))
                .map { .startResult(stale: $0, succeeded: $1, resumed: $2) }),
            (8, Gen.zip(Gen.bool(trueProbability: 0.3), Gen.bool(trueProbability: 0.3), Gen.bool(trueProbability: 0.75))
                .map { .commandResult(staleToken: $0, staleCmd: $1, succeeded: $2) }),
            (5, Gen.bool(trueProbability: 0.35).map { .outputStopCompleted(stale: $0) }),
            (10, Gen.zip(
                Gen.zip(Gen.bool(trueProbability: 0.3), Gen.int(in: 0...4)),
                Gen.zip(Gen.int(in: 0...2), Gen.double(in: 0...200)),
                Gen.zip(Gen.int(in: -4000...500), Gen.bool(trueProbability: 0.3))
            ).map { a, b, c in
                .sample(staleToken: a.0, stateIdx: a.1, streamIdx: b.0, position: b.1, sampleAgeMs: c.0, hasQueueUpdate: c.1)
            }),
            (3, Gen.bool(trueProbability: 0.35).map { .pollFailed(stale: $0) }),
            (3, Gen.bool(trueProbability: 0.35).map { .transferFailed(stale: $0) }),
            (4, Gen.zip(Gen.bool(trueProbability: 0.35), Gen.double(in: -2...180)).map { .localTick(stale: $0, position: $1) }),
            (3, Gen.zip(Gen.bool(trueProbability: 0.35), Gen.bool()).map { .localControl(stale: $0, playing: $1) }),
            (2, Gen.bool(trueProbability: 0.35).map { .localFailed(stale: $0) }),
            (4, Gen.bool(trueProbability: 0.35).map { .trackEnded(stale: $0) }),
            (5, Gen.bool(trueProbability: 0.35).map { .pollTimer(stale: $0) }),
            (4, Gen.bool(trueProbability: 0.35).map { .systemSleep(stale: $0) }),
            (4, Gen.bool().map { .systemWake(displayAwake: $0) }),
            (4, Gen.bool(trueProbability: 0.35).map { .sleepResume(stale: $0) }),
            (6, Gen.element(of: [250, 1000, 1500, 3000, 5000, 310_000]).map { .advanceTimeMs($0) }),
            (4, Gen.constant(.repeatLastAdapterEvent)),
        ])

        let seqGen = Gen.actions(of: actionGen, count: 10...35)
        let outputs = [macOutput, genericDLNA, denonDLNA]
        let sampleStates = ["PLAYING", "PAUSED_PLAYBACK", "STOPPED", "TRANSITIONING", "NO_MEDIA_PRESENT"]

        try forAll("playbackMachineModelCheck", iterations: 400, seqGen) { actions in
            var state = PlaybackState()
            var now = ContinuousClock.now
            var lastAdapterEvent: PlaybackEvent?
            let staleToken = PlaybackToken(rawValue: 999_999)

            func pickToken(stale: Bool) -> PlaybackToken {
                if stale { return staleToken }
                return state.activeToken ?? PlaybackToken(rawValue: 888_888)
            }

            for (step, action) in actions.enumerated() {
                let ctx = "step \(step) (\(action))"
                var isGuaranteedStale = false
                var event: PlaybackEvent?

                switch action {
                case .playCatalog(let start, let count):
                    let batch = Array(catalog.prefix(count))
                    event = .request(.catalog(batch, index: start % batch.count, openQueue: false))
                case .toggle(let restart):
                    event = .toggle(relayNeedsRestart: restart)
                case .seek(let seconds):
                    event = .seek(seconds)
                case .next:
                    event = .next
                case .previous:
                    event = .previous
                case .selectQueued(let idx):
                    if !state.queue.entries.isEmpty {
                        event = .request(.queued(state.queue.entries[idx % state.queue.entries.count].id))
                    }
                case .enqueue(let idx, let next):
                    event = .enqueue([catalog[idx % catalog.count]], next: next)
                case .clearUpcoming:
                    event = .clearUpcoming
                case .cycleRepeat:
                    event = .cycleRepeat
                case .toggleShuffle:
                    event = .toggleShuffle
                case .selectOutput(let idx, let cleanup, let played):
                    event = .selectOutput(outputs[idx % outputs.count], prewake: true,
                                          hasPendingCleanup: cleanup, playedOnPrevious: played)
                case .cancelStart:
                    event = .cancelStart
                case .clearRemotePlayback:
                    event = .clearRemotePlayback
                case .startResult(let stale, let ok, let resumed):
                    let token = pickToken(stale: stale)
                    isGuaranteedStale = stale
                    let sample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                    position: 1, duration: 150, sampledAt: now)
                    let ev: PlaybackEvent = ok
                        ? .startConfirmed(token: token, stream: streamA, sample: sample, resumed: resumed)
                        : .startFailed(token: token, message: "Start failed")
                    lastAdapterEvent = ev
                    event = ev
                case .commandResult(let staleTok, let staleCmd, let ok):
                    let token = pickToken(stale: staleTok)
                    let cmdTok: PlaybackToken
                    if !staleCmd, case .active(let s) = state.phase, let pending = s.pendingCommand {
                        cmdTok = pending.token
                    } else {
                        cmdTok = PlaybackToken(rawValue: 777_777)
                        isGuaranteedStale = true
                    }
                    if staleTok { isGuaranteedStale = true }
                    let ev: PlaybackEvent = ok
                        ? .commandSucceeded(token: token, commandToken: cmdTok)
                        : .commandFailed(token: token, commandToken: cmdTok, message: "Command failed")
                    lastAdapterEvent = ev
                    event = ev
                case .outputStopCompleted(let stale):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.outputStopCompleted(token: pickToken(stale: stale))
                    lastAdapterEvent = ev
                    event = ev
                case .sample(let stale, let stIdx, let uriIdx, let pos, let ageMs, let qUpdate):
                    isGuaranteedStale = stale
                    let currentStream: URL = {
                        if case .active(let s) = state.phase, let p = s.polling { return p.stream }
                        return streamA
                    }()
                    let armedStream = currentStream == streamA ? streamB : streamA
                    let armedEntry = state.nextEntry(automatic: true)
                    let uri: URL = switch uriIdx {
                    case 0: currentStream
                    case 1: armedStream
                    default: streamOther
                    }
                    let sampleTime = now.advanced(by: .milliseconds(ageMs))
                    let sample = DLNAPlaybackSample(
                        state: sampleStates[stIdx % sampleStates.count],
                        trackURI: uri.absoluteString, position: pos, duration: 150, sampledAt: sampleTime
                    )
                    let ev = PlaybackEvent.outputSampled(
                        token: pickToken(stale: stale), sample: sample,
                        armedEntry: armedEntry, armedStream: armedEntry == nil ? nil : armedStream,
                        hasQueueUpdate: qUpdate
                    )
                    lastAdapterEvent = ev
                    event = ev
                case .pollFailed(let stale):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.outputPollFailed(token: pickToken(stale: stale))
                    lastAdapterEvent = ev
                    event = ev
                case .transferFailed(let stale):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.outputTransferFailed(token: pickToken(stale: stale))
                    lastAdapterEvent = ev
                    event = ev
                case .localTick(let stale, let pos):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.localTimeObserved(token: pickToken(stale: stale), position: pos, duration: 150)
                    lastAdapterEvent = ev
                    event = ev
                case .localControl(let stale, let playing):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.localTimeControlChanged(token: pickToken(stale: stale), isPlaying: playing, isActivelyPlaying: playing)
                    lastAdapterEvent = ev
                    event = ev
                case .localFailed(let stale):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.localItemFailed(token: pickToken(stale: stale))
                    lastAdapterEvent = ev
                    event = ev
                case .trackEnded(let stale):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.trackEnded(token: pickToken(stale: stale))
                    lastAdapterEvent = ev
                    event = ev
                case .pollTimer(let stale):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.timerFired(.poll(pickToken(stale: stale)))
                    lastAdapterEvent = ev
                    event = ev
                case .systemSleep(let stale):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.systemSlept(token: pickToken(stale: stale))
                    lastAdapterEvent = ev
                    event = ev
                case .systemWake(let displayAwake):
                    let ev = PlaybackEvent.systemWoke(displayAwake: displayAwake)
                    lastAdapterEvent = ev
                    event = ev
                case .sleepResume(let stale):
                    isGuaranteedStale = stale
                    let ev = PlaybackEvent.sleepResumeReady(token: pickToken(stale: stale))
                    lastAdapterEvent = ev
                    event = ev
                case .advanceTimeMs(let ms):
                    now = now.advanced(by: .milliseconds(ms))
                case .repeatLastAdapterEvent:
                    event = lastAdapterEvent
                }

                guard let event else { continue }
                let before = StateDigest(state)
                let effects = reduce(&state, event, now: now)
                let after = StateDigest(state)
                if isGuaranteedStale {
                    try require(before == after && effects.isEmpty,
                                "\(ctx): stale adapter event mutated state or emitted effects (\(effects)).")
                }
                try assertInvariants(state, effects: effects, context: ctx)
            }
        }
    }

    // MARK: - 2. Stale PAUSED_PLAYBACK Poll Fix Property (Wave 1.1 Bug)

    private struct StalePausedCase: Sendable, CustomStringConvertible {
        let pauseHoldMs: Int
        let sampleAgeBeforeIntentMs: Int
        let deliveryDelayMs: Int
        let hasArmedNext: Bool
        let staleIsStopped: Bool

        var description: String {
            "pauseHold=\(pauseHoldMs)ms, ageBeforeIntent=\(sampleAgeBeforeIntentMs)ms, deliveryDelay=\(deliveryDelayMs)ms, armed=\(hasArmedNext), stopped=\(staleIsStopped)"
        }
    }

    static func stalePausedSampleProperty() throws {
        let gen = Gen.zip(
            Gen.int(in: 0...10_000),
            Gen.int(in: 1...5_000),
            Gen.int(in: 0...6_000), // includes both inside (<3000ms) and past (>=3000ms!) the 3s settling window
            Gen.bool(),
            Gen.bool(trueProbability: 0.25)
        ).map {
            StalePausedCase(pauseHoldMs: $0, sampleAgeBeforeIntentMs: $1, deliveryDelayMs: $2,
                            hasArmedNext: $3, staleIsStopped: $4)
        }

        try forAll("playbackMachineStalePausedSampleProperty", iterations: 400, gen) { c in
            var state = PlaybackState()
            var now = ContinuousClock.now
            _ = reduce(&state, .selectOutput(genericDLNA, prewake: false, hasPendingCleanup: false, playedOnPrevious: false), now: now)
            _ = reduce(&state, .request(.catalog([catalog[0], catalog[1]], index: 0, openQueue: false)), now: now)
            guard let startToken = state.activeToken else { throw CheckFailure("Expected starting token.") }
            let initialSample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                   position: 10, duration: 150, sampledAt: now)
            _ = reduce(&state, .startConfirmed(token: startToken, stream: streamA, sample: initialSample, resumed: true), now: now)

            // Pause cleanly and let Pause settle.
            _ = reduce(&state, .toggle(), now: now)
            guard case .active(let pausedSession) = state.phase, let pauseCmd = pausedSession.pendingCommand else {
                throw CheckFailure("Expected in-flight Pause command.")
            }
            _ = reduce(&state, .commandSucceeded(token: startToken, commandToken: pauseCmd.token), now: now)
            now = now.advanced(by: .seconds(1))
            let pausedConfirm = DLNAPlaybackSample(state: "PAUSED_PLAYBACK", trackURI: streamA.absoluteString,
                                                   position: 10, duration: 150, sampledAt: now)
            let pausedEffects = reduce(&state, .outputSampled(
                token: startToken, sample: pausedConfirm,
                armedEntry: c.hasArmedNext ? state.queue.entries[1] : nil,
                armedStream: c.hasArmedNext ? streamB : nil,
                hasQueueUpdate: false
            ), now: now)
            try require(!state.isPlaying && state.expectedTransportState == nil, "Expected settled paused state.")
            let expectedIdlePoll: Duration = c.hasArmedNext ? .seconds(1) : .seconds(3)
            let scheduledPausedPoll = pausedEffects.contains { effect in
                if case .scheduleTimer(.poll(startToken), after: expectedIdlePoll) = effect { return true }
                return false
            }
            try require(scheduledPausedPoll, "Expected paused poll cadence of \(expectedIdlePoll).")

            // User sits paused, then presses Play!
            now = now.advanced(by: .milliseconds(c.pauseHoldMs))
            let intentAt = now
            let playEffects = reduce(&state, .toggle(), now: now)
            try require(state.isPlaying, "Pressing Play must optimistically set isPlaying = true.")
            // Pressing Play MUST reschedule the poll timer to 1s (cancelling any 3s paused sleep).
            let rescheduledTo1s = playEffects.contains { effect in
                if case .scheduleTimer(.poll(startToken), after: .seconds(1)) = effect { return true }
                return false
            }
            try require(rescheduledTo1s, "Pressing Play from pause must reschedule poll timer to 1s.")

            guard case .active(let playingSession) = state.phase, let playCmd = playingSession.pendingCommand else {
                throw CheckFailure("Expected in-flight Play command.")
            }
            _ = reduce(&state, .commandSucceeded(token: startToken, commandToken: playCmd.token), now: now)

            // Deliver a stale PAUSED_PLAYBACK (or STOPPED) sample captured BEFORE the user's Play intent,
            // even after the 3s settling deadline has elapsed!
            now = now.advanced(by: .milliseconds(c.deliveryDelayMs))
            let staleSampledAt = intentAt.advanced(by: .milliseconds(-c.sampleAgeBeforeIntentMs))
            let staleSample = DLNAPlaybackSample(
                state: c.staleIsStopped ? "STOPPED" : "PAUSED_PLAYBACK",
                trackURI: streamA.absoluteString, position: 10, duration: 150, sampledAt: staleSampledAt
            )
            let staleEffects = reduce(&state, .outputSampled(
                token: startToken, sample: staleSample,
                armedEntry: c.hasArmedNext ? state.queue.entries[1] : nil,
                armedStream: c.hasArmedNext ? streamB : nil,
                hasQueueUpdate: false
            ), now: now)

            try require(state.isPlaying, "Stale sample older than Play intent must never flip isPlaying to false.")
            let emittedSpuriousDropout = staleEffects.contains { effect in
                if case .captureDropout = effect { return true }
                return false
            }
            try require(!emittedSpuriousDropout, "Stale sample older than Play intent must never record a spurious dropout.")
            try require(state.expectedTransportState?.playing == true,
                        "Stale sample older than Play intent must not clear expectedTransportState.")

            // Verify a genuine PAUSED_PLAYBACK sampled AFTER intent AND after the 3s window IS still caught!
            let afterWindow = intentAt.advanced(by: .seconds(4))
            if now < afterWindow { now = afterWindow }
            let genuinePause = DLNAPlaybackSample(state: "PAUSED_PLAYBACK", trackURI: streamA.absoluteString,
                                                  position: 10, duration: 150, sampledAt: now)
            let genuineEffects = reduce(&state, .outputSampled(
                token: startToken, sample: genuinePause,
                armedEntry: nil, armedStream: nil, hasQueueUpdate: false
            ), now: now)
            try require(!state.isPlaying, "A fresh PAUSED_PLAYBACK after the settling window must update isPlaying to false.")
            let recordedPauseDropout = genuineEffects.contains { effect in
                if case .captureDropout(.receiverPaused) = effect { return true }
                return false
            }
            try require(recordedPauseDropout, "A genuine receiver pause must still capture a .receiverPaused dropout.")
        }
    }

    // MARK: - 3. Capability-Gating Property

    static func capabilitiesProperty() throws {
        let capGen = Gen.zip(Gen.bool(), Gen.bool(), Gen.bool(), Gen.bool(), Gen.bool()).map {
            OutputCapabilities(standbyWake: $0, nativeHandoff: $1, relay: $2, needsPolling: $3, volume: $4)
        }
        try forAll("playbackMachineCapabilitiesProperty", iterations: 200, capGen) { caps in
            let output = OutputDescriptor(id: "cap-\(caps.hashValue)", name: "Cap Output", capabilities: caps)
            var state = PlaybackState()
            var now = ContinuousClock.now

            let selEffects = reduce(&state, .selectOutput(output, prewake: true, hasPendingCleanup: false, playedOnPrevious: false), now: now)
            let prewoke = selEffects.contains { if case .prewakeReceiver = $0 { return true }; return false }
            try require(prewoke == caps.standbyWake, "prewakeReceiver must match capabilities.standbyWake.")

            _ = reduce(&state, .request(.catalog([catalog[0], catalog[1]], index: 0, openQueue: false)), now: now)
            try require(state.isPreparingCast == caps.relay, "isPreparingCast must match capabilities.relay on start.")
            if case .starting(let s) = state.phase {
                try require(s.waking == caps.standbyWake, "starting.waking must match capabilities.standbyWake.")
                let confirmedSample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                         position: 1, duration: 150, sampledAt: now)
                let startEffects = reduce(&state, .startConfirmed(token: s.token, stream: streamA, sample: confirmedSample, resumed: true), now: now)
                let polled = startEffects.contains { if case .scheduleTimer(.poll, _) = $0 { return true }; return false }
                try require(polled == caps.needsPolling, "Poll timer scheduling must match capabilities.needsPolling.")
            }

            if let token = state.activeToken {
                let sleepEffects = reduce(&state, .systemSlept(token: token), now: now)
                try require((state.sleepPause != nil) == caps.relay, "sleepPause must only be entered when capabilities.relay is true.")
                if caps.relay {
                    now = now.advanced(by: .seconds(10))
                    let wakeEffects = reduce(&state, .systemWoke(displayAwake: true), now: now)
                    try require(wakeEffects.contains { if case .scheduleSleepResume = $0 { return true }; return false },
                                "Relay output must schedule sleep resume on short display wake.")
                } else {
                    try require(sleepEffects.isEmpty, "Non-relay output must ignore systemSlept.")
                }
            }
            try assertInvariants(state, effects: [], context: "capabilities \(caps)")
        }
    }

    // MARK: - 4. Final State Reflects User's Last Intent Property

    private enum IntentStep: Sendable, CustomStringConvertible {
        case playTrack(Int)
        case next
        case toggle
        case seek(Int)
        case switchOutput(Int)
        case staleNoise

        var description: String {
            switch self {
            case .playTrack(let i): "play(\(i))"
            case .next: "next"
            case .toggle: "toggle"
            case .seek(let s): "seek(\(s))"
            case .switchOutput(let o): "output(\(o))"
            case .staleNoise: "staleNoise"
            }
        }
    }

    static func finalIntentProperty() throws {
        let stepGen: Gen<IntentStep> = Gen.oneOf([
            Gen.int(in: 0...4).map { .playTrack($0) },
            Gen.constant(.next),
            Gen.constant(.toggle),
            Gen.int(in: 5...90).map { .seek($0) },
            Gen.int(in: 0...2).map { .switchOutput($0) },
            Gen.constant(.staleNoise),
        ])
        let outputs = [macOutput, genericDLNA, denonDLNA]

        try forAll("playbackMachineFinalIntentProperty", iterations: 300, Gen.actions(of: stepGen, count: 3...20)) { steps in
            var state = PlaybackState()
            var now = ContinuousClock.now
            let staleTok = PlaybackToken(rawValue: 555_555)

            // Seed a 5-track catalog on Mac first.
            _ = reduce(&state, .request(.catalog(Array(catalog.prefix(5)), index: 0, openQueue: false)), now: now)

            func settleCurrent() {
                for _ in 0..<4 {
                    switch state.phase {
                    case .switchingOutput(let sw):
                        _ = reduce(&state, .outputStopCompleted(token: sw.token), now: now)
                    case .starting(let st):
                        let sample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                        position: max(1, st.resumeAt), duration: st.length, sampledAt: now)
                        _ = reduce(&state, .startConfirmed(token: st.token, stream: streamA, sample: sample, resumed: true), now: now)
                    case .active(let act):
                        if let cmd = act.pendingCommand {
                            _ = reduce(&state, .commandSucceeded(token: act.token, commandToken: cmd.token), now: now)
                        } else if let seekTok = act.localSeekToken {
                            _ = reduce(&state, .localSeekCompleted(token: act.token, seekToken: seekTok, position: act.position), now: now)
                        } else {
                            return
                        }
                    case .idle, .ready:
                        return
                    }
                }
            }

            var lastIntendedOutput = state.output
            var lastIntendedTrackID: String? = state.current?.id
            var lastIntendedPlaying: Bool? = state.isPlaying
            var lastIntendedSeek: Double?

            for step in steps {
                now = now.advanced(by: .milliseconds(200))
                switch step {
                case .playTrack(let i):
                    settleCurrent()
                    let target = catalog[i]
                    _ = reduce(&state, .request(.catalog(Array(catalog.prefix(5)), index: i, openQueue: false)), now: now)
                    lastIntendedTrackID = target.id
                    lastIntendedPlaying = true
                    lastIntendedSeek = nil
                case .next:
                    if state.canAdvance() {
                        let expectedNext = state.nextEntry(automatic: false, skipping: state.pendingSkipCount)
                        _ = reduce(&state, .next, now: now)
                        if let expectedNext {
                            lastIntendedTrackID = expectedNext.track.id
                            lastIntendedPlaying = true
                            lastIntendedSeek = nil
                        }
                    }
                case .toggle:
                    settleCurrent()
                    let wasPlaying = state.isPlaying || state.isPreparingCast
                    _ = reduce(&state, .toggle(), now: now)
                    lastIntendedPlaying = !wasPlaying
                case .seek(let sec):
                    settleCurrent()
                    if state.current != nil && state.length > 0 {
                        _ = reduce(&state, .seek(Double(sec)), now: now)
                        lastIntendedSeek = min(Double(sec), state.length)
                    }
                case .switchOutput(let o):
                    settleCurrent()
                    let dest = outputs[o]
                    let playedPrev = state.capabilities.relay && state.activeToken != nil && !state.isPreparingCast
                    _ = reduce(&state, .selectOutput(dest, prewake: true, hasPendingCleanup: false, playedOnPrevious: playedPrev), now: now)
                    lastIntendedOutput = dest
                case .staleNoise:
                    // Inject stale completions that must NEVER alter the user's intent.
                    let staleSample = DLNAPlaybackSample(state: "PAUSED_PLAYBACK", trackURI: streamA.absoluteString,
                                                         position: 0, duration: 150, sampledAt: now.advanced(by: .seconds(-60)))
                    _ = reduce(&state, .startFailed(token: staleTok, message: "stale"), now: now)
                    _ = reduce(&state, .commandFailed(token: staleTok, commandToken: staleTok, message: "stale"), now: now)
                    _ = reduce(&state, .outputSampled(token: staleTok, sample: staleSample, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
                    _ = reduce(&state, .trackEnded(token: staleTok), now: now)
                }
            }

            settleCurrent()
            try assertInvariants(state, effects: [], context: "final settled")
            try require(state.output == lastIntendedOutput,
                        "Final output \(state.output.id) != last intended \(lastIntendedOutput.id).")
            if let lastIntendedTrackID {
                try require(state.current?.id == lastIntendedTrackID,
                            "Final track \(state.current?.id ?? "nil") != last intended \(lastIntendedTrackID).")
            }
            if let lastIntendedPlaying {
                try require(state.isPlaying == lastIntendedPlaying,
                            "Final isPlaying=\(state.isPlaying) != last intended \(lastIntendedPlaying).")
            }
            if let lastIntendedSeek {
                try require(abs(state.position - lastIntendedSeek) <= 1.0,
                            "Final position \(state.position) diverged from last intended seek \(lastIntendedSeek).")
            }
        }
    }

    // MARK: - 5. Arbitrary Output-Switch Sequence Property (Bugs 1 & 2)

    private struct SwitchStep: Sendable, CustomStringConvertible {
        let outputIndex: Int
        let settleBeforeSwitch: Bool
        let hasPendingCleanup: Bool
        let toggleBeforeSwitch: Bool

        var description: String {
            "switch(out:\(outputIndex), settle:\(settleBeforeSwitch), cleanup:\(hasPendingCleanup), toggle:\(toggleBeforeSwitch))"
        }
    }

    static func outputSwitchSequenceProperty() throws {
        // 0 = Mac, 1 = Mac (via AirPlay, same .mac descriptor), 2 = Generic DLNA, 3 = Denon DLNA
        let outputs = [macOutput, macOutput, genericDLNA, denonDLNA]
        let stepGen: Gen<SwitchStep> = Gen.zip(
            Gen.int(in: 0...(outputs.count - 1)),
            Gen.bool(),
            Gen.bool(trueProbability: 0.35),
            Gen.bool(trueProbability: 0.25)
        ).map { SwitchStep(outputIndex: $0, settleBeforeSwitch: $1, hasPendingCleanup: $2, toggleBeforeSwitch: $3) }

        let scenarioGen = Gen.zip(Gen.bool(), Gen.actions(of: stepGen, count: 2...12))

        try forAll("playbackMachineOutputSwitchProperty", iterations: 300, scenarioGen) { startPlaying, steps in
            var state = PlaybackState()
            var now = ContinuousClock.now
            _ = reduce(&state, .request(.catalog(Array(catalog.prefix(3)), index: 0, openQueue: false)), now: now)
            if !startPlaying {
                _ = reduce(&state, .toggle(), now: now)
            }

            func settleAll() {
                for _ in 0..<6 {
                    switch state.phase {
                    case .switchingOutput(let sw):
                        _ = reduce(&state, .outputStopCompleted(token: sw.token), now: now)
                    case .starting(let st):
                        let sample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                        position: max(1, st.resumeAt), duration: st.length, sampledAt: now)
                        _ = reduce(&state, .startConfirmed(token: st.token, stream: streamA, sample: sample, resumed: true), now: now)
                    case .active(let act):
                        if let cmd = act.pendingCommand {
                            _ = reduce(&state, .commandSucceeded(token: act.token, commandToken: cmd.token), now: now)
                        } else if let seekTok = act.localSeekToken {
                            _ = reduce(&state, .localSeekCompleted(token: act.token, seekToken: seekTok, position: act.position), now: now)
                        } else {
                            return
                        }
                    case .idle, .ready:
                        return
                    }
                }
            }

            var intendedPlaying = startPlaying
            var lastSelected = state.output

            for (i, step) in steps.enumerated() {
                now = now.advanced(by: .milliseconds(250))
                if step.settleBeforeSwitch {
                    settleAll()
                } else {
                    // Always finish .switchingOutput (canSelectOutput is false while awaiting previous stop),
                    // but intentionally allow switching while .starting (isPreparingCast == true)!
                    if case .switchingOutput(let sw) = state.phase {
                        _ = reduce(&state, .outputStopCompleted(token: sw.token), now: now)
                    }
                    if case .active(let act) = state.phase, let cmd = act.pendingCommand {
                        _ = reduce(&state, .commandSucceeded(token: act.token, commandToken: cmd.token), now: now)
                    }
                }
                if step.toggleBeforeSwitch {
                    settleAll()
                    let wasPausable = state.isPausable
                    _ = reduce(&state, .toggle(), now: now)
                    intendedPlaying = !wasPausable
                    if case .active(let act) = state.phase, let cmd = act.pendingCommand {
                        _ = reduce(&state, .commandSucceeded(token: act.token, commandToken: cmd.token), now: now)
                    }
                }

                let dest = outputs[step.outputIndex]
                let playedPrev = state.capabilities.relay && state.activeToken != nil && !state.isPreparingCast
                let cleanup = step.hasPendingCleanup || state.isPreparingCast
                let effects = reduce(&state, .selectOutput(dest, prewake: true, hasPendingCleanup: cleanup, playedOnPrevious: playedPrev), now: now)
                lastSelected = dest
                try assertInvariants(state, effects: effects, context: "switch step \(i) \(step)")

                // Verify switching from Mac to DLNA always stops local output.
                if dest.capabilities.relay && effects.contains(where: { if case .startOutput = $0 { return true }; return false }) {
                    try require(effects.contains(where: { if case .stopOutput = $0 { return true }; return false }),
                                "Switching to DLNA must stop local output before starting DLNA.")
                }
            }

            settleAll()
            try assertInvariants(state, effects: [], context: "outputSwitchSequence final")
            try require(state.output == lastSelected,
                        "Final output \(state.output.id) != last selected \(lastSelected.id).")
            try require(state.isPlaying == intendedPlaying,
                        "Final isPlaying=\(state.isPlaying) != intended \(intendedPlaying) on output \(state.output.id).")
        }
    }

    // MARK: - 6. Natural Track End on Mac Emits No Seek/Restart/Duplicate-Start (Bug 8)

    static func macNaturalEndProperty() throws {
        var state = PlaybackState()
        let now = ContinuousClock.now
        let tracks = Array(catalog.prefix(3))
        _ = reduce(&state, .request(.catalog(tracks, index: 0, openQueue: false)), now: now)
        guard let tok1 = state.activeToken, let second = state.queue.entries.dropFirst().first else {
            throw CheckFailure("Failed to start track 1 on Mac.")
        }

        // Gapless adoption of track 2 must not emit seekLocal, startOutput, pauseLocal, or resumeLocal.
        let adoptEffects = reduce(&state, .localTrackAdopted(token: tok1, entry: second, position: 0, isPlaying: true), now: now)
        try assertInvariants(state, effects: adoptEffects, context: "mac gapless adopt")
        for effect in adoptEffects {
            switch effect {
            case .startOutput, .seekLocal, .pauseLocal, .resumeLocal:
                throw CheckFailure("Gapless adoption emitted unexpected audio transport effect: \(effect)")
            default: break
            }
        }

        // Single-track natural end (no next track) must only stopOutput, never seekLocal/startOutput/resumeLocal.
        var single = PlaybackState()
        _ = reduce(&single, .request(.catalog([tracks[0]], index: 0, openQueue: false)), now: now)
        guard let sTok = single.activeToken else { throw CheckFailure("Missing token.") }
        let endEffects = reduce(&single, .trackEnded(token: sTok), now: now, env: PlaybackEnvironment(hasServer: false))
        try assertInvariants(single, effects: endEffects, context: "mac single track ended")
        for effect in endEffects {
            switch effect {
            case .startOutput, .seekLocal, .resumeLocal:
                throw CheckFailure("Natural track end emitted unexpected audio effect: \(effect)")
            default: break
            }
        }
        try require(endEffects.contains { if case .stopOutput = $0 { return true }; return false },
                    "Natural track end at queue tail must emit .stopOutput.")
    }

    // MARK: - 7. Silent Receiver Stall Property (Consecutive Frozen PLAYING/TRANSITIONING Samples)

    private struct StallCase: Sendable, CustomStringConvertible {
        let position: Int
        let useTransitioning: Bool
        let preStallCruiseTicks: Int
        let seekBeforeStall: Bool
        let postInterruptPolls: Int

        var description: String {
            "pos=\(position)s, transitioning=\(useTransitioning), cruise=\(preStallCruiseTicks), seekFirst=\(seekBeforeStall), postPolls=\(postInterruptPolls)"
        }
    }

    static func stalledPlayingProperty() throws {
        let stallLimit = 5
        let gen = Gen.zip(
            Gen.int(in: 2...120),
            Gen.bool(trueProbability: 0.3),
            Gen.int(in: 0...2),
            Gen.bool(trueProbability: 0.35),
            Gen.int(in: 1...4)
        ).map {
            StallCase(position: $0, useTransitioning: $1, preStallCruiseTicks: $2,
                      seekBeforeStall: $3, postInterruptPolls: $4)
        }

        try forAll("playbackMachineStalledPlayingProperty", iterations: 250, gen) { c in
            var state = PlaybackState()
            var now = ContinuousClock.now
            _ = reduce(&state, .selectOutput(denonDLNA, prewake: false, hasPendingCleanup: false, playedOnPrevious: false), now: now)
            _ = reduce(&state, .request(.catalog([catalog[1]], index: 0, openQueue: false)), now: now)
            guard let token = state.activeToken else { throw CheckFailure("Expected starting token.") }

            let startSample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                 position: Double(c.position - 1), duration: 150, sampledAt: now)
            _ = reduce(&state, .startConfirmed(token: token, stream: streamA, sample: startSample, resumed: true), now: now)

            // One advancing sample to establish steady playback (and cruising when pos >= 5).
            now = now.advanced(by: .seconds(1))
            let steadySample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                  position: Double(c.position), duration: 150, sampledAt: now)
            _ = reduce(&state, .outputSampled(token: token, sample: steadySample, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
            try require(state.isPlaying, "Advancing PLAYING sample must keep session playing.")

            // Optional seek settling: frozen samples while seekIntent is active must NOT false-trigger.
            var stallPos = Double(c.position)
            if c.seekBeforeStall {
                let target = Double(min(130, c.position + 10))
                _ = reduce(&state, .seek(target), now: now)
                if case .active(let s) = state.phase, let cmd = s.pendingCommand {
                    _ = reduce(&state, .commandSucceeded(token: token, commandToken: cmd.token), now: now)
                }
                // Receiver still reporting old position during the 3s seek settling window.
                for _ in 0..<2 {
                    now = now.advanced(by: .seconds(1))
                    let settling = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                      position: Double(c.position), duration: 150, sampledAt: now)
                    let fx = reduce(&state, .outputSampled(token: token, sample: settling, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
                    try assertInvariants(state, effects: fx, context: "seek settling")
                    try require(state.isPlaying, "Stall detector must not false-trigger while seek intent is settling.")
                }
                // Seek settles at target.
                now = now.advanced(by: .seconds(1))
                stallPos = target
                let settled = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                 position: stallPos, duration: 150, sampledAt: now)
                _ = reduce(&state, .outputSampled(token: token, sample: settled, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
                try require(state.isPlaying && state.expectedSeekPosition == nil, "Seek must settle while staying playing.")
            }

            // Optional cruise ticks before the receiver poll discovers the freeze.
            for _ in 0..<c.preStallCruiseTicks {
                now = now.advanced(by: .seconds(1))
                _ = reduce(&state, .timerFired(.poll(token)), now: now)
            }

            // Fewer than stallLimit frozen samples followed by 1 advancing sample must NOT interrupt.
            for _ in 0..<(stallLimit - 1) {
                now = now.advanced(by: .seconds(1))
                let pausedClock = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                     position: stallPos, duration: 150, sampledAt: now)
                _ = reduce(&state, .outputSampled(token: token, sample: pausedClock, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
                try require(state.isPlaying, "Must not interrupt before \(stallLimit) consecutive stalled polls.")
            }
            now = now.advanced(by: .seconds(1))
            stallPos += 1
            let resumedClock = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                  position: stallPos, duration: 150, sampledAt: now)
            _ = reduce(&state, .outputSampled(token: token, sample: resumedClock, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
            try require(state.isPlaying, "Advancing sample must reset the stall counter.")

            // Now feed stallLimit consecutive frozen samples with no seek/transport intent pending.
            let stalledState = c.useTransitioning ? "TRANSITIONING" : "PLAYING"
            var interruptEffects: [PlaybackEffect] = []
            for _ in 0..<stallLimit {
                now = now.advanced(by: .seconds(1))
                let frozen = DLNAPlaybackSample(state: stalledState, trackURI: streamA.absoluteString,
                                                position: stallPos, duration: 150, sampledAt: now)
                interruptEffects = reduce(&state, .outputSampled(token: token, sample: frozen, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
                try assertInvariants(state, effects: interruptEffects, context: "stalled sample")
            }

            try require(!state.isPlaying && state.interruptedPosition == stallPos && state.position == stallPos,
                        "After \(stallLimit) consecutive frozen \(stalledState) samples, session must leave .playing and enter .interrupted(at: \(stallPos)).")
            let expectedNotice = "\(denonDLNA.name) stopped at \(clock(stallPos)). Press Play to resume."
            let emittedNotice = interruptEffects.contains { effect in
                if case .setNotice(expectedNotice) = effect { return true }
                return false
            }
            try require(emittedNotice, "Interrupting on stall must emit notice '\(expectedNotice)'.")

            // Additional frozen PLAYING samples must NOT flip the interrupted session back to .playing.
            for _ in 0..<c.postInterruptPolls {
                now = now.advanced(by: .seconds(3))
                let stillFrozen = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                     position: stallPos, duration: 150, sampledAt: now)
                let postFx = reduce(&state, .outputSampled(token: token, sample: stillFrozen, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
                try assertInvariants(state, effects: postFx, context: "post-interrupt frozen sample")
                try require(!state.isPlaying && state.interruptedPosition == stallPos,
                            "Frozen PLAYING sample while interrupted must not resume playing.")
            }

            // Pressing Play restarts from the exact interrupted position.
            let restartEffects = reduce(&state, .toggle(), now: now)
            try assertInvariants(state, effects: restartEffects, context: "restart from interrupted")
            if case .starting(let starting) = state.phase {
                try require(starting.resumeAt == stallPos, "Play from interrupted must resume at \(stallPos), got \(starting.resumeAt).")
            } else {
                throw CheckFailure("Play from interrupted must enter .starting, got \(state.phase).")
            }

            // Also verify .outputTransferFailed interrupts immediately at lastRawPosition (even while cruising)
            // and ignores stale tokens.
            var tfState = PlaybackState()
            var tfNow = ContinuousClock.now
            _ = reduce(&tfState, .selectOutput(denonDLNA, prewake: false, hasPendingCleanup: false, playedOnPrevious: false), now: tfNow)
            _ = reduce(&tfState, .request(.catalog([catalog[1]], index: 0, openQueue: false)), now: tfNow)
            guard let tfToken = tfState.activeToken else { throw CheckFailure("Expected starting token.") }
            let tfStart = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                             position: Double(c.position - 1), duration: 150, sampledAt: tfNow)
            _ = reduce(&tfState, .startConfirmed(token: tfToken, stream: streamA, sample: tfStart, resumed: true), now: tfNow)
            tfNow = tfNow.advanced(by: .seconds(1))
            let tfSteady = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                              position: Double(c.position), duration: 150, sampledAt: tfNow)
            _ = reduce(&tfState, .outputSampled(token: tfToken, sample: tfSteady, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: tfNow)
            for _ in 0..<c.preStallCruiseTicks {
                tfNow = tfNow.advanced(by: .seconds(1))
                _ = reduce(&tfState, .timerFired(.poll(tfToken)), now: tfNow)
            }
            let staleEffects = reduce(&tfState, .outputTransferFailed(token: PlaybackToken(rawValue: 999_999)), now: tfNow)
            try require(staleEffects.isEmpty && tfState.isPlaying, "Stale outputTransferFailed must be ignored.")
            let tfEffects = reduce(&tfState, .outputTransferFailed(token: tfToken), now: tfNow)
            try assertInvariants(tfState, effects: tfEffects, context: "outputTransferFailed")
            let expectedTFPos = Double(c.position)
            try require(!tfState.isPlaying && tfState.interruptedPosition == expectedTFPos && tfState.position == expectedTFPos,
                        "outputTransferFailed must interrupt at last confirmed position \(expectedTFPos), not cruised \(tfState.position).")
        }
    }

    // MARK: - 8. DLNA Next-Track Arming Timing Property (Issue C)

    private struct ArmTimingCase: Sendable, CustomStringConvertible {
        let trackDuration: Int     // 0 = unknown, or 60...300
        let resumeAt: Int          // 0 or mid-track resume
        let earlyElapsedSec: Int   // 1...14

        var description: String {
            "dur=\(trackDuration)s, resumeAt=\(resumeAt)s, earlyElapsed=\(earlyElapsedSec)s"
        }
    }

    static func nextArmTimingProperty() throws {
        let gen = Gen.zip(
            Gen.element(of: [0, 60, 120, 180, 240, 300]),
            Gen.int(in: 0...100),
            Gen.int(in: 1...14)
        ).map { dur, rawResume, early in
            let resume = dur == 0 ? 0 : min(rawResume, max(0, dur - 60))
            return ArmTimingCase(trackDuration: dur, resumeAt: resume, earlyElapsedSec: early)
        }

        try forAll("playbackMachineNextArmTimingProperty", iterations: 200, gen) { c in
            let t1 = Track(id: "arm-1", title: "Track 1", duration: c.trackDuration > 0 ? Double(c.trackDuration) : nil)
            let t2 = Track(id: "arm-2", title: "Track 2", duration: 180)

            var state = PlaybackState()
            var now = ContinuousClock.now
            _ = reduce(&state, .selectOutput(denonDLNA, prewake: false, hasPendingCleanup: false, playedOnPrevious: false), now: now)
            _ = reduce(&state, .request(.catalog([t1, t2], index: 0, openQueue: false)), now: now)
            guard let token = state.activeToken else { throw CheckFailure("Expected starting token.") }

            let startPos = Double(max(1, c.resumeAt))
            let startSample = DLNAPlaybackSample(
                state: "PLAYING", trackURI: streamA.absoluteString, position: startPos,
                duration: c.trackDuration > 0 ? Double(c.trackDuration) : nil, sampledAt: now
            )
            let startEffects = reduce(&state, .startConfirmed(token: token, stream: streamA, sample: startSample, resumed: true), now: now)
            try assertInvariants(state, effects: startEffects, context: "startConfirmed arm timing")
            let preparedAtStart = startEffects.contains { if case .prepareNext = $0 { return true }; return false }
            try require(!preparedAtStart,
                        "DLNA startConfirmed must not emit .prepareNext immediately when remaining > 15s (case: \(c)).")

            // Early polls (elapsed < 15s, remaining > 45s) must NOT emit .prepareNext or .syncNextOnOutput.
            now = now.advanced(by: .seconds(c.earlyElapsedSec))
            let earlyPos = startPos + Double(c.earlyElapsedSec)
            let earlySample = DLNAPlaybackSample(
                state: "PLAYING", trackURI: streamA.absoluteString, position: earlyPos,
                duration: c.trackDuration > 0 ? Double(c.trackDuration) : nil, sampledAt: now
            )
            let earlyEffects = reduce(&state, .outputSampled(token: token, sample: earlySample, armedEntry: nil, armedStream: nil, hasQueueUpdate: true), now: now)
            try assertInvariants(state, effects: earlyEffects, context: "early poll arm timing")
            let earlyArmed = earlyEffects.contains {
                switch $0 { case .prepareNext, .syncNextOnOutput, .syncNextIfNeeded: return true; default: return false }
            }
            try require(!earlyArmed,
                        "DLNA must not prepare or arm SetNextAVTransportURI early in playback (case: \(c)).")

            // Once elapsed >= 15s and remaining <= 45s (or elapsed >= 30s for unknown duration),
            // both .prepareNext and .syncNextOnOutput MUST fire.
            let targetPos: Double
            let advanceBy: Int
            if c.trackDuration > 0 {
                targetPos = Double(max(Int(earlyPos) + 1, c.trackDuration - 35))
                advanceBy = max(16, Int(targetPos - earlyPos))
            } else {
                targetPos = earlyPos + 30
                advanceBy = 30
            }
            now = now.advanced(by: .seconds(advanceBy))
            let lateSample = DLNAPlaybackSample(
                state: "PLAYING", trackURI: streamA.absoluteString, position: targetPos,
                duration: c.trackDuration > 0 ? Double(c.trackDuration) : nil, sampledAt: now
            )
            let lateEffects = reduce(&state, .outputSampled(token: token, sample: lateSample, armedEntry: nil, armedStream: nil, hasQueueUpdate: true), now: now)
            try assertInvariants(state, effects: lateEffects, context: "late poll arm timing")
            let latePrepared = lateEffects.contains { if case .prepareNext(let entry) = $0 { return entry?.track.id == t2.id }; return false }
            let lateSynced = lateEffects.contains { if case .syncNextOnOutput = $0 { return true }; return false }
            try require(latePrepared && lateSynced,
                        "Approaching track end must emit .prepareNext and .syncNextOnOutput (case: \(c), prep=\(latePrepared), sync=\(lateSynced)).")

            // Resuming near the end (remaining <= 15s) must still prepare immediately for gapless handoff.
            if c.trackDuration >= 60 {
                var nearEndState = PlaybackState()
                let nearNow = ContinuousClock.now
                _ = reduce(&nearEndState, .selectOutput(denonDLNA, prewake: false, hasPendingCleanup: false, playedOnPrevious: false), now: nearNow)
                _ = reduce(&nearEndState, .request(.catalog([t1, t2], index: 0, openQueue: false)), now: nearNow)
                if let tok = nearEndState.activeToken {
                    let nearSample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                        position: Double(c.trackDuration - 10), duration: Double(c.trackDuration), sampledAt: nearNow)
                    let nearFx = reduce(&nearEndState, .startConfirmed(token: tok, stream: streamA, sample: nearSample, resumed: true), now: nearNow)
                    let preparedNearEnd = nearFx.contains { if case .prepareNext(let e) = $0 { return e?.track.id == t2.id }; return false }
                    try require(preparedNearEnd, "Resuming within 15s of track end must prepare next track immediately.")
                }
            }

            // Mac output must still emit .prepareNext immediately (unaffected by DLNA arming delay).
            var macState = PlaybackState()
            let macEffects = reduce(&macState, .request(.catalog([t1, t2], index: 0, openQueue: false)), now: now)
            let macPrepared = macEffects.contains { if case .prepareNext(let e) = $0 { return e?.track.id == t2.id }; return false }
            try require(macPrepared, "Mac output must continue preparing the next track immediately.")
        }
    }

    // MARK: - 9. Offset Stream Position, Seek, ListenTracker, and Interrupt Mapping Property (Issue C)

    private struct OffsetCase: Sendable, CustomStringConvertible {
        let streamOffset: Int
        let extraLength: Int
        let advanceSeconds: Int
        let forwardSeekDelta: Int
        let backSeekTarget: Int

        var description: String {
            "offset=\(streamOffset)s, len=\(streamOffset + extraLength)s, adv=\(advanceSeconds)s, fwd=+\(forwardSeekDelta)s, back=\(backSeekTarget)s"
        }
    }

    static func offsetStreamProperty() throws {
        let gen = Gen.zip(
            Gen.int(in: 10...120),
            Gen.int(in: 40...120),
            Gen.int(in: 5...20),
            Gen.int(in: 5...25),
            Gen.int(in: 0...9)
        ).map {
            OffsetCase(streamOffset: $0, extraLength: $1, advanceSeconds: $2,
                       forwardSeekDelta: $3, backSeekTarget: $4)
        }

        try forAll("playbackMachineOffsetStreamProperty", iterations: 200, gen) { c in
            let fullLength = Double(c.streamOffset + c.extraLength)
            let offset = Double(c.streamOffset)
            let slicedDur = Double(c.extraLength)
            let track = Track(id: "offset-track", title: "Offset Track", duration: fullLength)

            var state = PlaybackState()
            var now = ContinuousClock.now
            _ = reduce(&state, .selectOutput(denonDLNA, prewake: false, hasPendingCleanup: false, playedOnPrevious: false), now: now)
            _ = reduce(&state, .request(.catalog([track], index: 0, openQueue: false)), now: now)
            guard let token = state.activeToken else { throw CheckFailure("Expected starting token.") }

            // Receiver reports slice-relative RelTime = 1s and sliced TrackDuration.
            let startSample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                 position: 1, duration: slicedDur, sampledAt: now)
            let startFx = reduce(&state, .startConfirmed(token: token, stream: streamA, sample: startSample,
                                                         resumed: true, streamOffset: offset), now: now)
            try assertInvariants(state, effects: startFx, context: "offset startConfirmed")
            try require(abs(state.position - (offset + 1)) < 0.001 && abs(state.length - fullLength) < 0.001,
                        "startConfirmed with streamOffset must map position to \(offset + 1) and preserve length \(fullLength).")
            // Skipped 0..<offset must NOT count as listened time or trigger scrobble!
            let prematureScrobble = startFx.contains { if case .scrobbleListen = $0 { return true }; return false }
            try require(!prematureScrobble, "Resuming via streamOffset must not scrobble skipped prefix.")

            // Advance real playback; verify true position mapping and ListenTracker accumulation.
            for step in 2...c.advanceSeconds {
                now = now.advanced(by: .seconds(1))
                let s = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                           position: Double(step), duration: slicedDur, sampledAt: now)
                let fx = reduce(&state, .outputSampled(token: token, sample: s, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
                try assertInvariants(state, effects: fx, context: "offset advance \(step)")
                try require(abs(state.position - (offset + Double(step))) < 0.001 && abs(state.length - fullLength) < 0.001,
                            "Advancing sample on offset stream must map to true position and full length.")
            }

            // Forward seek (>= streamOffset) must send receiver-relative seek target (target - offset).
            let fwdTarget = min(fullLength - 5, offset + Double(c.advanceSeconds + c.forwardSeekDelta))
            let fwdFx = reduce(&state, .seek(fwdTarget), now: now)
            try assertInvariants(state, effects: fwdFx, context: "offset forward seek")
            let sentRelativeSeek = fwdFx.contains { effect in
                if case .sendOutputCommand(_, _, .seek(let rawTarget)) = effect {
                    return abs(rawTarget - (fwdTarget - offset)) < 0.001
                }
                return false
            }
            try require(sentRelativeSeek && abs(state.position - fwdTarget) < 0.001,
                        "Forward seek on offset stream must send relative target \(fwdTarget - offset) while state.position == \(fwdTarget).")
            if case .active(let s) = state.phase, let cmd = s.pendingCommand {
                _ = reduce(&state, .commandSucceeded(token: token, commandToken: cmd.token), now: now)
            }
            now = now.advanced(by: .seconds(1))
            let settledSample = DLNAPlaybackSample(state: "PLAYING", trackURI: streamA.absoluteString,
                                                   position: fwdTarget - offset, duration: slicedDur, sampledAt: now)
            _ = reduce(&state, .outputSampled(token: token, sample: settledSample, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: now)
            try require(state.expectedSeekPosition == nil && abs(state.position - fwdTarget) < 0.001,
                        "Forward seek must settle when receiver reports relative position \(fwdTarget - offset).")

            // Mid-track STOPPED must interrupt at true position (not raw receiver RelTime).
            var stopState = state
            var stopNow = now
            for _ in 0..<2 {
                stopNow = stopNow.advanced(by: .seconds(1))
                let stopped = DLNAPlaybackSample(state: "STOPPED", trackURI: streamA.absoluteString,
                                                 position: fwdTarget - offset, duration: slicedDur, sampledAt: stopNow)
                _ = reduce(&stopState, .outputSampled(token: token, sample: stopped, armedEntry: nil, armedStream: nil, hasQueueUpdate: false), now: stopNow)
            }
            try require(!stopState.isPlaying && stopState.interruptedPosition.map { abs($0 - fwdTarget) < 0.001 } == true,
                        "STOPPED on offset stream must interrupt at true position \(fwdTarget), got \(String(describing: stopState.interruptedPosition)).")

            // Backward seek (< streamOffset) while playing must restart via .startOutput(resumeAt: backTarget), NOT .seek.
            let backTarget = Double(c.backSeekTarget)
            let backFx = reduce(&state, .seek(backTarget), now: now)
            try assertInvariants(state, effects: backFx, context: "offset backward seek")
            let restartedAtBack = backFx.contains { effect in
                if case .startOutput(_, _, let resumeAt, true, nil) = effect {
                    return abs(resumeAt - backTarget) < 0.001
                }
                return false
            }
            let sentSeekCmd = backFx.contains { if case .sendOutputCommand(_, _, .seek) = $0 { return true }; return false }
            try require(restartedAtBack && !sentSeekCmd,
                        "Backward seek before streamOffset must restart via startOutput(resumeAt: \(backTarget)) without UPnP Seek.")
        }
    }
}
