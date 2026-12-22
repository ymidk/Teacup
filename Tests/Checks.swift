import AVFoundation
import Darwin
import Foundation
import MediaPlayer
import MediaToolbox
import Observation
import os

struct CheckFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct CheckTimeout: LocalizedError {
    let name: String
    let timeout: Duration
    var errorDescription: String? { "Check '\(name)' timed out after \(timeout)." }
}

struct CheckCase: Sendable {
    let name: String
    let timeout: Duration
    let parallel: Bool
    let lane: String?
    let run: @Sendable () async throws -> Void

    init(_ name: String, timeout: Duration = .seconds(15), _ run: @escaping @MainActor () async throws -> Void) {
        self.name = name
        self.timeout = timeout
        self.parallel = false
        self.lane = nil
        self.run = { try await run() }
    }

    init(parallel name: String, lane: String? = nil, timeout: Duration = .seconds(15),
         _ run: @escaping @Sendable () async throws -> Void) {
        self.name = name
        self.timeout = timeout
        self.parallel = true
        self.lane = lane
        self.run = run
    }
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckFailure(message) }
}

@MainActor private final class OutcomeBox<T> {
    var result: Result<T, Error>?
}

func durationMillis(_ duration: Duration) -> Int64 {
    duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000
}

func tick(_ origin: URL, route: String, milliseconds: Int64) async throws {
    guard milliseconds > 0 else { return }
    let url = origin.appendingPathComponent(route).appendingPathComponent("tick")
    var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    parts.queryItems = [URLQueryItem(name: "ms", value: String(milliseconds))]
    _ = try await URLSession.shared.data(from: parts.url!)
}

func release(_ origin: URL, route: String) async throws {
    _ = try await URLSession.shared.data(from: origin.appendingPathComponent(route).appendingPathComponent("release"))
}

/// Polls an I/O-bound condition with a short real-time interval until true or deadline expires.
@MainActor func waitUntil(
    timeout: Duration = .seconds(5),
    interval: Duration = .milliseconds(5),
    _ condition: @MainActor () async throws -> Bool
) async throws -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try await ContinuousClock().sleep(for: interval)
    }
    return try await condition()
}

/// Drives `clock` (and optionally ticks a fixture renderer route by the same virtual delta before waking sleepers)
/// until `condition` becomes true, `maxVirtual` elapses, or a real-time safety timeout expires.
@MainActor func drive(
    _ clock: TestClock,
    origin: URL? = nil,
    route: String? = nil,
    maxVirtual: Duration? = nil,
    timeout: Duration = .seconds(8),
    until condition: @MainActor () async throws -> Bool
) async throws -> Bool {
    let wallDeadline = ContinuousClock.now.advanced(by: timeout)
    let virtualDeadline = maxVirtual.map { clock.now.advanced(by: $0) }
    while ContinuousClock.now < wallDeadline {
        if try await condition() { return true }
        if let virtualDeadline, clock.now >= virtualDeadline { return false }
        if let next = clock.nextDeadline {
            let target = virtualDeadline.map { min(next, $0) } ?? next
            let delta = clock.now.duration(to: target)
            if let origin, let route, delta > .zero {
                try await tick(origin, route: route, milliseconds: max(1, durationMillis(delta)))
            }
            await clock.advance(to: target)
        } else {
            // Waiting on real local I/O rather than a clock sleep.
            try await ContinuousClock().sleep(for: .milliseconds(2))
        }
    }
    return try await condition()
}

@MainActor func driveTask<T>(
    _ clock: TestClock,
    origin: URL? = nil,
    route: String? = nil,
    timeout: Duration = .seconds(8),
    _ operation: @escaping @MainActor () async throws -> T
) async throws -> T {
    let box = OutcomeBox<T>()
    let task = Task { @MainActor in
        do {
            box.result = .success(try await operation())
        } catch {
            box.result = .failure(error)
        }
    }
    defer { task.cancel() }
    let completed = try await drive(clock, origin: origin, route: route, timeout: timeout) {
        box.result != nil
    }
    guard completed, let result = box.result else {
        task.cancel()
        throw CheckFailure("Timed out driving async operation.")
    }
    return try result.get()
}

@MainActor func testClockChecks() async throws {
    let clock = TestClock()
    let start = clock.now
    var order: [Int] = []
    let slow = Task { @MainActor in
        try await clock.sleep(for: .seconds(5))
        order.append(2)
    }
    let fast = Task { @MainActor in
        try await clock.sleep(for: .seconds(1))
        order.append(1)
    }
    let cancelled = Task { @MainActor in
        do {
            try await clock.sleep(for: .seconds(10))
            return false
        } catch is CancellationError {
            return true
        }
    }
    try await clock.waitForSleepers(3)
    cancelled.cancel()
    let wasCancelled = try await cancelled.value
    try require(wasCancelled && clock.sleeperCount == 2, "Cancelling a TestClock sleep must wake immediately with CancellationError.")
    await clock.advance(by: .seconds(6))
    try await fast.value
    try await slow.value
    try require(order == [1, 2] && start.duration(to: clock.now) == .seconds(6),
                "TestClock must wake sleepers in chronological order and advance now accurately.")
}

@MainActor func castWakeLockChecks() async throws {
    let clock = TestClock()
    let lock = CastWakeLock(grace: .milliseconds(150), clock: clock)
    try require(!lock.isHeld, "The Mac should be free to sleep before a cast starts.")
    lock.update(casting: true)
    try require(lock.isHeld, "A cast should keep the Mac awake.")
    lock.update(casting: false)
    try await clock.waitForSleepers()
    await clock.advance(by: .milliseconds(50))
    try require(lock.isHeld, "The gap between cast tracks should not release the Mac.")
    lock.update(casting: true)
    await clock.advance(by: .milliseconds(250))
    try require(lock.isHeld, "Resuming a cast should cancel the pending release.")
    lock.update(casting: false)
    try await clock.waitForSleepers()
    await clock.advance(by: .milliseconds(150))
    try require(!lock.isHeld, "A stopped cast should let the Mac sleep again.")
}

@main struct Checks {
    static func runWithTimeout(_ check: CheckCase) async throws {
        let work = check.parallel
            ? Task.detached { try await check.run() }
            : Task { @MainActor in try await check.run() }
        let settled = OSAllocatedUnfairLock(initialState: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                let shouldResume = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume { continuation.resume(with: result) }
            }
            let timer = Task {
                do {
                    try await ContinuousClock().sleep(for: check.timeout)
                    work.cancel()
                    finish(.failure(CheckTimeout(name: check.name, timeout: check.timeout)))
                } catch {}
            }
            Task {
                do {
                    try await work.value
                    timer.cancel()
                    finish(.success(()))
                } catch {
                    timer.cancel()
                    finish(.failure(error))
                }
            }
        }
    }

    @MainActor static func main() async {
        // Show each result as it happens, even when the output is piped to a file or CI log.
        setvbuf(stdout, nil, _IOLBF, 0)
        let origin = URL(string: CommandLine.arguments[1])!
        let checks: [CheckCase] = [
            CheckCase(parallel: "testClockChecks") { try await testClockChecks() },
            CheckCase("settingsChecks") { try settingsChecks() },
            CheckCase(parallel: "connectionChecks") { try connectionChecks() },
            CheckCase(parallel: "metadataChecks") { try metadataChecks() },
            CheckCase(parallel: "automaticDropoutChecks") { try automaticDropoutChecks() },
            CheckCase("castWakeLockChecks") { try await castWakeLockChecks() },
            CheckCase("listeningChecks") { try await listeningChecks(origin) },
            CheckCase(parallel: "autoplayChecks") { try autoplayChecks() },
            CheckCase("autoplayLibraryCheck") { try await autoplayLibraryCheck(origin) },
            CheckCase(parallel: "relayChecks") { try await relayChecks() },
            CheckCase(parallel: "relayHandoffBackpressureCheck") { try await relayHandoffBackpressureCheck(origin) },
            CheckCase("recoveryChecks") { try await recoveryChecks(origin) },
            CheckCase("replacementCheck") { try await replacementCheck(origin) },
            CheckCase("handoffCheck(playing: true)") { try await handoffCheck(origin, playing: true) },
            CheckCase("handoffCheck(playing: false)") { try await handoffCheck(origin, playing: false) },
            CheckCase("falseStartCheck") { try await falseStartCheck(origin) },
            CheckCase("slowPositionCheck") { try await slowPositionCheck(origin) },
            CheckCase("slowTransitionCheck") { try await slowTransitionCheck(origin) },
            CheckCase("sleepPauseCheck") { try await sleepPauseCheck(origin) },
            CheckCase("cruisePollingCheck") { try await cruisePollingCheck(origin) },
            CheckCase("queueSelectionCheck") { try await queueSelectionCheck(origin) },
            CheckCase("rapidSkipCheck") { try await rapidSkipCheck(origin) },
            CheckCase("catalogShuffleCheck") { try await catalogShuffleCheck(origin) },
            CheckCase("endClockResetCheck") { try await endClockResetCheck(origin) },
            CheckCase("pausedQueueRestoreCheck") { try await pausedQueueRestoreCheck(origin) },
            CheckCase("macPlaybackRetryCheck") { try await macPlaybackRetryCheck(origin) },
            CheckCase("outputSwitchingIntegrationCheck") { try await outputSwitchingIntegrationCheck(origin) },
            CheckCase("dlnaLocalSilenceCheck") { try await dlnaLocalSilenceCheck(origin) },
            CheckCase("macTestAudioMutedCheck") { try await macTestAudioMutedCheck() },
            CheckCase("dlnaSilentStallFrozenPlayingCheck") { try await dlnaSilentStallFrozenPlayingCheck(origin) },
            CheckCase("dlnaSilentStallTransferTimeoutCheck") { try await dlnaSilentStallTransferTimeoutCheck(origin) },
            CheckCase("dlnaSilentStallStoppedCheck") { try await dlnaSilentStallStoppedCheck(origin) },
            CheckCase("dlnaDelayedNextArmCheck") { try await dlnaDelayedNextArmCheck(origin) },
            CheckCase(parallel: "flacOffsetSliceCheck") { try await flacOffsetSliceCheck() },
            CheckCase("dlnaOffsetResumeCheck") { try await dlnaOffsetResumeCheck(origin) },
            CheckCase(parallel: "equalizerTapSafetyCheck") { try equalizerTapSafetyCheck() },
            CheckCase(parallel: "collaborationCreditsCheck") { try collaborationCreditsCheck() },
            CheckCase(parallel: "collaborationLyricsCheck") { try await collaborationLyricsCheck() },
            CheckCase("libraryCollaborationSplitCheck") { try await libraryCollaborationSplitCheck(origin) },
            CheckCase("coordinatedArtistLoadingCheck") { try await coordinatedArtistLoadingCheck(origin) },
            CheckCase("coordinatedHomeLoadingCheck") { try await coordinatedHomeLoadingCheck(origin) },
            CheckCase("catalogPageLoaderCoalescingCheck") { try await catalogPageLoaderCoalescingCheck() },
            CheckCase("synchronousCachesCheck") { try await synchronousCachesCheck(origin) },
            CheckCase("connectionKeyboardCheck") { try connectionKeyboardCheck() },
            CheckCase("observableIsolationCheck") { try observableIsolationCheck() },
            CheckCase(parallel: "pageStateChecks") { try pageStateChecks() },
            CheckCase(parallel: "commandResultsCheck") { try commandResultsCheck() },
            CheckCase("commandMenuLibraryCheck") { try await commandMenuLibraryCheck(origin) },
            CheckCase(parallel: "homePageConcurrentRefreshCheck") { try await homePageConcurrentRefreshCheck() },
            CheckCase(parallel: "artistDirectoryUnitAndPropertyChecks") { try artistDirectoryUnitAndPropertyChecks() },
            CheckCase(parallel: "sliderFocusVisualCheck") { try sliderFocusVisualCheck() },
            CheckCase(parallel: "waveformCheck", lane: "waveform") { try await waveformCheck(origin) },
            CheckCase(parallel: "bufferedWaveformCheck", lane: "waveform") { try await bufferedWaveformCheck(origin) },
            CheckCase(parallel: "dlnaStreamErrorDiagnosticsCheck") { try await dlnaStreamErrorDiagnosticsCheck(origin) },
            CheckCase(parallel: "newReleaseLibraryMatchingCheck") { try newReleaseLibraryMatchingCheck() },
            CheckCase("denonWakeCheck") { try await denonWakeCheck(origin) },
            CheckCase("denonWakeDroppedStreamCheck") { try await denonWakeDroppedStreamCheck(origin) },
            CheckCase("denonWakeStuckDropCheck") { try await denonWakeStuckDropCheck(origin) },
            CheckCase("releaseResumeCheck") { try await releaseResumeCheck(origin) },
            CheckCase("releaseRefreshFallbackCheck") { try await releaseRefreshFallbackCheck(origin) },
            CheckCase(parallel: "audioQualitySummaryCheck") { try audioQualitySummaryCheck() },
            CheckCase(parallel: "invariantPlaybackQueueChecks") { try InvariantChecks.playbackQueueChecks() },
            CheckCase(parallel: "invariantReleaseDateChecks") { try InvariantChecks.releaseDateChecks() },
            CheckCase(parallel: "invariantListenTrackerChecks") { try InvariantChecks.listenTrackerChecks() },
            CheckCase(parallel: "invariantByteSpanChecks") { try InvariantChecks.byteSpanChecks() },
            CheckCase(parallel: "invariantRemoteAudioRangesChecks") { try await InvariantChecks.remoteAudioRangesChecks() },
            CheckCase(parallel: "invariantDLNARelayChecks") { try await InvariantChecks.dlnaRelayChecks() },
            CheckCase("invariantDLNAPlaybackSessionChecks") { try await InvariantChecks.dlnaPlaybackSessionChecks(origin) },
            CheckCase("invariantLibraryPlaybackStateChecks") { try await InvariantChecks.libraryPlaybackStateChecks(origin) },
        ] + PlaybackMachineChecks.all + regressionPropertyChecks
        let argFilter = CommandLine.arguments.dropFirst(3).first { !$0.isEmpty }
        let envFilter = ProcessInfo.processInfo.environment["TEACUP_CHECKS"].flatMap { $0.isEmpty ? nil : $0 }
        let filter = argFilter ?? envFilter
        let selected = filter.map { pattern in
            checks.filter { $0.name.localizedCaseInsensitiveContains(pattern) }
        } ?? checks
        if let filter, selected.isEmpty {
            print("FAIL: No checks matched filter '\(filter)'.")
            exit(1)
        }

        let freeParallel = selected.filter { $0.parallel && $0.lane == nil }
        let lanedParallel = Dictionary(grouping: selected.filter { $0.parallel && $0.lane != nil }) { $0.lane! }
        let sequentialChecks = selected.filter { !$0.parallel }
        var passed = 0
        var failures: [(name: String, message: String)] = []
        let suiteStart = ContinuousClock.now

        let parallelTask = Task.detached { () -> (Int, [(String, String)]) in
            await withTaskGroup(of: [(String, Int64, String?)].self) { group in
                for check in freeParallel {
                    group.addTask {
                        let start = ContinuousClock.now
                        do {
                            try await runWithTimeout(check)
                            return [(check.name, durationMillis(start.duration(to: .now)), nil)]
                        } catch {
                            return [(check.name, durationMillis(start.duration(to: .now)), error.localizedDescription)]
                        }
                    }
                }
                for laneChecks in lanedParallel.values {
                    group.addTask {
                        var results: [(String, Int64, String?)] = []
                        for check in laneChecks {
                            let start = ContinuousClock.now
                            do {
                                try await runWithTimeout(check)
                                results.append((check.name, durationMillis(start.duration(to: .now)), nil))
                            } catch {
                                results.append((check.name, durationMillis(start.duration(to: .now)), error.localizedDescription))
                            }
                        }
                        return results
                    }
                }
                var ok = 0
                var failed: [(String, String)] = []
                for await batch in group {
                    for (name, ms, error) in batch {
                        if let error {
                            failed.append((name, error))
                            print("FAIL [\(name)] (\(ms)ms): \(error)")
                        } else {
                            ok += 1
                            print("PASS [\(name)] (\(ms)ms)")
                        }
                    }
                }
                return (ok, failed)
            }
        }

        for check in sequentialChecks {
            let checkStart = ContinuousClock.now
            do {
                try await runWithTimeout(check)
                passed += 1
                let ms = durationMillis(checkStart.duration(to: .now))
                print("PASS [\(check.name)] (\(ms)ms)")
            } catch {
                let message = error.localizedDescription
                failures.append((check.name, message))
                let ms = durationMillis(checkStart.duration(to: .now))
                print("FAIL [\(check.name)] (\(ms)ms): \(message)")
            }
        }
        let (parallelPassed, parallelFailures) = await parallelTask.value
        passed += parallelPassed
        failures += parallelFailures
        let totalMs = durationMillis(suiteStart.duration(to: .now))
        print("Summary: \(passed) passed, \(failures.count) failed out of \(selected.count) checks in \(totalMs)ms.")
        if !failures.isEmpty {
            for failure in failures {
                print("  - \(failure.name): \(failure.message)")
            }
            exit(1)
        }
    }

    static func connectionChecks() throws {
        func connect(_ address: String, allowHTTP: Bool = false) -> Server? {
            try? Server(address: address, username: "tester", password: "fixture-password", allowLocalHTTP: allowHTTP)
        }
        try require(connect("music.example.com:8443")?.root.absoluteString == "https://music.example.com:8443",
                    "Bare addresses must default to HTTPS.")
        try require(connect("http://192.168.1.10:4533") == nil, "HTTP must require opt-in.")
        try require(connect("http://192.168.1.10:4533", allowHTTP: true) != nil,
                    "An opted-in private IPv4 server must work.")
        try require(connect("http://public.example.com", allowHTTP: true) == nil, "Plaintext DNS hosts must be rejected.")
        try require(connect("http://203.0.113.20", allowHTTP: true) == nil, "Plaintext public IPs must be rejected.")
        try require(connect("https://user:password@music.example.com") == nil, "URL credentials must be rejected.")
        let url = connect("https://music.example.com")?.url("ping")
        try require(url?.absoluteString.contains("fixture-password") == false, "The password must not appear in the URL.")
        print("Connection policy passed.")
    }

    static func metadataChecks() throws {
        try require(dlnaSeconds("00:01:07.5") == 67.5 && dlnaSeconds("00:bad:01:07") == nil
                    && dlnaSeconds("00:61:00") == nil && dlnaSeconds("00:01:inf") == nil,
                    "Only valid Denon timestamps should reach the playback clock.")
        try require(ReleaseDate("2026").isValid && ReleaseDate("2026-02").isValid
                    && !ReleaseDate("2026-02-typo").isValid && !ReleaseDate("2026-02-29").isValid,
                    "Partial release dates are valid, but malformed and impossible dates must stay unknown.")
        print("Playback timestamps and release dates validated.")
    }

    static func automaticDropoutChecks() throws {
        let diagnostics = PlaybackDiagnostics()
        let start = Date.now
        diagnostics.record(.slowReceiverWrite, stream: "playing", milliseconds: 2_500)
        diagnostics.record(.slowSourceRead, stream: "preloading", milliseconds: 2_500)
        diagnostics.record(.slowSourceRead, stream: "playing", milliseconds: 900)
        try require(diagnostics.recentTransferFault(stream: "playing", since: start) == nil,
                    "Scheduled receiver backpressure and reads on other streams must not mark a dropout.")
        diagnostics.record(.slowSourceRead, stream: "playing", byteOffset: 524_288, milliseconds: 2_411)
        guard let fault = diagnostics.recentTransferFault(stream: "playing", since: start) else {
            throw CheckFailure("The startup source stall should trigger an automatic report.")
        }
        try require(fault.trigger == .sourceStall
                    && diagnostics.recentTransferFault(stream: "playing", since: fault.time) == nil,
                    "A long read on the playing stream should be handled only once.")
        let mark = PlaybackDiagnostics.Mark(time: fault.time, title: "Fixture", artist: nil,
            output: "Receiver", positionSeconds: 2, playing: true, stream: "playing")
        let report = diagnostics.report(for: mark, trigger: fault.trigger)
        let directory = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("dropout-reports", isDirectory: true)
        let first = try PlaybackDiagnostics.save(report, to: directory)
        let second = try PlaybackDiagnostics.save(report, to: directory)
        try require(first == second && report.events.contains(where: { $0.milliseconds == 2_411 }),
                    "The automatic report should retain the evidence and reuse its report file.")
        let stalls = PlaybackDiagnostics()
        let before = Date.now.addingTimeInterval(-1)
        stalls.record(.slowReceiverWrite, stream: "playing", milliseconds: 9_000)
        guard let stall = stalls.recentTransferFault(stream: "playing", since: before) else {
            throw CheckFailure("A receiver that stops reading for seconds should trigger an automatic report.")
        }
        try require(stall.trigger == .receiverStall && stall.span == 9, "A long receiver stall should report its length.")
        // Later events need later timestamps than the fault already handled.
        Thread.sleep(forTimeInterval: 0.01)
        stalls.record(.systemSleep, stream: "playing")
        stalls.record(.systemWake, stream: "playing")
        stalls.record(.slowReceiverWrite, stream: "playing", milliseconds: 70_000)
        guard let slept = stalls.recentTransferFault(stream: "playing", since: stall.time) else {
            throw CheckFailure("A stall across system sleep should trigger an automatic report.")
        }
        let sleepMark = PlaybackDiagnostics.Mark(time: slept.time.addingTimeInterval(60), title: "Fixture", artist: nil,
            output: "Receiver", positionSeconds: 80, playing: true, stream: "playing")
        try require(slept.trigger == .systemSleep
                    && stalls.report(for: sleepMark, trigger: slept.trigger).events.isEmpty
                    && stalls.report(for: sleepMark, trigger: slept.trigger, covering: slept.span).events
                        .contains(where: { $0.kind == .systemSleep }),
                    "A stall across system sleep should name the sleep and keep it in the report.")
        print("Automatic dropout reports preserve active-stream stalls and stay bounded.")
    }

    @MainActor static func settingsChecks() throws {
        let suiteName = "local.teacup.settings-check.\(UUID().uuidString)"
        let legacySuiteName = "local.teacup.settings-legacy.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName),
              let legacyDefaults = UserDefaults(suiteName: legacySuiteName) else {
            throw CheckFailure("Could not allocate test UserDefaults suites.")
        }
        defaults.removePersistentDomain(forName: suiteName)
        legacyDefaults.removePersistentDomain(forName: legacySuiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            legacyDefaults.removePersistentDomain(forName: legacySuiteName)
        }

        let settings = Settings(defaults: defaults)
        // 1. Defaults on an empty store.
        try require(settings.autoplayEnabled == true, "autoplayEnabled default must be true.")
        try require(settings.replayGainEnabled == false, "replayGainEnabled default must be false.")
        try require(settings.reportsPlays == true, "reportsPlays default must be true.")
        try require(settings.macTransition == .gapless, "macTransition default must be .gapless.")
        try require(settings.equalizerEnabled == false, "equalizerEnabled default must be false.")
        try require(settings.equalizerGains == [0, 0, 0, 0, 0], "equalizerGains default must be 5 zeros.")
        try require(settings.crossfadeSeconds == 4, "crossfadeSeconds default must be 4.")
        try require(settings.selectedOutputID == nil, "selectedOutputID default must be nil.")
        try require(settings.selectedOutputAddress == nil, "selectedOutputAddress default must be nil.")
        try require(settings.knownOutputAddresses.isEmpty, "knownOutputAddresses default must be empty.")
        try require(settings.expandedPlayerPanel == .lyrics, "expandedPlayerPanel default must be lyrics.")
        try require(settings.localLibrary.isEmpty, "localLibrary default must be empty.")
        try require(settings.playbackCheckpoint == nil, "playbackCheckpoint default must be nil.")
        try require(settings.history(forServerKey: "server-history-abc").isEmpty, "history default must be empty.")
        try require(!settings.keychainMigrated(account: "selected-server"), "keychainMigrated default must be false.")

        // 2. Round-trip every typed property.
        let sampleTrack = Track(id: "t1", title: "Tea", artist: "Cup", duration: 180)
        var queue = PlaybackQueue()
        queue.replace(with: [sampleTrack], startingAt: 0, shuffle: false)
        let checkpoint = PlaybackCheckpoint(queue: queue, serverID: "server-history-abc", position: 42.5,
                                            repeatMode: .all, shuffle: true)
        let outputURL = URL(string: "http://192.168.1.50:8080/description.xml")!

        settings.autoplayEnabled = false
        settings.replayGainEnabled = true
        settings.reportsPlays = false
        settings.macTransition = .crossfade
        settings.equalizerEnabled = true
        settings.equalizerGains = [3, 1, 0, -2, 4]
        settings.crossfadeSeconds = 7.5
        settings.selectedOutputID = "uuid-denon"
        settings.selectedOutputAddress = outputURL
        settings.knownOutputAddresses = ["uuid-denon": outputURL.absoluteString]
        settings.expandedPlayerPanel = .queue
        settings.localLibrary = [sampleTrack]
        settings.playbackCheckpoint = checkpoint
        settings.setHistory([sampleTrack], forServerKey: "server-history-abc")
        struct CacheProbe: Codable, Equatable { let tag: String }
        settings.setReleaseSnapshotData(try JSONEncoder().encode(CacheProbe(tag: "v1")), forServerKey: "server-history-abc")
        settings.setKeychainMigrated(account: "selected-server")

        let reloaded = Settings(defaults: defaults)
        try require(reloaded.autoplayEnabled == false, "autoplayEnabled did not round-trip.")
        try require(reloaded.replayGainEnabled == true, "replayGainEnabled did not round-trip.")
        try require(reloaded.reportsPlays == false, "reportsPlays did not round-trip.")
        try require(reloaded.macTransition == .crossfade, "macTransition did not round-trip.")
        try require(reloaded.equalizerEnabled == true, "equalizerEnabled did not round-trip.")
        try require(reloaded.equalizerGains == [3, 1, 0, -2, 4], "equalizerGains did not round-trip.")
        try require(reloaded.crossfadeSeconds == 7.5, "crossfadeSeconds did not round-trip.")
        try require(reloaded.selectedOutputID == "uuid-denon", "selectedOutputID did not round-trip.")
        try require(reloaded.selectedOutputAddress == outputURL, "selectedOutputAddress did not round-trip.")
        try require(reloaded.knownOutputAddresses == ["uuid-denon": outputURL.absoluteString], "knownOutputAddresses did not round-trip.")
        try require(reloaded.expandedPlayerPanel == .queue, "expandedPlayerPanel did not round-trip.")
        try require(reloaded.localLibrary.map(\.id) == ["t1"], "localLibrary did not round-trip.")
        try require(reloaded.playbackCheckpoint?.position == 42.5 && reloaded.playbackCheckpoint?.repeatMode == .all
                    && reloaded.playbackCheckpoint?.shuffle == true
                    && reloaded.playbackCheckpoint?.queue.entries.map(\.track.id) == ["t1"],
                    "playbackCheckpoint did not round-trip.")
        try require(reloaded.history(forServerKey: "server-history-abc").map(\.id) == ["t1"], "history did not round-trip.")
        try require(reloaded.releaseSnapshot(CacheProbe.self, forServerKey: "server-history-abc") == CacheProbe(tag: "v1"),
                    "releaseSnapshot did not round-trip.")
        try require(reloaded.keychainMigrated(account: "selected-server"), "keychainMigrated did not round-trip.")

        // 3. Exact legacy raw keys & stored formats written by pre-refactor code are read accurately.
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(false, forKey: "autoplay-enabled")
        defaults.set(true, forKey: "mac-replay-gain")
        defaults.set(false, forKey: "report-plays")
        defaults.set("Standard", forKey: "mac-transition")
        defaults.set(true, forKey: "equalizer-enabled")
        defaults.set([5.0, 3.0, 0.0, 0.0, 0.0], forKey: "equalizer-bands")
        defaults.set(9.0, forKey: "mac-crossfade")
        defaults.set("legacy-dlna-id", forKey: "selected-dlna-output")
        defaults.set(outputURL, forKey: "selected-dlna-description")
        defaults.set(["legacy-dlna-id": outputURL.absoluteString], forKey: "known-dlna-output-addresses")
        defaults.set("equalizer", forKey: "expanded-player-panel")
        defaults.set(try JSONEncoder().encode([sampleTrack]), forKey: "local-library")
        defaults.set(try JSONEncoder().encode(checkpoint), forKey: "playback-checkpoint")
        defaults.set(try JSONEncoder().encode([sampleTrack]), forKey: "server-history-legacy")
        defaults.set(try JSONEncoder().encode(CacheProbe(tag: "old")), forKey: "new-release-albums:server-history-legacy")
        defaults.set(true, forKey: "teacup-migrated-keychain:other-servers")

        let fromLegacy = Settings(defaults: defaults)
        try require(fromLegacy.autoplayEnabled == false, "Legacy autoplay-enabled key mismatch.")
        try require(fromLegacy.replayGainEnabled == true, "Legacy mac-replay-gain key mismatch.")
        try require(fromLegacy.reportsPlays == false, "Legacy report-plays key mismatch.")
        try require(fromLegacy.macTransition == .standard, "Legacy mac-transition key mismatch.")
        try require(fromLegacy.equalizerEnabled == true, "Legacy equalizer-enabled key mismatch.")
        try require(fromLegacy.equalizerGains == [5, 3, 0, 0, 0], "Legacy equalizer-bands key mismatch.")
        try require(fromLegacy.crossfadeSeconds == 9.0, "Legacy mac-crossfade key mismatch.")
        try require(fromLegacy.selectedOutputID == "legacy-dlna-id", "Legacy selected-dlna-output key mismatch.")
        try require(fromLegacy.selectedOutputAddress == outputURL, "Legacy selected-dlna-description key mismatch.")
        try require(fromLegacy.knownOutputAddresses["legacy-dlna-id"] == outputURL.absoluteString,
                    "Legacy known-dlna-output-addresses key mismatch.")
        try require(fromLegacy.expandedPlayerPanel == .equalizer, "Legacy expanded-player-panel key mismatch.")
        try require(fromLegacy.localLibrary.map(\.id) == ["t1"], "Legacy local-library key mismatch.")
        try require(fromLegacy.playbackCheckpoint?.position == 42.5, "Legacy playback-checkpoint key mismatch.")
        try require(fromLegacy.history(forServerKey: "server-history-legacy").map(\.id) == ["t1"],
                    "Legacy server-history key mismatch.")
        try require(fromLegacy.releaseSnapshot(CacheProbe.self, forServerKey: "server-history-legacy") == CacheProbe(tag: "old"),
                    "Legacy new-release-albums key mismatch.")
        try require(fromLegacy.keychainMigrated(account: "other-servers"), "Legacy keychain migration flag mismatch.")

        // 4. Malformed equalizer-bands length falls back cleanly to 5 zeros, and legacy domain migration preserves existing keys.
        defaults.set([1.0, 2.0], forKey: "equalizer-bands")
        try require(fromLegacy.equalizerGains == [0, 0, 0, 0, 0], "Wrong equalizer band count must fall back to flat.")

        legacyDefaults.set(true, forKey: "mac-replay-gain")
        legacyDefaults.set(6.0, forKey: "mac-crossfade")
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(8.0, forKey: "mac-crossfade")
        fromLegacy.migrateLegacyDefaults(from: legacySuiteName)
        try require(fromLegacy.replayGainEnabled == true && fromLegacy.crossfadeSeconds == 8.0
                    && defaults.bool(forKey: "teacup-migrated-defaults"),
                    "Legacy defaults migration must copy missing keys without overwriting existing ones.")
    }

    static func listeningChecks(_ origin: URL) async throws {
        var short = ListenTracker()
        var counted = (0...40).contains { short.advance(to: Double($0), length: 25, playing: true) }
        try require(!counted, "A track of thirty seconds or less must not count as a listen.")
        var skipped = ListenTracker()
        _ = skipped.advance(to: 0, length: 200, playing: true)
        counted = skipped.advance(to: 150, length: 200, playing: true)
            || (151...180).contains { skipped.advance(to: Double($0), length: 200, playing: false) }
        try require(!counted, "Seeking ahead or sitting paused must not count as a listen.")
        var heard = ListenTracker()
        let reports = (0...200).filter { heard.advance(to: Double($0), length: 200, playing: true) }
        try require(reports == [100], "A listen should be reported once, at half the track.")
        var long = ListenTracker()
        try require((0...900).first { long.advance(to: Double($0), length: 1_800, playing: true) } == 240,
                    "A long track should count as a listen after four minutes.")

        let server = try Server(address: origin.absoluteString, username: "listener", password: "fixture-password",
                                allowLocalHTTP: true)
        await server.scrobble("song-1", submission: false)
        await server.scrobble("song-1", submission: true, at: Date(timeIntervalSince1970: 1_700_000_000))
        let (body, _) = try await URLSession.shared.data(from: origin.appendingPathComponent("scrobbles"))
        let sent = try JSONDecoder().decode([String].self, from: body).filter { $0.contains("id=song-1") }
        try require(sent.count == 2 && sent[0].contains("submission=false") && !sent[0].contains("time=")
                    && sent[1].contains("submission=true") && sent[1].contains("time=1700000000000"),
                    "The server should hear a track start and then the listen with its time.")

        let track = Track(id: "now", title: "Title", artist: "Artist", album: "Album")
        let info = SystemNowPlaying.info(for: track, position: 12, length: 200, playing: false)
        try require(info[MPMediaItemPropertyTitle] as? String == "Title" && info[MPMediaItemPropertyArtist] as? String == "Artist"
                    && info[MPMediaItemPropertyPlaybackDuration] as? Double == 200
                    && info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 12
                    && info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0,
                    "Now Playing should describe the track, its clock and whether it is paused.")
        print("Plays are reported to the server and to Now Playing.")
    }

    static func autoplayChecks() throws {
        let seed = Track(id: "seed", title: "Seed", artist: "Artist", album: "Seed Album", albumId: "seed-album")
        let recentAlbum = Track(id: "heard-six-ago", title: "Heard It", artist: "Artist",
                                album: "Recent Album", albumId: "recent-album")
        let olderSong = Track(id: "older", title: "Older Song", artist: "Artist", albumId: "older-album")
        let recent = [seed] + (1...5).map { Track(id: "before-\($0)", title: "Before \($0)") } + [recentAlbum]
            + (7...16).map { Track(id: "before-\($0)", title: "Before \($0)") } + [olderSong]
        let queued = Track(id: "queued", title: "Queued", albumId: "upcoming-album")
        let matches = [
            recentAlbum,
            Track(id: "same-album", title: "Different Song", artist: "Guest", albumId: "recent-album"),
            Track(id: "same-album-no-id", title: "Another Song", artist: "Artist", album: "Recent Album"),
            Track(id: "remaster", title: "Older Song (2018 Remaster)", artist: "Artist", albumId: "remasters"),
            Track(id: "upcoming-sibling", title: "Upcoming Sibling", albumId: "upcoming-album"),
            Track(id: "fresh-first", title: "Fresh First", artist: "Artist", albumId: "fresh-album"),
            Track(id: "fresh-sibling", title: "Fresh Sibling", artist: "Artist", albumId: "fresh-album"),
            Track(id: "fresh-second", title: "Fresh Second", artist: "Different Artist", albumId: "different-album")
        ].map { RelatedTrack(track: $0, source: .sonic) }
        let picks = RecommendationRanking.select(matches, seed: seed, recent: recent, queued: [queued], limit: 10)
        try require(Set(picks.map(\.id)) == ["fresh-first", "fresh-second"],
                    "Autoplay must skip recent songs and albums and use each queued album only once.")
        let playbackDuringSearch = Track(id: "heard-while-searching", title: "Another Track", albumId: "fresh-album")
        let refreshed = RecommendationRanking.withoutRepeats(picks, seed: seed,
                                                             recent: [playbackDuringSearch] + recent, queued: [queued])
        try require(refreshed.map(\.id) == ["fresh-second"],
                    "Suggestions from a pending search must respect music played while searching.")
        let longRecent = recent + (30...95).map { Track(id: "older-\($0)", title: "Older \($0)") }
        let replay = Track(id: "crowded-out", title: "Domesticated Animals", artist: "Queens of the Stone Age",
                           albumId: "villains")
        let otherSong = Track(id: "album-neighbor", title: "The Evil Has Landed", artist: "Queens of the Stone Age",
                              albumId: "villains")
        let alternative = Track(id: "unplayed", title: "Unplayed")
        let pool = [replay, otherSong, alternative].map { RelatedTrack(track: $0, source: .sonic) }
        let eligible = RecommendationRanking.select(pool, seed: seed, recent: longRecent + [replay],
                                                    queued: [], limit: 10)
        try require(Set(eligible.map(\.id)) == [otherSong.id, alternative.id],
                    "A song heard more than 40 tracks ago should remain excluded without blocking its whole album.")

        // Queue tail seeding should follow the end of the queue, skip short intros, and keep distinct context artists.
        let opener = Track(id: "q-1", title: "Opener", artist: "Artist A", duration: 220, artistId: "a", genre: "Indie Rock")
        let middle = Track(id: "q-2", title: "Middle", artist: "Artist B", duration: 210, artistId: "b", genre: "Dream Pop")
        let skit = Track(id: "q-3", title: "Interlude", artist: "Artist C", duration: 28, artistId: "c", genre: "Dream Pop")
        let tailSeeds = RecommendationRanking.queueSeeds(current: opener, upcoming: [middle, skit])
        try require(tailSeeds.seed.id == "q-2" && tailSeeds.context.map(\.id).contains("q-1"),
                    "Queue seeding must pick the last real song in the queue and keep earlier artists as context.")

        // Ranking should favor matching era, normal duration, genre families, favorites, and artist variety, while avoiding 1-star tracks.
        let vibeSeed = Track(id: "vibe-seed", title: "Vibe", artist: "Seed Band", albumId: "vibe-a",
                             duration: 215, genre: "Indie Rock", year: 2022)
        let recentBySeed = (1...4).map {
            Track(id: "recent-seed-\($0)", title: "Recent \($0)", artist: "Seed Band", albumId: "recent-\($0)")
        }
        let familyMatch = Track(id: "family-match", title: "Hazy Skies", artist: "Fresh Band", albumId: "alb-1",
                                duration: 220, genre: "Dream Pop", year: 2021, starred: "2026-01-01")
        let distantEra = Track(id: "distant-era", title: "Old Anthem", artist: "Old Band", albumId: "alb-2",
                               duration: 220, genre: "Indie", year: 1978)
        let shortSkit = Track(id: "short-skit", title: "Skit", artist: "Skit Band", albumId: "alb-3",
                              duration: 25, genre: "Indie Rock", year: 2022)
        let oneStar = Track(id: "one-star", title: "Skipped One", artist: "Bad Band", albumId: "alb-4",
                            duration: 220, genre: "Indie Rock", year: 2022, userRating: 1)
        let sameRecentArtist = Track(id: "repeat-artist", title: "Same Band Song", artist: "Seed Band", albumId: "alb-5",
                                     duration: 220, genre: "Dream Pop", year: 2021)
        let scoredPool = [distantEra, shortSkit, oneStar, sameRecentArtist, familyMatch].map {
            RelatedTrack(track: $0, source: .genre)
        }
        let ranked = RecommendationRanking.select(scoredPool, seed: vibeSeed, recent: recentBySeed, queued: [], limit: 5)
        try require(ranked.first?.id == familyMatch.id
                    && ranked.firstIndex(where: { $0.id == distantEra.id })! < ranked.firstIndex(where: { $0.id == shortSkit.id })!
                    && ranked.last?.id == oneStar.id,
                    "Autoplay ranking must reward genre-family/era/favorite matches and penalize skits, recent-artist repeats, and 1-star tracks.")
        print("Autoplay cooldown passed.")
    }

    static func autoplayLibraryCheck(_ origin: URL) async throws {
        let server = try Server(address: origin.absoluteString, username: "tester", password: "fixture-password",
                                allowLocalHTTP: true)
        let seed = Track(id: "seed", title: "Seed", albumId: "seed-album")
        let heard = Track(id: "heard", title: "Heard", albumId: "heard-album")
        let recent = [seed] + (1...5).map { Track(id: "before-\($0)", title: "Before \($0)") } + [heard]
        let picks = try await server.relatedTracks(to: seed, recentlyPlayed: recent, excluding: [], limit: 1)
        try require(picks.map(\.id) == ["unplayed-library-song"],
                    "When sonic matches come from a recent album, autoplay should find an unplayed album in the library.")
        let songSeed = Track(id: "song-sim-seed", title: "Song Seed", artist: "Seed Artist", albumId: "seed-album-2",
                             duration: 210, genre: "Indie Rock", year: 2022)
        let songPicks = try await server.relatedTracks(to: songSeed, recentlyPlayed: [songSeed], excluding: [], limit: 1)
        try require(songPicks.first?.id == "song-similar-match",
                    "Autoplay should use song-level getSimilarSongs matches ahead of random fallback.")
        _ = try await server.relatedTracks(to: songSeed, recentlyPlayed: [songSeed], excluding: [], limit: 1)
        let (genreCountData, _) = try await URLSession.shared.data(from: origin.appendingPathComponent("genre-request-count"))
        let genreCount = try JSONDecoder().decode(Int.self, from: genreCountData)
        try require(genreCount == 1, "Genre lists should be cached across autoplay requests.")
        print("Autoplay Navidrome fallback passed.")
    }

    static func relayChecks() async throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let relay = try await DLNARelay.prepare(resource: DLNAResource(source: file, contentType: "audio/flac", suffix: "flac"),
                                               peer: "127.0.0.1", headerTimeout: .milliseconds(400))
        defer { relay.stop() }
        let url = try await relay.start()
        var stalled: [Int32] = []
        defer { for fd in stalled { close(fd) } }
        for _ in 0..<12 {
            let fd = try connectRelay(url)
            stalled.append(fd)
            let incoming = Array("GET ".utf8)
            _ = incoming.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        }
        for fd in stalled {
            var connection = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&connection, 1, 2_000)
            var byte: UInt8 = 0
            try require(ready == 1 && recv(fd, &byte, 1, 0) <= 0,
                        "Each incomplete header should be closed by the relay deadline.")
        }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-15", forHTTPHeaderField: "Range")
        let (body, reply) = try await URLSession.shared.data(for: request)
        try require((reply as? HTTPURLResponse)?.statusCode == 206 && body.count == 16,
                    "A valid range must still work after the stalled connection is closed.")
        print("Relay deadline and byte range passed.")
    }

    static func connectRelay(_ url: URL, receiveBuffer: Int32? = nil) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try require(fd >= 0, "Fixture socket could not open.")
        if var receiveBuffer {
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
        }
        var peer = sockaddr_in()
        peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        peer.sin_family = sa_family_t(AF_INET)
        peer.sin_port = UInt16(url.port!).bigEndian
        _ = inet_pton(AF_INET, "127.0.0.1", &peer.sin_addr)
        let connected = withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            throw CheckFailure("Fixture client could not reach the local relay.")
        }
        return fd
    }

    static func relayHandoffBackpressureCheck(_ origin: URL) async throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac")
        let original = try Data(contentsOf: file)
        let source = origin.appendingPathComponent("buffered-flac")
        let relay = try await DLNARelay.prepare(resource: DLNAResource(source: source, contentType: "audio/flac", suffix: "flac"),
                                               peer: "127.0.0.1", fullyBuffered: true, stallLimit: .milliseconds(250))
        defer { relay.stop() }
        relay.setAwaitingHandoff(true)
        let url = try await relay.start()
        let fd = try connectRelay(url, receiveBuffer: 16_384)
        defer { close(fd) }
        let request = Data("GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
        let sent = request.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        try require(sent == request.count, "The renderer fixture could not request the queued stream.")
        // A renderer may open the next stream early and leave its receive window full.
        // Each wait outlasts the relay's stall limit unless the relay has a reason to hold on.
        try await ContinuousClock().sleep(for: .milliseconds(320))
        relay.setAwaitingHandoff(false)
        try await ContinuousClock().sleep(for: .milliseconds(150))
        relay.noteReceiverProgress()
        try await ContinuousClock().sleep(for: .milliseconds(150))
        // A paused receiver stops reading for as long as the listener likes.
        relay.setPaused(true)
        try await ContinuousClock().sleep(for: .milliseconds(320))
        try require(!relay.needsRestartAfterPause, "A pause must keep the receiver’s audio connection.")
        relay.setPaused(false)
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            var connection = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&connection, 1, 1_000)
            if ready <= 0 { continue }
            let received = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if received <= 0 { break }
            response.append(contentsOf: buffer.prefix(received))
        }
        guard let headers = response.range(of: Data("\r\n\r\n".utf8)) else {
            throw CheckFailure("Queued audio did not return an HTTP response.")
        }
        try require(response.suffix(from: headers.upperBound) == original,
                    "Buffered FLAC must survive pausing reads during prefetch, while playback advances, and through a pause.")
        print("Queued receiver backpressure and FLAC integrity passed.")
    }

    static func renderer(_ origin: URL, route: String) async throws -> DLNARenderer {
        let endpoint = origin.appendingPathComponent(route).appendingPathComponent("description")
        guard let device = await DLNARenderer.reconnect(endpoint, expectedID: "A001AD00-ABCD-4000-8000-D00100000001")
        else { throw CheckFailure("Could not connect to fixture renderer.") }
        return device
    }

    struct Counts: Decodable, Sendable {
        let loads: Int
        let plays: Int
        let stops: Int
        let playedOld: Bool
        let nextLoads: Int
        let pauses: Int
        let polls: Int
        let seeks: Int
    }

    static func counts(_ origin: URL, route: String) async throws -> Counts {
        let (body, _) = try await URLSession.shared.data(from: origin.appendingPathComponent(route).appendingPathComponent("counts"))
        return try JSONDecoder().decode(Counts.self, from: body)
    }

    @MainActor private static func runRecoveryRoute(
        _ origin: URL, resource: DLNAResource, route: String, loads: Int, plays: Int
    ) async throws {
        let clock = TestClock()
        let device = try await renderer(origin, route: route)
        let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", clock: clock)
        defer { relay.stop() }
        let stream = try await relay.start()
        let sample = try await driveTask(clock, origin: origin, route: route) {
            try await device.startAfterDenonWake(stream, mime: resource.mime, title: "Fixture", artist: nil,
                relay: relay, wokeAt: clock.now.advanced(by: .seconds(-15)),
                commandTimeout: 0.2, clock: clock, didSubmit: {})
        }
        let count = try await counts(origin, route: route)
        try require(sample.belongs(to: stream) && (sample.position ?? 0) > 0,
                    "Recovery must verify advancing position for the chosen stream.")
        try require(count.loads == loads && count.plays == plays && !count.playedOld,
                    "Unexpected commands or the wrong stream played in \(route).")
        print("Receiver recovery passed:", route)
    }

    static func recoveryChecks(_ origin: URL) async throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: file, contentType: "audio/flac", suffix: "flac")
        let cases: [(String, Int, Int)] = [("missing-uri", 2, 1), ("missing-play", 1, 2), ("lost-reply", 1, 1)]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (route, loads, plays) in cases {
                group.addTask {
                    try await runRecoveryRoute(origin, resource: resource, route: route, loads: loads, plays: plays)
                }
            }
            try await group.waitForAll()
        }
    }

    @MainActor static func replacementCheck(_ origin: URL) async throws {
        for route in ["replace", "pause", "switch-output"] {
            let clock = TestClock()
            let device = try await renderer(origin, route: route)
            let session = DLNAPlaybackSession(clock: clock)
            let file = URL(fileURLWithPath: CommandLine.arguments[2])
            let resource = DLNAResource(source: file, contentType: "audio/flac", suffix: "flac")
            var abandonedCompleted = false
            let first = Track(id: "first", title: "First")
            let second = Track(id: "second", title: "Second")
            session.start(PlaybackQueue.Entry(track: first), resource: resource, on: device, at: 0) { _ in abandonedCompleted = true }
            let reached = try await waitUntil(timeout: .seconds(4)) {
                try await counts(origin, route: route).plays > 0
            }
            try require(reached, "The first Play did not reach the test receiver.")
            try require(session.cancelStart(), "The pending playback should be cancellable.")
            try await release(origin, route: route)
            await session.whenIdle()
            if route == "replace" {
                try await driveTask(clock, origin: origin, route: route) {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        session.start(PlaybackQueue.Entry(track: second), resource: resource, on: device, at: 0) { result in
                            continuation.resume(with: result.map { _ in () })
                        }
                    }
                }
            }
            let state = try await counts(origin, route: route)
            try require(!abandonedCompleted && state.stops == 1 && state.plays == (route == "replace" ? 2 : 1),
                        "Cancelled playback must stop once and never complete or retry.")
            session.stopTransport()
            print("Pending playback cancellation passed:", route)
        }
    }

    @MainActor static func handoffCheck(_ origin: URL, playing: Bool) async throws {
        let route = playing ? "handoff" : "stopped-handoff"
        let clock = TestClock()
        let device = try await renderer(origin, route: route)
        let session = DLNAPlaybackSession(clock: clock)
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: file, contentType: "audio/flac", suffix: "flac")
        let first = Track(id: "first", title: "First")
        let second = Track(id: "second", title: "Second")
        defer { session.stopTransport(); session.clearUpcoming() }
        let started = try await driveTask(clock, origin: origin, route: route) {
            try await withCheckedThrowingContinuation { continuation in
                session.start(PlaybackQueue.Entry(track: first), resource: resource, on: device, at: 0) { continuation.resume(with: $0) }
            }
        }
        let next = PlaybackQueue.Entry(track: second)
        session.prepareUpcoming(next, resource: resource, device: device)
        let ready = try await waitUntil(timeout: .seconds(5)) { session.hasQueueUpdate }
        try require(ready, "The next relay did not become ready.")
        await session.updateQueue(on: device)
        guard let armed = session.armed else { throw CheckFailure("The receiver did not arm the next relay.") }
        let stream = armed.stream
        try require(stream != started.stream, "Queued audio must have its own URL.")
        _ = try await URLSession.shared.data(from: origin.appendingPathComponent(route).appendingPathComponent("advance"))
        if playing {
            try await tick(origin, route: route, milliseconds: 1_000)
            let sample = try await device.playbackSample(clock: clock)
            try require(sample.confirmsNativeHandoff(to: stream) && session.adopt(armed.upcoming),
                        "The session must adopt the receiver’s advancing native transition.")
        } else {
            let premature = try await device.playbackSample(clock: clock)
            try require(premature.state == "PLAYING" && premature.belongs(to: stream) &&
                        !premature.confirmsNativeHandoff(to: stream),
                        "A PLAYING reply at 0:00 must leave the next stream armed for recovery.")
            _ = try await URLSession.shared.data(from: origin.appendingPathComponent(route).appendingPathComponent("stall"))
            let sample = try await device.playbackSample(clock: clock)
            try require(!sample.confirmsStoppedHandoff(to: stream, nearEnd: false),
                        "Do not restart a different stream during the current song.")
            try require(!sample.confirmsStoppedHandoff(to: started.stream, nearEnd: true),
                        "An unrelated receiver URI must not count as a handoff.")
            try require(sample.confirmsStoppedHandoff(to: stream, nearEnd: true),
                        "Recognize when the receiver switched to the queued stream and stayed stopped.")
            let recovered = try await driveTask(clock, origin: origin, route: route) {
                try await withCheckedThrowingContinuation { continuation in
                    session.start(next, resource: resource, on: device, at: 0) { continuation.resume(with: $0) }
                }
            }
            try require(recovered.sample.state == "PLAYING" && recovered.sample.belongs(to: recovered.stream)
                        && recovered.stream != stream,
                        "Explicitly starting queued audio must use a fresh URL, independent of the prefetched connection.")
        }
        let count = try await counts(origin, route: route)
        try require(count.plays == (playing ? 1 : 2) && count.stops == 0,
                    "The receiver should receive an extra Play only when the native handoff stalls.")
        print(playing ? "Native receiver handoff passed." : "Stopped next-track handoff passed.")
    }

    @MainActor static func falseStartCheck(_ origin: URL) async throws {
        let clock = TestClock()
        let device = try await renderer(origin, route: "false-start-paused")
        let source = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: source, contentType: "audio/flac", suffix: "flac")
        let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", clock: clock)
        defer { relay.stop() }
        let stream = try await relay.start()
        _ = try await URLSession.shared.data(from: stream)
        try require(relay.audioTransferStarted, "The fixture must simulate a receiver that has already read audio.")
        let zeroDuration = DLNAPlaybackSample(state: "PLAYING", trackURI: stream.absoluteString, position: 0, duration: 0)
        try require(!zeroDuration.confirmsStart(of: stream, at: 0, elapsed: .seconds(1)),
                    "A receiver reporting zero duration must still show progress.")
        do {
            _ = try await driveTask(clock) {
                try await device.startPlayback(stream, mime: resource.mime, title: "Skipped Track",
                                               artist: nil, resumeAt: 0, relay: relay, clock: clock)
            }
            throw CheckFailure("PLAYING at 0:00 before a pause must not count as a successful start.")
        } catch let failure as DLNAStartTimeout {
            try require(failure.sample?.pausedBeforeProgress == true && failure.errorDescription != nil,
                        "A receiver that immediately pauses before advancing must surface a start error.")
        }
        let count = try await counts(origin, route: "false-start-paused")
        try require(count.plays == 1 && count.stops == 0,
                    "An explicit pause must not be overridden by another Play.")
        print("False receiver start reports an error.")
    }

    @MainActor static func slowPositionCheck(_ origin: URL) async throws {
        let route = "slow-position"
        let clock = TestClock()
        let device = try await renderer(origin, route: route)
        let source = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: source, contentType: "audio/flac", suffix: "flac")
        let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", clock: clock)
        defer { relay.stop() }
        let stream = try await relay.start()
        let result = try await driveTask(clock, origin: origin, route: route) {
            try await device.startPlayback(stream, mime: resource.mime, title: "Slow position",
                                           artist: nil, resumeAt: 0, relay: relay, clock: clock)
        }
        if result.relay !== relay { result.relay.stop() }
        let count = try await counts(origin, route: route)
        try require(result.stream == stream && (result.sample.position ?? 0) >= 1 && count.loads == 1 && count.plays == 1,
                    "A late playback clock must confirm the original stream without loading it again.")
        print("Delayed receiver position confirms the original Play.")
    }

    @MainActor static func slowTransitionCheck(_ origin: URL) async throws {
        let route = "slow-transition"
        let clock = TestClock()
        let device = try await renderer(origin, route: route)
        let source = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: source, contentType: "audio/flac", suffix: "flac")
        let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", clock: clock)
        defer { relay.stop() }
        let stream = try await relay.start()
        let result = try await driveTask(clock, origin: origin, route: route) {
            try await device.startPlayback(stream, mime: resource.mime, title: "Slow transition",
                                           artist: nil, resumeAt: 0, relay: relay, clock: clock)
        }
        if result.relay !== relay { result.relay.stop() }
        let count = try await counts(origin, route: route)
        try require(result.stream == stream && count.loads == 1 && count.plays == 1,
                    "A receiver still buffering the requested stream must not be loaded again.")
        print("A receiver buffering the requested stream keeps its original Play.")
    }

    @MainActor static func sleepPauseCheck(_ origin: URL) async throws {
        let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
        for (route, limit, resumes) in [("sleep-pause", Duration.seconds(300), true), ("sleep-stay-paused", .zero, false)] {
            let clock = TestClock()
            let receiver = try await renderer(origin, route: route)
            let library = Library(clock: clock)
            library.sleepResumeLimit = limit
            library.addDiscoveredOutput(receiver)
            library.selectOutput(receiver)
            library.files = [Track(id: path, title: "Playing at sleep", duration: 30)]
            library.play(library.files)
            _ = try await drive(clock, origin: origin, route: route) { library.playing }
            try require(library.playing, "The fixture cast must be playing before the Mac sleeps.")
            library.systemWillSleep()
            var count = try await counts(origin, route: route)
            try require(!library.playing && count.pauses == 1, "System sleep must pause the receiver before audio stops arriving.")
            library.systemDidWake(displayAwake: false)
            await clock.advance(by: .milliseconds(600))
            try require(!library.playing, "A wake with the display off must leave the receiver paused.")
            library.systemDidWake(displayAwake: true)
            if resumes {
                _ = try await drive(clock, origin: origin, route: route) { library.playing && !library.outputBusy }
            } else {
                await clock.advance(by: .seconds(2))
            }
            count = try await counts(origin, route: route)
            try require(library.playing == resumes && count.loads == 1 && count.plays == (resumes ? 2 : 1),
                        resumes ? "A short sleep must resume the same stream without loading it again."
                                : "A long sleep must leave the receiver paused.")
            library.selectOutput(nil)
        }
        print("System sleep pauses the receiver and a short sleep resumes it.")
    }

    @MainActor static func cruisePollingCheck(_ origin: URL) async throws {
        let route = "cruise"
        let clock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let library = Library(clock: clock)
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
        library.files = [Track(id: path, title: "Steady track", duration: 30)]
        library.play(library.files)
        _ = try await drive(clock, origin: origin, route: route) { library.position >= 6 }
        try await clock.waitForSleepers()
        let began = (position: library.position, polls: try await counts(origin, route: route).polls)
        _ = try await drive(clock, origin: origin, route: route, maxVirtual: .seconds(6)) { false }
        try await clock.waitForSleepers()
        let polls = try await counts(origin, route: route).polls - began.polls
        try require(library.playing && polls <= 3 && library.position >= began.position + 5,
                    "Mid-track, the receiver should be asked every few seconds while the clock keeps moving.")
        library.selectOutput(nil)
        print("Steady playback asks the receiver less often and keeps the clock moving.")
    }

    @MainActor static func queueSelectionCheck(_ origin: URL) async throws {
        let route = "slow-queue-update"
        let clock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let library = Library(clock: clock)
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
        let first = Track(id: path, title: "Current")
        let intervening = Track(id: path + "#repeated", title: "Intervening")
        let chosen = Track(id: intervening.id, title: "Chosen")
        library.play([first])
        try require(library.current == nil, "Playback must reject a local file that the user has not imported.")
        library.files = [first, intervening, chosen]
        library.play(library.files)
        _ = try await drive(clock, origin: origin, route: route) {
            try await counts(origin, route: route).nextLoads > 0
        }
        try require(library.outputBusy && library.canRequestPlayback,
                    "Queue rows must remain usable while the receiver preloads its next track.")
        let selectedID = library.queue[2].id
        library.requestPlayback(.queued(selectedID))
        library.changeUpcoming(selectedID, by: -1)
        try await release(origin, route: route)
        _ = try await drive(clock, origin: origin, route: route) {
            library.playbackQueue.currentID == selectedID && library.playing
        }
        let count = try await counts(origin, route: route)
        try require(library.playbackQueue.currentID == selectedID && library.current?.title == chosen.title
                    && library.playing && count.loads == 2 && count.plays == 2,
                    "A queue click during preloading must start the selected track exactly once.")
        let folder = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("dropout-reports", isDirectory: true)
        let pollsBeforeMark = count.polls
        let markTask = Task { @MainActor in await library.markDropout(directory: folder) }
        try await clock.waitForSleepers(2)
        // Step one polling tick and wait for the post-mark sample before finishing the 3s observation window.
        try await tick(origin, route: route, milliseconds: 1_000)
        await clock.advance(by: .seconds(1))
        let sampledAfterMark = try await waitUntil(timeout: .seconds(4)) {
            try await counts(origin, route: route).polls > pollsBeforeMark
        }
        try require(sampledAfterMark, "Receiver poll should record a sample after the dropout mark.")
        try await tick(origin, route: route, milliseconds: 2_000)
        await clock.advance(by: .seconds(2))
        await markTask.value
        guard let capture = library.dropoutCapture else { throw CheckFailure("No dropout report was saved.") }
        let file = try capture.get()
        let data = try Data(contentsOf: file)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let report = try decoder.decode(PlaybackDiagnostics.Report.self, from: data)
        let captured = try await counts(origin, route: route)
        try require(report.mark.title == chosen.title && report.mark.output == receiver.name
                    && report.mark.playing && report.mark.positionSeconds != nil,
                    "The marker should save the track, output, and position at the time of the click.")
        try require(report.events.contains { $0.kind == .receiverSample && $0.time < report.mark.time }
                    && report.events.contains { $0.kind == .receiverSample && $0.time >= report.mark.time
                        && $0.stream == report.mark.stream && $0.transport == "PLAYING" && $0.expectedStream == true },
                    "A report should preserve position samples from before and after the marker.")
        try require(!String(decoding: data, as: UTF8.self).contains("127.0.0.1")
                    && !String(decoding: data, as: UTF8.self).contains("file:"),
                    "A report should omit stream URLs and local file paths.")
        try require(captured.loads == count.loads && captured.plays == count.plays && captured.stops == count.stops,
                    "Marking a dropout must leave the receiver’s playback commands alone.")
        _ = try await waitUntil(timeout: .seconds(3)) { !library.outputBusy }
        library.toggle()
        try require(library.outputBusy && library.outputCommandQuiet && !library.playing && library.canRequestPlayback,
                    "Pausing must update the play/pause state immediately without dimming controls or flashing a busy label.")
        _ = try await waitUntil(timeout: .seconds(3)) { try await counts(origin, route: route).pauses > 0 }
        try await release(origin, route: route)
        _ = try await waitUntil(timeout: .seconds(3)) { !library.outputBusy }
        try require(!library.playing && !library.outputBusy, "The receiver should finish pausing.")
        library.toggle()
        try require(library.outputBusy && library.outputCommandQuiet && library.playing && library.canRequestPlayback,
                    "Resuming must update the play/pause state immediately without dimming controls or flashing a busy label.")
        _ = try await waitUntil(timeout: .seconds(3)) { !library.outputBusy }
        try require(library.playing && !library.outputBusy, "The receiver should finish resuming.")
        library.selectOutput(nil)
        print("Queue selection survives an in-flight receiver update.")
        print("Dropout report captures receiver samples without interrupting playback.")
    }

    @MainActor static func rapidSkipCheck(_ origin: URL) async throws {
        for (route, whilePreloading) in [("rapid-skip", false), ("rapid-skip-preload", true)] {
            let clock = TestClock()
            let receiver = try await renderer(origin, route: route)
            let library = Library(clock: clock)
            library.addDiscoveredOutput(receiver)
            library.selectOutput(receiver)
            let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
            library.files = (1...3).map { Track(id: path, title: "Skip Track \($0)") }
            library.play(library.files)
            if whilePreloading {
                _ = try await drive(clock, origin: origin, route: route) {
                    try await counts(origin, route: route).nextLoads > 0
                }
                try require(library.outputBusy && library.playing, "The receiver should be preloading the next track.")
            } else {
                _ = try await drive(clock, origin: origin, route: route) { library.playing }
                try require(library.playing && !library.outputBusy, "The first track should be playing before the skips.")
            }
            library.next()
            if whilePreloading {
                try require(library.canAdvance, "The second skip should be available before the first finishes.")
                library.next()
                try await release(origin, route: route)
            } else {
                // The first skip must be in flight before the user presses Next again.
                let reachedSecond = try await waitUntil(timeout: .seconds(4)) {
                    try await counts(origin, route: route).plays >= 2
                }
                try require(reachedSecond && library.preparingCast, "The second track should still be starting.")
                try require(library.canAdvance, "The second skip should be available before the first finishes.")
                library.next()
                try await release(origin, route: route)
            }
            _ = try await drive(clock, origin: origin, route: route) {
                library.current?.title == "Skip Track 3" && library.playing
            }
            let count = try await counts(origin, route: route)
            try require(library.current?.title == "Skip Track 3" && library.playing
                        && count.plays == (whilePreloading ? 2 : 3),
                        "Two Next actions should land on the third track from either receiver state.")
            library.selectOutput(nil)
        }
        print("Two quick skips reach the correct track during start and receiver preloading.")
    }

    @MainActor static func catalogShuffleCheck(_ origin: URL) async throws {
        let route = "slow-catalog-update"
        let clock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let library = Library(clock: clock)
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
        let original = [Track(id: path, title: "Original"), Track(id: path + "#old", title: "Old Next")]
        let catalog = [Track(id: path + "#one", title: "Shuffle One"), Track(id: path + "#two", title: "Shuffle Two")]
        library.files = original + catalog
        library.play(original)
        _ = try await drive(clock, origin: origin, route: route) {
            try await counts(origin, route: route).nextLoads > 0
        }
        try require(library.outputBusy && library.canRequestPlayback, "Shuffle must be available during receiver queue updates.")
        library.shuffle(catalog)
        try await release(origin, route: route)
        _ = try await drive(clock, origin: origin, route: route) {
            library.current.map { catalog.map(\.id).contains($0.id) } ?? false && library.playing
        }
        let count = try await counts(origin, route: route)
        try require(library.playing && Set(library.queue.map { $0.track.id }) == Set(catalog.map(\.id))
                    && count.loads == 2 && count.plays == 2,
                    "One Shuffle click during a receiver update must replace the queue and start the new catalog once.")
        library.selectOutput(nil)
        print("Shuffle survives an in-flight receiver queue update.")
    }

    @MainActor static func endClockResetCheck(_ origin: URL) async throws {
        let route = "end-clock-reset"
        let clock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let library = Library(clock: clock)
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
        let first = Track(id: path, title: "Finishing track", duration: 30)
        let second = Track(id: path + "#next", title: "Queued track", duration: 30)
        library.files = [first, second]
        library.play(library.files)
        _ = try await drive(clock, origin: origin, route: route) {
            library.current?.id == second.id && library.playing
        }
        let count = try await counts(origin, route: route)
        try require(library.current?.id == second.id && library.playing && library.notice == nil && count.plays == 2,
                    "A reset to 0:00 before STOPPED must preserve the end position and start the queued track once.")
        library.selectOutput(nil)
        print("Receiver clock reset at track end advances the queue.")
    }

    @MainActor static func pausedQueueRestoreCheck(_ origin: URL) async throws {
        guard let defaults = UserDefaults(suiteName: "local.teacup.checkpoint-fixture") else {
            throw CheckFailure("No fixture preferences available.")
        }
        let server = try Server(address: origin.absoluteString, username: "checkpoint", password: "fixture-password",
                                allowLocalHTTP: true)
        let otherServer = try Server(address: origin.absoluteString, username: "other-account", password: "fixture-password",
                                     allowLocalHTTP: true)
        let track = Track(id: "repeated", title: "Repeated", duration: 120)
        let upcoming = Track(id: "upcoming", title: "Upcoming")
        var queue = PlaybackQueue()
        queue.replace(with: [track, track, upcoming], startingAt: 1, shuffle: false)
        let checkpoint = PlaybackCheckpoint(queue: queue, serverID: server.historyKey, position: 39,
                                            repeatMode: .one, shuffle: true)
        defaults.set(try JSONEncoder().encode(checkpoint), forKey: PlaybackCheckpoint.key)
        let library = Library(settings: Settings(defaults: defaults), persistsCheckpoint: true)
        try await library.connect(otherServer, remember: false)
        try require(library.queue.isEmpty && !library.playing && library.macAudioPlayer.currentItem == nil,
                    "An account change must not expose a different account’s queue.")
        try await library.connect(server, remember: false)
        try require(library.queue.map(\.id) == queue.entries.map(\.id)
                    && library.playbackQueue.currentID == queue.entries[1].id && library.position == 39
                    && !library.playing && library.macAudioPlayer.currentItem == nil,
                    "Restore the same duplicate occurrence and position without preparing or playing audio.")
        let automatic = library.playbackQueue.next(repeatMode: library.repeatMode, automatic: true, autoplay: [])
        let manual = library.playbackQueue.next(repeatMode: library.repeatMode, automatic: false, autoplay: [])
        try require(library.shuffleEnabled && automatic?.id == queue.entries[1].id && manual?.id == queue.entries[2].id,
                    "Repeat-one must repeat the same entry automatically while manual Next advances.")
        library.seek(27)
        let reopened = Library(settings: Settings(defaults: defaults), persistsCheckpoint: true)
        try await reopened.connect(server, remember: false)
        try require(reopened.position == 27 && !reopened.playing && reopened.macAudioPlayer.currentItem == nil,
                    "A manual seek in the restored queue must save the new paused position.")
        print("Queue checkpoint restores the exact occurrence and position paused for its own account.")
    }

    @MainActor static func macPlaybackRetryCheck(_ origin: URL) async throws {
        let suiteName = "local.teacup.mac-retry.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("No fixture preferences available.")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let library = Library(settings: Settings(defaults: defaults))
        library.selectOutput(nil)
        library.server = try Server(address: origin.absoluteString, username: "tester", password: "fixture-password",
                                    allowLocalHTTP: true)
        library.play([Track(id: "broken-fixture", title: "Broken audio")])
        guard let failedItem = library.macAudioPlayer.currentItem else { throw CheckFailure("Missing Mac audio item.") }
        _ = try await waitUntil(timeout: .seconds(10)) { library.notice != nil }
        try require(failedItem.status == .failed && !library.playing && library.notice != nil,
                    "An unreadable Mac stream must visibly stop with a playback warning (status=\(failedItem.status.rawValue), error=\(String(describing: failedItem.error)), playing=\(library.playing), notice=\(String(describing: library.notice))).")
        library.toggle()
        try require(library.macAudioPlayer.currentItem != nil && library.macAudioPlayer.currentItem !== failedItem,
                    "Play after failure must create a fresh audio item.")
        print("Mac playback retries a failed audio item.")
    }

    @MainActor static func outputSwitchingIntegrationCheck(_ origin: URL) async throws {
        let suiteName = "local.teacup.output-switch-fixture"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("No fixture preferences available.")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let route = "switch-loop"
        let clock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let library = Library(settings: Settings(defaults: defaults), clock: clock)
        defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
        let flac = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac").standardizedFileURL
        let track = Track(id: flac.absoluteString, title: "Switch Loop Track", duration: 27)
        library.files = [track]
        library.addDiscoveredOutput(receiver)

        // 1. Mac -> DLNA -> Mac -> DLNA -> Mac settled cycle
        library.play([track])
        let mac1 = try await waitUntil(timeout: .seconds(4)) {
            library.playing && library.macAudioPlayer.timeControlStatus != .paused
        }
        try require(mac1 && library.renderer == nil, "Track must start playing on Mac.")

        // Mac -> DLNA (1st)
        library.selectOutput(receiver)
        let dlna1 = try await drive(clock, origin: origin, route: route) {
            library.renderer == receiver && library.playing && !library.outputBusy
        }
        try require(dlna1 && library.player.items().isEmpty && library.macAudioPlayer.rate == 0,
                    "Mac -> DLNA (1st) must play on DLNA and stop Mac audio.")

        // DLNA -> Mac (1st)
        library.selectOutput(nil)
        let mac2 = try await drive(clock, origin: origin, route: route) {
            library.renderer == nil && !library.outputBusy
        }
        try require(mac2 && library.playing && library.macAudioPlayer.rate > 0,
                    "DLNA -> Mac (1st) must continue playing on Mac.")

        // Advance virtual clock >8s on Mac (simulating normal listening / AirPlay playback before switching back to DLNA).
        // Bug 2 / Bug 1: stale outputVerifiedAt must NOT silently drop a click on a verified receiver!
        await clock.advance(by: .seconds(10))
        library.selectOutput(receiver)
        let dlna2 = try await drive(clock, origin: origin, route: route) {
            library.renderer == receiver && library.playing && !library.outputBusy
        }
        try require(dlna2 && library.player.items().isEmpty && library.macAudioPlayer.rate == 0,
                    "Mac/AirPlay -> DLNA after >8s must switch to DLNA and stop local Mac playback.")

        // DLNA -> Mac (2nd)
        library.selectOutput(nil)
        let mac3 = try await drive(clock, origin: origin, route: route) {
            library.renderer == nil && !library.outputBusy
        }
        try require(mac3 && library.playing && library.macAudioPlayer.rate > 0,
                    "DLNA -> Mac (2nd) must continue playing on Mac.")

        // 2. Bug 1: Switching Mac -> DLNA (while still starting / preparingCast) -> Mac must preserve playing state!
        library.selectOutput(receiver)
        try require(library.preparingCast && library.renderer == receiver, "DLNA should be starting.")
        try require(library.player.items().isEmpty && library.macAudioPlayer.rate == 0,
                    "Local Mac player must be stopped and empty as soon as DLNA starts.")
        library.selectOutput(nil)
        let macAfterStartingCancel = try await drive(clock, origin: origin, route: route) {
            library.renderer == nil && !library.outputBusy
        }
        try require(macAfterStartingCancel && library.playing && library.macAudioPlayer.rate > 0,
                    "Switching DLNA (while starting) -> Mac must keep playback playing on Mac.")

        print("Output switching Mac <-> DLNA loop and mid-start switch preserved playback.")
    }

    @MainActor static func dlnaLocalSilenceCheck(_ origin: URL) async throws {
        let suiteName = "local.teacup.dlna-silence-fixture"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("No fixture preferences available.")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let flac = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac").standardizedFileURL
        let first = Track(id: flac.absoluteString, title: "FLAC One", duration: 30)
        let second = Track(id: flac.absoluteString + "#2", title: "FLAC Two", duration: 30)

        // Start on Mac with 2-track gapless queue, then switch to DLNA and play across natural track end.
        let route = "end-clock-reset-silence"
        let clock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let library = Library(settings: Settings(defaults: defaults), clock: clock)
        defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
        library.files = [first, second]
        library.addDiscoveredOutput(receiver)

        library.play([first, second])
        let startedMac = try await waitUntil(timeout: .seconds(4)) {
            library.playing && library.player.items().count >= 1
        }
        try require(startedMac, "Must start on Mac before switching to DLNA.")

        library.selectOutput(receiver)
        try require(library.player.items().isEmpty && library.macAudioPlayer.rate == 0,
                    "Switching from Mac (gapless queue) to DLNA must empty and pause AVQueuePlayer immediately.")
        let startedDLNA = try await drive(clock, origin: origin, route: route) {
            library.renderer == receiver && library.playing && !library.outputBusy
        }
        try require(startedDLNA && library.player.items().isEmpty && library.macAudioPlayer.rate == 0,
                    "While casting Track 1 on DLNA, AVQueuePlayer must stay empty and paused.")

        // Advance through natural track end (end-clock-reset transitions to Track 2).
        let advancedDLNA = try await drive(clock, origin: origin, route: route) {
            library.current?.id == second.id && library.playing
        }
        try require(advancedDLNA && library.player.items().isEmpty && library.macAudioPlayer.rate == 0
                    && library.macAudioPlayer.timeControlStatus == .paused,
                    "Across natural track end on DLNA, AVQueuePlayer must remain completely empty and paused.")

        // Also verify native handoff adoption leaves AVQueuePlayer empty and paused.
        if let token = library.playback.activeToken {
            let third = Track(id: flac.absoluteString + "#3", title: "FLAC Three", duration: 30)
            library.files.append(third)
            library.enqueue([third], next: true)
            let armedEntry = library.queue.last!
            let armedStream = URL(string: "http://127.0.0.1:9123/next.flac")!
            let sample = DLNAPlaybackSample(state: "PLAYING", trackURI: armedStream.absoluteString,
                                            position: 1, duration: 30, sampledAt: clock.now)
            library.dispatch(.outputSampled(token: token, sample: sample, armedEntry: armedEntry,
                                            armedStream: armedStream, hasQueueUpdate: false))
            try require(library.current?.id == third.id && library.player.items().isEmpty
                        && library.macAudioPlayer.rate == 0,
                        "Across native DLNA handoff adoption, AVQueuePlayer must remain empty and paused.")
        }
        print("DLNA cast keeps local AVQueuePlayer empty and silent across natural track end and handoff.")
    }

    @MainActor static func macTestAudioMutedCheck() async throws {
        let suiteName = "local.teacup.muted-audio-fixture"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("No fixture preferences available.")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let flac = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac").standardizedFileURL
        let first = Track(id: flac.absoluteString, title: "Muted One", duration: 27,
                          replayGain: Track.ReplayGain(trackGain: 3.0, trackPeak: nil))
        let second = Track(id: flac.absoluteString + "#2", title: "Muted Two", duration: 27,
                           replayGain: Track.ReplayGain(trackGain: -2.0, trackPeak: nil))

        let library = Library(settings: Settings(defaults: defaults))
        defer { library.stopMacOutput() }
        try require(!library.audioOutputEnabled, "TEACUP_TEST builds must disable Mac audio output by default.")
        library.files = [first, second]
        library.macTransition = .crossfade
        library.play([first, second])

        let started = try await waitUntil(timeout: .seconds(4)) {
            library.playing && library.macAudioPlayer.timeControlStatus != .paused
        }
        try require(started, "Mac playback scenario must start playing.")
        try require(library.activeMacPlayers.count == 2,
                    "Crossfade playback must create both the main and overlap AVQueuePlayer.")

        // Exercise volume, ReplayGain, seek, and pause/resume to ensure nothing can unmute test players.
        library.volume = 1.0
        library.adjustVolume(by: -0.1)
        library.replayGainEnabled.toggle()
        library.replayGainEnabled.toggle()
        library.seek(5)
        library.toggle()
        library.toggle()

        let players = library.activeMacPlayers
        try require(!players.isEmpty && players.allSatisfy { $0.isMuted && $0.volume == 0 },
                    "Every AVPlayer owned by Library in TEACUP_TEST must stay muted with volume 0.")

        // Production path (audioOutputEnabled: true) remains unmuted without playing any item.
        let prod = Library(settings: Settings(defaults: defaults), audioOutputEnabled: true)
        try require(!prod.macAudioPlayer.isMuted && prod.macAudioPlayer.volume > 0,
                    "Production audioOutputEnabled path must keep AVPlayer unmuted.")
        print("Test builds mute every Library AVPlayer across Mac playback, crossfade, volume, and ReplayGain.")
    }

    struct FreezeResult: Decodable, Sendable { let position: Int }

    static func freeze(_ origin: URL, route: String, state: String = "PLAYING", clearURI: Bool = false) async throws -> Int {
        var components = URLComponents(url: origin.appendingPathComponent(route).appendingPathComponent("freeze"),
                                       resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "clear_uri", value: clearURI ? "1" : "0")
        ]
        let (body, _) = try await URLSession.shared.data(from: components.url!)
        return try JSONDecoder().decode(FreezeResult.self, from: body).position
    }

    @MainActor static func dlnaSilentStallFrozenPlayingCheck(_ origin: URL) async throws {
        let route = "silent-stall-playing"
        let testClock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let library = Library(clock: testClock)
        defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
        let flac = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac").standardizedFileURL
        library.files = [Track(id: flac.absoluteString, title: "Stalling Track", duration: 30)]
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        library.play(library.files)

        let cruising = try await drive(testClock, origin: origin, route: route) {
            library.playing && library.position >= 6
        }
        try require(cruising, "Fixture cast must reach mid-track playback before freezing.")

        let frozenPos = Double(try await freeze(origin, route: route, state: "PLAYING"))
        let frozenAt = testClock.now
        let interrupted = try await drive(testClock, origin: origin, route: route, maxVirtual: .seconds(15)) {
            !library.playing && library.notice != nil
        }
        let expectedNotice = "\(receiver.name) stopped at \(clock(frozenPos)). Press Play to resume."
        try require(interrupted && !library.playing && library.playback.interruptedPosition == frozenPos
                    && library.position == frozenPos && library.notice == expectedNotice
                    && frozenAt.duration(to: testClock.now) <= .seconds(12),
                    "Frozen PLAYING RelTime must interrupt at \(clock(frozenPos)) with notice; got playing=\(library.playing), pos=\(library.position), int=\(String(describing: library.playback.interruptedPosition)), notice=\(String(describing: library.notice)).")

        // Subsequent frozen PLAYING polls must NOT flip Teacup back to playing.
        _ = try await drive(testClock, origin: origin, route: route, maxVirtual: .seconds(6)) { false }
        try require(!library.playing && library.playback.interruptedPosition == frozenPos && library.notice == expectedNotice,
                    "Continued frozen PLAYING samples must keep the session interrupted.")

        // Pressing Play restarts from the interrupted position.
        library.toggle()
        let resumed = try await drive(testClock, origin: origin, route: route) {
            library.playing && !library.outputBusy
        }
        let count = try await counts(origin, route: route)
        try require(resumed && library.playing && library.notice == nil && library.position >= frozenPos
                    && count.loads == 2 && count.plays == 2,
                    "Play after silent stall must restart the track from \(clock(frozenPos)).")
        print("Silent DLNA stall (frozen PLAYING RelTime) interrupts and resumes cleanly.")
    }

    @MainActor static func dlnaSilentStallTransferTimeoutCheck(_ origin: URL) async throws {
        let route = "silent-stall-timeout"
        let testClock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let library = Library(clock: testClock)
        library.dlna.relayStallLimit = .milliseconds(250)
        defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
        let flac = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac").standardizedFileURL
        library.files = [Track(id: flac.absoluteString, title: "Timeout Track", duration: 30)]
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        library.play(library.files)

        let playing = try await drive(testClock, origin: origin, route: route) {
            library.playing && library.position >= 4
        }
        try require(playing, "Fixture cast must be playing before simulating relay timeout.")
        guard let traceID = library.dlna.relay?.traceID else {
            throw CheckFailure("Expected active DLNARelay during playback.")
        }

        let beforeFreeze = Date.now
        let frozenPos = Double(try await freeze(origin, route: route, state: "PLAYING"))
        // Take 1 poll so lastRawPosition matches frozenPos (well below the 5-poll frozen-RelTime threshold).
        let pollsBefore = try await counts(origin, route: route).polls
        _ = try await drive(testClock, origin: origin, route: route, maxVirtual: .seconds(2)) {
            try await counts(origin, route: route).polls > pollsBefore
        }

        // Wait for the real DLNARelay writeWatchdog to time out and drop the stalled TCP connection.
        let timedOut = try await waitUntil(timeout: .seconds(3)) {
            PlaybackDiagnostics.shared.recentTransferFault(stream: traceID, since: beforeFreeze)?.trigger == .transferFailed
        }
        try require(timedOut, "DLNARelay writeWatchdog must record .receiverWriteTimedOut when the receiver stops reading.")

        // One poll timer tick must deliver .outputTransferFailed and interrupt immediately (before 5 stalled polls).
        let interrupted = try await drive(testClock, origin: origin, route: route, maxVirtual: .seconds(2)) {
            !library.playing && library.notice != nil
        }
        let expectedNotice = "\(receiver.name) stopped at \(clock(frozenPos)). Press Play to resume."
        try require(interrupted && !library.playing && library.playback.interruptedPosition == frozenPos
                    && library.position == frozenPos && library.notice == expectedNotice,
                    "Relay write timeout must interrupt playback immediately at \(clock(frozenPos)); got playing=\(library.playing), pos=\(library.position), int=\(String(describing: library.playback.interruptedPosition)), notice=\(String(describing: library.notice)).")

        library.toggle()
        let resumed = try await drive(testClock, origin: origin, route: route) {
            library.playing && !library.outputBusy
        }
        try require(resumed && library.playing && library.notice == nil && library.position >= frozenPos,
                    "Play after relay write timeout must restart from \(clock(frozenPos)).")
        print("DLNA relay write timeout interrupts playback immediately and resumes cleanly.")
    }

    @MainActor static func dlnaSilentStallStoppedCheck(_ origin: URL) async throws {
        let flac = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac").standardizedFileURL
        for (route, clearURI) in [("silent-stall-stopped", false), ("silent-stall-stopped-other-uri", true)] {
            let testClock = TestClock()
            let receiver = try await renderer(origin, route: route)
            let library = Library(clock: testClock)
            defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
            library.files = [Track(id: flac.absoluteString, title: "Stopped Track", duration: 30)]
            library.addDiscoveredOutput(receiver)
            library.selectOutput(receiver)
            library.play(library.files)

            let playing = try await drive(testClock, origin: origin, route: route) {
                library.playing && library.position >= 6
            }
            try require(playing, "Fixture cast must reach mid-track playback for \(route).")
            let lastRaw: Double = {
                if case .active(let session) = library.playback.phase, let raw = session.polling?.lastRawPosition {
                    return raw
                }
                return library.position
            }()
            let frozenPos = Double(try await freeze(origin, route: route, state: "STOPPED", clearURI: clearURI))
            let expectedPos = clearURI ? lastRaw : max(lastRaw, frozenPos)

            let interrupted = try await drive(testClock, origin: origin, route: route, maxVirtual: .seconds(10)) {
                !library.playing && library.notice != nil
            }
            let expectedNotice = "\(receiver.name) stopped at \(clock(expectedPos)). Press Play to resume."
            try require(interrupted && !library.playing && library.playback.interruptedPosition == expectedPos
                        && library.position == expectedPos && library.notice == expectedNotice,
                        "Mid-track STOPPED (\(route)) must interrupt at \(clock(expectedPos)); got playing=\(library.playing), pos=\(library.position), int=\(String(describing: library.playback.interruptedPosition)), notice=\(String(describing: library.notice)).")

            library.toggle()
            let resumed = try await drive(testClock, origin: origin, route: route) {
                library.playing && !library.outputBusy
            }
            try require(resumed && library.playing && library.notice == nil && library.position >= expectedPos,
                        "Play after STOPPED (\(route)) must restart from \(clock(expectedPos)).")
        }
        print("Mid-track DLNA STOPPED (same URI and cleared URI) interrupts and resumes cleanly.")
    }

    @MainActor static func dlnaDelayedNextArmCheck(_ origin: URL) async throws {
        let route = "delayed-arm"
        let testClock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let library = Library(clock: testClock)
        defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
        let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
        let first = Track(id: path, title: "Long Track One", duration: 180)
        let second = Track(id: path + "#2", title: "Long Track Two", duration: 180)
        library.files = [first, second]
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        library.play([first, second])

        let started = try await drive(testClock, origin: origin, route: route) {
            library.playing && !library.outputBusy
        }
        try require(started, "Long DLNA track must start playing.")

        // Early in a 3-minute track (first 20s), Teacup must NOT prefetch or send SetNextAVTransportURI.
        _ = try await drive(testClock, origin: origin, route: route, maxVirtual: .seconds(20)) { false }
        let earlyCounts = try await counts(origin, route: route)
        try require(earlyCounts.nextLoads == 0 && library.dlna.upcoming == nil && library.dlna.armed == nil,
                    "Early in a 3-minute DLNA track, SetNextAVTransportURI must not arm yet (nextLoads=\(earlyCounts.nextLoads)).")

        // Seeking into the last 45s of the track (140s / 180s, after >15s elapsed) arms the next track cleanly.
        library.seek(140)
        let armed = try await drive(testClock, origin: origin, route: route, maxVirtual: .seconds(10)) {
            try await counts(origin, route: route).nextLoads > 0 && library.dlna.armed != nil
        }
        let lateCounts = try await counts(origin, route: route)
        try require(armed && lateCounts.nextLoads == 1 && library.dlna.armed?.entry.track.id == second.id,
                    "Approaching the end of a DLNA track must prepare and arm SetNextAVTransportURI once.")
        print("DLNA delays next-track preparation and SetNextAVTransportURI until approaching track end.")
    }

    static func flacOffsetSliceCheck() async throws {
        let flac = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac").standardizedFileURL
        let resource = DLNAResource(source: flac, contentType: "audio/flac", suffix: "flac")
        let target = 13.5
        let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", resumeAt: target)
        defer { relay.stop() }
        try require(relay.startOffset >= 12.5 && relay.startOffset <= target,
                    "FLAC slice must start at a frame boundary at or just before \(target)s, got \(relay.startOffset)s.")
        try require(relay.byteCount < relay.sourceByteCount && relay.byteCount > 0,
                    "Sliced FLAC relay must serve fewer bytes than the original file.")

        let streamURL = try await relay.start()
        let (slicedData, response) = try await URLSession.shared.data(from: streamURL)
        let http = response as? HTTPURLResponse
        try require(http?.statusCode == 200 && UInt64(slicedData.count) == relay.byteCount,
                    "Sliced FLAC HTTP response must match relay.byteCount.")

        // Also verify HTTP Range 206 across the header/body boundary.
        var rangeReq = URLRequest(url: streamURL)
        rangeReq.setValue("bytes=0-127", forHTTPHeaderField: "Range")
        let (partialData, partialResp) = try await URLSession.shared.data(for: rangeReq)
        try require((partialResp as? HTTPURLResponse)?.statusCode == 206 && partialData == slicedData.prefix(128),
                    "Sliced FLAC Range 206 across header/body boundary must match full GET bytes.")

        // Verify macOS CoreAudio / AVAssetReader decodes the sliced FLAC cleanly with exact remaining duration.
        let tempURL = flac.deletingLastPathComponent().appendingPathComponent("sliced-decode-check.flac")
        try slicedData.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let asset = AVURLAsset(url: tempURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let audioTrack = tracks.first else { throw CheckFailure("Sliced FLAC had no decodable audio track.") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        try require(reader.startReading(), "AVAssetReader failed to start reading sliced FLAC.")
        var totalDecodedBytes = 0
        while let sampleBuffer = output.copyNextSampleBuffer() {
            if let block = CMSampleBufferGetDataBuffer(sampleBuffer) {
                totalDecodedBytes += CMBlockBufferGetDataLength(block)
            }
        }
        try require(reader.status == .completed,
                    "AVAssetReader failed decoding sliced FLAC: \(String(describing: reader.error)).")
        let sourceDuration = try await AVURLAsset(url: flac).load(.duration).seconds
        let decodedSeconds = Double(totalDecodedBytes) / (44_100.0 * 4.0)
        let expectedRemaining = sourceDuration - relay.startOffset
        try require(abs(decodedSeconds - expectedRemaining) < 0.1,
                    "Decoded sliced FLAC duration \(decodedSeconds)s != expected \(expectedRemaining)s.")
        print("FLAC frame-boundary slice decodes bit-accurately with exact remaining duration.")
    }

    @MainActor static func dlnaOffsetResumeCheck(_ origin: URL) async throws {
        let suiteName = "local.teacup.offset-resume-fixture"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("No fixture preferences available.")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let flac = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac").standardizedFileURL
        // 1. Option (a): Real FLAC resume via frame-boundary slice (ZERO Seek SOAP calls!).
        do {
            let route = "flac-slice-resume"
            let testClock = TestClock()
            let receiver = try await renderer(origin, route: route)
            let library = Library(settings: Settings(defaults: defaults), clock: testClock)
            defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
            let track = Track(id: flac.absoluteString, title: "Sliced FLAC", duration: 27)
            library.files = [track]
            library.addDiscoveredOutput(receiver)
            library.play([track])
            let macReady = try await waitUntil(timeout: .seconds(4)) { library.playing }
            try require(macReady, "Must start on Mac before seeking and switching to DLNA.")
            library.seek(12)
            _ = try await waitUntil(timeout: .seconds(4)) { !library.playback.isLocalSeeking }

            library.selectOutput(receiver)
            let resumedOnDLNA = try await drive(testClock, origin: origin, route: route) {
                library.renderer == receiver && library.playing && !library.outputBusy
            }
            let c1 = try await counts(origin, route: route)
            let offset = library.dlna.relay?.startOffset ?? 0
            try require(resumedOnDLNA && c1.loads == 1 && c1.plays == 1 && c1.seeks == 0
                        && offset >= 11 && offset <= 12.5 && library.position >= 12,
                        "FLAC resume on DLNA must use offset slice with 0 Seek calls (seeks=\(c1.seeks), offset=\(offset), pos=\(library.position)).")

            // Forward seek (>= streamOffset) sends a relative Seek to the receiver and maps back to true position.
            library.seek(20)
            let soughtForward = try await drive(testClock, origin: origin, route: route, maxVirtual: .seconds(6)) {
                !library.outputBusy && library.expectedSeekPosition == nil && library.position >= 19
            }
            let c2 = try await counts(origin, route: route)
            try require(soughtForward && c2.seeks == 1 && c2.loads == 1,
                        "Forward seek on sliced stream must send 1 relative Seek without reloading (seeks=\(c2.seeks), loads=\(c2.loads)).")

            // Backward seek (< streamOffset) restarts cleanly via a fresh FLAC slice at 3s with NO extra Seek call.
            library.seek(3)
            let soughtBack = try await drive(testClock, origin: origin, route: route, maxVirtual: .seconds(8)) {
                library.playing && !library.outputBusy && library.position < 8
            }
            let c3 = try await counts(origin, route: route)
            let newOffset = library.dlna.relay?.startOffset ?? 0
            try require(soughtBack && c3.loads == 2 && c3.seeks == 1 && newOffset >= 2 && newOffset <= 3.5,
                        "Backward seek before slice start must re-slice cleanly without Seek (loads=\(c3.loads), seeks=\(c3.seeks), offset=\(newOffset)).")
        }

        // 2. Option (b) fallback: Non-FLAC / unslicable file uses pre-Play Seek if accepted,
        // and falls back cleanly to post-Play Seek if rejected with UPnP 701.
        let fakeAudio = URL(fileURLWithPath: CommandLine.arguments[2])
        for (route, expectedSeeks) in [("pre-seek", 1), ("reject-pre-seek", 2)] {
            defaults.removePersistentDomain(forName: suiteName)
            let testClock = TestClock()
            let receiver = try await renderer(origin, route: route)
            let library = Library(settings: Settings(defaults: defaults), clock: testClock)
            defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
            let track = Track(id: fakeAudio.absoluteString, title: "Fallback Track", duration: 30)
            library.files = [track]
            library.addDiscoveredOutput(receiver)
            library.selectOutput(receiver)
            // Restore paused at 12s then press Play to trigger resumeAt = 12s on unslicable audio.
            let entry = PlaybackQueue.Entry(track: track)
            var q = PlaybackQueue()
            _ = q.replace(with: [track], startingAt: 0, shuffle: false)
            library.dispatch(.restoreCheckpoint(PlaybackCheckpoint(queue: q, serverID: nil, position: 12, repeatMode: .off, shuffle: false)))
            _ = entry
            library.toggle()
            let started = try await drive(testClock, origin: origin, route: route) {
                library.playing && !library.outputBusy
            }
            let c = try await counts(origin, route: route)
            try require(started && c.loads == 1 && c.plays == 1 && c.seeks == expectedSeeks && library.position >= 12,
                        "Fallback resume (\(route)) expected seeks=\(expectedSeeks), got seeks=\(c.seeks), pos=\(library.position).")
        }
        print("DLNA resume uses FLAC offset slicing (0 seeks) and pre-Play Seek fallback cleanly.")
    }

    static func equalizerTapSafetyCheck() throws {
        let format = AudioStreamBasicDescription(
            mSampleRate: 44_100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        func runProcess(
            tap: EqualizerTap,
            samples: inout [Float],
            frames: CMItemCount,
            flags: MTAudioProcessingTapFlags = 0,
            sourceStatus: OSStatus = noErr,
            initialOutCount: CMItemCount? = nil,
            initialOutFlags: MTAudioProcessingTapFlags = 0
        ) -> (outCount: CMItemCount, outFlags: MTAudioProcessingTapFlags) {
            var outCount = initialOutCount ?? frames
            var outFlags = initialOutFlags
            samples.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(raw.count),
                        mData: raw.baseAddress
                    )
                )
                tap.process(&list, frames: frames, flags: flags, sourceStatus: sourceStatus,
                            outCount: &outCount, outFlags: &outFlags)
            }
            return (outCount, outFlags)
        }

        // 1. Failed source read must zero garbage buffer, outCount, and outFlags.
        let failTap = EqualizerTap([6, 3, 0, -2, 4])
        failTap.prepare(format)
        var garbage: [Float] = [0.75, -0.5, 0.9, -0.8]
        let failRes = runProcess(tap: failTap, samples: &garbage, frames: 4,
                                 sourceStatus: -12780, initialOutCount: 4, initialOutFlags: 0xFF)
        try require(failRes.outCount == 0 && failRes.outFlags == 0 && garbage.allSatisfy { $0 == 0 },
                    "Failed source read must zero audio buffer, outCount, and outFlags.")

        // 2. Non-finite sample (NaN/Inf) at EOF must not poison biquad state into rail static on subsequent samples.
        let nanTap = EqualizerTap([6, 3, 0, 3, 6])
        nanTap.prepare(format)
        var poisoned: [Float] = [0.1, .nan, 0, 0, 0, 0]
        _ = runProcess(tap: nanTap, samples: &poisoned, frames: 6)
        try require(poisoned.allSatisfy { $0.isFinite && abs($0) < 0.5 },
                    "NaN sample must not poison EQ biquad state into full-scale static (got \(poisoned)).")

        // 3. StartOfStream must clear prior biquad ringing so it cannot bleed into a new stream.
        let resetTap = EqualizerTap([12, 0, 0, 0, 0])
        resetTap.prepare(format)
        var impulse: [Float] = [1.0, 0, 0, 0]
        _ = runProcess(tap: resetTap, samples: &impulse, frames: 4)
        var freshSilence: [Float] = [0, 0, 0, 0]
        _ = runProcess(tap: resetTap, samples: &freshSilence, frames: 4, flags: kMTAudioProcessingTapFlag_StartOfStream)
        try require(freshSilence.allSatisfy { $0 == 0 },
                    "StartOfStream must reset EQ filter state so prior ringing cannot bleed (got \(freshSilence)).")

        // 4. Short / zero frame counts at EndOfStream must succeed cleanly with finite outputs.
        var shortBuf: [Float] = [0.25, -0.25, 0.5, 0.5]
        _ = runProcess(tap: resetTap, samples: &shortBuf, frames: 4,
                       flags: kMTAudioProcessingTapFlag_EndOfStream, initialOutCount: 2)
        try require(shortBuf.allSatisfy { $0.isFinite }, "Short EOF buffer must stay finite.")
        var zeroBuf: [Float] = [0, 0]
        _ = runProcess(tap: resetTap, samples: &zeroBuf, frames: 2,
                       flags: kMTAudioProcessingTapFlag_EndOfStream, initialOutCount: 0)
        try require(zeroBuf.allSatisfy { $0 == 0 }, "Zero-frame EOF buffer must stay silent.")
    }

    static func collaborationCreditsCheck() throws {
        // 1. OpenSubsonic `artists` array decoded on Track & Album maps each artist with its own ID.
        let trackJSON = """
        {
          "id": "storm-2",
          "title": "STORM II",
          "artist": "GENER8ION; Yung Lean",
          "artistId": "ar-gen",
          "album": "STORM",
          "albumId": "al-storm",
          "artists": [
            {"id": "ar-gen", "name": "GENER8ION"},
            {"id": "ar-lean", "name": "Yung Lean"}
          ]
        }
        """
        let decodedTrack = try JSONDecoder().decode(Track.self, from: Data(trackJSON.utf8))
        let trackCredits = decodedTrack.creditedArtists
        try require(trackCredits.map(\.name) == ["GENER8ION", "Yung Lean"]
                    && trackCredits.map(\.artistID) == ["ar-gen", "ar-lean"],
                    "Track with OpenSubsonic artists array must map each credited artist with its ID (got \(trackCredits)).")

        let stubAlbum = Album(stubFrom: decodedTrack)
        try require(stubAlbum?.creditedArtists == trackCredits,
                    "Album stub from Track must preserve individual credited artists.")

        // 2. Combined `;` display string without `artists` array splits into separate navigable credits.
        let semicolonOnly = Track(id: "s1", title: "STORM II", artist: "GENER8ION; Yung Lean", artistId: "ar-combined")
        let semicolonCredits = semicolonOnly.creditedArtists
        try require(semicolonCredits.map(\.name) == ["GENER8ION", "Yung Lean"]
                    && semicolonCredits.allSatisfy { $0.artistID == nil },
                    "Combined semicolon artist string must split into separate credits without reusing the combined ID.")

        // 3. Single artist in `artists` array while `artist` has additional semicolon collaborator preserves primary ID.
        let partialArtists = Track(
            id: "s2", title: "STORM II", artist: "GENER8ION; Yung Lean", artistId: "ar-gen",
            artists: [Artist(id: "ar-gen", name: "GENER8ION", coverArt: nil, albumCount: nil, musicBrainzId: nil)]
        )
        let partialCredits = partialArtists.creditedArtists
        try require(partialCredits.map(\.name) == ["GENER8ION", "Yung Lean"]
                    && partialCredits.map(\.artistID) == ["ar-gen", nil],
                    "Partial artists array + semicolon display must preserve primary ID and include collaborator.")

        // 4. Single-ID artist name containing `&` ("Simon & Garfunkel") must NOT be split!
        let duo = Track(id: "sg1", title: "The Sound of Silence", artist: "Simon & Garfunkel", artistId: "ar-sg")
        let duoCredits = duo.creditedArtists
        try require(duoCredits.count == 1 && duoCredits[0].name == "Simon & Garfunkel" && duoCredits[0].artistID == "ar-sg",
                    "Single-ID duo name like 'Simon & Garfunkel' must not be split (got \(duoCredits)).")

        // 5. Explicit `feat.` splits guests while preserving a duo name before `feat.`.
        let featured = Track(id: "f1", title: "Guest Track", artist: "Simon & Garfunkel feat. Pharrell & Nile", artistId: "ar-sg")
        try require(featured.creditedArtists.map(\.name) == ["Simon & Garfunkel", "Pharrell", "Nile"],
                    "Explicit feat. must split featured collaborators cleanly (got \(featured.creditedArtists)).")

        // 6. Unlinked display list (no artistId) splits on `,` and ` & `.
        let unlinked = Track(id: "u1", title: "Collab", artist: "GENER8ION, Yung Lean & 070 Shake", artistId: nil)
        try require(unlinked.creditedArtists.map(\.name) == ["GENER8ION", "Yung Lean", "070 Shake"],
                    "Unlinked multi-artist list must split on commas and ampersands (got \(unlinked.creditedArtists)).")
    }

    static func collaborationLyricsCheck() async throws {
        let storm = Track(
            id: "storm-2", title: "STORM II", artist: "GENER8ION; Yung Lean", album: "STORM",
            duration: 185, artistId: "ar-gen",
            artists: [
                Artist(id: "ar-gen", name: "GENER8ION", coverArt: nil, albumCount: nil, musicBrainzId: nil),
                Artist(id: "ar-lean", name: "Yung Lean", coverArt: nil, albumCount: nil, musicBrainzId: nil)
            ]
        )

        // 1. Query candidate order: primary credited artist first, then collaborator, comma-joined, then raw string.
        let candidates = LyricsCatalog.artistQueryCandidates(for: storm)
        try require(candidates == ["GENER8ION", "Yung Lean", "GENER8ION, Yung Lean", "GENER8ION; Yung Lean"],
                    "Collaboration lyrics candidates must try primary artist first (got \(candidates)).")

        // 2. Solo artist produces only one candidate (no extra requests).
        let solo = Track(id: "sg", title: "The Sound of Silence", artist: "Simon & Garfunkel", artistId: "ar-sg")
        try require(LyricsCatalog.artistQueryCandidates(for: solo) == ["Simon & Garfunkel"],
                    "Solo/duo artist with single ID must keep a single lyrics candidate.")

        // 3. Matching accepts primary, collaborator, comma/ampersand forms, and rejects unrelated covers.
        try require(LyricsCatalog.artistMatches(entryArtist: "GENER8ION", for: storm), "Must match primary artist.")
        try require(LyricsCatalog.artistMatches(entryArtist: "Yung Lean", for: storm), "Must match collaborator.")
        try require(LyricsCatalog.artistMatches(entryArtist: "GENER8ION, Yung Lean", for: storm), "Must match comma form.")
        try require(LyricsCatalog.artistMatches(entryArtist: "GENER8ION & Yung Lean", for: storm), "Must match ampersand form.")
        try require(!LyricsCatalog.artistMatches(entryArtist: "Random Cover Band", for: storm), "Must reject unrelated artist.")

        // 4. Full lookup finds lyrics when LRCLIB only indexes under the second credited artist ("Yung Lean").
        var exactQueries: [String] = []
        let foundByCollaborator = try await LyricsCatalog.lookup(
            storm,
            fetchExact: { query in
                let artist = query.first { $0.name == "artist_name" }?.value ?? ""
                exactQueries.append(artist)
                guard artist == "Yung Lean" else { return nil }
                return LyricsCatalog.Entry(
                    trackName: "STORM II", artistName: "Yung Lean", albumName: "STORM",
                    duration: 185, instrumental: false, plainLyrics: "Thunder in the night", syncedLyrics: nil
                )
            },
            fetchSearch: { _ in [] }
        )
        guard case .lyrics(let lyrics) = foundByCollaborator, lyrics.lines.first?.value == "Thunder in the night" else {
            throw CheckFailure("Lyrics lookup must retry credited artists and return match.")
        }
        try require(exactQueries == ["GENER8ION", "Yung Lean"],
                    "Lookup must query primary artist first and stop once collaborator matches (got \(exactQueries)).")

        // 5. Search fallback deduplicates normalized forms and matches ampersand-formatted LRCLIB search hits.
        var searchQueries: [String] = []
        let foundBySearch = try await LyricsCatalog.lookup(
            storm,
            fetchExact: { _ in nil },
            fetchSearch: { query in
                let artist = query.first { $0.name == "artist_name" }?.value ?? ""
                searchQueries.append(artist)
                guard artist == "GENER8ION" else { return [] }
                return [
                    LyricsCatalog.Entry(
                        trackName: "STORM II", artistName: "GENER8ION & Yung Lean", albumName: "STORM",
                        duration: 185, instrumental: false, plainLyrics: nil, syncedLyrics: "[00:01.00]Storm rises"
                    )
                ]
            }
        )
        guard case .lyrics(let synced) = foundBySearch, synced.synced, synced.lines.first?.value == "Storm rises" else {
            throw CheckFailure("Lyrics search fallback must match differently separated collaboration credits.")
        }
        try require(searchQueries == ["GENER8ION"], "Search must stop on first matching candidate.")
    }

    @MainActor static func libraryCollaborationSplitCheck(_ origin: URL) async throws {
        let server = try Server(address: origin.absoluteString, username: "collab-tester", password: "fixture-password",
                                allowLocalHTTP: true)
        let library = Library()
        library.server = server

        let directory = try await library.loadArtistDirectory()
        let names = Set(directory.artists.map(\.name))
        let ids = Set(directory.artists.map(\.id))

        // 1. Compound collaborations are hidden; standalone & unsplit duo remain visible.
        try require(!names.contains("deadmau5 & Lights") && !ids.contains("ar-deadmau5-lights"),
                    "Compound 'deadmau5 & Lights' must be hidden from Artists list.")
        try require(!names.contains("Emma Louise & Flume") && !ids.contains("ar-emma-flume"),
                    "Compound 'Emma Louise & Flume' must be hidden from Artists list.")
        try require(names.contains("Simon & Garfunkel") && ids.contains("ar-simon-garfunkel"),
                    "Protected duo 'Simon & Garfunkel' must stay visible in Artists list.")

        guard let deadmau5 = directory.artist(id: "ar-deadmau5") else {
            throw CheckFailure("Expected Deadmau5 in ArtistDirectory.")
        }
        guard let flume = directory.artist(id: "ar-flume") else {
            throw CheckFailure("Expected Flume in ArtistDirectory.")
        }
        guard let simon = directory.artist(id: "ar-simon-garfunkel") else {
            throw CheckFailure("Expected Simon & Garfunkel in ArtistDirectory.")
        }
        guard let lights = directory.artist(named: "Lights") else {
            throw CheckFailure("Expected synthetic 'Lights' artist in ArtistDirectory.")
        }
        guard let emmaLouise = directory.artist(named: "Emma Louise") else {
            throw CheckFailure("Expected synthetic 'Emma Louise' artist in ArtistDirectory.")
        }

        // Merged album counts in the Artists list.
        try require(deadmau5.albumCount == 3, "Deadmau5 merged albumCount must be 3 (got \(String(describing: deadmau5.albumCount))).")
        try require(flume.albumCount == 3, "Flume merged albumCount must be 3 (got \(String(describing: flume.albumCount))).")
        try require(simon.albumCount == 2, "Simon & Garfunkel albumCount must stay 2 (got \(String(describing: simon.albumCount))).")
        try require(ArtistDirectory.isSyntheticID(lights.id) && lights.albumCount == 1,
                    "Synthetic Lights row must have a synthetic ID and albumCount 1 (got \(lights)).")
        try require(ArtistDirectory.isSyntheticID(emmaLouise.id) && emmaLouise.albumCount == 1,
                    "Synthetic Emma Louise row must have a synthetic ID and albumCount 1 (got \(emmaLouise)).")

        // 2. Deadmau5's page fetches own + compound albums concurrently and includes the collaboration album.
        let deadmau5Page = try await library.loadArtistPage(for: deadmau5)
        let dmAlbumIDs = Set(deadmau5Page.albums.map(\.id))
        try require(dmAlbumIDs == ["al-dm-1", "al-dm-2", "al-dm-lights"],
                    "Deadmau5's page must contain own + collaboration albums (got \(dmAlbumIDs)).")
        if let collabAlbum = deadmau5Page.albums.first(where: { $0.id == "al-dm-lights" }) {
            try require(collabAlbum.section(for: deadmau5, directory: directory) == .album,
                        "Collaboration album must appear under Albums (not Featured On) on Deadmau5's page.")
        }

        let flumePage = try await library.loadArtistPage(for: flume)
        try require(Set(flumePage.albums.map(\.id)) == ["al-flume-1", "al-flume-2", "al-emma-flume"],
                    "Flume's page must include 'Emma Louise & Flume' album.")

        // 3. Synthetic "Lights" opens cleanly and shows the collaboration album under its own name.
        let lightsPage = try await library.loadArtistPage(for: lights)
        try require(lightsPage.artist.name == "Lights" && lightsPage.artist.id == lights.id,
                    "Synthetic artist page must keep synthetic name and ID (got \(lightsPage.artist)).")
        try require(lightsPage.albums.map(\.id) == ["al-dm-lights"],
                    "Synthetic Lights page must load the collaboration album (got \(lightsPage.albums.map(\.id))).")
        try require(lightsPage.albums[0].section(for: lights, directory: directory) == .album,
                    "Collaboration album must appear under Albums on synthetic Lights page.")

        // 3b. Overlapping albums returned by both own and compound IDs are deduplicated by album ID.
        let dupDir = ArtistDirectory(rawArtists: [
            Artist(id: "ar-dup-main", name: "DupMain", coverArt: nil, albumCount: 2, musicBrainzId: nil),
            Artist(id: "ar-dup-collab", name: "DupMain & DupGuest", coverArt: nil, albumCount: 2, musicBrainzId: nil)
        ])
        let dupPage = try await server.artistPage(for: dupDir.artist(id: "ar-dup-main")!, directory: dupDir)
        try require(dupPage.albums.map(\.id) == ["al-dup-shared", "al-dup-solo", "al-dup-extra"]
                    && dupPage.artist.albumCount == 3,
                    "Concurrent multi-source artist fetch must deduplicate albums by ID (got \(dupPage.albums.map(\.id))).")

        // 4. Track & album credits split into two clickable credits; clicking opens Deadmau5 and synthetic Lights.
        let albumDetail = try await server.request("getAlbum", ["id": "al-dm-lights"]).album
        guard let collabTrack = albumDetail?.song?.first, let collabRecord = albumDetail?.record else {
            throw CheckFailure("Expected fixture album and track for 'al-dm-lights'.")
        }
        let trackCredits = collabTrack.creditedArtists(using: directory)
        try require(trackCredits.map(\.name) == ["deadmau5", "Lights"],
                    "Collaboration track credits must split into ['deadmau5', 'Lights'] (got \(trackCredits)).")
        try require(trackCredits[0].artistID == "ar-deadmau5" && trackCredits[1].artistID == lights.id,
                    "Split credits must link to real Deadmau5 ID and synthetic Lights ID (got \(trackCredits)).")
        try require(collabRecord.creditedArtists(using: directory) == trackCredits,
                    "Album credits must split identically to track credits.")

        await library.openArtist(trackCredits[0].name, id: trackCredits[0].artistID, catalogID: trackCredits[0].catalogID)
        try require(library.route.key == .artist("ar-deadmau5"), "Clicking first credit must open Deadmau5.")
        await library.openArtist(trackCredits[1].name, id: trackCredits[1].artistID, catalogID: trackCredits[1].catalogID)
        try require(library.route.key == .artist(lights.id), "Clicking second credit must open synthetic Lights.")

        // Simon & Garfunkel track credits remain unsplit.
        let sgTrack = try await server.request("getAlbum", ["id": "al-sg-1"]).album?.song?.first
        guard let sgTrack else { throw CheckFailure("Expected fixture track for 'al-sg-1'.") }
        let sgCredits = sgTrack.creditedArtists(using: directory)
        try require(sgCredits.count == 1 && sgCredits[0].name == "Simon & Garfunkel" && sgCredits[0].artistID == "ar-simon-garfunkel",
                    "Simon & Garfunkel track must remain a single unsplit credit (got \(sgCredits)).")

        // 5. Lyrics candidates include primary piece first, then collaborator, then original compound string.
        let candidates = LyricsCatalog.artistQueryCandidates(for: collabTrack, directory: directory)
        try require(candidates.first == "deadmau5"
                    && candidates.contains("Lights")
                    && candidates.last == "deadmau5 & Lights"
                    && (candidates.firstIndex(of: "Lights") ?? Int.max) < (candidates.firstIndex(of: "deadmau5 & Lights") ?? -1),
                    "Lyrics candidates must list primary piece, then collaborators, then original compound (got \(candidates)).")
        try require(LyricsCatalog.artistMatches(entryArtist: "deadmau5", for: collabTrack, directory: directory)
                    && LyricsCatalog.artistMatches(entryArtist: "Lights", for: collabTrack, directory: directory)
                    && LyricsCatalog.artistMatches(entryArtist: "deadmau5 & Lights", for: collabTrack, directory: directory)
                    && !LyricsCatalog.artistMatches(entryArtist: "Unrelated Band", for: collabTrack, directory: directory),
                    "Lyrics matching must accept split pieces and compound name while rejecting unrelated artists.")

        let (lyricsResult, queriedArtists) = try await runCollaborationLyricsLookup(collabTrack, directory: directory)
        guard case .lyrics(let foundLyrics) = lyricsResult, foundLyrics.lines.first?.value == "Hold onto the summer" else {
            throw CheckFailure("Lyrics lookup with ArtistDirectory must find lyrics indexed under a split collaborator.")
        }
        try require(queriedArtists == ["deadmau5", "Lights"],
                    "Lyrics lookup must try primary artist 'deadmau5' before 'Lights' (got \(queriedArtists)).")
        try require(LyricsCatalog.artistQueryCandidates(for: sgTrack, directory: directory) == ["Simon & Garfunkel"],
                    "Protected duo must keep a single lyrics candidate.")
    }

    private static func runCollaborationLyricsLookup(
        _ track: Track,
        directory: ArtistDirectory
    ) async throws -> (LyricsCatalog.Result, [String]) {
        var queriedArtists: [String] = []
        let result = try await LyricsCatalog.lookup(
            track,
            directory: directory,
            fetchExact: { query in
                let artist = query.first { $0.name == "artist_name" }?.value ?? ""
                queriedArtists.append(artist)
                guard artist == "Lights" else { return nil }
                return LyricsCatalog.Entry(
                    trackName: "When the Summer Dies", artistName: "Lights", albumName: "When the Summer Dies",
                    duration: 215, instrumental: false, plainLyrics: "Hold onto the summer", syncedLyrics: nil
                )
            },
            fetchSearch: { _ in [] }
        )
        return (result, queriedArtists)
    }

    static func artistDirectoryUnitAndPropertyChecks() throws {
        func artist(_ id: String, _ name: String, albums: Int? = 1, cover: String? = nil) -> Artist {
            Artist(id: id, name: name, coverArt: cover, albumCount: albums, musicBrainzId: nil)
        }

        // 0. Multi-word library names stay whole inside a larger collaboration, and stay standalone themselves.
        do {
            let dir = ArtistDirectory(rawArtists: [
                artist("ab", "Above & Beyond"),
                artist("avb", "Armin van Buuren"),
                artist("c", "Above & Beyond & Armin van Buuren"),
                artist("sg", "Simon & Garfunkel")
            ])
            try require(dir.compoundIDs == ["c"],
                        "Only the three-way collaboration is a compound; 'Above & Beyond' and 'Simon & Garfunkel' stay whole.")
            try require(dir.artist(named: "Above") == nil && dir.artist(named: "Beyond") == nil,
                        "Splitting must not invent 'Above' or 'Beyond' artists.")
            try require(dir.sourceIDs(for: dir.artist(id: "ab")!) == ["ab", "c"]
                        && dir.sourceIDs(for: dir.artist(id: "avb")!) == ["avb", "c"],
                        "Both whole names must gain the collaboration's albums.")
        }

        // 1. All supported collaboration separators split when at least one piece matches a standalone artist.
        let separators = [" & ", ", ", " x ", " X ", " + ", " vs ", " vs. ", " with ", " and "]
        for (idx, sep) in separators.enumerated() {
            let raw = [
                artist("a1", "Deadmau5", albums: 2),
                artist("c1", "deadmau5\(sep)Guest\(idx)", albums: 1)
            ]
            let dir = ArtistDirectory(rawArtists: raw)
            try require(dir.compoundIDs == ["c1"], "Separator '\(sep)' must classify compound as collaboration.")
            try require(dir.artist(id: "c1") == nil, "Hidden compound for '\(sep)' must not appear in visible artists.")
            try require(dir.artist(id: "a1")?.albumCount == 3, "Standalone albumCount must merge for '\(sep)'.")
            try require(dir.sourceIDs(for: dir.artist(id: "a1")!) == ["a1", "c1"], "Extra source ID must attach for '\(sep)'.")
            guard let synth = dir.artist(named: "Guest\(idx)") else {
                throw CheckFailure("Synthetic row missing for separator '\(sep)'.")
            }
            try require(ArtistDirectory.isSyntheticID(synth.id) && dir.sourceIDs(for: synth) == ["c1"],
                        "Synthetic row must be backed by compound for '\(sep)'.")
            let credits = dir.credits(forArtistID: "c1", name: nil) ?? []
            try require(credits.map(\.name) == ["deadmau5", "Guest\(idx)"]
                        && credits[0].artistID == "a1" && credits[1].artistID == synth.id,
                        "Credits mismatch for separator '\(sep)': \(credits)")
        }

        // 2. Protected multi-word band/duo names whose pieces match no standalone artist stay unchanged.
        let protectedNames = [
            "Simon & Garfunkel",
            "Above & Beyond",
            "Florence and the Machine",
            "Earth, Wind & Fire",
            "Tyler, The Creator",
            "The xx",
            "X Ambassadors",
            "Malcolm X",
            "R&B",
            "Witherspoon",
            "Android"
        ]
        let protectedRaw = [artist("dm", "Deadmau5", albums: 2)] + protectedNames.enumerated().map {
            artist("p-\($0.offset)", $0.element, albums: 2)
        }
        let protectedDir = ArtistDirectory(rawArtists: protectedRaw)
        try require(protectedDir.compoundIDs.isEmpty,
                    "Protected band names must never be split (got \(protectedDir.compoundIDs)).")
        for (i, name) in protectedNames.enumerated() {
            let kept = protectedDir.artist(id: "p-\(i)")
            try require(kept?.name == name && protectedDir.sourceIDs(for: kept!) == ["p-\(i)"],
                        "Protected name '\(name)' must stay intact.")
        }

        // 3. Case-insensitive and diacritic-insensitive matching + merging synthetic rows across compounds.
        let mergedDir = ArtistDirectory(rawArtists: [
            artist("c-dm-l", "deadmau5 & Lights", albums: 1, cover: "ca-1"),
            artist("c-fl-l", "Flume x lights", albums: 2, cover: "ca-2"),
            artist("c-bey", "Beyonce & Jay-Z", albums: 1),
            artist("a-dm", "Deadmau5", albums: 2),
            artist("a-fl", "Flume", albums: 3),
            artist("a-bey", "Beyoncé", albums: 4)
        ])
        try require(mergedDir.compoundIDs == ["c-dm-l", "c-fl-l", "c-bey"],
                    "Compounds appearing before standalones and with diacritics must still split.")
        let synthLightsRows = mergedDir.artists.filter { ReleaseCatalog.normalizedName($0.name) == "lights" }
        try require(synthLightsRows.count == 1, "Synthetic rows sharing piece name must merge into one row.")
        let synthLights = synthLightsRows[0]
        try require(synthLights.albumCount == 3 && Set(mergedDir.sourceIDs(for: synthLights)) == ["c-dm-l", "c-fl-l"],
                    "Merged synthetic Lights row must sum albumCount (3) and retain both compound source IDs.")
        try require(mergedDir.artist(id: "a-bey")?.albumCount == 5,
                    "Diacritic-insensitive matching must merge 'Beyonce & Jay-Z' into 'Beyoncé'.")

        // 4. Semicolon & feat. splitting keep working alongside directory collaboration splitting.
        let featCollab = Track(id: "t-fc", title: "Track", artist: "deadmau5 & Lights feat. Shotty Horroh", artistId: "c-dm-l")
        let featCredits = featCollab.creditedArtists(using: mergedDir)
        try require(featCredits.map(\.name) == ["deadmau5", "Lights", "Shotty Horroh"]
                    && featCredits[0].artistID == "a-dm"
                    && featCredits[1].artistID == synthLights.id
                    && featCredits[2].artistID == nil,
                    "feat. combined with known collaboration must split all three artists (got \(featCredits)).")

        // 5. Property-based tests for library-aware collaboration splitting invariants.
        let standalonePool = ["Deadmau5", "Flume", "Fred again..", "Skrillex", "Four Tet", "Kaskade"]
        let guestPool = ["Lights", "Emma Louise", "Baby Keem", "Toro y Moi", "Chet Faker", "Kilo Kish"]
        let protectedPool = [
            "Simon & Garfunkel",
            "Above & Beyond",
            "Florence and the Machine",
            "Earth, Wind & Fire"
        ]

        struct Scenario: Sendable {
            let standaloneIndices: [Int]
            let compounds: [(firstIsStandalone: Bool, first: Int, second: Int, sepIdx: Int, flipCase: Bool, albums: Int)]
            let protectedMask: [Bool]
        }

        let compoundGen = Gen<(Bool, Int, Int, Int, Bool)>.zip(
            Gen<Bool>.bool(),
            Gen<Int>.int(in: 0...(standalonePool.count - 1)),
            Gen<Int>.int(in: 0...(guestPool.count - 1)),
            Gen<Int>.int(in: 0...(separators.count - 1)),
            Gen<Bool>.bool()
        ).flatMap { tuple in
            Gen<Int>.int(in: 1...4).map { albums in
                (tuple.0, tuple.1, tuple.2, tuple.3, tuple.4, albums)
            }
        }
        let scenarioGen = Gen<([Int], [(Bool, Int, Int, Int, Bool, Int)], [Bool])>.zip(
            Gen<Int>.array(of: Gen<Int>.int(in: 0...(standalonePool.count - 1)), count: 1...standalonePool.count),
            Gen<(Bool, Int, Int, Int, Bool, Int)>.array(of: compoundGen, count: 1...6),
            Gen<Bool>.array(of: Gen<Bool>.bool(), count: protectedPool.count...protectedPool.count)
        ).map { Scenario(standaloneIndices: $0.0, compounds: $0.1, protectedMask: $0.2) }

        try forAll("artistDirectorySplitInvariants", iterations: 120, scenarioGen) { scenario in
            var uniqueStandalones: [Int] = []
            for idx in scenario.standaloneIndices where !uniqueStandalones.contains(idx) {
                uniqueStandalones.append(idx)
            }
            var raw: [Artist] = []
            var expectedCounts: [String: Int] = [:]
            var expectedSources: [String: Set<String>] = [:]

            for idx in uniqueStandalones {
                let id = "st-\(idx)"
                let baseAlbums = (idx % 3) + 1
                raw.append(artist(id, standalonePool[idx], albums: baseAlbums))
                expectedCounts[id] = baseAlbums
                expectedSources[id] = [id]
            }

            var protectedIDs: [String] = []
            for (pIdx, include) in scenario.protectedMask.enumerated() where include {
                let id = "pr-\(pIdx)"
                raw.append(artist(id, protectedPool[pIdx], albums: 2))
                protectedIDs.append(id)
            }

            var expectedHidden = Set<String>()
            var expectedSynthSources: [String: Set<String>] = [:]
            var expectedSynthCounts: [String: Int] = [:]
            var compoundRecords: [(id: String, name: String, firstName: String, secondName: String)] = []

            for (cIdx, spec) in scenario.compounds.enumerated() {
                let stIdx = uniqueStandalones[spec.first % uniqueStandalones.count]
                let stID = "st-\(stIdx)"
                let stName = spec.flipCase ? standalonePool[stIdx].lowercased() : standalonePool[stIdx]
                let guestName = spec.flipCase ? guestPool[spec.second].lowercased() : guestPool[spec.second]
                let sep = separators[spec.sepIdx]
                let firstName = spec.firstIsStandalone ? stName : guestName
                let secondName = spec.firstIsStandalone ? guestName : stName
                let compoundName = "\(firstName)\(sep)\(secondName)"
                let cid = "co-\(cIdx)"

                raw.append(artist(cid, compoundName, albums: spec.albums))
                expectedHidden.insert(cid)
                expectedSources[stID, default: [stID]].insert(cid)
                expectedCounts[stID, default: 0] += spec.albums
                let guestNorm = ReleaseCatalog.normalizedName(guestName)
                expectedSynthSources[guestNorm, default: []].insert(cid)
                expectedSynthCounts[guestNorm, default: 0] += spec.albums
                compoundRecords.append((cid, compoundName, firstName, secondName))
            }

            let dir = ArtistDirectory(rawArtists: raw)

            // Every collaboration is hidden; every protected band stays visible & unsplit.
            try require(dir.compoundIDs == expectedHidden, "Hidden compound set mismatch.")
            for cid in expectedHidden {
                try require(dir.artist(id: cid) == nil, "Hidden compound \(cid) leaked into visible list.")
            }
            for pid in protectedIDs {
                guard let kept = dir.artist(id: pid) else {
                    throw CheckFailure("Protected band \(pid) disappeared.")
                }
                try require(dir.sourceIDs(for: kept) == [pid], "Protected band \(pid) gained unexpected sources.")
            }

            // Every standalone artist merges sources and albumCount accurately.
            for idx in uniqueStandalones {
                let id = "st-\(idx)"
                guard let merged = dir.artist(id: id) else { throw CheckFailure("Standalone \(id) missing.") }
                try require(Set(dir.sourceIDs(for: merged)) == expectedSources[id], "Standalone source IDs mismatch.")
                try require(merged.albumCount == expectedCounts[id], "Standalone albumCount mismatch.")
            }

            // Every unmatched guest gets exactly one synthetic row with merged sources & albumCount.
            let allIDs = dir.artists.map(\.id)
            try require(Set(allIDs).count == allIDs.count, "Duplicate artist IDs in directory.")
            for (guestNorm, sources) in expectedSynthSources {
                let matching = dir.artists.filter { ReleaseCatalog.normalizedName($0.name) == guestNorm }
                try require(matching.count == 1, "Expected 1 synthetic row for \(guestNorm), got \(matching.count).")
                let synth = matching[0]
                try require(ArtistDirectory.isSyntheticID(synth.id), "Guest \(guestNorm) must have synthetic ID.")
                try require(Set(dir.sourceIDs(for: synth)) == sources, "Synthetic source IDs mismatch for \(guestNorm).")
                try require(synth.albumCount == expectedSynthCounts[guestNorm], "Synthetic albumCount mismatch for \(guestNorm).")
            }

            // Credits & lyrics candidates preserve piece order and end with the compound name.
            for record in compoundRecords {
                let track = Track(id: "t-\(record.id)", title: "Song", artist: record.name, artistId: record.id)
                let credits = track.creditedArtists(using: dir)
                try require(credits.count == 2
                            && credits[0].name == record.firstName
                            && credits[1].name == record.secondName
                            && credits.allSatisfy { $0.artistID != nil },
                            "Track credits mismatch for '\(record.name)': \(credits)")
                let candidates = LyricsCatalog.artistQueryCandidates(for: track, directory: dir)
                try require(candidates.first == record.firstName
                            && candidates.contains(record.secondName)
                            && candidates.contains(record.name),
                            "Lyrics candidates mismatch for '\(record.name)': \(candidates)")
            }

            // Reversing raw artist order preserves hidden set, visible IDs, source sets, and album counts.
            let reversedDir = ArtistDirectory(rawArtists: raw.reversed())
            try require(reversedDir.compoundIDs == dir.compoundIDs, "Compound detection must be order-independent.")
            try require(Set(reversedDir.artists.map(\.id)) == Set(dir.artists.map(\.id)),
                        "Visible artist IDs must be order-independent.")
            for a in dir.artists {
                guard let b = reversedDir.artist(id: a.id) else { throw CheckFailure("Missing \(a.id) after reverse.") }
                try require(a.albumCount == b.albumCount, "Album counts must be order-independent.")
                try require(Set(dir.sourceIDs(for: a)) == Set(reversedDir.sourceIDs(for: b)),
                            "Source ID sets must be order-independent.")
            }
        }
    }

    static func sliderFocusVisualCheck() throws {
        // Active pointer drag shows halo but no keyboard focus ring.
        let whileDragging = AccentSlider.visualState(enabled: true, hovered: true, dragging: true, focused: true, pointerFocused: true)
        try require(whileDragging.halo && !whileDragging.focusRing,
                    "Active mouse drag should show halo without keyboard focus ring.")

        // After pointer drag ends and pointer leaves, both halo and focus ring must clear!
        let afterDragLeft = AccentSlider.visualState(enabled: true, hovered: false, dragging: false, focused: true, pointerFocused: true)
        try require(!afterDragLeft.halo && !afterDragLeft.focusRing,
                    "After mouse drag ends and pointer leaves, halo and focus ring must disappear.")

        // Hovering without focus shows halo only.
        let hovering = AccentSlider.visualState(enabled: true, hovered: true, dragging: false, focused: false, pointerFocused: false)
        try require(hovering.halo && !hovering.focusRing, "Hovering should show halo without focus ring.")

        // Keyboard Tab focus (pointerFocused == false) shows both halo and focus ring.
        let keyboardTab = AccentSlider.visualState(enabled: true, hovered: false, dragging: false, focused: true, pointerFocused: false)
        try require(keyboardTab.halo && keyboardTab.focusRing, "Keyboard focus must show both halo and focus ring.")

        // Disabled slider never shows halo or focus ring.
        let disabled = AccentSlider.visualState(enabled: false, hovered: true, dragging: true, focused: true, pointerFocused: false)
        try require(!disabled.halo && !disabled.focusRing, "Disabled slider must not show halo or focus ring.")
    }

    static func bufferedWaveformCheck(_ origin: URL) async throws {
        func requests() async throws -> Int {
            let (data, _) = try await URLSession.shared.data(from: origin.appendingPathComponent("waveform-request-count"))
            return try JSONDecoder().decode(Int.self, from: data)
        }
        let source = origin.appendingPathComponent("waveform-prefix")
        let resource = DLNAResource(source: source, contentType: "audio/flac", suffix: "flac")
        let before = try await requests()
        let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", fullyBuffered: true)
        defer { relay.stop() }
        let preview = WaveformPreviewCheck()
        let complete = await relay.waveform { await preview.record($0) }
        let opening = await preview.trace
        let after = try await requests()
        try require(complete.complete && opening?.window(at: 0.5) != nil
                    && complete.trace?.window(at: 15) != nil && after == before + 1,
                    "A fully buffered relay must supply the entire waveform from its original network request.")

        let ranged = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1")
        defer { ranged.stop() }
        let prefix = await ranged.waveform { _ in }
        let afterPrefix = try await requests()
        try require(!prefix.complete && prefix.trace?.window(at: 0.5) != nil
                    && prefix.trace?.window(at: 15) == nil && afterPrefix == after + 1,
                    "A range-backed relay must reuse the opening bytes it already fetched.")
        print("Buffered DLNA waveform reuses full files and opening ranges without another request.")
    }

    @MainActor static func releaseResumeCheck(_ origin: URL) async throws {
        let suiteName = "local.teacup.release-scan-fixture"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("No fixture preferences available.")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let server = try Server(address: origin.absoluteString, username: "release-scan", password: "fixture-password",
                                allowLocalHTTP: true)
        let date = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let first = ArtistRelease(id: UUID(), title: "Saved Batch Album", format: "Album",
                                  firstReleaseDate: date, releases: nil, credits: nil)
        let second = ArtistRelease(id: UUID(), title: "Resumed Batch Album", format: "Album",
                                   firstReleaseDate: date, releases: nil, credits: nil)
        let clock = TestClock()
        let firstRun = Library(clock: clock)
        firstRun.server = server
        let firstScan = Task {
            await firstRun.loadHomeReleases(refresh: true, settings: Settings(defaults: defaults)) { batch, _, _ in
                if batch.contains(where: { $0.id == "41" || $0.id == "42" }) {
                    try await clock.sleep(for: .seconds(10))
                    throw CheckFailure("The second batch is temporarily unavailable.")
                }
                return [first]
            }
        }
        _ = try await waitUntil(timeout: .seconds(4)) {
            !firstRun.homeReleases.isEmpty && clock.sleeperCount > 0
        }
        firstScan.cancel()
        await firstScan.value
        try require(firstRun.homeReleasesIncomplete && firstRun.homeReleases.map(\.title) == [first.title],
                    "An interrupted scan must keep its completed release cards on screen.")

        let reopened = Library()
        reopened.server = server
        let recorder = ReleaseResumeRecorder()
        await reopened.loadHomeReleases(settings: Settings(defaults: defaults)) { batch, _, _ in
            let visible = await reopened.homeReleases.map(\.title)
            await recorder.record(batch.map(\.id), visible: visible)
            return [second]
        }
        let batches = await recorder.batches
        let visible = await recorder.visible
        try require(batches.count == 1 && Set(batches[0]) == ["41", "42"] && visible == [first.title],
                    "Reopening must show the saved cards and query only the unfinished artist IDs.")
        try require(!reopened.homeReleasesIncomplete && Set(reopened.homeReleases.map(\.title)) == [first.title, second.title],
                    "Finishing a resumed scan must merge both batches and clear the incomplete state.")
        print("New Releases resumes only unfinished artists and keeps completed cards visible.")
    }

    static func waveformCheck(_ origin: URL) async throws {
        guard let trace = await AudioLevelTrace.sampleStream(origin.appendingPathComponent("waveform")) else {
            throw CheckFailure("Waveform analysis could not decode a streamed audio file.")
        }
        let loud = trace.window(at: 1.5)?.bands
        try require(trace.window(at: 0.5)?.bands == .zero && trace.window(at: 2.5)?.bands == .zero,
                    "Silent parts of the audio should have no band energy.")
        try require((loud?[3] ?? 0) > 0.5 && (loud?[3] ?? 0) > (loud?[0] ?? 0) + 0.25,
                    "The high-frequency tone should move the treble bar more than the bass bar.")

        let preview = WaveformPreviewCheck()
        let complete = await AudioLevelTrace.sampleStream(origin.appendingPathComponent("waveform-prefix")) {
            await preview.record($0)
        }
        let first = await preview.trace
        try require(first?.window(at: 0.5) != nil && first?.window(at: 15) == nil && complete?.window(at: 15) != nil,
                    "The first FLAC range should provide opening levels before the entire track arrives.")
        let silent = PlayingIndicatorLevels.bars(trace: trace, position: 0.5, animationTime: 1)
        let waiting = PlayingIndicatorLevels.bars(trace: nil, position: 0, animationTime: 1)
        let afterWaiting = PlayingIndicatorLevels.bars(trace: nil, position: 0, animationTime: 1.25)
        let later = PlayingIndicatorLevels.bars(trace: first, position: 15, animationTime: 1.25)
        let recovered = PlayingIndicatorLevels.bars(trace: complete, position: 15, animationTime: 1.25)
        try require(silent == Array(repeating: 0, count: 5)
                    && waiting != afterWaiting && later == afterWaiting && recovered != later,
                    "Keep motion when samples are missing and let actual silence settle all five bars.")
        let loudBars = PlayingIndicatorLevels.bars(trace: trace, position: 1.5, animationTime: 1)
        let lullBars = PlayingIndicatorLevels.bars(trace: trace, position: 3.5, animationTime: 1)
        try require(loudBars[2] == loudBars.max() && lullBars[2] == lullBars.max()
                    && loudBars[2] > 0.8 && lullBars[2] > 0 && lullBars[2] < 0.16
                    && loudBars[2] - lullBars[2] > loudBars[1] - lullBars[1]
                    && loudBars[2] - lullBars[2] > loudBars[3] - lullBars[3],
                    "The center bar must respond most strongly and visibly contract during a quiet passage.")
        var clock = PlayingIndicatorClock()
        let now = ContinuousClock.now
        clock.sync(to: 10, at: now, easing: false)
        let poll = now.advanced(by: .milliseconds(1200))
        let beforePoll = clock.position(at: poll)
        clock.sync(to: 11, at: poll, easing: true)
        try require(abs(clock.position(at: poll) - beforePoll) < 0.001
                    && abs(clock.position(at: poll.advanced(by: .milliseconds(800))) - 11.8) < 0.001,
                    "Smooth small receiver-clock corrections instead of jumping between samples.")
        clock.sync(to: 35, at: poll.advanced(by: .seconds(1)), easing: true)
        try require(abs(clock.position(at: poll.advanced(by: .seconds(1))) - 35) < 0.001,
                    "A seek must move the waveform to the new position immediately.")
        let stalledAt = poll.advanced(by: .seconds(2))
        clock.sync(to: 35, at: stalledAt, easing: false, advancing: false)
        try require(abs(clock.position(at: stalledAt.advanced(by: .seconds(1))) - 35) < 0.001,
                    "A buffering or stalled clock must hold its position instead of running ahead.")

        // Startup 0 -> 1 transition 120ms apart pins the receiver's sub-second phase tightly.
        var startupPhase = ReceiverClockPhase()
        let t0 = ContinuousClock.now
        _ = startupPhase.observe(position: 0, at: t0, uncertainty: 0.02, quantized: true)
        let started = startupPhase.observe(position: 1, at: t0.advanced(by: .milliseconds(120)),
                                           uncertainty: 0.02, quantized: true)
        try require(started.advancing && abs(started.position - 1.06) < 0.08,
                    "A startup second rollover should lock the receiver phase within tens of milliseconds.")

        // Mid-track integer-second polls narrow phase and detect stalls cleanly.
        var phase = ReceiverClockPhase()
        // True track position is 10.85s at t0 (floor -> 10), 11.93s at +1.08s (11), 13.01s at +2.16s (13).
        _ = phase.observe(position: 10, at: t0, uncertainty: 0.02, quantized: true)
        _ = phase.observe(position: 11, at: t0.advanced(by: .milliseconds(1080)), uncertainty: 0.02, quantized: true)
        let locked = phase.observe(position: 13, at: t0.advanced(by: .milliseconds(2160)), uncertainty: 0.02, quantized: true)
        try require(locked.advancing && !locked.discontinuity && abs(locked.position - 13.01) < 0.1,
                    "Mid-track integer RelTime polls should narrow the receiver's sub-second phase.")
        let stall1 = phase.observe(position: 13, at: t0.advanced(by: .milliseconds(3260)), uncertainty: 0.02, quantized: true)
        let stall2 = phase.observe(position: 13, at: t0.advanced(by: .milliseconds(4360)), uncertainty: 0.02, quantized: true)
        let resumed = phase.observe(position: 14, at: t0.advanced(by: .milliseconds(5460)), uncertainty: 0.02, quantized: true)
        try require(!stall1.advancing && !stall2.advancing && resumed.advancing && resumed.discontinuity,
                    "Repeated integer RelTime samples across a second must pause the indicator until playback resumes.")

        print("Streamed waveform follows the audio and keeps moving while samples load.")
    }

    @MainActor static func denonWakeCheck(_ origin: URL) async throws {
        struct TelnetState: Decodable {
            let port: UInt16
            let power: String
            let source: String
            let connections: Int
        }
        func telnetState() async throws -> TelnetState {
            let (data, _) = try await URLSession.shared.data(from: origin.appendingPathComponent("denon-telnet"))
            return try JSONDecoder().decode(TelnetState.self, from: data)
        }
        let clock = TestClock()
        let initial = try await telnetState()
        guard let wokeAt = await DenonMainZone.wakeIfInStandby(at: "127.0.0.1", port: initial.port, clock: clock) else {
            throw CheckFailure("Denon wake should detect ZMOFF and issue ZMON.")
        }
        let afterWake = try await telnetState()
        try require(afterWake.power == "ZMON" && afterWake.connections == initial.connections + 1,
                    "Standby wake must check power, wake, and request network input on a single telnet connection.")

        let device = try await renderer(origin, route: "denon-wake")
        let audio = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: audio, contentType: "audio/flac", suffix: "flac")
        let relay = try await DLNARelay.prepare(resource: resource, peer: device.address, clock: clock)
        defer { relay.stop() }
        let stream = try await relay.start()
        var submitted = false
        let sample = try await driveTask(clock, origin: origin, route: "denon-wake") {
            try await device.startAfterDenonWake(
                stream, mime: resource.mime, title: "Wake Track", artist: "Artist", relay: relay,
                wokeAt: wokeAt, telnetPort: initial.port, clock: clock
            ) { submitted = true }
        }
        let afterPlay = try await telnetState()
        let count = try await counts(origin, route: "denon-wake")
        try require(submitted && sample.state == "PLAYING" && afterPlay.source == "SINET" && count.loads == 2,
                    "Denon cold start must confirm network input, recover from an early 701 load rejection, and start promptly.")
        print("Denon wake uses a single telnet session, confirms network input, and retries early load rejections.")
    }

    @MainActor static func denonWakeDroppedStreamCheck(_ origin: URL) async throws {
        struct TelnetState: Decodable { let port: UInt16 }
        let (data, _) = try await URLSession.shared.data(from: origin.appendingPathComponent("denon-telnet"))
        let telnet = try JSONDecoder().decode(TelnetState.self, from: data)
        let clock = TestClock()
        let device = try await renderer(origin, route: "denon-wake-drop")
        let audio = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: audio, contentType: "audio/flac", suffix: "flac")
        let relay = try await DLNARelay.prepare(resource: resource, peer: device.address, clock: clock)
        defer { relay.stop() }
        let stream = try await relay.start()
        let wokeAt = clock.now
        let sample = try await driveTask(clock, origin: origin, route: "denon-wake-drop") {
            try await device.startAfterDenonWake(
                stream, mime: resource.mime, title: "Wake Track", artist: "Artist", relay: relay,
                wokeAt: wokeAt, telnetPort: telnet.port, clock: clock
            ) {}
        }
        let count = try await counts(origin, route: "denon-wake-drop")
        try require(sample.state == "PLAYING" && count.loads == 2 && count.plays == 2,
                    "A woken Denon that drops the stream and stops must be reloaded with SetAVTransportURI, not sent a bare Play (loads \(count.loads), plays \(count.plays)).")
        print("A woken Denon that drops the first stream is reloaded rather than sent a bare Play.")
    }

    @MainActor static func denonWakeStuckDropCheck(_ origin: URL) async throws {
        struct TelnetState: Decodable { let port: UInt16 }
        let (data, _) = try await URLSession.shared.data(from: origin.appendingPathComponent("denon-telnet"))
        let telnet = try JSONDecoder().decode(TelnetState.self, from: data)
        let clock = TestClock()
        let device = try await renderer(origin, route: "denon-wake-stuck-drop")
        let audio = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: audio, contentType: "audio/flac", suffix: "flac")
        let relay = try await DLNARelay.prepare(resource: resource, peer: device.address, clock: clock)
        defer { relay.stop() }
        let stream = try await relay.start()
        let wokeAt = clock.now
        let sample = try await driveTask(clock, origin: origin, route: "denon-wake-stuck-drop") {
            try await device.startAfterDenonWake(
                stream, mime: resource.mime, title: "Wake Track", artist: "Artist", relay: relay,
                wokeAt: wokeAt, telnetPort: telnet.port, clock: clock
            ) {}
        }
        let count = try await counts(origin, route: "denon-wake-stuck-drop")
        try require(sample.state == "PLAYING" && count.stops >= 1 && count.loads == 2 && count.plays == 2,
                    "A woken Denon that drops the stream while stuck in TRANSITIONING must be Stop + reloaded (stops \(count.stops), loads \(count.loads), plays \(count.plays)).")
        print("A woken Denon stuck in TRANSITIONING after dropping the stream is stopped and reloaded.")
    }

    @MainActor static func coordinatedArtistLoadingCheck(_ origin: URL) async throws {
        let server = try Server(address: origin.absoluteString, username: "loading-test", password: "fixture-password",
                                allowLocalHTTP: true)
        let clock = TestClock()
        let library = Library(clock: clock)
        library.server = server
        let directory = try await library.loadArtistDirectory(refresh: true)
        guard let deadmau5 = directory.artist(id: "ar-deadmau5"),
              let flume = directory.artist(id: "ar-flume") else {
            throw CheckFailure("Missing fixture artists for coordinated artist load check.")
        }

        // Primary artist load fetches discography AND top songs together, filtering duplicates and videos.
        let dmInitial = try await library.loadArtistInitial(for: deadmau5)
        try require(Set(dmInitial.albums.map(\.id)) == ["al-dm-1", "al-dm-2", "al-dm-lights"],
                    "Coordinated artist load must merge solo and collaboration albums.")
        try require(dmInitial.topSongs.map(\.id) == ["top-dm-1", "top-dm-2"],
                    "Coordinated artist load must return deduplicated non-video top songs alongside albums, got \(dmInitial.topSongs.map(\.id)).")

        // A failing getTopSongs endpoint must not fail the artist page.
        let flumeInitial = try await library.loadArtistInitial(for: flume)
        try require(Set(flumeInitial.albums.map(\.id)) == ["al-flume-1", "al-flume-2", "al-emma-flume"]
                    && flumeInitial.topSongs.isEmpty,
                    "Artist page must still load albums cleanly when getTopSongs fails.")

        // Artist page snapshot cache serves hits synchronously within TTL and expires after 90s.
        let snapshot = Library.ArtistPageSnapshot(
            artist: dmInitial.artist, albums: dmInitial.albums, topSongs: dmInitial.topSongs,
            featuredAlbums: [], mostPlayedSongs: [], similarArtists: [], similarFromGenres: false,
            releaseCatalog: nil, secondaryLoaded: true, loadedAt: clock.now
        )
        library.storeArtistPageSnapshot(snapshot, for: deadmau5.id)
        let hit = library.cachedArtistPage(for: deadmau5)
        try require(hit?.albums.count == 3 && hit?.topSongs.count == 2 && hit?.secondaryLoaded == true,
                    "Artist page cache must return stored snapshot immediately within TTL.")

        await clock.advance(by: .seconds(91))
        try require(library.cachedArtistPage(for: deadmau5) == nil,
                    "Artist page cache must expire after its 90-second TTL.")

        // Disconnecting clears cached artist snapshots.
        library.storeArtistPageSnapshot(
            Library.ArtistPageSnapshot(
                artist: dmInitial.artist, albums: dmInitial.albums, topSongs: dmInitial.topSongs,
                featuredAlbums: [], mostPlayedSongs: [], similarArtists: [], similarFromGenres: false,
                releaseCatalog: nil, secondaryLoaded: true, loadedAt: clock.now
            ),
            for: deadmau5.id
        )
        library.disconnect()
        library.server = server
        try require(library.cachedArtistPage(for: deadmau5) == nil,
                    "Disconnecting must wipe cached artist page snapshots.")
        print("Coordinated artist loading returns albums and top songs together and caches cleanly.")
    }

    @MainActor static func coordinatedHomeLoadingCheck(_ origin: URL) async throws {
        let server = try Server(address: origin.absoluteString, username: "loading-test", password: "fixture-password",
                                allowLocalHTTP: true)
        let library = Library()
        library.server = server

        let home = await library.loadHomeInitial()
        try require(home.newestAlbums.map(\.id) == ["al-dm-lights", "al-sg-1"]
                    && home.playlists.map(\.id) == ["pl-1", "pl-2"]
                    && !home.playlistsFailed && home.newestError == nil,
                    "Coordinated Home load must return newest albums and playlists together.")
        try require(library.cachedHome?.newestAlbums.count == 2 && library.cachedPlaylists?.count == 2,
                    "Coordinated Home load must populate Home and playlist session caches.")

        library.disconnect()
        try require(library.cachedHome == nil && library.cachedPlaylists == nil,
                    "Disconnecting must wipe Home and playlist session caches.")
        print("Coordinated Home loading populates all primary sections together and caches cleanly.")
    }

    @MainActor static func catalogPageLoaderCoalescingCheck() async throws {
        struct Row: Identifiable, Sendable { let id: Int }
        let clock = TestClock()

        // Fast multi-page load (< publishDelay): publishes ONCE with all items deduplicated.
        var fastPublishes: [[Int]] = []
        let fastResult = try await CatalogPageLoader.load(
            pageSize: 2,
            clock: clock,
            publishDelay: .milliseconds(350),
            publishInterval: .milliseconds(450),
            onPage: { batch in fastPublishes.append(batch.map(\.id)) },
            fetchPage: { offset, _ in
                switch offset {
                case 0: return [Row(id: 1), Row(id: 2)]
                case 2: return [Row(id: 2), Row(id: 3)]
                case 4: return [Row(id: 4)]
                default: return []
                }
            }
        )
        try require(fastResult.map(\.id) == [1, 2, 3, 4] && fastPublishes == [[1, 2, 3, 4]],
                    "Fast multi-page catalog must publish once without intermediate re-sort jumps, got \(fastPublishes).")

        // Slow multi-page load: publishes progressively once publishDelay elapses, throttled by publishInterval.
        var slowPublishes: [[Int]] = []
        let slowTask = Task { @MainActor in
            try await CatalogPageLoader.load(
                pageSize: 2,
                clock: clock,
                publishDelay: .milliseconds(350),
                publishInterval: .milliseconds(450),
                onPage: { batch in slowPublishes.append(batch.map(\.id)) },
                fetchPage: { offset, _ in
                    switch offset {
                    case 0:
                        try await clock.sleep(for: .milliseconds(400))
                        return [Row(id: 10), Row(id: 11)]
                    case 2:
                        try await clock.sleep(for: .milliseconds(200))
                        return [Row(id: 12), Row(id: 13)]
                    case 4:
                        try await clock.sleep(for: .milliseconds(300))
                        return [Row(id: 14)]
                    default:
                        return []
                    }
                }
            )
        }
        try await clock.waitForSleepers(1)
        await clock.advance(by: .milliseconds(400))
        try await clock.waitForSleepers(1)
        try require(slowPublishes == [[10, 11]], "First slow page after 400ms must publish progressively, got \(slowPublishes).")
        await clock.advance(by: .milliseconds(200))
        try await clock.waitForSleepers(1)
        try require(slowPublishes == [[10, 11]], "Second page only 200ms later must coalesce instead of re-sorting immediately.")
        await clock.advance(by: .milliseconds(300))
        let slowResult = try await slowTask.value
        try require(slowResult.map(\.id) == [10, 11, 12, 13, 14]
                    && slowPublishes == [[10, 11], [10, 11, 12, 13, 14]],
                    "Slow multi-page catalog must throttle intermediate publishes and end with complete items, got \(slowPublishes).")
        print("CatalogPageLoader coalesces fast loads into one publish and throttles slow progressive loads.")
    }

    @MainActor static func synchronousCachesCheck(_ origin: URL) async throws {
        let server = try Server(address: origin.absoluteString, username: "loading-test", password: "fixture-password",
                                allowLocalHTTP: true)
        await AlbumDetailCache.shared.clear()
        try require(AlbumDetailCache.shared.cachedDetail(on: server, id: "al-dm-lights") == nil,
                    "Cleared AlbumDetailCache must return nil synchronously.")

        // catalogTracks warms AlbumDetailCache so subsequent album opens hit synchronously.
        let stub = Album(stubFrom: Track(id: "t", title: "When the Summer Dies", artist: "deadmau5 & Lights",
                                         album: "When the Summer Dies", albumId: "al-dm-lights"))!
        let tracks = try await server.catalogTracks(from: [stub])
        try require(tracks.map(\.id) == ["tr-dm-lights-1"], "catalogTracks must return album tracks.")
        let cachedDetail = AlbumDetailCache.shared.cachedDetail(on: server, id: "al-dm-lights")
        try require(cachedDetail?.song?.map(\.id) == ["tr-dm-lights-1"],
                    "AlbumDetailCache must serve prefetched albums synchronously with zero async hop.")

        // LyricsCatalog synchronous cache stores and isolates results by track + directory candidates.
        LyricsCatalog.clearCache()
        let song = Track(id: "lyric-cache-1", title: "When the Summer Dies", artist: "deadmau5 & Lights",
                         duration: 215, artistId: "ar-deadmau5-lights")
        try require(LyricsCatalog.cachedResult(for: song) == nil, "Cleared lyrics cache must return nil.")
        let lyricLines = SongLyrics(synced: false, lines: [SongLyrics.Line(start: nil, value: "Test line")])
        LyricsCatalog.storeCachedResult(.lyrics(lyricLines), for: song)
        if case .lyrics(let hit) = LyricsCatalog.cachedResult(for: song) {
            try require(hit.lines.first?.value == "Test line", "Lyrics cache must return stored lyrics.")
        } else {
            throw CheckFailure("Lyrics cache missed immediately after store.")
        }
        let splitDir = ArtistDirectory(rawArtists: [
            Artist(id: "ar-deadmau5", name: "Deadmau5", coverArt: nil, albumCount: 2, musicBrainzId: nil),
            Artist(id: "ar-deadmau5-lights", name: "deadmau5 & Lights", coverArt: nil, albumCount: 1, musicBrainzId: nil)
        ])
        try require(LyricsCatalog.cachedResult(for: song, directory: splitDir) == nil,
                    "Lyrics cache key must distinguish enriched artist candidates from unsplit candidates.")
        LyricsCatalog.clearCache()
        print("Synchronous album detail and lyrics caches hit immediately without async flashes.")
    }

    @MainActor static func connectionKeyboardCheck() throws {
        // Return in Server advances to Username even when other fields are filled.
        try require(
            ConnectionSheet.returnOutcome(from: .address, address: "music.local", username: "u", password: "p", working: false) == .focus(.username),
            "Return in Server must advance focus to Username."
        )
        // Return in Username advances to Password.
        try require(
            ConnectionSheet.returnOutcome(from: .username, address: "music.local", username: "u", password: "p", working: false) == .focus(.password),
            "Return in Username must advance focus to Password."
        )
        // Return in Password connects when complete, or jumps to the first missing field.
        try require(
            ConnectionSheet.returnOutcome(from: .password, address: "music.local", username: "u", password: "p", working: false) == .connect,
            "Return in Password must connect when all fields are present."
        )
        try require(
            ConnectionSheet.returnOutcome(from: .password, address: "  ", username: "u", password: "p", working: false) == .focus(.address),
            "Return in Password with empty Server must focus Server."
        )
        try require(
            ConnectionSheet.returnOutcome(from: .password, address: "music.local", username: "", password: "p", working: false) == .focus(.username),
            "Return in Password with empty Username must focus Username."
        )
        // Return does nothing while a connection attempt is in flight.
        try require(
            ConnectionSheet.returnOutcome(from: .password, address: "music.local", username: "u", password: "p", working: true) == .none,
            "Return must be ignored while connecting."
        )

        // Global playback shortcuts suspend while editing text or while a modal sheet is open.
        let library = Library()
        try require(!library.playbackShortcutsSuspended, "Playback shortcuts should be active by default.")
        library.modalSheetActive = true
        try require(library.playbackShortcutsSuspended, "Playback shortcuts must suspend while a modal sheet is open.")
        library.modalSheetActive = false
        library.textInputActive = true
        try require(library.playbackShortcutsSuspended, "Playback shortcuts must suspend while a text field is focused.")
        library.textInputActive = false
        try require(!library.playbackShortcutsSuspended, "Playback shortcuts must resume once sheets and text input end.")

        // Instantiating TextInputResponderObserver before NSApp exists (as in App.init()) must not trap.
        var observedEditing = true
        let observer = TextInputResponderObserver { observedEditing = $0 }
        observer.refresh()
        try require(!observedEditing, "TextInputResponderObserver must safely report false before NSApp is initialized.")
        print("Connection sheet keyboard flow and playback shortcut suspension passed.")
    }

    @MainActor static func observableIsolationCheck() throws {
        let library = Library()

        // 1. Mutating navigation, preferences, or playhead position must not invalidate a playback observer.
        let playbackInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = library.playing
        } onChange: {
            playbackInvalidated.withLock { $0 = true }
        }
        library.searchText = "ambient"
        library.volume = 0.4
        library.notice = "status"
        library.playbackPosition.seconds = 42.5
        library.cycleRepeat()
        try require(!playbackInvalidated.withLock { $0 },
                    "Unrelated search, volume, notice, position, and repeat mutations must not invalidate a `playing` observer.")

        // 2. Mutating a tracked property invalidates only observers of that property.
        let repeatInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = library.repeatMode
        } onChange: {
            repeatInvalidated.withLock { $0 = true }
        }
        library.searchText = "jazz"
        try require(!repeatInvalidated.withLock { $0 },
                    "Mutating searchText must not invalidate a `repeatMode` observer.")
        library.cycleRepeat()
        try require(repeatInvalidated.withLock { $0 },
                    "Mutating repeatMode must invalidate a `repeatMode` observer.")

        // 3. ServerConnectionPhase and HomeReleaseScanPhase enforce mutual exclusion.
        try require(!ServerConnectionPhase.idle.isRestoring && !ServerConnectionPhase.idle.isReadingSavedPassword,
                    "Idle connection phase must not report restoring.")
        try require(ServerConnectionPhase.readingSavedPassword.isRestoring
                    && ServerConnectionPhase.readingSavedPassword.isReadingSavedPassword
                    && ServerConnectionPhase.readingSavedPassword.statusText == "Reading saved password…",
                    "Reading saved password phase mismatch.")
        try require(ServerConnectionPhase.connecting.isRestoring && !ServerConnectionPhase.connecting.isReadingSavedPassword
                    && ServerConnectionPhase.connecting.statusText == "Connecting…",
                    "Connecting phase mismatch.")
        let scanning = HomeReleaseScanPhase.scanning(checked: 12, total: 40)
        try require(scanning.isScanning && !scanning.isIncomplete && scanning.progress?.checked == 12 && scanning.progress?.total == 40,
                    "Scanning home release phase must report progress and not incomplete.")
        let incomplete = HomeReleaseScanPhase.idle(incomplete: true)
        try require(!incomplete.isScanning && incomplete.isIncomplete && incomplete.progress == nil,
                    "Idle incomplete phase must not report scanning or progress.")
        print("Fine-grained @Observable store isolation and phase enums passed.")
    }

    static func commandResultsCheck() throws {
        func song(_ id: String, _ title: String, artist: String = "Band", album: String = "Record") -> Track {
            Track(id: id, title: title, artist: artist, album: album)
        }
        func artist(_ id: String, _ name: String) -> Artist {
            Artist(id: id, name: name, coverArt: nil, albumCount: nil, musicBrainzId: nil)
        }
        let playlist = MusicPlaylist(id: "p1", name: "Late Night Tea", owner: nil)
        let catalog = [
            CommandItem(song("s1", "Steam")), CommandItem(song("s2", "Tea")), CommandItem(song("s3", "Teardrop")),
            CommandItem(playlist), CommandItem(artist("a1", "Tea")), CommandItem(song("s4", "Kettle", artist: "Teal Room")),
            CommandItem(song("s5", "Unrelated")), CommandItem(song("s6", "Días – Uno"))
        ]
        func ids(_ query: String) -> [CommandItem.ID] { CommandItem.ranked(catalog, for: query).map(\.id) }

        // 1. Exact, prefix, word-prefix, credited name, then mid-word; artists before songs on a tie.
        try require(ids("tea") == [.artist("a1"), .song("s2"), .song("s3"), .playlist("p1"), .song("s4"), .song("s1")],
                    "Command ranking order mismatch: \(ids("tea")).")
        try require(ids("DIAS uno") == [.song("s6")], "Ranking must ignore case, accents and punctuation.")
        try require(ids("teal kettle") == [.song("s4")], "Words may match across the title and the credit.")

        // 2. Suggestions show before typing; typing selects the best match.
        var results = CommandResults()
        let home = CommandItem(.page(.home), title: "Home", symbol: "house")
        let queue = CommandItem(.action(.queue), title: "Show Queue", symbol: "list.bullet", keywords: "up next")
        results.setSuggestions([queue, home])
        results.setCatalog(catalog)
        try require(results.items.map(\.id) == [.action(.queue), .page(.home)] && results.selection == .action(.queue),
                    "An empty query must list only the suggestions.")
        results.moveSelection(by: -1)
        try require(results.selection == .action(.queue), "Selection must stop at the first row.")
        results.moveSelection(by: 9)
        try require(results.selection == .page(.home), "Selection must stop at the last row.")
        results.search("up next")
        try require(results.selected?.id == .action(.queue), "Keywords must find an action.")

        // 3. Server results land below, without duplicates, and never move the selection.
        results.search("tea")
        results.moveSelection(by: 1)
        let before = results.local.map(\.id)
        try require(results.selection == .song("s2"), "Arrow must select the second match.")
        results.receive(SearchResults(songs: [song("s2", "Tea"), song("s9", "Tea for Two")]), for: "tea")
        try require(results.local.map(\.id) == before && results.server.map(\.id) == [.song("s9")]
                    && results.selection == .song("s2"), "Server results must be appended without moving the selection.")

        // 4. A reply for an earlier query is dropped; still-matching rows stay up while the next reply loads.
        results.search("tea f")
        try require(results.server.map(\.id) == [.song("s9")], "Rows that still match must survive the next keystroke.")
        results.receive(SearchResults(songs: [song("s10", "Tea Party")]), for: "tea")
        try require(!results.items.contains { $0.id == .song("s10") }, "A stale reply must be ignored.")

        // 5. With no local match, the first server result is selected; clearing drops server rows.
        results.search("zither")
        try require(results.items.isEmpty && results.selected == nil, "Nothing should be selected without matches.")
        results.receive(SearchResults(artists: [artist("a9", "Zither Trio")]), for: "zither")
        try require(results.selection == .artist("a9"), "The first server result must be selected when it is the only match.")
        results.search("")
        try require(results.server.isEmpty && results.items.count == 2, "Clearing the query must return to the suggestions.")
        results.receive(SearchResults(artists: [artist("a9", "Zither Trio")]), for: "")
        try require(results.server.isEmpty, "An empty query must never list server results.")

        // 6. Names arriving late from the catalog keep the chosen item selected, even when 8+ better matches arrive.
        results.setSuggestions([])
        results.setCatalog([CommandItem(song("s3", "Teardrop"))])
        results.search("tea")
        results.setCatalog(catalog)
        try require(results.selection == .song("s3") && results.local.first?.id == .artist("a1"),
                    "A late catalog must not change what Return opens.")

        var crowded = CommandResults()
        let theEnd = song("the-end", "The End")
        let manyArtists = (1...(CommandResults.localLimit + 2)).map { CommandItem(artist("the-band-\($0)", "The Band \($0)")) }
        crowded.setCatalog([CommandItem(theEnd)])
        crowded.search("the")
        try require(crowded.selection == .song("the-end"), "The initial local song should be selected.")
        crowded.setCatalog(manyArtists + [CommandItem(theEnd)])
        try require(crowded.selected?.id == .song("the-end")
                    && crowded.local.count == CommandResults.localLimit
                    && crowded.local.first?.id == .artist("the-band-1")
                    && Set(crowded.items.map(\.id)).count == crowded.items.count,
                    "A late artist directory filling all local slots must keep the chosen song selected.")

        // 6b. Advancing playback while a track-bound suggestion is selected must not jump selection to Play/Pause.
        var trackSuggestions = CommandResults()
        let firstSong = song("first", "First")
        let secondSong = song("second", "Second")
        func playbackSuggestions(for track: Track) -> [CommandItem] {
            [
                CommandItem(.action(.playPause), title: "Pause", subtitle: track.title, symbol: "pause.fill"),
                CommandItem(.favorite(track, true), title: "Add to Favorites", subtitle: track.title, symbol: "heart"),
                CommandItem(.songRadio(track), title: "Song Radio", subtitle: track.title, symbol: "dot.radiowaves.left.and.right")
            ]
        }
        trackSuggestions.setSuggestions(playbackSuggestions(for: firstSong))
        trackSuggestions.moveSelection(by: 1)
        try require(trackSuggestions.selected?.id == .favorite("first", true), "Arrow should select Add to Favorites for First.")
        trackSuggestions.setSuggestions(playbackSuggestions(for: secondSong))
        try require(trackSuggestions.selected?.id == .favorite("first", true)
                    && Set(trackSuggestions.items.map(\.id)).count == trackSuggestions.items.count,
                    "A track change must keep Add to Favorites · First selected instead of jumping to Play/Pause.")
        trackSuggestions.search("radio")
        try require(trackSuggestions.selected?.id == .songRadio("second"), "Typing a query should refresh to the current track.")
        trackSuggestions.setSuggestions(playbackSuggestions(for: firstSong))
        try require(trackSuggestions.selected?.id == .songRadio("second"),
                    "A track change while filtered must keep Song Radio · Second selected.")
        trackSuggestions.search("")
        try require(!trackSuggestions.items.contains { $0.id == .songRadio("second") },
                    "Clearing the query drops the previously retained stale-track row.")

        // 7. Broadening a query replaces retained server results with fresh matches while preserving any selected row.
        let fullTea = (1...CommandResults.serverLimit).map { song("tea-\($0)", "Tea Song \($0)") }
        let freshTe = [song("te-exact", "Te")] + (1...CommandResults.serverLimit).map { song("te-\($0)", "Tempo \($0)") }
        results.setSuggestions([])
        results.setCatalog([CommandItem(song("local-te", "Teacup"))])
        results.search("tea")
        results.receive(SearchResults(songs: fullTea), for: "tea")
        try require(results.server.count == CommandResults.serverLimit, "Initial server reply must fill the limit.")
        results.search("te")
        try require(results.selection == .song("local-te") && results.server.count == CommandResults.serverLimit,
                    "Still-matching server results stay up while the broadened query loads.")
        results.receive(SearchResults(songs: freshTe), for: "te")
        try require(results.server.count == CommandResults.serverLimit
                    && results.server.first?.id == .song("te-exact")
                    && results.selection == .song("local-te"),
                    "Fresh results for a broadened query must replace retained rows instead of being discarded.")

        // When the user selected a retained server item, keep it selected while filling remaining slots with fresh matches.
        results.setSuggestions([])
        results.setCatalog([])
        results.search("tea")
        results.receive(SearchResults(songs: fullTea), for: "tea")
        results.search("te")
        results.moveSelection(by: 2)
        try require(results.selection == .song("tea-3"), "Arrow keys should select a retained server row.")
        results.receive(SearchResults(songs: freshTe), for: "te")
        try require(results.selection == .song("tea-3")
                    && results.server.contains { $0.id == .song("tea-3") }
                    && results.server.contains { $0.id == .song("te-exact") }
                    && results.server.count == CommandResults.serverLimit,
                    "A selected retained server row must stay selected while fresh results fill the remaining slots.")

        // 8. Switching servers drops old catalog, server rows and selection while keeping the typed query and fencing stale replies.
        var switched = CommandResults()
        let albumA = Album(stubFrom: Track(id: "t-a", title: "Track", artist: "Artist A",
                                           album: "Shared Album", albumId: "a-album-1"))!
        let albumB = Album(stubFrom: Track(id: "t-b", title: "Track", artist: "Artist B",
                                           album: "Shared Album", albumId: "b-album-1"))!
        switched.syncRevision(1, suggestions: [home])
        switched.setCatalog([CommandItem(artist("a-artist-1", "Shared Artist"))], forRevision: 1)
        switched.search("Shared Album")
        switched.receive(SearchResults(albums: [albumA]), for: "Shared Album", revision: 1)
        try require(switched.selected?.id == .album("a-album-1"), "Server A album must be selected before switching.")
        switched.syncRevision(2, suggestions: [home])
        try require(switched.query == "Shared Album" && switched.items.isEmpty && switched.selected == nil,
                    "Switching servers must drop server A rows and selection while keeping the typed query.")
        switched.setCatalog([CommandItem(artist("a-artist-1", "Shared Artist"))], forRevision: 1)
        switched.receive(SearchResults(albums: [albumA]), for: "Shared Album", revision: 1)
        try require(switched.items.isEmpty && switched.selected == nil,
                    "Late catalog and search replies from the previous server revision must be ignored.")
        switched.receive(SearchResults(albums: [albumB]), for: "Shared Album", revision: 2)
        try require(switched.selected?.id == .album("b-album-1")
                    && !switched.items.contains { $0.id == .album("a-album-1") },
                    "Fresh results for the new server revision must replace server A and become selected.")

        // 9. Typing before connecting preserves the query so results land once the server connects.
        var reconnecting = CommandResults()
        reconnecting.setSuggestions([home])
        reconnecting.search("Shared Album")
        try require(reconnecting.items.isEmpty && reconnecting.selected == nil,
                    "Searching while disconnected should show no matches.")
        reconnecting.syncRevision(1, suggestions: [home])
        try require(reconnecting.query == "Shared Album", "Connecting must preserve the already-typed query.")
        reconnecting.receive(SearchResults(albums: [albumB]), for: "Shared Album", revision: 1)
        try require(reconnecting.selected?.id == .album("b-album-1"),
                    "Results arriving after reconnect must populate and select the matching item.")

        // 10. Reconnecting keeps a chosen page or local Files song selected even when Play appears at row 0.
        let play = CommandItem(.action(.playPause), title: "Play", subtitle: "Saved Track", symbol: "play.fill")
        let albumsPage = CommandItem(.page(.albums), title: "Albums", symbol: "square.stack")
        let decadesPage = CommandItem(.page(.decades), title: "Decades", symbol: "calendar")
        let addFiles = CommandItem(.action(.addFiles), title: "Add Files…", symbol: "folder.badge.plus")
        let connectServer = CommandItem(.action(.connectServer), title: "Connect Server…", symbol: "network")
        let offlineSuggestions = [queue, home, albumsPage, decadesPage, addFiles, connectServer]
        let onlineSuggestions = [play, queue, home, albumsPage, decadesPage, addFiles]

        var pageReconnect = CommandResults()
        pageReconnect.setSuggestions(offlineSuggestions)
        pageReconnect.moveSelection(by: 2)
        try require(pageReconnect.selected?.id == .page(.albums), "Arrow keys should select Albums before reconnect.")
        pageReconnect.syncRevision(1, suggestions: onlineSuggestions)
        try require(pageReconnect.selected?.id == .page(.albums) && pageReconnect.items.first?.id == .action(.playPause),
                    "Reconnecting with Play at row 0 must keep the chosen page selected.")

        var filteredReconnect = CommandResults()
        filteredReconnect.setSuggestions(offlineSuggestions)
        filteredReconnect.search("a")
        while filteredReconnect.selected?.id != .page(.decades) {
            let beforeID = filteredReconnect.selection
            filteredReconnect.moveSelection(by: 1)
            if filteredReconnect.selection == beforeID { break }
        }
        try require(filteredReconnect.selected?.id == .page(.decades), "Arrow keys should select Decades while filtered on 'a'.")
        filteredReconnect.syncRevision(1, suggestions: onlineSuggestions)
        try require(filteredReconnect.selected?.id == .page(.decades),
                    "Reconnecting while filtered must keep Decades selected instead of jumping to Albums.")

        let localFile = Track(id: "file:///tmp/amber-demo.flac", title: "Amber Demo", artist: "Local Band", album: "Local Tape")
        let remoteSong = song("remote-amber", "Amber Remote")
        var filesReconnect = CommandResults()
        filesReconnect.setSuggestions(offlineSuggestions)
        filesReconnect.setCatalog([CommandItem(localFile), CommandItem(remoteSong), CommandItem(artist("a-amber", "Amber Artist"))])
        filesReconnect.search("amber")
        while filesReconnect.selected?.id != .song(localFile.id) {
            let beforeID = filesReconnect.selection
            filesReconnect.moveSelection(by: 1)
            if filesReconnect.selection == beforeID { break }
        }
        try require(filesReconnect.selected?.id == .song(localFile.id), "Should select the local Files song before reconnect.")
        filesReconnect.syncRevision(1, suggestions: onlineSuggestions)
        try require(filesReconnect.selected?.id == .song(localFile.id)
                    && !filesReconnect.items.contains { $0.id == .song(remoteSong.id) || $0.id == .artist("a-amber") },
                    "Reconnecting must keep a selected local Files song while dropping server-bound catalog items.")

        var connectActionDrop = CommandResults()
        connectActionDrop.setSuggestions(offlineSuggestions)
        connectActionDrop.moveSelection(by: 9)
        try require(connectActionDrop.selected?.id == .action(.connectServer), "Should select Connect Server while offline.")
        connectActionDrop.syncRevision(1, suggestions: onlineSuggestions)
        try require(connectActionDrop.selected?.id == .action(.playPause)
                    && !connectActionDrop.items.contains { $0.id == .action(.connectServer) },
                    "Connecting must drop Connect Server… when it is no longer offered.")
        print("Command menu ranking and stale-result checks passed.")
    }

    @MainActor static func commandMenuLibraryCheck(_ origin: URL) async throws {
        let suite = "local.teacup.command-menu-fixture-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CheckFailure("No fixture preferences available.")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let library = Library(settings: Settings(defaults: defaults))
        try require(library.commandSuggestions(playerOpen: false, macOutput: "This Mac").contains { $0.id == .action(.connectServer) },
                    "Offline suggestions must offer to connect a server.")
        try require(try await library.searchServer("tea").isEmpty, "Searching without a server must return nothing.")
        library.toggleCommandMenu()
        try require(library.navigation.commandMenuOpen && library.playbackShortcutsSuspended,
                    "Playback shortcuts must suspend while the command menu is open.")
        library.navigation.playerOpen = true
        library.jump(to: .home)
        try require(!library.navigation.commandMenuOpen && !library.navigation.playerOpen && !library.playbackShortcutsSuspended,
                    "Jumping to the current page must still uncover it.")
        library.modalSheetActive = true
        library.toggleCommandMenu(); library.jump(to: .albums)
        try require(!library.navigation.commandMenuOpen && library.route == .page(.home), "A sheet must block the Go commands.")
        library.modalSheetActive = false
        library.toggleCommandMenu(); library.navigate(.page(.albums))
        try require(!library.navigation.commandMenuOpen, "Navigating must close the command menu.")

        // Favorite and Song Radio commands bind directly to the displayed track, not a later library.current.
        let authed = Library(settings: Settings(defaults: defaults))
        authed.server = try Server(address: origin.absoluteString, username: "tester", password: "fixture-password",
                                   allowLocalHTTP: true)
        let first = Track(id: "remote-1", title: "First Song")
        let second = Track(id: "remote-2", title: "Second Song")
        authed.playbackUI.queue.replace(with: [first, second], startingAt: 0, shuffle: false)
        let firstSuggestions = authed.commandSuggestions(playerOpen: false, macOutput: "This Mac")
        authed.playbackUI.queue.replace(with: [first, second], startingAt: 1, shuffle: false)
        let favoriteTarget = firstSuggestions.first {
            if case .favorite(let track, let flag) = $0.target { return track.id == first.id && flag }
            return false
        }
        let radioTarget = firstSuggestions.first {
            if case .songRadio(let track) = $0.target { return track.id == first.id }
            return false
        }
        try require(favoriteTarget != nil && radioTarget != nil,
                    "Favorite and Song Radio commands must carry the displayed song even if playback advances.")

        // Pausing a DLNA cast temporarily drops canStartPlayback; once settled, Play replaces the retained Pause row.
        let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
        let route = "command-menu-cast-pause"
        let clock = TestClock()
        let receiver = try await renderer(origin, route: route)
        let casting = Library(settings: Settings(defaults: defaults), clock: clock)
        casting.addDiscoveredOutput(receiver)
        casting.selectOutput(receiver)
        casting.files = [Track(id: path, title: "Cast Song", duration: 30)]
        casting.play(casting.files)
        _ = try await drive(clock, origin: origin, route: route) { casting.playing && casting.canStartPlayback }
        try require(casting.playing && casting.canStartPlayback, "The cast fixture must be playing and controllable.")
        var menu = CommandResults()
        var filteredMenu = CommandResults()
        let beforeSuggestions = casting.commandSuggestions(playerOpen: false, macOutput: "This Mac")
        let beforeStamps = CommandPalette.suggestionStamps(for: beforeSuggestions)
        menu.setSuggestions(beforeSuggestions)
        filteredMenu.setSuggestions(beforeSuggestions)
        filteredMenu.search("pause")
        try require(menu.selected?.id == .action(.playPause) && menu.selected?.title == "Pause",
                    "A playing cast must select Pause by default.")
        try require(filteredMenu.selected?.id == .action(.playPause) && filteredMenu.selected?.title == "Pause",
                    "Searching 'pause' while casting must select Pause.")
        var catalogUpdates: [[CommandItem]] = []
        let catalogLoad = Task {
            await CommandPalette.loadCatalog(for: casting) { catalogUpdates.append($0) }
        }
        casting.toggle()
        let duringSuggestions = casting.commandSuggestions(playerOpen: false, macOutput: "This Mac")
        let duringStamps = CommandPalette.suggestionStamps(for: duringSuggestions)
        if duringStamps != beforeStamps {
            menu.setSuggestions(duringSuggestions)
            filteredMenu.setSuggestions(duringSuggestions)
        }
        try require(menu.selected?.id == .action(.playPause) && filteredMenu.selected?.id == .action(.playPause),
                    "While the cast pause is in flight, selection must not jump to an unrelated row.")
        _ = try await drive(clock, origin: origin, route: route) { !casting.playing && casting.canStartPlayback }
        let afterSuggestions = casting.commandSuggestions(playerOpen: false, macOutput: "This Mac")
        let afterStamps = CommandPalette.suggestionStamps(for: afterSuggestions)
        try require(afterStamps != duringStamps && afterStamps != beforeStamps,
                    "Suggestion stamps must change when canStartPlayback returns so the menu refreshes to Play.")
        menu.setSuggestions(afterSuggestions)
        filteredMenu.setSuggestions(afterSuggestions)
        try require(filteredMenu.selected?.id == .action(.playPause) && filteredMenu.selected?.title == "Play",
                    "After searching 'pause' and pausing the cast, the retained selected row must refresh to Play.")
        await catalogLoad.value
        try require(!catalogUpdates.isEmpty, "loadCatalog must deliver the local catalog.")
        for catalog in catalogUpdates {
            menu.setCatalog(catalog)
            filteredMenu.setCatalog(catalog)
        }
        try require(menu.selected?.id == .action(.playPause) && menu.selected?.title == "Play",
                    "Once the cast pauses, finishing loadCatalog must keep the fresh Play row.")
        try require(filteredMenu.selected?.id == .action(.playPause) && filteredMenu.selected?.title == "Play"
                    && Set(filteredMenu.items.map(\.id)).count == filteredMenu.items.count,
                    "Finishing loadCatalog while filtered on 'pause' must keep the fresh Play row without duplicates.")
        menu.search("Cast Song")
        try require(menu.selected?.id == .song(path),
                    "The loaded catalog must remain searchable after playback state changes.")
        casting.selectOutput(nil)

        // Switching servers while the command menu is open drops server A's catalog/results and reloads server B's.
        let serverA = try Server(address: origin.absoluteString, username: "command-menu-a",
                                 password: "fixture-password", allowLocalHTTP: true)
        let serverB = try Server(address: origin.absoluteString, username: "command-menu-b",
                                 password: "fixture-password", allowLocalHTTP: true)
        let switching = Library(settings: Settings(defaults: defaults))
        try await switching.connect(serverA, remember: false)
        let revA = switching.revision
        var switchMenu = CommandResults()
        switchMenu.syncRevision(revA, suggestions: switching.commandSuggestions(playerOpen: false, macOutput: "This Mac"))
        await CommandPalette.loadCatalog(for: switching) { switchMenu.setCatalog($0, forRevision: revA) }
        switchMenu.search("Shared Album")
        let keyA = CommandPalette.SearchKey(query: switchMenu.query, revision: switching.revision)
        let foundA = try await switching.searchServer(switchMenu.query, artists: 4, albums: 6, songs: 12)
        switchMenu.receive(foundA, for: switchMenu.query, revision: revA)
        try require(switchMenu.selected?.id == .album("a-album-1"),
                    "Server A search must select server A's album.")

        try await switching.connect(serverB, remember: false)
        let revB = switching.revision
        let keyB = CommandPalette.SearchKey(query: switchMenu.query, revision: switching.revision)
        try require(revB != revA && keyB != keyA,
                    "Switching servers must advance library.revision and change the search task key.")
        switchMenu.syncRevision(revB, suggestions: switching.commandSuggestions(playerOpen: false, macOutput: "This Mac"))
        try require(switchMenu.query == "Shared Album" && switchMenu.selected == nil && switchMenu.items.isEmpty,
                    "Switching servers must immediately clear server A items and selection while keeping the typed query.")
        await CommandPalette.loadCatalog(for: switching) { switchMenu.setCatalog($0, forRevision: revB) }
        let foundB = try await switching.searchServer(switchMenu.query, artists: 4, albums: 6, songs: 12)
        switchMenu.receive(foundB, for: switchMenu.query, revision: revB)
        try require(switchMenu.selected?.id == .album("b-album-1"),
                    "Searching after switching to server B must select server B's album.")
        switchMenu.search("Shared Artist")
        try require(switchMenu.selected?.id == .artist("b-artist-1"),
                    "Reloaded catalog after switching to server B must return server B's artist.")
        switchMenu.search("Shared Playlist")
        try require(switchMenu.selected?.id == .playlist("b-pl-1"),
                    "Reloaded catalog after switching to server B must return server B's playlist.")

        // Typing a query before reconnecting triggers a fresh search task key and catalog load once connected.
        let reconnectLib = Library(settings: Settings(defaults: defaults))
        var reconnectMenu = CommandResults()
        reconnectMenu.syncRevision(reconnectLib.revision,
                                   suggestions: reconnectLib.commandSuggestions(playerOpen: false, macOutput: "This Mac"))
        reconnectMenu.search("Shared Album")
        let offlineKey = CommandPalette.SearchKey(query: reconnectMenu.query, revision: reconnectLib.revision)
        try require(try await reconnectLib.searchServer(reconnectMenu.query).isEmpty && reconnectMenu.selected == nil,
                    "Before connecting, server search must return nothing.")
        try await reconnectLib.connect(serverB, remember: false)
        let onlineRev = reconnectLib.revision
        let onlineKey = CommandPalette.SearchKey(query: reconnectMenu.query, revision: onlineRev)
        try require(onlineKey != offlineKey,
                    "Reconnecting must change the command menu's search task key so the typed query is sent.")
        reconnectMenu.syncRevision(onlineRev,
                                   suggestions: reconnectLib.commandSuggestions(playerOpen: false, macOutput: "This Mac"))
        await CommandPalette.loadCatalog(for: reconnectLib) { reconnectMenu.setCatalog($0, forRevision: onlineRev) }
        let afterReconnect = try await reconnectLib.searchServer(reconnectMenu.query, artists: 4, albums: 6, songs: 12)
        reconnectMenu.receive(afterReconnect, for: reconnectMenu.query, revision: onlineRev)
        try require(reconnectMenu.selected?.id == .album("b-album-1"),
                    "After reconnecting, the previously typed query must return and select the server's album.")
        reconnectMenu.search("Shared Playlist")
        try require(reconnectMenu.selected?.id == .playlist("b-pl-1"),
                    "After reconnecting, loadCatalog must populate the newly connected server's playlists.")
        print("Command menu navigation and shortcut suspension passed.")
    }

    static func pageStateChecks() throws {
        // 1. LoadPhase mutual exclusion across initial load, cached refresh, loaded, and failure states.
        let initial: LoadPhase<[Int]> = .loading(cached: nil)
        try require(initial.isInitialLoading && initial.isBusy && !initial.hasLoaded && initial.value == nil && initial.failureMessage == nil,
                    "Initial loading phase mismatch.")
        let refreshing: LoadPhase<[Int]> = .loading(cached: [1, 2])
        try require(!refreshing.isInitialLoading && refreshing.isBusy && !refreshing.hasLoaded && refreshing.value == [1, 2],
                    "Cached refresh loading phase mismatch.")
        let loaded: LoadPhase<[Int]> = .loaded([1, 2, 3])
        try require(!loaded.isInitialLoading && !loaded.isBusy && loaded.hasLoaded && loaded.value == [1, 2, 3] && loaded.failureMessage == nil,
                    "Loaded phase mismatch.")
        let failed: LoadPhase<[Int]> = .failed("offline", cached: [1, 2])
        try require(!failed.isInitialLoading && !failed.isBusy && !failed.hasLoaded && failed.value == [1, 2] && failed.failureMessage == "offline",
                    "Failed phase must preserve cached data alongside error message.")

        // 2. PaginatedPage deduplicates items and advances offset/hasMore accurately.
        let t1 = Track(id: "p1", title: "One")
        let t2 = Track(id: "p2", title: "Two")
        let t3 = Track(id: "p3", title: "Three")
        var page = PaginatedPage<Track>()
        page.append([t1, t2], batchSize: 2)
        try require(page.items.map(\.id) == ["p1", "p2"] && page.offset == 2 && page.hasMore,
                    "Full batch must advance offset and keep hasMore true.")
        page.append([t2, t3], batchSize: 2)
        try require(page.items.map(\.id) == ["p1", "p2", "p3"] && page.offset == 4 && page.hasMore,
                    "PaginatedPage must deduplicate overlapping rows.")
        page.append([], batchSize: 2)
        try require(!page.hasMore, "Short batch must clear hasMore.")
        page.reset()
        try require(page.items.isEmpty && page.offset == 0 && !page.hasMore && !page.isLoadingMore,
                    "Reset must clear all pagination fields.")

        // 3. SearchPhase prevents stale empty states while searching or after query changes.
        try require(!SearchPhase.idle.hasEmptyResults(for: "tea") && !SearchPhase.idle.isSearching,
                    "Idle search phase mismatch.")
        let searching = SearchPhase.searching(query: "tea", previous: SearchResults(songs: [t1]))
        try require(searching.isSearching && searching.results.songs.count == 1 && !searching.hasEmptyResults(for: "tea"),
                    "Searching phase must keep previous results and never show empty state.")
        let emptyLoaded = SearchPhase.loaded(query: "tea", results: SearchResults())
        try require(emptyLoaded.hasEmptyResults(for: "tea") && !emptyLoaded.hasEmptyResults(for: "coffee"),
                    "Empty state must match only the settled query.")
        let failedSearch = SearchPhase.failed(query: "tea", message: "timeout", previous: SearchResults(songs: [t1]))
        try require(failedSearch.failureMessage == "timeout" && !failedSearch.hasEmptyResults(for: "tea") && failedSearch.results.songs.count == 1,
                    "Failed search phase mismatch.")
        print("Typed page load, pagination, and search state checks passed.")
    }

    @MainActor
    static func homePageConcurrentRefreshCheck() async throws {
        guard let a1 = Album(stubFrom: Track(id: "t1", title: "One", album: "First", albumId: "a1")),
              let a2 = Album(stubFrom: Track(id: "t2", title: "Two", album: "Second", albumId: "a2")),
              let a3 = Album(stubFrom: Track(id: "t3", title: "Three", album: "Third", albumId: "a3")),
              let n1 = Album(stubFrom: Track(id: "tn1", title: "N1", album: "Newest 1", albumId: "n1")),
              let n2 = Album(stubFrom: Track(id: "tn2", title: "N2", album: "Newest 2", albumId: "n2"))
        else { throw CheckFailure("Expected stub albums for HomePage concurrent refresh check.") }
        let p1 = MusicPlaylist(id: "pl1", name: "Morning", owner: nil)
        let p2 = MusicPlaylist(id: "pl2", name: "Evening", owner: nil)
        let p3 = MusicPlaylist(id: "pl3", name: "Night", owner: nil)

        @MainActor final class StateBox {
            var phase: LoadPhase<HomePageData>
            var resumePending: CheckedContinuation<Void, Never>?
            var pendingStarted: CheckedContinuation<Void, Never>?

            init(_ phase: LoadPhase<HomePageData>) { self.phase = phase }

            func suspendUntilReleased() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    pendingStarted?.resume()
                    pendingStarted = nil
                    resumePending = cont
                }
            }

            func waitUntilSuspended() async {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    if resumePending != nil {
                        cont.resume()
                    } else {
                        pendingStarted = cont
                    }
                }
            }

            func release() {
                resumePending?.resume()
                resumePending = nil
            }
        }

        let box = StateBox(.loaded(HomePageData(
            recentAlbums: [a1],
            newestAlbums: [n1],
            playlists: [p1],
            playlistFailed: false,
            loadedHistorySignature: ["t1"],
            loadedPlaylistRevision: 1
        )))

        // 1. Overlapping history refresh and playlist save must preserve both updates.
        let historyTask = Task { @MainActor in
            await box.suspendUntilReleased()
            box.phase.applyRecentAlbums([a2], signature: ["t2"])
        }
        await box.waitUntilSuspended()
        let playlistTask = Task { @MainActor in
            box.phase.applyPlaylists([p1, p2], revision: 2)
        }
        await playlistTask.value
        box.release()
        await historyTask.value

        guard let afterHistoryAndPlaylist = box.phase.value else {
            throw CheckFailure("Expected loaded HomePageData after overlapping updates.")
        }
        try require(afterHistoryAndPlaylist.recentAlbums == [a2] && afterHistoryAndPlaylist.loadedHistorySignature == ["t2"],
                    "History update must be applied.")
        try require(afterHistoryAndPlaylist.playlists == [p1, p2] && afterHistoryAndPlaylist.loadedPlaylistRevision == 2,
                    "Overlapping history refresh must not overwrite concurrent playlist update.")

        // 2. Overlapping 60-second Recently Added refresh and history refresh must preserve both.
        let newestTask = Task { @MainActor in
            await box.suspendUntilReleased()
            _ = box.phase.applyNewestAlbumsRefresh([n2])
        }
        await box.waitUntilSuspended()
        box.phase.applyRecentAlbums([a3], signature: ["t3"])
        box.release()
        await newestTask.value

        guard let afterNewestAndHistory = box.phase.value else {
            throw CheckFailure("Expected loaded HomePageData after timer refresh.")
        }
        try require(afterNewestAndHistory.newestAlbums == [n2], "Timer refresh must update newestAlbums.")
        try require(afterNewestAndHistory.recentAlbums == [a3] && afterNewestAndHistory.loadedHistorySignature == ["t3"],
                    "Timer refresh must not overwrite concurrent history update.")
        try require(afterNewestAndHistory.playlists == [p1, p2] && afterNewestAndHistory.loadedPlaylistRevision == 2,
                    "Timer refresh must preserve existing playlists.")

        // 3. In-flight Retry (.loading) must not be clobbered by a completing timer refresh or failure.
        let beforeRetry = box.phase.value
        box.phase = .loading(cached: beforeRetry)
        let appliedWhileLoading = box.phase.applyNewestAlbumsRefresh([n1])
        try require(!appliedWhileLoading && box.phase.isBusy,
                    "Timer refresh must not overwrite an active .loading retry.")
        box.phase.applyNewestAlbumsFailure("timeout")
        try require(box.phase.isBusy, "Timer failure must not overwrite an active .loading retry.")

        // 4. Concurrent playlist update finishing during loadInitial must survive applyInitialLoad.
        box.phase.applyPlaylists([p1, p2, p3], revision: 3)
        try require(box.phase.isBusy, "Background playlist update must preserve .loading phase.")
        box.phase.applyInitialLoad(
            recentAlbums: [a3],
            newestAlbums: [n2],
            newestError: nil,
            playlists: [p1, p2],
            playlistsFailed: false,
            startedHistorySignature: ["t3"],
            currentHistorySignature: ["t3"],
            startedPlaylistRevision: 2,
            existingBeforeLoad: beforeRetry
        )
        guard let afterInitial = box.phase.value else {
            throw CheckFailure("Expected loaded HomePageData after applyInitialLoad.")
        }
        try require(box.phase.hasLoaded && afterInitial.playlists == [p1, p2, p3] && afterInitial.loadedPlaylistRevision == 3,
                    "Initial load must preserve newer playlist update that completed while loading.")
        print("Home page concurrent refresh checks passed.")
    }

    static func dlnaStreamErrorDiagnosticsCheck(_ origin: URL) async throws {
        let cases: [(id: String, fullyBuffered: Bool, expected: String)] = [
            ("subsonic-missing", false, "The music server couldn’t find this track (code 70)."),
            ("subsonic-missing", true, "The music server couldn’t find this track (code 70)."),
            ("subsonic-auth", false, "The music server rejected your credentials (code 40)."),
            ("subsonic-forbidden", false, "Your account isn’t allowed to stream this track (code 50)."),
            ("subsonic-generic", false, "The music server couldn’t stream this track (code 0)."),
            ("broken-fixture", false, "The music server couldn’t find this track (HTTP 404)."),
            ("http-500-audio", false, "The music server did not return a playable audio file (HTTP 500)."),
            ("html-200", false, "The music server did not return a playable audio file (text/html).")
        ]
        for item in cases {
            var components = URLComponents(url: origin.appendingPathComponent("rest/stream.view"),
                                           resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "id", value: item.id)]
            let resource = DLNAResource(source: components.url!, contentType: "audio/flac", suffix: "flac")
            do {
                let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1",
                                                        fullyBuffered: item.fullyBuffered)
                relay.stop()
                throw CheckFailure("Expected stream error for \(item.id) (fullyBuffered=\(item.fullyBuffered)).")
            } catch let error as DLNAError {
                try require(error.message == item.expected,
                            "Unexpected error for \(item.id): got '\(error.message)', expected '\(item.expected)'.")
            }
        }
        print("DLNA stream error diagnostics passed.")
    }

    static func newReleaseLibraryMatchingCheck() throws {
        let decoder = JSONDecoder()
        func decodeAlbum(_ json: String) throws -> Album {
            try decoder.decode(Album.self, from: Data(json.utf8))
        }
        let now = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 6, day: 15))!

        // 1. Unicode punctuation differences ("–" vs "-", "’" vs "'") match library albums.
        let hyphenAlbum = try decodeAlbum("""
            {"id":"al-remixes","name":"Science - The Remixes","artist":"deadmau5","year":2026,"releaseTypes":["album"]}
            """)
        let hyphenRelease = ArtistRelease(
            id: UUID(), title: "Science – The Remixes", format: "Album", firstReleaseDate: "2026-03-20", releases: nil,
            credits: [.init(artist: .init(id: UUID(), name: "deadmau5"), name: "deadmau5", joinphrase: nil)]
        )
        let mergedHyphen = HomeRelease.merge(albums: [hyphenAlbum], catalog: [hyphenRelease], asOf: now)
        try require(mergedHyphen.count == 1 && mergedHyphen.first?.album?.id == "al-remixes",
                    "New Release with typographic en-dash must match ASCII-hyphen library album.")

        // 2. Multi-artist collaboration matches via album.artists even when display separators differ.
        let collabArtistID = UUID()
        let collabAlbum = try decodeAlbum("""
            {"id":"al-collab","name":"9 months & 50 hours","artist":"Fred again..; LATIN MAFIA","year":2026,
             "artists":[{"id":"ar-1","name":"Fred again..","musicBrainzId":"\(collabArtistID.uuidString.lowercased())"},
                        {"id":"ar-2","name":"LATIN MAFIA"}]}
            """)
        let collabRelease = ArtistRelease(
            id: UUID(), title: "9 months & 50 hours", format: "Album", firstReleaseDate: "2026-05-01", releases: nil,
            credits: [
                .init(artist: .init(id: collabArtistID, name: "Fred again.."), name: "Fred again..", joinphrase: " & "),
                .init(artist: .init(id: UUID(), name: "LATIN MAFIA"), name: "LATIN MAFIA", joinphrase: nil)
            ]
        )
        let mergedCollab = HomeRelease.merge(albums: [collabAlbum], catalog: [collabRelease], asOf: now)
        try require(mergedCollab.count == 1 && mergedCollab.first?.album?.id == "al-collab",
                    "Collaboration New Release must match library album across different artist separators.")

        // 3. Year-only album from year-1 matches a recent MusicBrainz release, while an unmatched year-only year-1
        //    album does NOT appear as a standalone local-only new release.
        let yearOnlyMatched = try decodeAlbum("""
            {"id":"al-dec25","name":"Late Year LP","artist":"The National","year":2025,"releaseTypes":["album"]}
            """)
        let yearOnlyUnmatched = try decodeAlbum("""
            {"id":"al-old25","name":"Early 2025 LP","artist":"The National","year":2025,"releaseTypes":["album"]}
            """)
        let decRelease = ArtistRelease(
            id: UUID(), title: "Late Year LP", format: "Album", firstReleaseDate: "2025-12-10", releases: nil,
            credits: [.init(artist: .init(id: UUID(), name: "The National"), name: "The National", joinphrase: nil)]
        )
        let mergedYear = HomeRelease.merge(albums: [yearOnlyMatched, yearOnlyUnmatched], catalog: [decRelease], asOf: now)
        try require(mergedYear.count == 1 && mergedYear.first?.album?.id == "al-dec25",
                    "Year-only year-1 album must match recent catalog release without surfacing unmatched old albums.")

        // 4. Single with same title does not falsely match an Album release.
        let singleAlbum = try decodeAlbum("""
            {"id":"al-single","name":"Same Title","artist":"Artist A","year":2026,"releaseTypes":["single"]}
            """)
        let albumRelease = ArtistRelease(
            id: UUID(), title: "Same Title", format: "Album", firstReleaseDate: "2026-04-01", releases: nil,
            credits: [.init(artist: .init(id: UUID(), name: "Artist A"), name: "Artist A", joinphrase: nil)]
        )
        let mergedSingle = HomeRelease.merge(albums: [singleAlbum], catalog: [albumRelease], asOf: now)
        try require(mergedSingle.count == 1 && mergedSingle.first?.album == nil,
                    "Single release type must not match an Album new release.")

        // 5. ArtistPage refreshed matches featured collaboration albums without adding them as local-only duplicates.
        let refreshed = HomeRelease.refreshed([collabRelease], saved: [], albums: [],
                                              additionalLibraryAlbums: [collabAlbum], asOf: now)
        try require(refreshed.count == 1 && refreshed.first?.album?.id == "al-collab",
                    "HomeRelease.refreshed must resolve featured library albums for artist New Releases.")

        // 6. Featured album by another artist with the same title/year must NOT match unless artist credits or MBID match.
        let unrelatedGuestAlbum = try decodeAlbum("""
            {"id":"al-guest","name":"Same Title","artist":"Other Artist","year":2026,"releaseTypes":["album"],
             "artists":[{"id":"ar-other","name":"Other Artist"}]}
            """)
        let refreshedUnrelated = HomeRelease.refreshed([albumRelease], saved: [], albums: [],
                                                       additionalLibraryAlbums: [unrelatedGuestAlbum], asOf: now)
        try require(refreshedUnrelated.count == 1 && refreshedUnrelated.first?.album == nil,
                    "HomeRelease.refreshed must verify artist credits before matching additional library albums by title/year.")

        // 7. Direct MBID match in additionalLibraryAlbums still resolves even when album artist text differs.
        let mbidReleaseID = UUID()
        let mbidFeaturedAlbum = try decodeAlbum("""
            {"id":"al-mbid","name":"Different Local Title","artist":"Various Artists","year":2026,"releaseTypes":["album"],
             "musicBrainzId":"\(mbidReleaseID.uuidString.lowercased())"}
            """)
        let mbidRelease = ArtistRelease(
            id: mbidReleaseID, title: "Same Title", format: "Album", firstReleaseDate: "2026-04-01", releases: nil,
            credits: [.init(artist: .init(id: UUID(), name: "Artist A"), name: "Artist A", joinphrase: nil)]
        )
        let refreshedMBID = HomeRelease.refreshed([mbidRelease], saved: [], albums: [],
                                                  additionalLibraryAlbums: [mbidFeaturedAlbum], asOf: now)
        try require(refreshedMBID.count == 1 && refreshedMBID.first?.album?.id == "al-mbid",
                    "HomeRelease.refreshed must retain direct MBID matches for additional library albums.")

        // 8. Undated and precise earlier self-titled albums must NOT falsely match a newer self-titled release.
        let undatedSelfTitled = try decodeAlbum("""
            {"id":"al-undated","name":"Self Titled","artist":"Same Artist","releaseTypes":["album"]}
            """)
        let earlierFullDate = try decodeAlbum("""
            {"id":"al-2025-jan","name":"Self Titled","artist":"Same Artist","year":2025,
             "releaseDate":{"year":2025,"month":1,"day":10},"releaseTypes":["album"]}
            """)
        let earlierYearOnly = try decodeAlbum("""
            {"id":"al-2025-yr","name":"Self Titled","artist":"Same Artist","year":2025,"releaseTypes":["album"]}
            """)
        let late2026Release = ArtistRelease(
            id: UUID(), title: "Self Titled", format: "Album", firstReleaseDate: "2026-11-20", releases: nil,
            credits: [.init(artist: .init(id: UUID(), name: "Same Artist"), name: "Same Artist", joinphrase: nil)]
        )
        let jan2026Release = ArtistRelease(
            id: UUID(), title: "Self Titled", format: "Album", firstReleaseDate: "2026-01-15", releases: nil,
            credits: [.init(artist: .init(id: UUID(), name: "Same Artist"), name: "Same Artist", joinphrase: nil)]
        )
        let dec2025Release = ArtistRelease(
            id: UUID(), title: "Self Titled", format: "Album", firstReleaseDate: "2025-12-27", releases: nil,
            credits: [.init(artist: .init(id: UUID(), name: "Same Artist"), name: "Same Artist", joinphrase: nil)]
        )
        let year2026Only = try decodeAlbum("""
            {"id":"al-2026-yr","name":"Self Titled","artist":"Same Artist","year":2026,"releaseTypes":["album"]}
            """)
        try require(HomeRelease.refreshed([late2026Release], saved: [], albums: [undatedSelfTitled], asOf: now).first?.album == nil,
                    "Undated same-title library album must not match a new release.")
        try require(HomeRelease.refreshed([late2026Release], saved: [], albums: [earlierFullDate], asOf: now).first?.album == nil,
                    "Full-date 2025-01-10 album must not match a 2026-11-20 release.")
        try require(HomeRelease.refreshed([jan2026Release], saved: [], albums: [earlierFullDate], asOf: now).first?.album == nil,
                    "Full-date 2025-01-10 album must not match a 2026-01-15 release.")
        try require(HomeRelease.refreshed([late2026Release], saved: [], albums: [earlierYearOnly], asOf: now).first?.album == nil,
                    "Year-only 2025 album must not match a November 2026 release.")
        try require(HomeRelease.refreshed([jan2026Release], saved: [], albums: [earlierYearOnly], asOf: now).first?.album?.id == "al-2025-yr",
                    "Year-only 2025 album should match a compatible January 2026 release.")
        try require(HomeRelease.refreshed([dec2025Release], saved: [], albums: [year2026Only], asOf: now).first?.album?.id == "al-2026-yr",
                    "Year-only 2026 album should match a compatible December 2025 release.")

        // 9. Artist disambiguation requires exact year matches so homonymous artists do not tie or misidentify.
        let novaA = UUID()
        let novaB = UUID()
        let novaLibraryAlbum = try decodeAlbum("""
            {"id":"al-home-2024","name":"Home","artist":"Nova","year":2024,"releaseTypes":["album"]}
            """)
        let novaARelease = ArtistRelease(
            id: UUID(), title: "Home", format: "Album", firstReleaseDate: "2024-01-10", releases: nil,
            credits: [.init(artist: .init(id: novaA, name: "Nova"), name: "Nova", joinphrase: nil)]
        )
        let novaBRelease = ArtistRelease(
            id: UUID(), title: "Home", format: "Album", firstReleaseDate: "2023-12-20", releases: nil,
            credits: [.init(artist: .init(id: novaB, name: "Nova"), name: "Nova", joinphrase: nil)]
        )
        let resolvedBoth = ReleaseCatalog.disambiguateArtistID(
            candidates: [novaA, novaB], albums: [novaLibraryAlbum], response: [novaARelease, novaBRelease]
        )
        try require(resolvedBoth == novaA,
                    "Artist disambiguation must require exact year and pick artist A (2024) over artist B (2023).")
        let resolvedOnlyB = ReleaseCatalog.disambiguateArtistID(
            candidates: [novaA, novaB], albums: [novaLibraryAlbum], response: [novaBRelease]
        )
        try require(resolvedOnlyB == nil,
                    "Artist disambiguation must not misidentify artist B from an adjacent-year release.")
        print("New Release library matching checks passed.")
    }

    @MainActor static func releaseRefreshFallbackCheck(_ origin: URL) async throws {
        let suiteName = "local.teacup.release-refresh-fallback"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("No fixture preferences available.")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let server = try Server(address: origin.absoluteString, username: "release-scan-503", password: "fixture-password",
                                allowLocalHTTP: true)
        let calendar = Calendar(identifier: .gregorian)
        let cutoff = calendar.date(byAdding: .year, value: -1, to: Date.now)!
        let recentPrevYearDate = calendar.date(byAdding: .day, value: 5, to: cutoff)!
        let releaseDateStr = recentPrevYearDate.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let release = ArtistRelease(
            id: UUID(), title: "Late Year LP", format: "Album", firstReleaseDate: releaseDateStr, releases: nil,
            credits: [.init(artist: .init(id: UUID(), name: "The National"), name: "The National", joinphrase: nil)]
        )

        let library = Library(clock: TestClock())
        library.server = server
        let settings = Settings(defaults: defaults)

        // 1. First scan succeeds and matches the year-only previous-year album to the recent catalog release.
        await library.loadHomeReleases(refresh: true, settings: settings) { _, _, _ in [release] }
        try require(library.homeReleases.count == 1 && library.homeReleases.first?.album?.id == "al-prev-year",
                    "Initial scan must match year-only previous-year library album.")

        // 2. Refresh when getAlbumList2 fails (HTTP 503) with unchanged artists preserves the matched album.
        await library.loadHomeReleases(refresh: true, settings: settings) { _, _, _ in [release] }
        try require(library.homeReleases.count == 1 && library.homeReleases.first?.album?.id == "al-prev-year",
                    "Failed getAlbumList2 refresh must preserve previously matched year-only album.")

        // 3. Refresh when getAlbumList2 fails (HTTP 503) and artist list changed also preserves the matched album.
        await library.loadHomeReleases(refresh: true, settings: settings) { _, _, _ in [release] }
        try require(library.homeReleases.count == 1 && library.homeReleases.first?.album?.id == "al-prev-year",
                    "Failed getAlbumList2 refresh after artist list change must preserve previously matched year-only album.")
        print("Release refresh fallback preserves year-only library matches.")
    }

    static func audioQualitySummaryCheck() throws {
        let flacTrack = Track(id: "t-flac", title: "Tea", artist: "Cup", suffix: "flac",
                              bitRate: 900, bitDepth: 16, samplingRate: 44_100)
        let flacSource = AudioStreamDetails(format: "FLAC", kilobitsPerSecond: 900)
        let aacStream = AudioStreamDetails(format: "AAC", kilobitsPerSecond: 131)

        // 1. Transcoded stream: VoiceOver announces played AAC quality first, then source FLAC and output.
        guard let transcoded = AudioQualitySummary(stream: aacStream, source: flacSource, track: flacTrack, outputName: "This Mac") else {
            throw CheckFailure("Expected AudioQualitySummary for transcoded stream.")
        }
        try require(transcoded.label == "AAC · 131 kbps",
                    "Unexpected transcoded hover label: \(transcoded.label)")
        try require(transcoded.help == "FLAC · 900 kbps · 44.1 kHz · 16-bit\nOutput: This Mac",
                    "Unexpected transcoded help: \(transcoded.help)")
        try require(transcoded.accessibilityText == "AAC · 131 kbps\nSource: FLAC · 900 kbps · 44.1 kHz · 16-bit\nOutput: This Mac",
                    "Unexpected transcoded VoiceOver text: \(transcoded.accessibilityText)")

        // 2. Stream known with no track source metadata: VoiceOver includes played stream, no leading newline.
        let bareTrack = Track(id: "t-bare", title: "Bare", artist: "Cup")
        guard let streamOnly = AudioQualitySummary(stream: aacStream, source: nil, track: bareTrack, outputName: "This Mac") else {
            throw CheckFailure("Expected AudioQualitySummary when only stream details exist.")
        }
        try require(streamOnly.label == "AAC · 131 kbps",
                    "Unexpected stream-only label: \(streamOnly.label)")
        try require(streamOnly.help == "Output: This Mac",
                    "Unexpected stream-only help: \(streamOnly.help)")
        try require(streamOnly.accessibilityText == "AAC · 131 kbps\nOutput: This Mac",
                    "Unexpected stream-only VoiceOver text: \(streamOnly.accessibilityText)")

        // 3. Stream unknown: VoiceOver keeps the same "Source ..." prefix as the hover label.
        guard let sourceOnly = AudioQualitySummary(stream: nil, source: flacSource, track: flacTrack, outputName: "Living Room") else {
            throw CheckFailure("Expected AudioQualitySummary when only source details exist.")
        }
        try require(sourceOnly.label == "Source FLAC · 900 kbps",
                    "Unexpected source-only label: \(sourceOnly.label)")
        try require(sourceOnly.accessibilityText == "Source FLAC · 900 kbps\n44.1 kHz · 16-bit\nOutput: Living Room",
                    "Unexpected source-only VoiceOver text: \(sourceOnly.accessibilityText)")

        // 4. Direct playback matching source: no duplicated format/bitrate line.
        guard let direct = AudioQualitySummary(stream: flacSource, source: flacSource, track: flacTrack, outputName: "This Mac") else {
            throw CheckFailure("Expected AudioQualitySummary for direct stream.")
        }
        try require(direct.label == "FLAC · 900 kbps",
                    "Unexpected direct label: \(direct.label)")
        try require(direct.accessibilityText == "FLAC · 900 kbps\n44.1 kHz · 16-bit\nOutput: This Mac",
                    "Unexpected direct VoiceOver text: \(direct.accessibilityText)")

        // 5. Neither stream nor source known: omitted.
        try require(AudioQualitySummary(stream: nil, source: nil, track: bareTrack, outputName: "This Mac") == nil,
                    "Expected nil AudioQualitySummary when both stream and source are absent.")

        print("Audio quality summary checks passed.")
    }
}

private actor WaveformPreviewCheck {
    private(set) var trace: AudioLevelTrace?

    func record(_ trace: AudioLevelTrace) {
        self.trace = trace
    }
}


private actor ReleaseResumeRecorder {
    private(set) var batches: [[String]] = []
    private(set) var visible: [String] = []

    func record(_ artists: [String], visible: [String]) {
        batches.append(artists)
        self.visible = visible
    }
}
