import Foundation
import SwiftUI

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

/// Runs `transform` concurrently on each element while preserving input order.
func concurrentMap<Input: Sendable, Output: Sendable>(
    _ items: [Input],
    _ transform: @escaping @Sendable (Input) async -> Output
) async -> [Output] {
    guard !items.isEmpty else { return [] }
    return await withTaskGroup(of: (Int, Output).self, returning: [Output].self) { group in
        for (index, item) in items.enumerated() {
            group.addTask { (index, await transform(item)) }
        }
        var ordered = Array<Output?>(repeating: nil, count: items.count)
        for await (index, output) in group { ordered[index] = output }
        return ordered.compactMap { $0 }
    }
}

/// Throwing variant of `concurrentMap` preserving input order.
func concurrentTryMap<Input: Sendable, Output: Sendable>(
    _ items: [Input],
    _ transform: @escaping @Sendable (Input) async throws -> Output
) async throws -> [Output] {
    guard !items.isEmpty else { return [] }
    return try await withThrowingTaskGroup(of: (Int, Output).self, returning: [Output].self) { group in
        for (index, item) in items.enumerated() {
            group.addTask { (index, try await transform(item)) }
        }
        var ordered = Array<Output?>(repeating: nil, count: items.count)
        for try await (index, output) in group { ordered[index] = output }
        return ordered.compactMap { $0 }
    }
}
