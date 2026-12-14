import Foundation

/// Deterministic SplitMix64 PRNG for reproducible property tests.
struct SeededRNG: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextBool(trueProbability: Double = 0.5) -> Bool {
        nextUnitDouble() < trueProbability
    }

    mutating func nextUnitDouble() -> Double {
        Double(next() >> 11) * (1.0 / Double(1 << 53))
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        if range.lowerBound == range.upperBound { return range.lowerBound }
        let span = UInt64(bitPattern: Int64(range.upperBound) &- Int64(range.lowerBound))
        if span == UInt64.max {
            return Int(bitPattern: UInt(truncatingIfNeeded: next()))
        }
        let offset = nextBounded(span &+ 1)
        return Int(Int64(range.lowerBound) &+ Int64(bitPattern: offset))
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        range.lowerBound + nextUnitDouble() * (range.upperBound - range.lowerBound)
    }

    mutating func split() -> SeededRNG {
        SeededRNG(seed: next())
    }

    private mutating func nextBounded(_ bound: UInt64) -> UInt64 {
        let threshold = (0 &- bound) % bound
        while true {
            let value = next()
            if value >= threshold { return value % bound }
        }
    }
}

/// Lazy rose tree carrying a generated value together with progressively simpler shrinks.
struct ShrinkTree<Value: Sendable>: Sendable {
    let value: Value
    let children: @Sendable () -> [ShrinkTree<Value>]

    init(_ value: Value, children: @escaping @Sendable () -> [ShrinkTree<Value>] = { [] }) {
        self.value = value
        self.children = children
    }

    func map<B: Sendable>(_ transform: @escaping @Sendable (Value) -> B) -> ShrinkTree<B> {
        let mapped = transform(value)
        let makeChildren = children
        return ShrinkTree<B>(mapped) {
            makeChildren().map { $0.map(transform) }
        }
    }

    func flatMap<B: Sendable>(_ transform: @escaping @Sendable (Value) -> ShrinkTree<B>) -> ShrinkTree<B> {
        let inner = transform(value)
        let makeChildren = children
        return ShrinkTree<B>(inner.value) {
            makeChildren().map { $0.flatMap(transform) } + inner.children()
        }
    }

    func filter(_ predicate: @escaping @Sendable (Value) -> Bool) -> ShrinkTree<Value> {
        let makeChildren = children
        return ShrinkTree<Value>(value) {
            makeChildren().compactMap { child in
                predicate(child.value) ? child.filter(predicate) : nil
            }
        }
    }
}

/// Composable generator with integrated shrinking.
struct Gen<Value: Sendable>: Sendable {
    let run: @Sendable (inout SeededRNG) -> ShrinkTree<Value>

    init(_ run: @escaping @Sendable (inout SeededRNG) -> ShrinkTree<Value>) {
        self.run = run
    }

    func generate(using rng: inout SeededRNG) -> ShrinkTree<Value> {
        run(&rng)
    }

    func map<B: Sendable>(_ transform: @escaping @Sendable (Value) -> B) -> Gen<B> {
        Gen<B> { rng in
            self.run(&rng).map(transform)
        }
    }

    func flatMap<B: Sendable>(_ transform: @escaping @Sendable (Value) -> Gen<B>) -> Gen<B> {
        Gen<B> { rng in
            let innerSeed = rng.next()
            let outer = self.run(&rng)
            return outer.flatMap { value in
                var innerRNG = SeededRNG(seed: innerSeed)
                return transform(value).run(&innerRNG)
            }
        }
    }

    func suchThat(maxAttempts: Int = 64, _ predicate: @escaping @Sendable (Value) -> Bool) -> Gen<Value> {
        Gen<Value> { rng in
            var last: ShrinkTree<Value>?
            for _ in 0..<maxAttempts {
                let candidate = self.run(&rng)
                if predicate(candidate.value) {
                    return candidate.filter(predicate)
                }
                last = candidate
            }
            return last!
        }
    }

    static func constant(_ value: Value) -> Gen<Value> {
        Gen { _ in ShrinkTree(value) }
    }

    static func element(of values: [Value]) -> Gen<Value> {
        precondition(!values.isEmpty, "Gen.element requires at least one element")
        return Gen<Int>.int(in: 0...(values.count - 1)).map { values[$0] }
    }

    static func oneOf(_ generators: [Gen<Value>]) -> Gen<Value> {
        precondition(!generators.isEmpty, "Gen.oneOf requires at least one generator")
        return Gen<Int>.int(in: 0...(generators.count - 1)).flatMap { generators[$0] }
    }

    static func frequency(_ weighted: [(Int, Gen<Value>)]) -> Gen<Value> {
        let valid = weighted.filter { $0.0 > 0 }
        precondition(!valid.isEmpty, "Gen.frequency requires positive weights")
        let total = valid.reduce(0) { $0 + $1.0 }
        return Gen<Value> { rng in
            var pick = rng.nextInt(in: 0...(total - 1))
            var chosenIndex = 0
            for (index, entry) in valid.enumerated() {
                if pick < entry.0 {
                    chosenIndex = index
                    break
                }
                pick -= entry.0
            }
            let innerSeed = rng.next()
            var innerRNG = SeededRNG(seed: innerSeed)
            let chosenTree = valid[chosenIndex].1.run(&innerRNG)
            if chosenIndex == 0 { return chosenTree }
            // Also offer shrinking toward the first (simplest) generator variant.
            let fallbackSeed = rng.next()
            return ShrinkTree(chosenTree.value) {
                var fallbackRNG = SeededRNG(seed: fallbackSeed)
                let simpler = valid[0].1.run(&fallbackRNG)
                return [simpler] + chosenTree.children()
            }
        }
    }

    static func optional(_ inner: Gen<Value>, nilProbability: Double = 0.25) -> Gen<Value?> {
        Gen<Value?> { rng in
            if rng.nextBool(trueProbability: nilProbability) {
                return ShrinkTree(nil)
            }
            return shrinkOptionalTree(inner.run(&rng))
        }
    }

    static func array(of element: Gen<Value>, count: ClosedRange<Int>) -> Gen<[Value]> {
        Gen<[Value]> { rng in
            let n = rng.nextInt(in: count)
            var trees: [ShrinkTree<Value>] = []
            trees.reserveCapacity(n)
            for _ in 0..<n {
                trees.append(element.run(&rng))
            }
            return shrinkArrayTree(trees, minCount: count.lowerBound)
        }
    }

    /// Generator for domain action sequences with integrated chunk-deletion and per-step shrinking.
    static func actions(of action: Gen<Value>, count: ClosedRange<Int>) -> Gen<[Value]> {
        array(of: action, count: count)
    }

    static func zip<A: Sendable, B: Sendable>(_ a: Gen<A>, _ b: Gen<B>) -> Gen<(A, B)> where Value == (A, B) {
        Gen<(A, B)> { rng in
            shrinkPair(a.run(&rng), b.run(&rng))
        }
    }

    static func zip<A: Sendable, B: Sendable, C: Sendable>(
        _ a: Gen<A>, _ b: Gen<B>, _ c: Gen<C>
    ) -> Gen<(A, B, C)> where Value == (A, B, C) {
        Gen<(A, B)>.zip(a, b).flatMap { pair in
            c.map { (pair.0, pair.1, $0) }
        }
    }

    static func zip<A: Sendable, B: Sendable, C: Sendable, D: Sendable>(
        _ a: Gen<A>, _ b: Gen<B>, _ c: Gen<C>, _ d: Gen<D>
    ) -> Gen<(A, B, C, D)> where Value == (A, B, C, D) {
        Gen<(A, B)>.zip(a, b).flatMap { ab in
            Gen<(C, D)>.zip(c, d).map { (ab.0, ab.1, $0.0, $0.1) }
        }
    }

    static func zip<A: Sendable, B: Sendable, C: Sendable, D: Sendable, E: Sendable>(
        _ a: Gen<A>, _ b: Gen<B>, _ c: Gen<C>, _ d: Gen<D>, _ e: Gen<E>
    ) -> Gen<(A, B, C, D, E)> where Value == (A, B, C, D, E) {
        Gen<(A, B, C)>.zip(a, b, c).flatMap { abc in
            Gen<(D, E)>.zip(d, e).map { (abc.0, abc.1, abc.2, $0.0, $0.1) }
        }
    }
}

extension Gen where Value == Int {
    static func int(in range: ClosedRange<Int>) -> Gen<Int> {
        Gen<Int> { rng in
            let value = rng.nextInt(in: range)
            let target = range.contains(0) ? 0 : range.lowerBound
            return shrinkIntTree(value, toward: target)
        }
    }
}

extension Gen where Value == Bool {
    static func bool(trueProbability: Double = 0.5) -> Gen<Bool> {
        Gen<Bool> { rng in
            let value = rng.nextBool(trueProbability: trueProbability)
            return value ? ShrinkTree(true) { [ShrinkTree(false)] } : ShrinkTree(false)
        }
    }
}

extension Gen where Value == Double {
    static func double(in range: ClosedRange<Double>) -> Gen<Double> {
        Gen<Double> { rng in
            let value = rng.nextDouble(in: range)
            let target = range.contains(0) ? 0.0 : range.lowerBound
            return shrinkDoubleTree(value, toward: target, in: range)
        }
    }
}

extension Gen where Value == String {
    static let alphanumericAlphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")

    static func string(
        length: ClosedRange<Int>,
        alphabet: [Character] = alphanumericAlphabet
    ) -> Gen<String> {
        Gen<Character>.array(of: .element(of: alphabet), count: length).map { String($0) }
    }
}

// MARK: - Integrated Shrink Tree Builders

private func shrinkIntTree(_ value: Int, toward target: Int) -> ShrinkTree<Int> {
    if value == target { return ShrinkTree(value) }
    return ShrinkTree(value) {
        var candidates: [Int] = []
        candidates.append(target)
        var step = (value - target) / 2
        while step != 0 {
            let candidate = value - step
            if candidate != value && candidate != target && candidates.last != candidate {
                candidates.append(candidate)
            }
            step /= 2
        }
        let unit = value > target ? value - 1 : value + 1
        if unit != target && unit != value && !candidates.contains(unit) {
            candidates.append(unit)
        }
        return candidates.map { shrinkIntTree($0, toward: target) }
    }
}

private func shrinkDoubleTree(_ value: Double, toward target: Double, in range: ClosedRange<Double>) -> ShrinkTree<Double> {
    guard value.isFinite, abs(value - target) > 1e-6 else { return ShrinkTree(value) }
    return ShrinkTree(value) {
        var candidates: [Double] = [target]
        let rounded = value.rounded()
        if range.contains(rounded), abs(rounded - value) > 1e-6, abs(rounded - target) > 1e-6 {
            candidates.append(rounded)
        }
        let mid = target + (value - target) * 0.5
        if range.contains(mid), abs(mid - value) > 1e-4, abs(mid - target) > 1e-4 {
            candidates.append(mid)
        }
        return candidates.map { shrinkDoubleTree($0, toward: target, in: range) }
    }
}

private func shrinkOptionalTree<T: Sendable>(_ node: ShrinkTree<T>) -> ShrinkTree<T?> {
    ShrinkTree<T?>(node.value) {
        [ShrinkTree<T?>(nil)] + node.children().map(shrinkOptionalTree)
    }
}

private func shrinkPair<A: Sendable, B: Sendable>(_ a: ShrinkTree<A>, _ b: ShrinkTree<B>) -> ShrinkTree<(A, B)> {
    ShrinkTree((a.value, b.value)) {
        a.children().map { shrinkPair($0, b) } + b.children().map { shrinkPair(a, $0) }
    }
}

private func shrinkArrayTree<T: Sendable>(_ elements: [ShrinkTree<T>], minCount: Int) -> ShrinkTree<[T]> {
    ShrinkTree(elements.map(\.value)) {
        var next: [ShrinkTree<[T]>] = []
        let count = elements.count
        // 1. Remove progressively smaller chunks (fast binary shrinking for long arrays/action sequences).
        if count > minCount {
            if minCount == 0 && count > 1 {
                next.append(ShrinkTree([]))
            }
            var chunk = max(1, (count - minCount) / 2)
            while true {
                if count - chunk >= minCount {
                    var start = 0
                    while start < count {
                        let end = min(count, start + chunk)
                        if count - (end - start) >= minCount {
                            var reduced = elements
                            reduced.removeSubrange(start..<end)
                            next.append(shrinkArrayTree(reduced, minCount: minCount))
                        }
                        if chunk == 1 {
                            start += 1
                        } else {
                            start = end
                        }
                    }
                }
                if chunk == 1 { break }
                chunk = max(1, chunk / 2)
            }
        }
        // 2. Shrink individual elements in place.
        for index in 0..<count {
            for child in elements[index].children() {
                var replaced = elements
                replaced[index] = child
                next.append(shrinkArrayTree(replaced, minCount: minCount))
            }
        }
        return next
    }
}

// MARK: - Runner & Configuration

enum PropertyConfig {
    static var seedOverride: UInt64? {
        guard let raw = ProcessInfo.processInfo.environment["TEACUP_PROPERTY_SEED"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if raw.hasPrefix("0x") || raw.hasPrefix("0X") {
            return UInt64(raw.dropFirst(2), radix: 16)
        }
        return UInt64(raw)
    }

    static var iterationsOverride: Int? {
        guard let raw = ProcessInfo.processInfo.environment["TEACUP_PROPERTY_ITERATIONS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let parsed = Int(raw), parsed > 0 else { return nil }
        return parsed
    }

    static func defaultSeed(for name: String) -> UInt64 {
        // FNV-1a 64-bit hash so each property has a stable, distinct default seed.
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in name.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01B3
        }
        return hash
    }

    static func resolveSeed(name: String, explicit: UInt64?) -> UInt64 {
        explicit ?? seedOverride ?? defaultSeed(for: name)
    }

    static func resolveIterations(default count: Int) -> Int {
        iterationsOverride ?? count
    }
}

struct PropertyFailure: LocalizedError {
    let propertyName: String
    let seed: UInt64
    let iteration: Int
    let totalIterations: Int
    let shrinkSteps: Int
    let shrunkExample: String
    let originalExample: String
    let underlyingMessage: String

    var errorDescription: String? {
        """
        Property '\(propertyName)' failed on iteration \(iteration)/\(totalIterations) (shrunk in \(shrinkSteps) step\(shrinkSteps == 1 ? "" : "s")).
          Seed: \(seed) (reproduce: TEACUP_PROPERTY_SEED=\(seed) ./scripts/test.sh \(propertyName))
          Error: \(underlyingMessage)
          Shrunk: \(shrunkExample)
          Original: \(originalExample)
        """
    }
}

/// Runs a synchronous property test with integrated shrinking on failure.
func forAll<T: Sendable>(
    _ name: String,
    iterations: Int = 200,
    seed: UInt64? = nil,
    maxShrinkSteps: Int = 150,
    _ generator: Gen<T>,
    check: (T) throws -> Void
) throws {
    let resolvedSeed = PropertyConfig.resolveSeed(name: name, explicit: seed)
    let total = PropertyConfig.resolveIterations(default: iterations)
    var rng = SeededRNG(seed: resolvedSeed)

    for iteration in 1...total {
        let tree = generator.generate(using: &rng)
        do {
            try check(tree.value)
        } catch {
            var current = tree
            var currentError = error
            var shrinks = 0
            while shrinks < maxShrinkSteps {
                var improved = false
                for candidate in current.children().prefix(64) {
                    do {
                        try check(candidate.value)
                    } catch let candidateError {
                        current = candidate
                        currentError = candidateError
                        shrinks += 1
                        improved = true
                        break
                    }
                }
                if !improved { break }
            }
            throw PropertyFailure(
                propertyName: name,
                seed: resolvedSeed,
                iteration: iteration,
                totalIterations: total,
                shrinkSteps: shrinks,
                shrunkExample: String(describing: current.value),
                originalExample: String(describing: tree.value),
                underlyingMessage: currentError.localizedDescription
            )
        }
    }
}

/// Runs an async property test with integrated shrinking on failure.
func forAllAsync<T: Sendable>(
    _ name: String,
    iterations: Int = 60,
    seed: UInt64? = nil,
    maxShrinkSteps: Int = 60,
    _ generator: Gen<T>,
    check: (T) async throws -> Void
) async throws {
    let resolvedSeed = PropertyConfig.resolveSeed(name: name, explicit: seed)
    let total = PropertyConfig.resolveIterations(default: iterations)
    var rng = SeededRNG(seed: resolvedSeed)

    for iteration in 1...total {
        let tree = generator.generate(using: &rng)
        do {
            try await check(tree.value)
        } catch {
            var current = tree
            var currentError = error
            var shrinks = 0
            while shrinks < maxShrinkSteps {
                var improved = false
                for candidate in current.children().prefix(48) {
                    do {
                        try await check(candidate.value)
                    } catch let candidateError {
                        current = candidate
                        currentError = candidateError
                        shrinks += 1
                        improved = true
                        break
                    }
                }
                if !improved { break }
            }
            throw PropertyFailure(
                propertyName: name,
                seed: resolvedSeed,
                iteration: iteration,
                totalIterations: total,
                shrinkSteps: shrinks,
                shrunkExample: String(describing: current.value),
                originalExample: String(describing: tree.value),
                underlyingMessage: currentError.localizedDescription
            )
        }
    }
}

/// Runs a `@MainActor` async property test with integrated shrinking on failure.
@MainActor
func forAllMainActor<T: Sendable>(
    _ name: String,
    iterations: Int = 40,
    seed: UInt64? = nil,
    maxShrinkSteps: Int = 40,
    _ generator: Gen<T>,
    check: @MainActor (T) async throws -> Void
) async throws {
    let resolvedSeed = PropertyConfig.resolveSeed(name: name, explicit: seed)
    let total = PropertyConfig.resolveIterations(default: iterations)
    var rng = SeededRNG(seed: resolvedSeed)

    for iteration in 1...total {
        let tree = generator.generate(using: &rng)
        do {
            try await check(tree.value)
        } catch {
            var current = tree
            var currentError = error
            var shrinks = 0
            while shrinks < maxShrinkSteps {
                var improved = false
                for candidate in current.children().prefix(48) {
                    do {
                        try await check(candidate.value)
                    } catch let candidateError {
                        current = candidate
                        currentError = candidateError
                        shrinks += 1
                        improved = true
                        break
                    }
                }
                if !improved { break }
            }
            throw PropertyFailure(
                propertyName: name,
                seed: resolvedSeed,
                iteration: iteration,
                totalIterations: total,
                shrinkSteps: shrinks,
                shrunkExample: String(describing: current.value),
                originalExample: String(describing: tree.value),
                underlyingMessage: currentError.localizedDescription
            )
        }
    }
}
