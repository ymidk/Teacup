import Foundation
import SwiftUI
#if TEACUP_TEST
import os
#endif

/// Injectable monotonic clock abstraction. Production uses `ContinuousClock`; tests inject `TestClock`.
protocol AppClock: Sendable {
    var now: ContinuousClock.Instant { get }
    func sleep(until deadline: ContinuousClock.Instant) async throws
    func sleep(for duration: Duration) async throws
}

extension AppClock {
    func sleep(for duration: Duration) async throws {
        try await sleep(until: now.advanced(by: duration))
    }
}

extension ContinuousClock: AppClock {
    func sleep(until deadline: ContinuousClock.Instant) async throws {
        try await sleep(until: deadline, tolerance: nil)
    }

    func sleep(for duration: Duration) async throws {
        try await sleep(for: duration, tolerance: nil)
    }
}

private struct AppClockKey: EnvironmentKey {
    static let defaultValue: any AppClock = ContinuousClock()
}

extension EnvironmentValues {
    var appClock: any AppClock {
        get { self[AppClockKey.self] }
        set { self[AppClockKey.self] = newValue }
    }
}

#if TEACUP_TEST
/// Deterministic manual clock for tests. Time only moves when explicitly advanced.
final class TestClock: AppClock, Sendable {
    private struct Waiter: Sendable {
        let id: UInt64
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct Hook: Sendable {
        let id: UInt64
        let threshold: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State: Sendable {
        var now: ContinuousClock.Instant
        var nextID: UInt64 = 0
        var waiters: [Waiter] = []
        var hooks: [Hook] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(now: ContinuousClock.Instant = ContinuousClock.now) {
        self.state = OSAllocatedUnfairLock(initialState: State(now: now))
    }

    var now: ContinuousClock.Instant {
        state.withLock { $0.now }
    }

    var sleeperCount: Int {
        state.withLock { $0.waiters.count }
    }

    var nextDeadline: ContinuousClock.Instant? {
        state.withLock { $0.waiters.map(\.deadline).min() }
    }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        let id = state.withLock { state -> UInt64? in
            if deadline <= state.now { return nil }
            state.nextID += 1
            return state.nextID
        }
        guard let id else {
            await Task.yield()
            try Task.checkCancellation()
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Action { case resumeNow, cancelNow, wait([CheckedContinuation<Void, Error>]) }
                let action: Action = state.withLock { state in
                    if Task.isCancelled { return .cancelNow }
                    if deadline <= state.now { return .resumeNow }
                    state.waiters.append(Waiter(id: id, deadline: deadline, continuation: continuation))
                    let count = state.waiters.count
                    var satisfied: [CheckedContinuation<Void, Error>] = []
                    state.hooks.removeAll { hook in
                        if count >= hook.threshold {
                            satisfied.append(hook.continuation)
                            return true
                        }
                        return false
                    }
                    return .wait(satisfied)
                }
                switch action {
                case .resumeNow:
                    continuation.resume()
                case .cancelNow:
                    continuation.resume(throwing: CancellationError())
                case .wait(let hooks):
                    for hook in hooks { hook.resume() }
                }
            }
        } onCancel: {
            let removed = state.withLock { state -> CheckedContinuation<Void, Error>? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index).continuation
            }
            removed?.resume(throwing: CancellationError())
        }
    }

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        if duration <= .zero {
            await Task.yield()
            try Task.checkCancellation()
            return
        }
        let deadline = state.withLock { $0.now.advanced(by: duration) }
        try await sleep(until: deadline)
    }

    /// Suspends until at least `count` tasks are sleeping on this clock.
    func waitForSleepers(_ count: Int = 1) async throws {
        try Task.checkCancellation()
        let id = state.withLock { state -> UInt64? in
            if state.waiters.count >= count { return nil }
            state.nextID += 1
            return state.nextID
        }
        guard let id else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Action { case resumeNow, cancelNow, wait }
                let action: Action = state.withLock { state in
                    if Task.isCancelled { return .cancelNow }
                    if state.waiters.count >= count { return .resumeNow }
                    state.hooks.append(Hook(id: id, threshold: count, continuation: continuation))
                    return .wait
                }
                switch action {
                case .resumeNow: continuation.resume()
                case .cancelNow: continuation.resume(throwing: CancellationError())
                case .wait: break
                }
            }
        } onCancel: {
            let removed = state.withLock { state -> CheckedContinuation<Void, Error>? in
                guard let index = state.hooks.firstIndex(where: { $0.id == id }) else { return nil }
                return state.hooks.remove(at: index).continuation
            }
            removed?.resume(throwing: CancellationError())
        }
    }

    /// Advances virtual time by `duration`, stepping chronologically through each due sleeper.
    func advance(by duration: Duration) async {
        let target = state.withLock { $0.now.advanced(by: duration) }
        await advance(to: target)
    }

    /// Advances virtual time to `target`, stepping chronologically through each due sleeper.
    func advance(to target: ContinuousClock.Instant) async {
        while true {
            let batch: [CheckedContinuation<Void, Error>] = state.withLock { state in
                guard state.now < target else { return [] }
                let earliest = state.waiters.map(\.deadline).min()
                if let earliest, earliest <= target {
                    state.now = earliest
                    var due: [CheckedContinuation<Void, Error>] = []
                    state.waiters.removeAll { waiter in
                        if waiter.deadline <= earliest {
                            due.append(waiter.continuation)
                            return true
                        }
                        return false
                    }
                    return due
                } else {
                    state.now = target
                    return []
                }
            }
            if batch.isEmpty { break }
            for continuation in batch { continuation.resume() }
            for _ in 0..<4 { await Task.yield() }
        }
        for _ in 0..<4 { await Task.yield() }
    }

    /// Advances directly to the earliest pending sleeper and wakes it, returning the elapsed virtual duration.
    @discardableResult
    func advanceToNextSleeper() async -> Duration? {
        let step: (delta: Duration, continuations: [CheckedContinuation<Void, Error>])? = state.withLock { state in
            guard let earliest = state.waiters.map(\.deadline).min() else { return nil }
            let delta = state.now.duration(to: earliest)
            state.now = earliest
            var due: [CheckedContinuation<Void, Error>] = []
            state.waiters.removeAll { waiter in
                if waiter.deadline <= earliest {
                    due.append(waiter.continuation)
                    return true
                }
                return false
            }
            return (delta, due)
        }
        guard let step else { return nil }
        for continuation in step.continuations { continuation.resume() }
        for _ in 0..<4 { await Task.yield() }
        return step.delta
    }
}
#endif
