import Foundation
import Network

/// Tiny seeded PRNG (SplitMix64) for deterministic randomized invariant checks.
fileprivate struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(bitPattern: Int64(range.upperBound) &- Int64(range.lowerBound)) &+ 1
        return Int(Int64(range.lowerBound) &+ Int64(bitPattern: next() % span))
    }

    mutating func nextBool() -> Bool {
        (next() & 1) == 1
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(next() >> 11) * (1.0 / Double(1 << 53))
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }
}

enum InvariantChecks {
    // MARK: - PlaybackQueue

    static func assertQueueInvariants(_ queue: PlaybackQueue, context: String) throws {
        let ids = queue.entries.map(\.id)
        try require(Set(ids).count == ids.count, "\(context): duplicate entry IDs in queue.")

        if let idx = queue.currentIndex {
            try require(queue.entries.indices.contains(idx), "\(context): currentIndex \(idx) out of bounds 0..<\(queue.entries.count).")
            try require(queue.currentID == queue.entries[idx].id, "\(context): currentID does not match entries[currentIndex].id.")
            try require(queue.current?.id == queue.entries[idx].id, "\(context): current does not match entries[currentIndex].")
            try require(queue.firstUpcoming == idx + 1, "\(context): firstUpcoming \(queue.firstUpcoming) != currentIndex + 1.")
        } else {
            try require(queue.currentID == nil, "\(context): currentID is non-nil while currentIndex is nil.")
            try require(queue.current == nil, "\(context): current is non-nil while currentIndex is nil.")
            try require(queue.firstUpcoming == 0, "\(context): firstUpcoming \(queue.firstUpcoming) != 0 while currentIndex is nil.")
        }

        try require((0...queue.entries.count).contains(queue.firstUpcoming),
                    "\(context): firstUpcoming \(queue.firstUpcoming) out of 0...\(queue.entries.count).")
    }

    private static func assertNextModel(_ queue: PlaybackQueue, autoplay: [PlaybackQueue.Entry], context: String) throws {
        for mode in PlaybackQueue.RepeatMode.allCases {
            for automatic in [false, true] {
                for offset in [-2, -1, 0, 1, 2, 3, 5] {
                    let actual = queue.next(repeatMode: mode, automatic: automatic, skipping: offset, autoplay: autoplay)
                    let expected: PlaybackQueue.Entry?
                    if offset < 0 {
                        expected = nil
                    } else if automatic && mode == .one {
                        expected = queue.current
                    } else if queue.firstUpcoming + offset < queue.entries.count {
                        expected = queue.entries[queue.firstUpcoming + offset]
                    } else if mode == .all && !queue.entries.isEmpty {
                        expected = queue.entries[(queue.firstUpcoming + offset) % queue.entries.count]
                    } else if mode == .off {
                        let suggestion = queue.firstUpcoming + offset - queue.entries.count
                        expected = autoplay.indices.contains(suggestion) ? autoplay[suggestion] : nil
                    } else {
                        expected = nil
                    }
                    try require(actual?.id == expected?.id,
                                "\(context): next(mode=\(mode), auto=\(automatic), offset=\(offset)) mismatch.")
                }
            }
        }
    }

    static func playbackQueueChecks() throws {
        let tracks = (0..<5).map { Track(id: "t\($0)", title: "Track \($0)") }

        // Counterexample 1a: decoding a queue whose currentID is absent from entries.
        struct RawQueuePayload: Encodable {
            let entries: [PlaybackQueue.Entry]
            let currentID: UUID?
        }
        let e0 = PlaybackQueue.Entry(track: tracks[0])
        let orphanData = try JSONEncoder().encode(RawQueuePayload(entries: [e0], currentID: UUID()))
        let decodedOrphan = try JSONDecoder().decode(PlaybackQueue.self, from: orphanData)
        try assertQueueInvariants(decodedOrphan, context: "decoded queue with orphan currentID")

        // Counterexample 1b: duplicate entry IDs via decode and via insert.
        let dupData = try JSONEncoder().encode(RawQueuePayload(entries: [e0, e0], currentID: e0.id))
        let decodedDup = try JSONDecoder().decode(PlaybackQueue.self, from: dupData)
        try assertQueueInvariants(decodedDup, context: "decoded queue with duplicate IDs")
        try require(decodedDup.entries.count == 1, "Duplicate IDs in decoded queue must be collapsed.")

        var dupInsert = PlaybackQueue()
        dupInsert.insert([e0], next: false)
        dupInsert.insert([e0, PlaybackQueue.Entry(track: tracks[1]), e0], next: true)
        try assertQueueInvariants(dupInsert, context: "insert with duplicate IDs")
        try require(dupInsert.entries.count == 2, "Inserting already-present or duplicate IDs must keep IDs unique.")

        // Counterexample 1c: negative / overflowing skip offset and out-of-bounds replace/changeUpcoming.
        var q = PlaybackQueue()
        try require(q.replace(with: Array(tracks.prefix(3)), startingAt: 0, shuffle: false), "Valid replace must succeed.")
        try require(q.next(repeatMode: .all, automatic: false, skipping: -2, autoplay: []) == nil,
                    "Negative skipping offset must return nil rather than trap.")
        try require(q.next(repeatMode: .off, automatic: false, skipping: Int.max, autoplay: []) == nil,
                    "Overflowing skipping offset must return nil rather than trap.")
        try require(q.next(repeatMode: .all, automatic: false, skipping: Int.max, autoplay: []) != nil,
                    "Repeat-all with large skipping offset must wrap safely without overflow.")
        try require(!q.changeUpcoming(q.entries[1].id, by: Int.max),
                    "Overflowing changeUpcoming offset must fail cleanly.")
        try require(!q.changeUpcoming(q.entries[1].id, by: Int.min),
                    "Underflowing changeUpcoming offset must fail cleanly.")
        try assertQueueInvariants(q, context: "after negative/overflow queries")

        let beforeIDs = q.entries.map(\.id)
        let beforeCurrent = q.currentID
        try require(!q.replace(with: [], startingAt: 0, shuffle: false), "Empty replace must fail.")
        try require(!q.replace(with: [tracks[0]], startingAt: -1, shuffle: false), "Negative-index replace must fail.")
        try require(!q.replace(with: [tracks[0]], startingAt: 5, shuffle: false), "Out-of-bounds replace must fail.")
        try require(q.entries.map(\.id) == beforeIDs && q.currentID == beforeCurrent,
                    "Failed replace must leave queue unchanged.")

        // Exhaustive check over all queues of length 0...3 and every valid currentIndex (nil, 0..<len),
        // applying all single-step and depth-2 operation sequences from a bounded operation alphabet.
        let autoplay = [PlaybackQueue.Entry(track: tracks[3]), PlaybackQueue.Entry(track: tracks[4])]
        enum SmallOp {
            case insertNext, insertEnd, selectFirst, selectLast, moveFirstBeforeLast,
                 shiftFirstUpcomingUp, shiftFirstUpcomingDown, removeFirstUpcoming, clearUpcoming,
                 removeOddTracks, codableRoundTrip
        }
        let ops: [SmallOp] = [
            .insertNext, .insertEnd, .selectFirst, .selectLast, .moveFirstBeforeLast,
            .shiftFirstUpcomingUp, .shiftFirstUpcomingDown, .removeFirstUpcoming,
            .clearUpcoming, .removeOddTracks, .codableRoundTrip
        ]

        func apply(_ op: SmallOp, to queue: inout PlaybackQueue, step: String) throws {
            let prefixBefore = Array(queue.entries.prefix(queue.firstUpcoming).map(\.id))
            let currentBefore = queue.currentID
            let indexBefore = queue.currentIndex
            switch op {
            case .insertNext:
                queue.insert([PlaybackQueue.Entry(track: tracks[0])], next: true)
                try require(Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore
                            && queue.currentID == currentBefore && queue.currentIndex == indexBefore,
                            "\(step): insert(next: true) must preserve prefix and current.")
            case .insertEnd:
                queue.insert([PlaybackQueue.Entry(track: tracks[1])], next: false)
                try require(Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore
                            && queue.currentID == currentBefore && queue.currentIndex == indexBefore,
                            "\(step): insert(next: false) must preserve prefix and current.")
            case .selectFirst:
                if let first = queue.entries.first { _ = queue.select(first.id) }
            case .selectLast:
                if let last = queue.entries.last { _ = queue.select(last.id) }
            case .moveFirstBeforeLast:
                if queue.firstUpcoming < queue.entries.count, let last = queue.entries.last {
                    let firstUp = queue.entries[queue.firstUpcoming].id
                    let countBefore = queue.entries.count
                    let setBefore = Set(queue.entries.map(\.id))
                    _ = queue.moveUpcoming(firstUp, before: last.id)
                    try require(queue.entries.count == countBefore && Set(queue.entries.map(\.id)) == setBefore
                                && Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore,
                                "\(step): moveUpcoming must preserve multiset and history/current prefix.")
                }
            case .shiftFirstUpcomingUp:
                if queue.firstUpcoming < queue.entries.count {
                    let id = queue.entries[queue.firstUpcoming].id
                    let setBefore = Set(queue.entries.map(\.id))
                    _ = queue.changeUpcoming(id, by: -1)
                    try require(Set(queue.entries.map(\.id)) == setBefore
                                && Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore,
                                "\(step): changeUpcoming(-1) must preserve multiset and prefix.")
                }
            case .shiftFirstUpcomingDown:
                if queue.firstUpcoming < queue.entries.count {
                    let id = queue.entries[queue.firstUpcoming].id
                    let setBefore = Set(queue.entries.map(\.id))
                    _ = queue.changeUpcoming(id, by: 1)
                    try require(Set(queue.entries.map(\.id)) == setBefore
                                && Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore,
                                "\(step): changeUpcoming(+1) must preserve multiset and prefix.")
                }
            case .removeFirstUpcoming:
                if queue.firstUpcoming < queue.entries.count {
                    let id = queue.entries[queue.firstUpcoming].id
                    _ = queue.changeUpcoming(id, by: nil)
                    try require(Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore
                                && queue.currentID == currentBefore,
                                "\(step): removing an upcoming item must preserve prefix and current.")
                }
            case .clearUpcoming:
                _ = queue.clearUpcoming()
                try require(queue.entries.count == queue.firstUpcoming
                            && queue.entries.map(\.id) == prefixBefore && queue.currentID == currentBefore,
                            "\(step): clearUpcoming must remove only upcoming items.")
            case .removeOddTracks:
                let hadCurrent = queue.current
                queue.removeUnavailable { $0.id != "t1" && $0.id != "t3" }
                if let hadCurrent, hadCurrent.track.id != "t1" && hadCurrent.track.id != "t3" {
                    try require(queue.currentID == hadCurrent.id,
                                "\(step): removeUnavailable must preserve an available current entry.")
                } else {
                    try require(queue.currentID == nil,
                                "\(step): removeUnavailable must clear current when unavailable.")
                }
            case .codableRoundTrip:
                let encoded = try JSONEncoder().encode(queue)
                let decoded = try JSONDecoder().decode(PlaybackQueue.self, from: encoded)
                try require(decoded.entries.map(\.id) == queue.entries.map(\.id)
                            && decoded.currentID == queue.currentID
                            && decoded.currentIndex == queue.currentIndex,
                            "\(step): Codable round-trip must preserve entries and current.")
                queue = decoded
            }
            try assertQueueInvariants(queue, context: step)
            try assertNextModel(queue, autoplay: autoplay, context: step)
        }

        for len in 0...3 {
            let startIndices: [Int?] = [nil] + (0..<len).map { Optional($0) }
            for startIdx in startIndices {
                var base = PlaybackQueue()
                if len > 0 {
                    base.insert((0..<len).map { PlaybackQueue.Entry(track: tracks[$0]) }, next: false)
                    if let startIdx { _ = base.select(base.entries[startIdx].id) }
                }
                try assertQueueInvariants(base, context: "base len=\(len) idx=\(String(describing: startIdx))")
                try assertNextModel(base, autoplay: autoplay, context: "base len=\(len) idx=\(String(describing: startIdx))")
                for op1 in ops {
                    var after1 = base
                    try apply(op1, to: &after1, step: "len=\(len) idx=\(String(describing: startIdx)) op1=\(op1)")
                    for op2 in ops {
                        var after2 = after1
                        try apply(op2, to: &after2, step: "len=\(len) idx=\(String(describing: startIdx)) op1=\(op1) op2=\(op2)")
                    }
                }
            }
        }

        // Seeded randomized property check: 400 sequences of 25 operations each.
        let seed: UInt64 = 0x51A7_B001_2026_0001
        var rng = SplitMix64(seed: seed)
        for trial in 0..<400 {
            var queue = PlaybackQueue()
            for step in 0..<25 {
                let ctx = "seed=\(seed) trial=\(trial) step=\(step)"
                let prefixBefore = Array(queue.entries.prefix(queue.firstUpcoming).map(\.id))
                let currentBefore = queue.currentID
                switch rng.nextInt(in: 0...9) {
                case 0:
                    let count = rng.nextInt(in: 0...5)
                    let batch = (0..<count).map { _ in tracks[rng.nextInt(in: 0...4)] }
                    let idx = rng.nextInt(in: -1...5)
                    let ok = queue.replace(with: batch, startingAt: idx, shuffle: rng.nextBool())
                    try require(ok == batch.indices.contains(idx), "\(ctx): replace return value mismatch.")
                case 1:
                    let count = rng.nextInt(in: 0...3)
                    var batch = (0..<count).map { _ in PlaybackQueue.Entry(track: tracks[rng.nextInt(in: 0...4)]) }
                    if !queue.entries.isEmpty && rng.nextBool() {
                        batch.append(queue.entries[rng.nextInt(in: 0...(queue.entries.count - 1))])
                    }
                    queue.insert(batch, next: rng.nextBool())
                    try require(Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore
                                && queue.currentID == currentBefore,
                                "\(ctx): insert disturbed prefix.")
                case 2:
                    if !queue.entries.isEmpty && rng.nextBool() {
                        let id = queue.entries[rng.nextInt(in: 0...(queue.entries.count - 1))].id
                        try require(queue.select(id), "\(ctx): select existing ID failed.")
                    } else {
                        try require(!queue.select(UUID()), "\(ctx): select unknown ID succeeded.")
                    }
                case 3:
                    if !queue.entries.isEmpty {
                        let id = queue.entries[rng.nextInt(in: 0...(queue.entries.count - 1))].id
                        let offset: Int? = rng.nextBool() ? rng.nextInt(in: -3...3) : nil
                        let changed = queue.changeUpcoming(id, by: offset)
                        try require(Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore
                                    && queue.currentID == currentBefore,
                                    "\(ctx): changeUpcoming disturbed prefix.")
                        if let idx = queue.index(of: id), idx < queue.firstUpcoming {
                            try require(!changed, "\(ctx): changeUpcoming mutated non-upcoming entry.")
                        }
                    }
                case 4:
                    if queue.entries.count >= 2 {
                        let a = queue.entries[rng.nextInt(in: 0...(queue.entries.count - 1))].id
                        let b = queue.entries[rng.nextInt(in: 0...(queue.entries.count - 1))].id
                        let setBefore = Set(queue.entries.map(\.id))
                        _ = queue.moveUpcoming(a, before: b)
                        try require(Set(queue.entries.map(\.id)) == setBefore
                                    && Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore
                                    && queue.currentID == currentBefore,
                                    "\(ctx): moveUpcoming violated multiset or prefix.")
                    }
                case 5:
                    _ = queue.clearUpcoming()
                    try require(queue.entries.count == queue.firstUpcoming
                                && queue.entries.map(\.id) == prefixBefore,
                                "\(ctx): clearUpcoming violated prefix.")
                case 6:
                    let setBefore = Set(queue.entries.map(\.id))
                    queue.shuffleUpcoming()
                    try require(Set(queue.entries.map(\.id)) == setBefore
                                && Array(queue.entries.prefix(queue.firstUpcoming).map(\.id)) == prefixBefore
                                && queue.currentID == currentBefore,
                                "\(ctx): shuffleUpcoming violated multiset or prefix.")
                case 7:
                    let banned = "t\(rng.nextInt(in: 0...4))"
                    queue.removeUnavailable { $0.id != banned }
                    try require(!queue.entries.contains { $0.track.id == banned },
                                "\(ctx): removeUnavailable left unavailable track.")
                case 8:
                    let data = try JSONEncoder().encode(queue)
                    let roundTripped = try JSONDecoder().decode(PlaybackQueue.self, from: data)
                    try require(roundTripped.entries.map(\.id) == queue.entries.map(\.id)
                                && roundTripped.currentID == queue.currentID
                                && roundTripped.currentIndex == queue.currentIndex,
                                "\(ctx): Codable round-trip mismatch.")
                default:
                    try assertNextModel(queue, autoplay: autoplay, context: ctx)
                }
                try assertQueueInvariants(queue, context: ctx)
            }
        }
    }

    // MARK: - ReleaseDate

    static func releaseDateChecks() throws {
        // Counterexample 2a: day without month must be invalid.
        let dayWithoutMonth = ReleaseDate(year: 2025, month: nil, day: 15)
        try require(!dayWithoutMonth.isValid && dayWithoutMonth.label == nil,
                    "ReleaseDate with day but nil month must be invalid (got label: \(String(describing: dayWithoutMonth.label))).")

        let decodedDayWithoutMonth = try JSONDecoder().decode(
            ReleaseDate.self, from: Data(#"{"year":2025,"day":15}"#.utf8)
        )
        try require(!decodedDayWithoutMonth.isValid && decodedDayWithoutMonth.year == nil,
                    "Decoded ReleaseDate with day and no month must normalize to unknown.")

        // Counterexample 2b: Comparable must be consistent with Equatable for invalid dates.
        let empty = ReleaseDate("")
        let zero = ReleaseDate("0")
        try require((!(empty < zero) && !(zero < empty)) == (empty == zero),
                    "Comparable trichotomy violated for ReleaseDate(\"\") and ReleaseDate(\"0\").")
        let nilYear = ReleaseDate(year: nil)
        let zeroYear = ReleaseDate(year: 0)
        try require((!(nilYear < zeroYear) && !(zeroYear < nilYear)) == (nilYear == zeroYear),
                    "Comparable trichotomy violated for ReleaseDate(year: nil) and ReleaseDate(year: 0).")

        // Counterexample 2c: signed/malformed ISO strings and invalid-date field leakage.
        let signed = ReleaseDate("+2025")
        try require(!signed.isValid, "Signed ISO year '+2025' must not be accepted as a valid ReleaseDate.")
        let invalidFeb29 = ReleaseDate("2026-02-29")
        try require(!invalidFeb29.isValid && invalidFeb29.year == nil && invalidFeb29.month == nil && invalidFeb29.day == nil,
                    "Invalid ReleaseDate must not leak non-nil year/month/day components.")

        // Exhaustive calendar validity check across representative leap, century, and boundary years.
        let testYears = [-1, 0, 1, 1900, 2000, 2024, 2025, 2100, 9999, 10000]
        for y in testYears {
            let validYear = (1...9999).contains(y)
            let yOnly = ReleaseDate(year: y)
            try require(yOnly.isValid == validYear, "Year-only validity wrong for \(y).")
            try require((yOnly.label != nil) == validYear && (yOnly.isoString != nil) == validYear,
                        "label/isoString presence must match isValid for year \(y).")
            if let iso = yOnly.isoString {
                try require(ReleaseDate(iso) == yOnly, "ISO round-trip failed for \(iso).")
            }
            for m in 0...13 {
                let validMonth = validYear && (1...12).contains(m)
                let ym = ReleaseDate(year: y, month: m)
                try require(ym.isValid == validMonth, "Year-month validity wrong for \(y)-\(m).")
                if let iso = ym.isoString {
                    try require(ReleaseDate(iso) == ym, "ISO round-trip failed for \(iso).")
                }
                let leap = (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
                let maxDay = [0, 31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31, 0][m]
                for d in [0, 1, 28, 29, 30, 31, 32] {
                    let expected = validMonth && (1...maxDay).contains(d)
                    let full = ReleaseDate(year: y, month: m, day: d)
                    try require(full.isValid == expected, "Full date validity wrong for \(y)-\(m)-\(d).")
                    try require((full.isoString != nil) == expected, "isoString presence mismatch for \(y)-\(m)-\(d).")
                    if expected {
                        try require(full.year == y && full.month == m && full.day == d,
                                    "Valid ReleaseDate components mismatch for \(y)-\(m)-\(d).")
                        try require(ReleaseDate(full.isoString!) == full,
                                    "ISO round-trip failed for \(full.isoString!).")
                    } else {
                        try require(full.year == nil && full.month == nil && full.day == nil && full.label == nil,
                                    "Invalid ReleaseDate must normalize to unknown for \(y)-\(m)-\(d).")
                    }
                }
            }
        }

        // Exhaustive strict total order (irreflexive, asymmetric, transitive, trichotomous + Hashable)
        // over a grid covering invalid, year-only, year-month, full, leap-year, and boundary dates.
        let orderedSample: [ReleaseDate] = [
            ReleaseDate(""),
            ReleaseDate("0"),
            ReleaseDate(year: 2025, month: nil, day: 15),
            ReleaseDate("2026-02-29"),
            ReleaseDate(year: 1),
            ReleaseDate(year: 1, month: 1),
            ReleaseDate(year: 1, month: 1, day: 1),
            ReleaseDate(year: 1900, month: 2, day: 28),
            ReleaseDate(year: 2000, month: 2, day: 29),
            ReleaseDate(year: 2024, month: 2, day: 28),
            ReleaseDate(year: 2024, month: 2, day: 29),
            ReleaseDate(year: 2025),
            ReleaseDate(year: 2025, month: 1),
            ReleaseDate(year: 2025, month: 1, day: 1),
            ReleaseDate(year: 2025, month: 1, day: 2),
            ReleaseDate(year: 2025, month: 1, day: 31),
            ReleaseDate(year: 2025, month: 2),
            ReleaseDate(year: 2025, month: 2, day: 1),
            ReleaseDate(year: 9999, month: 12, day: 31),
        ]
        // First 4 are all unknown (equal); remaining 15 are strictly increasing.
        for i in 0..<4 {
            for j in 0..<4 {
                try require(orderedSample[i] == orderedSample[j]
                            && orderedSample[i].hashValue == orderedSample[j].hashValue,
                            "All invalid ReleaseDates must be equal and share hashValue.")
            }
        }
        for i in 4..<(orderedSample.count - 1) {
            try require(orderedSample[i] < orderedSample[i + 1],
                        "Expected \(orderedSample[i]) < \(orderedSample[i + 1]).")
        }
        for a in orderedSample {
            try require(!(a < a), "Irreflexivity failed for \(a).")
            for b in orderedSample {
                if a < b { try require(!(b < a), "Asymmetry failed for \(a), \(b).") }
                try require((!(a < b) && !(b < a)) == (a == b), "Trichotomy failed for \(a), \(b).")
                if a == b { try require(a.hashValue == b.hashValue, "Hashable consistency failed.") }
                for c in orderedSample {
                    if a < b && b < c { try require(a < c, "Transitivity failed for \(a), \(b), \(c).") }
                }
            }
        }

        // Seeded randomized property check: 2,000 dates testing representation invariants, ISO round-trip, and isRecent.
        let seed: UInt64 = 0x51A7_B002_2026_0002
        var rng = SplitMix64(seed: seed)
        let gregorian = Calendar(identifier: .gregorian)
        let referenceNow = gregorian.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12))!
        for i in 0..<2_000 {
            let y: Int? = rng.nextInt(in: 0...9) == 0 ? nil : rng.nextInt(in: -5...10_005)
            let m: Int? = rng.nextInt(in: 0...3) == 0 ? nil : rng.nextInt(in: -1...14)
            let d: Int? = rng.nextInt(in: 0...2) == 0 ? nil : rng.nextInt(in: -1...33)
            let rd = ReleaseDate(year: y, month: m, day: d)
            let ctx = "seed=\(seed) case=\(i) input=(\(String(describing: y)), \(String(describing: m)), \(String(describing: d)))"
            if rd.day != nil { try require(rd.month != nil && rd.year != nil, "\(ctx): day without month/year.") }
            if rd.month != nil { try require(rd.year != nil, "\(ctx): month without year.") }
            try require(rd.isValid == (rd.year != nil), "\(ctx): isValid must equal year != nil.")
            try require(rd.isValid == (rd.isoString != nil), "\(ctx): isoString must match isValid.")
            if let iso = rd.isoString {
                let reparsed = ReleaseDate(iso)
                try require(reparsed == rd && reparsed.hashValue == rd.hashValue, "\(ctx): ISO round-trip mismatch.")
            } else {
                try require(!rd.isRecent(asOf: referenceNow), "\(ctx): unknown date must not be recent.")
            }
        }

        // Exact isRecent boundary checks.
        try require(ReleaseDate("2025-06-15").isRecent(asOf: referenceNow), "Exactly 1 year ago must be recent.")
        try require(!ReleaseDate("2025-06-14").isRecent(asOf: referenceNow), "1 year + 1 day ago must not be recent.")
        try require(ReleaseDate("2026-06-15").isRecent(asOf: referenceNow), "Today must be recent.")
        try require(!ReleaseDate("2026-06-16").isRecent(asOf: referenceNow), "Future date must not be recent.")
    }

    // MARK: - ListenTracker

    static func listenTrackerChecks() throws {
        // Counterexample 3a: negative positions must not accumulate listening time.
        var neg = ListenTracker()
        _ = neg.advance(to: -5, length: 60, playing: true)
        _ = neg.advance(to: 0, length: 60, playing: true)
        try require(neg.listened == 0, "Negative positions must not contribute to listened (got \(neg.listened)).")

        // Counterexample 3b: NaN position must not poison lastPosition and drop the next valid step.
        var nanCase = ListenTracker()
        _ = nanCase.advance(to: 10, length: 60, playing: true)
        _ = nanCase.advance(to: .nan, length: 60, playing: true)
        _ = nanCase.advance(to: 12, length: 60, playing: true)
        try require(nanCase.listened == 2, "A NaN sample must be ignored without poisoning lastPosition (got \(nanCase.listened)).")

        // Exact boundary checks: 30s ineligible, 30.1s eligible, 5.0s step accepted, 5.001s step ignored,
        // unknown duration (length <= 0) requires 240s, long duration caps at 240s.
        for shortLen in [0.1, 15.0, 29.9, 30.0] {
            var tracker = ListenTracker()
            let fired = (0...400).contains { tracker.advance(to: Double($0), length: shortLen, playing: true) }
            try require(!fired && !tracker.isSubmitted, "Length \(shortLen)s must never scrobble.")
        }
        do {
            var exact = ListenTracker()
            _ = exact.advance(to: 0, length: 60, playing: true)
            _ = exact.advance(to: 5.0, length: 60, playing: true)
            _ = exact.advance(to: 10.001, length: 60, playing: true) // step 5.001 > 5, ignored
            try require(abs(exact.listened - 5.0) < 1e-9, "Step == 5.0 must count; step > 5.0 must not.")
        }
        do {
            var unknownLen = ListenTracker()
            let firedAt = (0...300).filter { unknownLen.advance(to: Double($0), length: 0, playing: true) }
            try require(firedAt == [240] && unknownLen.isSubmitted, "Unknown duration must submit once at 240s.")
        }
        do {
            var nanLen = ListenTracker()
            let fired = (0...300).contains { nanLen.advance(to: Double($0), length: .nan, playing: true) }
            try require(!fired && !nanLen.isSubmitted, "NaN length must never submit.")
        }

        // Seeded randomized property check: 500 playback traces of up to 120 samples each.
        let seed: UInt64 = 0x51A7_B003_2026_0003
        var rng = SplitMix64(seed: seed)
        let candidateLengths: [Double] = [-5, 0, 10, 30, 30.5, 60, 120, 480, 900, .nan, .infinity]
        for trial in 0..<500 {
            var tracker = ListenTracker()
            var modelListened = 0.0
            var modelLast: Double?
            var modelSubmitted = false
            var submissions = 0
            let baseLength = candidateLengths[rng.nextInt(in: 0...(candidateLengths.count - 1))]
            var pos = 0.0
            let steps = rng.nextInt(in: 20...120)
            for step in 0..<steps {
                let ctx = "seed=\(seed) trial=\(trial) step=\(step)"
                let playing = rng.nextInt(in: 0...4) != 0 // 80% playing
                let len = rng.nextInt(in: 0...19) == 0
                    ? candidateLengths[rng.nextInt(in: 0...(candidateLengths.count - 1))]
                    : baseLength
                let sample: Double
                switch rng.nextInt(in: 0...9) {
                case 0...5:
                    pos += rng.nextDouble(in: 0.1...5.0)
                    sample = pos
                case 6:
                    pos += rng.nextDouble(in: 5.1...60.0) // forward seek
                    sample = pos
                case 7:
                    pos = max(0, pos - rng.nextDouble(in: 0.5...30.0)) // backward seek
                    sample = pos
                case 8:
                    sample = pos // duplicate position
                default:
                    let glitches: [Double] = [-10, -0.01, .nan, .infinity, -.infinity]
                    sample = glitches[rng.nextInt(in: 0...(glitches.count - 1))]
                }

                let prevListened = tracker.listened
                let submittedNow = tracker.advance(to: sample, length: len, playing: playing)

                // Reference model check.
                var expectedSubmit = false
                if !modelSubmitted && sample.isFinite && sample >= 0 {
                    if playing, let prev = modelLast {
                        let delta = sample - prev
                        if delta > 0 && delta <= 5 { modelListened += delta }
                    }
                    let eligible = !len.isNaN && (len <= 0 || len > 30)
                    let threshold = len > 0 ? min(len / 2, 240) : 240
                    if playing && modelLast != nil && eligible && modelListened >= threshold {
                        modelSubmitted = true
                        expectedSubmit = true
                    }
                    modelLast = sample
                }

                if submittedNow { submissions += 1 }
                try require(submittedNow == expectedSubmit, "\(ctx): submit mismatch (got \(submittedNow), expected \(expectedSubmit)).")
                try require(submissions <= 1, "\(ctx): submitted more than once.")
                try require(tracker.isSubmitted == modelSubmitted, "\(ctx): isSubmitted mismatch.")
                try require(tracker.listened.isFinite && tracker.listened >= 0, "\(ctx): listened must be finite and non-negative.")
                try require(tracker.listened >= prevListened, "\(ctx): listened must be monotonically non-decreasing.")
                try require(abs(tracker.listened - modelListened) < 1e-9, "\(ctx): listened diverged from model.")
                if submittedNow {
                    try require(playing, "\(ctx): must never submit while paused.")
                    try require(!len.isNaN && (len <= 0 || len > 30), "\(ctx): submitted for ineligible length \(len).")
                }
            }
        }
    }

    // MARK: - ByteSpan

    static func byteSpanChecks() throws {
        // Counterexample 4a: empty length must not construct a 0-byte ByteSpan.
        try require(ByteSpan(range: nil, length: 0) == nil,
                    "ByteSpan(range: nil, length: 0) must return nil so every ByteSpan is non-empty.")

        // Counterexample 4b: signed range digits like '+0' or '+5' violate RFC 9110 byte-range-spec.
        for bad in ["bytes=+0-5", "bytes=0-+5", "bytes=-+5", "bytes=+0-", "bytes= 0-5", "bytes=0-5 ",
                    "bytes=-", "bytes=-0", "bytes=0-1,2-3", "items=0-5", "bytes=", "bytes=0--5"] {
            try require(ByteSpan(range: bad, length: 100) == nil,
                        "Malformed Range '\(bad)' must be rejected.")
        }

        // Exhaustive check over all lengths 0...12 and all bounded closed/open/suffix ranges.
        func assertSpan(_ span: ByteSpan, length: UInt64, ctx: String) throws {
            try require(span.count >= 1, "\(ctx): count must be >= 1.")
            try require(span.start < length, "\(ctx): start must be < length.")
            try require(span.last == span.start + span.count - 1 && span.last < length,
                        "\(ctx): last out of bounds.")
            try require(span.end == span.start + span.count && span.end <= length,
                        "\(ctx): end out of bounds.")
            let roundTripped = ByteSpan(range: "bytes=\(span.start)-\(span.last)", length: length)
            try require(roundTripped == span, "\(ctx): explicit range round-trip mismatch.")
        }

        for length: UInt64 in 0...12 {
            let full = ByteSpan(range: nil, length: length)
            if length == 0 {
                try require(full == nil, "length 0 must yield nil full span.")
            } else {
                guard let full else { throw CheckFailure("length \(length) must yield full span.") }
                try require(full.start == 0 && full.count == length, "Full span mismatch for length \(length).")
                try assertSpan(full, length: length, ctx: "full len=\(length)")
            }
            for suffix: UInt64 in 0...14 {
                let s = ByteSpan(range: "bytes=-\(suffix)", length: length)
                if length == 0 || suffix == 0 {
                    try require(s == nil, "Suffix -\(suffix) len=\(length) must be nil.")
                } else {
                    guard let s else { throw CheckFailure("Suffix -\(suffix) len=\(length) must succeed.") }
                    let expectedCount = min(suffix, length)
                    try require(s.count == expectedCount && s.start == length - expectedCount,
                                "Suffix -\(suffix) len=\(length) wrong bounds.")
                    try assertSpan(s, length: length, ctx: "suffix -\(suffix) len=\(length)")
                }
            }
            for from: UInt64 in 0...14 {
                let open = ByteSpan(range: "bytes=\(from)-", length: length)
                if from >= length {
                    try require(open == nil, "Open \(from)- len=\(length) must be nil.")
                } else {
                    guard let open else { throw CheckFailure("Open \(from)- len=\(length) must succeed.") }
                    try require(open.start == from && open.end == length, "Open \(from)- len=\(length) wrong bounds.")
                    try assertSpan(open, length: length, ctx: "open \(from)- len=\(length)")
                }
                for to: UInt64 in 0...14 {
                    let closed = ByteSpan(range: "bytes=\(from)-\(to)", length: length)
                    if from >= length || to < from {
                        try require(closed == nil, "Closed \(from)-\(to) len=\(length) must be nil.")
                    } else {
                        guard let closed else { throw CheckFailure("Closed \(from)-\(to) len=\(length) must succeed.") }
                        let expectedEnd = min(to, length - 1) + 1
                        try require(closed.start == from && closed.end == expectedEnd,
                                    "Closed \(from)-\(to) len=\(length) wrong bounds.")
                        try assertSpan(closed, length: length, ctx: "closed \(from)-\(to) len=\(length)")
                    }
                }
            }
        }

        // UInt64.max overflow safety checks.
        let maxLen = UInt64.max
        guard let maxFull = ByteSpan(range: nil, length: maxLen),
              let maxOpen = ByteSpan(range: "bytes=0-", length: maxLen),
              let maxClosed = ByteSpan(range: "bytes=0-\(maxLen)", length: maxLen),
              let maxSuffix = ByteSpan(range: "bytes=-\(maxLen)", length: maxLen),
              let maxTail = ByteSpan(range: "bytes=\(maxLen - 1)-\(maxLen)", length: maxLen) else {
            throw CheckFailure("UInt64.max ByteSpan boundary cases must succeed without overflow.")
        }
        try require(maxFull == maxOpen && maxFull == maxClosed && maxFull == maxSuffix
                    && maxFull.start == 0 && maxFull.count == maxLen && maxFull.last == maxLen - 1 && maxFull.end == maxLen,
                    "UInt64.max full span bounds mismatch.")
        try require(maxTail.start == maxLen - 1 && maxTail.count == 1 && maxTail.last == maxLen - 1 && maxTail.end == maxLen,
                    "UInt64.max single-byte tail span bounds mismatch.")
        try require(ByteSpan(range: "bytes=\(maxLen)-", length: maxLen) == nil,
                    "from == UInt64.max must be out of range.")
    }

    // MARK: - RemoteAudioRanges

    private final class MockRangeProtocol: URLProtocol, @unchecked Sendable {
        struct State {
            var payload = Data()
            var counts: [String: Int] = [:]
            var failOnceRanges: Set<String> = []
            var gateRange: String?
            var gateSemaphore: DispatchSemaphore?
            var gateEntered = false
        }
        static let lock = NSLock()
        nonisolated(unsafe) static var state = State()

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.scheme == "mock-range"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? ""
            let (payload, shouldFail, sem) = Self.lock.withLock {
                () -> (Data, Bool, DispatchSemaphore?) in
                Self.state.counts[rangeHeader, default: 0] += 1
                let fail = Self.state.failOnceRanges.remove(rangeHeader) != nil
                let sem = Self.state.gateRange == rangeHeader ? Self.state.gateSemaphore : nil
                if sem != nil { Self.state.gateEntered = true }
                return (Self.state.payload, fail, sem)
            }
            if let sem {
                _ = sem.wait(timeout: .now() + 2)
            }
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            if shouldFail {
                let resp = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            guard let span = ByteSpan(range: rangeHeader, length: UInt64(payload.count)) else {
                let resp = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let slice = payload[Int(span.start)..<Int(span.end)]
            let resp = HTTPURLResponse(
                url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Range": "bytes \(span.start)-\(span.last)/\(payload.count)",
                    "Content-Length": String(slice.count),
                    "Content-Type": "audio/flac"
                ]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(slice))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    static func remoteAudioRangesChecks() async throws {
        // Counterexample 4c: RemoteAudioRanges.span(_:) accepts malformed Content-Range headers
        // with swapped separators, duplicate separators, missing slash, or signed digits.
        let url = URL(string: "mock-range://fixture/audio.flac")!
        for bad in ["bytes 0/10-100", "bytes 0--10//100", "bytes -0-10/100",
                    "bytes 0-10-100", "bytes +0-+10/+100", "bytes 0-10/*", "bytes 0-10/10",
                    "bytes 10-5/100", "bytes 0-10/9223372036854775808", "items 0-5/10"] {
            let response = HTTPURLResponse(
                url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Range": bad]
            )!
            try require(RemoteAudioRanges.span(response) == nil,
                        "Malformed Content-Range '\(bad)' must be rejected.")
        }
        let validResp = HTTPURLResponse(
            url: url, statusCode: 206, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 64-127/657"]
        )!
        guard let parsed = RemoteAudioRanges.span(validResp) else {
            throw CheckFailure("Valid Content-Range must parse.")
        }
        try require(parsed.start == 64 && parsed.end == 127 && parsed.length == 657,
                    "Parsed Content-Range values mismatch.")

        // In-process mock backing store: 10 full blocks of 64 bytes + 17 trailing bytes = 657 bytes.
        let blockSize: UInt64 = 64
        let totalLength: UInt64 = 657
        let backing = Data((0..<Int(totalLength)).map { UInt8(($0 * 37 + 13) & 0xFF) })
        MockRangeProtocol.lock.withLock {
            MockRangeProtocol.state = MockRangeProtocol.State(payload: backing)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockRangeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let ranges = RemoteAudioRanges(
            url: url, session: session, length: totalLength, blockSize: blockSize,
            first: Data(backing.prefix(Int(blockSize))), validator: "\"etag-v1\""
        )

        // Counterexample 4d: out-of-bounds offset or non-positive count must throw rather than trap.
        for (badOffset, badCount) in [(totalLength, 1), (totalLength + 500, 10), (0, 0), (10, -5)] {
            var threw = false
            do {
                _ = try await ranges.read(at: badOffset, count: badCount)
            } catch {
                threw = true
            }
            try require(threw, "read(at: \(badOffset), count: \(badCount)) must throw cleanly.")
        }

        // Seeded randomized property check: 200 reads verifying byte accuracy, cache cap (<= 6),
        // pinned block 0, and block alignment.
        let seed: UInt64 = 0x51A7_B004_2026_0004
        var rng = SplitMix64(seed: seed)
        for i in 0..<200 {
            let offset = UInt64(rng.nextInt(in: 0...Int(totalLength - 1)))
            let count = rng.nextInt(in: 1...128)
            let chunk = try await ranges.read(at: offset, count: count)
            let blockStart = offset / blockSize * blockSize
            let blockEnd = min(blockStart + blockSize, totalLength)
            let expectedEnd = min(offset + UInt64(count), blockEnd)
            let expected = backing[Int(offset)..<Int(expectedEnd)]
            try require(chunk == expected, "seed=\(seed) read #\(i) at \(offset)+\(count) returned wrong bytes.")

            let offsets = await ranges.cachedBlockOffsets
            try require(offsets.count <= 6, "seed=\(seed) read #\(i): cache exceeded 6 blocks (\(offsets.count)).")
            try require(offsets.contains(0), "seed=\(seed) read #\(i): opening block 0 must stay pinned.")
            try require(offsets.allSatisfy { $0 % blockSize == 0 && $0 < totalLength },
                        "seed=\(seed) read #\(i): cached block offset misaligned or out of bounds.")
        }

        // Concurrent deduplication & stale-fetch identity check:
        // Block at offset 192 (bytes=192-255): fail once, then gate the retry while two concurrent readers ask for it.
        let freshRanges = RemoteAudioRanges(
            url: url, session: session, length: totalLength, blockSize: blockSize,
            first: Data(backing.prefix(Int(blockSize))), validator: nil
        )
        let targetRange = "bytes=192-255"
        let gateSem = DispatchSemaphore(value: 0)
        MockRangeProtocol.lock.withLock {
            MockRangeProtocol.state.counts = [:]
            MockRangeProtocol.state.failOnceRanges = [targetRange]
            MockRangeProtocol.state.gateRange = nil
            MockRangeProtocol.state.gateEntered = false
        }
        // First read fails (503).
        var firstFailed = false
        do { _ = try await freshRanges.read(at: 192, count: 16) } catch { firstFailed = true }
        try require(firstFailed, "Injected 503 failure must surface to reader.")

        // Gate the retry and launch two concurrent reads for the same block; both must share a single fetch.
        MockRangeProtocol.lock.withLock {
            MockRangeProtocol.state.counts = [:]
            MockRangeProtocol.state.gateRange = targetRange
            MockRangeProtocol.state.gateSemaphore = gateSem
            MockRangeProtocol.state.gateEntered = false
        }
        let r1 = Task { try await freshRanges.read(at: 192, count: 16) }
        let entered = try await waitUntil(timeout: .seconds(2)) {
            MockRangeProtocol.lock.withLock { MockRangeProtocol.state.gateEntered }
        }
        try require(entered, "First fetch did not reach mock protocol gate.")
        let r2 = Task { try await freshRanges.read(at: 200, count: 16) }
        await Task.yield()
        gateSem.signal()
        let d1 = try await r1.value
        let d2 = try await r2.value
        MockRangeProtocol.lock.withLock { MockRangeProtocol.state.gateRange = nil }
        try require(d1 == backing[192..<208] && d2 == backing[200..<216],
                    "Concurrent reads of the same block must return exact bytes.")
        let fetchCount = MockRangeProtocol.lock.withLock { MockRangeProtocol.state.counts[targetRange] ?? 0 }
        try require(fetchCount == 1, "Concurrent reads of block 192 must deduplicate to 1 fetch (got \(fetchCount)).")
    }

    // MARK: - DLNARelay

    static func dlnaRelayChecks() async throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: file, contentType: "audio/flac", suffix: "flac")
        let clock = TestClock()

        // Counterexample 4e: starting an already-stopped DLNARelay must immediately fail with CancellationError
        // instead of hanging forever on a cancelled NWListener.
        let stoppedRelay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", clock: clock)
        try require(!stoppedRelay.isStopped, "Freshly prepared DLNARelay must not be stopped.")
        stoppedRelay.stop()
        stoppedRelay.stop() // stop() must be idempotent.
        try require(stoppedRelay.isStopped && stoppedRelay.activeConnectionCount == 0 && stoppedRelay.trackedTaskCount == 0,
                    "Stopped DLNARelay must report isStopped and zero tracked connections/tasks.")
        var threwCancellation = false
        do {
            _ = try await stoppedRelay.start()
        } catch is CancellationError {
            threwCancellation = true
        }
        try require(threwCancellation, "Starting a stopped DLNARelay must immediately throw CancellationError.")

        // Protocol & state invariants on a live relay.
        let fileData = try Data(contentsOf: file)
        let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", clock: clock)
        defer { relay.stop() }
        try require(relay.byteCount == UInt64(fileData.count), "Relay byteCount must match backing file.")
        try require(!relay.audioTransferStarted && !relay.needsRestartAfterPause,
                    "Fresh relay must not report transfer started or restart needed.")
        let streamURL = try await relay.start()

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // HEAD returns 200 with full Content-Length and does not flip audioTransferStarted.
        var headReq = URLRequest(url: streamURL)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await session.data(for: headReq)
        try require((headResp as? HTTPURLResponse)?.statusCode == 200 && headData.isEmpty
                    && (headResp as? HTTPURLResponse)?.expectedContentLength == Int64(fileData.count)
                    && !relay.audioTransferStarted,
                    "HEAD must return 200 with full length and leave audioTransferStarted false.")

        // Wrong path returns 404.
        let wrongPathURL = streamURL.deletingLastPathComponent().appendingPathComponent("wrong.flac")
        let (_, notFoundResp) = try await session.data(from: wrongPathURL)
        try require((notFoundResp as? HTTPURLResponse)?.statusCode == 404, "Wrong path must return 404.")

        // Unsatisfiable range returns 416.
        var badRangeReq = URLRequest(url: streamURL)
        badRangeReq.setValue("bytes=\(fileData.count + 10)-", forHTTPHeaderField: "Range")
        let (_, rangeErrResp) = try await session.data(for: badRangeReq)
        try require((rangeErrResp as? HTTPURLResponse)?.statusCode == 416, "Out-of-bounds range must return 416.")

        // Valid partial GET returns 206 with exact bytes and flips audioTransferStarted monotonically.
        var rangeReq = URLRequest(url: streamURL)
        rangeReq.setValue("bytes=0-31", forHTTPHeaderField: "Range")
        let (partialData, partialResp) = try await session.data(for: rangeReq)
        try require((partialResp as? HTTPURLResponse)?.statusCode == 206
                    && partialData == fileData.prefix(32)
                    && relay.audioTransferStarted,
                    "Valid 206 range must return exact bytes and set audioTransferStarted.")

        // freshListener() yields an independent live relay sharing the same audio length.
        let fresh = try relay.freshListener()
        defer { fresh.stop() }
        try require(fresh.traceID != relay.traceID && fresh.byteCount == relay.byteCount
                    && !fresh.isStopped && !fresh.audioTransferStarted,
                    "freshListener() must create a distinct live relay sharing audio length.")
        relay.stop()
        try require(relay.isStopped && !fresh.isStopped, "Stopping original relay must not stop freshListener().")
        let freshURL = try await fresh.start()
        try require(freshURL.path != streamURL.path, "freshListener() must serve a distinct path.")
        fresh.stop()
        try require(fresh.isStopped && fresh.activeConnectionCount == 0 && fresh.trackedTaskCount == 0,
                    "Stopped freshListener() must clear all connections and tasks.")
    }

    // MARK: - In-process fake DLNA renderer for deterministic session & Library invariant tests

    private final class FakeDLNARendererServer: @unchecked Sendable {
        struct State {
            var transportState = "STOPPED"
            var trackURI = ""
            var nextURI = ""
            var relTimeSeconds = 0.0
            var durationSeconds = 30.0
            var loads = 0
            var plays = 0
            var pauses = 0
            var stops = 0
            var nextLoads = 0
            var gateNextLoad = false
            var gateWaiters: [CheckedContinuation<Void, Never>] = []
            var failSetNext = false
            var failPause = false
            var failSeek = false
        }

        private let listener: NWListener
        private let queue = DispatchQueue(label: "local.teacup.fake-dlna")
        private let udn = UUID()
        let lock = NSLock()
        var state = State()
        private(set) var port: UInt16 = 0

        init() throws {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: params)
        }

        func start() async throws -> DLNARenderer {
            let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
                listener.newConnectionHandler = { [weak self] conn in
                    self?.handle(conn)
                }
                listener.stateUpdateHandler = { [weak self] st in
                    guard let self else { return }
                    switch st {
                    case .ready:
                        self.listener.stateUpdateHandler = nil
                        let p = self.listener.port?.rawValue ?? 0
                        self.port = p
                        continuation.resume(returning: p)
                    case .failed(let err):
                        self.listener.stateUpdateHandler = nil
                        continuation.resume(throwing: err)
                    default: break
                    }
                }
                listener.start(queue: queue)
            }
            let descURL = URL(string: "http://127.0.0.1:\(boundPort)/desc.xml")!
            guard let renderer = await DLNARenderer.reconnect(descURL, expectedID: udn.uuidString) else {
                throw CheckFailure("Failed to connect to in-process FakeDLNARendererServer.")
            }
            return renderer
        }

        func stop() {
            releaseGate()
            listener.cancel()
        }

        func releaseGate() {
            let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                state.gateNextLoad = false
                let w = state.gateWaiters
                state.gateWaiters = []
                return w
            }
            waiters.forEach { $0.resume() }
        }

        private func handle(_ conn: NWConnection) {
            conn.start(queue: queue)
            Task {
                defer { conn.cancel() }
                guard let raw = try? await readHTTPRequest(conn) else { return }
                let (status, body) = await process(raw)
                let response = "HTTP/1.1 \(status)\r\nContent-Type: text/xml; charset=\"utf-8\"\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                await sendAll(Data(response.utf8), on: conn)
            }
        }

        private func readHTTPRequest(_ conn: NWConnection) async throws -> String {
            var buf = Data()
            let headerEnd = Data("\r\n\r\n".utf8)
            var contentLength = 0
            var bodyStart: Int?
            while buf.count < 65_536 {
                let chunk: Data = try await withCheckedThrowingContinuation { cont in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, err in
                        if let err { cont.resume(throwing: err) }
                        else { cont.resume(returning: data ?? (isComplete ? Data() : Data())) }
                    }
                }
                if chunk.isEmpty { break }
                buf.append(chunk)
                if bodyStart == nil, let range = buf.range(of: headerEnd) {
                    bodyStart = range.upperBound
                    let headerText = String(decoding: buf[..<range.lowerBound], as: UTF8.self)
                    for line in headerText.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:"),
                           let len = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) {
                            contentLength = len
                        }
                    }
                }
                if let start = bodyStart, buf.count >= start + contentLength { break }
            }
            return String(decoding: buf, as: UTF8.self)
        }

        private func sendAll(_ data: Data, on conn: NWConnection) async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                conn.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    cont.resume()
                })
            }
        }

        private func extractTag(_ name: String, from xml: String) -> String? {
            guard let open = xml.range(of: "<\(name)>"),
                  let close = xml.range(of: "</\(name)>", range: open.upperBound..<xml.endIndex) else { return nil }
            return String(xml[open.upperBound..<close.lowerBound])
                .replacingOccurrences(of: "&amp;", with: "&")
        }

        private func process(_ raw: String) async -> (String, String) {
            let parts = raw.components(separatedBy: "\r\n\r\n")
            let head = parts.first ?? ""
            let body = parts.dropFirst().joined(separator: "\r\n\r\n")
            let firstLine = head.components(separatedBy: "\r\n").first ?? ""
            if firstLine.hasPrefix("GET /desc.xml") {
                let xml = """
                <?xml version="1.0"?>
                <root xmlns="urn:schemas-upnp-org:device-1-0"><device>
                <friendlyName>Fake Invariant Renderer</friendlyName>
                <UDN>uuid:\(udn.uuidString)</UDN>
                <serviceList><service>
                <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
                <controlURL>/control</controlURL>
                </service></serviceList>
                </device></root>
                """
                return ("200 OK", xml)
            }
            let actionLine = head.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("soapaction:") } ?? ""
            let action = actionLine.split(separator: "#").last?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\" \r\n")) ?? ""

            var shouldGate = false
            var responseFields: [(String, String)] = []
            var failCode: String?
            lock.withLock {
                switch action {
                case "SetAVTransportURI":
                    state.loads += 1
                    state.trackURI = extractTag("CurrentURI", from: body) ?? ""
                    state.relTimeSeconds = 0
                    state.transportState = "STOPPED"
                case "SetNextAVTransportURI":
                    state.nextLoads += 1
                    if state.failSetNext {
                        failCode = "501"
                    } else {
                        state.nextURI = extractTag("NextURI", from: body) ?? ""
                        shouldGate = state.gateNextLoad
                    }
                case "Play":
                    state.plays += 1
                    state.transportState = "PLAYING"
                    state.relTimeSeconds = max(1, state.relTimeSeconds)
                case "Pause":
                    state.pauses += 1
                    if state.failPause { failCode = "701" }
                    else { state.transportState = "PAUSED_PLAYBACK" }
                case "Stop":
                    state.stops += 1
                    state.transportState = "STOPPED"
                case "Seek":
                    if state.failSeek { failCode = "711" }
                    else if let target = extractTag("Target", from: body), let secs = dlnaSeconds(target) {
                        state.relTimeSeconds = secs
                    }
                case "GetTransportInfo":
                    responseFields = [
                        ("CurrentTransportState", state.transportState),
                        ("CurrentTransportStatus", "OK"),
                        ("CurrentSpeed", "1")
                    ]
                case "GetPositionInfo":
                    responseFields = [
                        ("TrackURI", state.trackURI),
                        ("RelTime", dlnaClock(state.relTimeSeconds)),
                        ("TrackDuration", dlnaClock(state.durationSeconds))
                    ]
                default:
                    break
                }
            }
            if shouldGate {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let resumeNow = lock.withLock { () -> Bool in
                        if !state.gateNextLoad { return true }
                        state.gateWaiters.append(cont)
                        return false
                    }
                    if resumeNow { cont.resume() }
                }
            }
            if let failCode {
                let errXML = """
                <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><detail><UPnPError><errorCode>\(failCode)</errorCode></UPnPError></detail></s:Fault></s:Body></s:Envelope>
                """
                return ("500 Internal Server Error", errXML)
            }
            let tags = responseFields.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
            let replyXML = """
            <?xml version="1.0" encoding="utf-8"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:\(action)Response xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">\(tags)</u:\(action)Response></s:Body></s:Envelope>
            """
            return ("200 OK", replyXML)
        }
    }

    // MARK: - DLNAPlaybackSession

    @MainActor static func assertSessionInvariants(_ session: DLNAPlaybackSession, context: String) throws {
        // Every held relay must be live (not stopped).
        if let relay = session.relay {
            try require(!relay.isStopped, "\(context): active relay must not be stopped.")
        }
        if let armed = session.armed {
            try require(session.relay != nil, "\(context): armed upcoming exists while active relay is nil.")
            try require(!armed.relay.isStopped, "\(context): armed relay is stopped.")
            try require(session.relay !== armed.relay, "\(context): active relay must never equal armed relay.")
        }
        if let upcoming = session.upcoming, let upRelay = upcoming.relay {
            try require(!upRelay.isStopped, "\(context): upcoming relay must not be stopped.")
            try require(session.relay !== upRelay, "\(context): active relay must never equal upcoming relay.")
            if let armed = session.armed {
                try require(armed.upcoming !== upcoming, "\(context): armed upcoming must hand relay ownership to ArmedNext.")
                try require(armed.relay !== upRelay, "\(context): distinct armed and upcoming must not share a relay.")
            }
        }
        if session.relay == nil {
            try require(session.armed == nil, "\(context): armed must be nil when relay is nil.")
            try require(session.interruptedPosition == nil, "\(context): interruptedPosition must be nil when relay is nil.")
        }
    }

    @MainActor static func dlnaPlaybackSessionChecks(_ origin: URL) async throws {
        let clock = TestClock()
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: file, contentType: "audio/flac", suffix: "flac")
        let t1 = PlaybackQueue.Entry(track: Track(id: "s1", title: "First"))
        let t2 = PlaybackQueue.Entry(track: Track(id: "s2", title: "Second"))
        let t3 = PlaybackQueue.Entry(track: Track(id: "s3", title: "Third"))

        let server = try FakeDLNARendererServer()
        let device = try await server.start()
        defer { server.stop() }

        // Counterexample 5a & 5b: adopt() on unarmed upcoming leaks armed relay; stopTransport() leaves
        // upcoming pointing at a stopped relay when armed === upcoming.
        do {
            let session = DLNAPlaybackSession(clock: clock)
            defer { session.stopTransport(); session.clearUpcoming() }
            try assertSessionInvariants(session, context: "fresh session")

            _ = try await driveTask(clock) {
                try await withCheckedThrowingContinuation { continuation in
                    session.start(t1, resource: resource, on: device, at: 0) { continuation.resume(with: $0) }
                }
            }
            try assertSessionInvariants(session, context: "after start t1")

            session.prepareUpcoming(t2, resource: resource, device: device)
            let t2Ready = try await waitUntil(timeout: .seconds(5)) { session.hasQueueUpdate }
            try require(t2Ready, "t2 upcoming did not prepare.")
            await session.updateQueue(on: device)
            guard let armedT2 = session.armed else {
                throw CheckFailure("t2 was not armed.")
            }
            let relayT2 = armedT2.relay
            try assertSessionInvariants(session, context: "after arming t2")

            // Replace upcoming with t3 without running updateQueue: armed is still t2, upcoming is t3.
            session.prepareUpcoming(t3, resource: resource, device: device)
            let t3Ready = try await waitUntil(timeout: .seconds(5)) { session.upcoming?.relay != nil }
            try require(t3Ready, "t3 upcoming did not prepare.")
            try assertSessionInvariants(session, context: "armed=t2 upcoming=t3")
            guard let upcomingT3 = session.upcoming else { throw CheckFailure("t3 upcoming missing.") }
            // Adopting unarmed t3 must be rejected and must NOT leak armed t2's relay.
            try require(!session.adopt(upcomingT3), "adopt() must reject an upcoming item that is not armed.")
            try require(!relayT2.isStopped && session.armed?.upcoming === armedT2.upcoming,
                        "Rejected adopt() must leave armed t2 intact.")
            try assertSessionInvariants(session, context: "after rejected adopt(t3)")

            // Now arm t3 -> armedT2's relay must be stopped; then stopTransport() must not leave upcoming holding a stopped relay.
            await session.updateQueue(on: device)
            try require(relayT2.isStopped, "Replacing armed t2 with t3 must stop t2's relay.")
            try require(session.armed?.upcoming === upcomingT3 && session.upcoming === upcomingT3, "t3 should now be armed.")
            try assertSessionInvariants(session, context: "after arming t3")

            session.stopTransport()
            try assertSessionInvariants(session, context: "after stopTransport while armed === upcoming")
        }

        // Counterexample 5c: clearing upcoming while updateQueue is awaiting device.setNext(...)
        // must not arm a stopped relay or leave armed != nil after stopTransport().
        do {
            let session = DLNAPlaybackSession(clock: clock)
            defer { session.stopTransport(); session.clearUpcoming() }

            _ = try await driveTask(clock) {
                try await withCheckedThrowingContinuation { continuation in
                    session.start(t1, resource: resource, on: device, at: 0) { continuation.resume(with: $0) }
                }
            }
            session.prepareUpcoming(t2, resource: resource, device: device)
            let ready = try await waitUntil(timeout: .seconds(5)) { session.hasQueueUpdate }
            try require(ready, "t2 did not prepare for gated setNext.")

            let loadsBefore = server.lock.withLock { () -> Int in
                server.state.gateNextLoad = true
                return server.state.nextLoads
            }
            let updateTask = Task { @MainActor in await session.updateQueue(on: device) }
            let hitSetNext = try await waitUntil(timeout: .seconds(5)) {
                server.lock.withLock { server.state.nextLoads > loadsBefore }
            }
            try require(hitSetNext, "updateQueue did not reach SetNextAVTransportURI.")
            let staleRelay = session.upcoming?.relay
            session.clearUpcoming()
            server.releaseGate()
            await updateTask.value
            try require(staleRelay?.isStopped == true, "Cleared upcoming relay must be stopped.")
            try require(session.armed == nil, "updateQueue must not arm an item cleared mid-SetNextAVTransportURI.")
            try assertSessionInvariants(session, context: "after clearUpcoming mid-updateQueue")
        }

        // Counterexample 5d: stopTransport() mid-SetNextAVTransportURI must not leave armed != nil while relay == nil.
        do {
            let session = DLNAPlaybackSession(clock: clock)
            defer { session.stopTransport(); session.clearUpcoming() }

            _ = try await driveTask(clock) {
                try await withCheckedThrowingContinuation { continuation in
                    session.start(t1, resource: resource, on: device, at: 0) { continuation.resume(with: $0) }
                }
            }
            session.prepareUpcoming(t2, resource: resource, device: device)
            _ = try await waitUntil(timeout: .seconds(5)) { session.hasQueueUpdate }
            let loadsBefore = server.lock.withLock { () -> Int in
                server.state.gateNextLoad = true
                return server.state.nextLoads
            }
            let updateTask = Task { @MainActor in await session.updateQueue(on: device) }
            _ = try await waitUntil(timeout: .seconds(5)) { server.lock.withLock { server.state.nextLoads > loadsBefore } }
            let activeBefore = session.relay
            let pendingRelay = session.upcoming?.relay
            session.stopTransport()
            server.releaseGate()
            await updateTask.value
            try require(activeBefore?.isStopped == true && pendingRelay?.isStopped == true,
                        "Both active and abandoned next relays must be stopped after stopTransport mid-updateQueue.")
            try require(session.relay == nil && session.armed == nil,
                        "relay and armed must remain nil after stopTransport mid-updateQueue.")
            try assertSessionInvariants(session, context: "after stopTransport mid-updateQueue")
        }

        // SetNextAVTransportURI failure must stop the failed upcoming relay, clear next.relay, and clear prior armed.
        do {
            let session = DLNAPlaybackSession(clock: clock)
            defer {
                server.lock.withLock { server.state.failSetNext = false }
                session.stopTransport()
                session.clearUpcoming()
            }
            _ = try await driveTask(clock) {
                try await withCheckedThrowingContinuation { continuation in
                    session.start(t1, resource: resource, on: device, at: 0) { continuation.resume(with: $0) }
                }
            }
            session.prepareUpcoming(t2, resource: resource, device: device)
            _ = try await waitUntil(timeout: .seconds(5)) { session.hasQueueUpdate }
            await session.updateQueue(on: device)
            let armedRelay = session.armed?.relay
            try require(armedRelay != nil, "t2 should be armed before failure test.")

            server.lock.withLock { server.state.failSetNext = true }
            session.prepareUpcoming(t3, resource: resource, device: device)
            _ = try await waitUntil(timeout: .seconds(5)) { session.upcoming?.relay != nil }
            let failedRelay = session.upcoming?.relay
            await session.updateQueue(on: device)
            server.lock.withLock { server.state.failSetNext = false }
            try require(failedRelay?.isStopped == true && session.upcoming?.relay == nil,
                        "Failed SetNextAVTransportURI must stop and clear the failed upcoming relay.")
            try require(session.armed != nil && armedRelay?.isStopped == false,
                        "When clearNext also fails, prior armed relay must stay live so the receiver's NextURI remains served.")
            try assertSessionInvariants(session, context: "after failed SetNextAVTransportURI + failed clearNext")

            // Once the receiver accepts SetNextAVTransportURI again, updateQueue clears and stops the stale armed relay.
            await session.updateQueue(on: device)
            try require(session.armed == nil && armedRelay?.isStopped == true,
                        "Once clearNext succeeds, prior armed relay must be cleared and stopped.")
            try assertSessionInvariants(session, context: "after clearNext recovers")
        }

        // Seeded randomized session lifecycle check (60 operations): verifies all session invariants
        // and zero leaked relays across start, prepareUpcoming, updateQueue, clearUpcoming, adopt, stopTransport.
        do {
            let seed: UInt64 = 0x51A7_B005_2026_0005
            var rng = SplitMix64(seed: seed)
            let pool = [t1, t2, t3]
            let session = DLNAPlaybackSession(clock: clock)
            var observedRelays: [DLNARelay] = []

            func recordRelays() {
                for r in [session.relay, session.armed?.relay, session.upcoming?.relay].compactMap({ $0 }) {
                    if !observedRelays.contains(where: { $0 === r }) { observedRelays.append(r) }
                }
            }

            func assertNoLeakedRelays(_ ctx: String) throws {
                let held = [session.relay, session.armed?.relay, session.upcoming?.relay].compactMap { $0 }
                for r in observedRelays where !held.contains(where: { $0 === r }) {
                    try require(r.isStopped, "\(ctx): unreferenced relay \(r.traceID) was leaked (not stopped).")
                }
            }

            defer { session.stopTransport(); session.clearUpcoming() }
            for step in 0..<60 {
                let ctx = "seed=\(seed) step=\(step)"
                switch rng.nextInt(in: 0...5) {
                case 0:
                    let entry = pool[rng.nextInt(in: 0...2)]
                    _ = try await driveTask(clock) {
                        try await withCheckedThrowingContinuation { continuation in
                            session.start(entry, resource: resource, on: device, at: 0) { continuation.resume(with: $0) }
                        }
                    }
                case 1:
                    let entry = pool[rng.nextInt(in: 0...2)]
                    session.prepareUpcoming(entry, resource: resource, device: device)
                    _ = try await waitUntil(timeout: .seconds(5)) {
                        session.upcoming?.relay != nil || session.armed?.upcoming === session.upcoming
                    }
                case 2:
                    await session.updateQueue(on: device)
                case 3:
                    session.clearUpcoming()
                case 4:
                    if let candidate = session.upcoming {
                        let expectedOK = (session.armed?.upcoming === candidate)
                        let ok = session.adopt(candidate)
                        try require(ok == expectedOK, "\(ctx): adopt() returned \(ok), expected \(expectedOK).")
                    }
                default:
                    session.stopTransport()
                }
                recordRelays()
                try assertSessionInvariants(session, context: ctx)
                try assertNoLeakedRelays(ctx)
            }
            session.stopTransport()
            session.clearUpcoming()
            try assertSessionInvariants(session, context: "final cleanup")
            try assertNoLeakedRelays("final cleanup")
        }
    }

    // MARK: - Library playback state

    @MainActor static func assertLibraryInvariants(_ library: Library, allowSleepWakeLockReleased: Bool = false, context: String) throws {
        try assertQueueInvariants(library.playbackQueue, context: "\(context) [queue]")
        try assertSessionInvariants(library.dlna, context: "\(context) [dlna]")

        // L1: playing implies current != nil.
        if library.playing {
            try require(library.current != nil, "\(context): playing is true while current is nil.")
        }

        // L2: preparingCast implies outputBusy && !playing && renderer != nil && current != nil.
        if library.preparingCast {
            try require(library.outputBusy && !library.playing && library.renderer != nil && library.current != nil,
                        "\(context): preparingCast violated (outputBusy=\(library.outputBusy), playing=\(library.playing), renderer=\(library.renderer != nil), current=\(library.current != nil)).")
        }

        // L3: outputCommandQuiet implies outputBusy.
        if library.outputCommandQuiet {
            try require(library.outputBusy, "\(context): outputCommandQuiet is true while outputBusy is false.")
        }

        // L4 & L5: pendingPlaybackRequest implies deferringPlaybackRequests implies outputBusy && !preparingCast.
        if library.pendingPlaybackRequest != nil {
            try require(library.deferringPlaybackRequests, "\(context): pendingPlaybackRequest set while not deferring.")
        }
        if library.deferringPlaybackRequests {
            try require(library.outputBusy && !library.preparingCast,
                        "\(context): deferringPlaybackRequests requires outputBusy && !preparingCast.")
        }

        // L6: Mac output (renderer == nil) has no DLNA-only state.
        if library.renderer == nil {
            try require(!library.preparingCast, "\(context): preparingCast must be false when renderer == nil.")
            try require(library.expectedTransportState == nil, "\(context): expectedTransportState must be nil when renderer == nil.")
            try require(library.expectedSeekPosition == nil, "\(context): expectedSeekPosition must be nil when renderer == nil.")
            try require(library.dlna.relay == nil && library.dlna.armed == nil,
                        "\(context): dlna relay/armed must be nil when renderer == nil.")
            try require(library.sleepPause == nil, "\(context): sleepPause must be nil when renderer == nil.")
        }

        // L7: CastWakeLock held whenever casting (outside system sleep).
        if !allowSleepWakeLockReleased && library.renderer != nil && (library.playing || library.preparingCast) {
            try require(library.dlna.wakeLock.isHeld, "\(context): CastWakeLock must be held while casting.")
        }

        // L8: finite non-negative position/length; zeroed when current == nil.
        try require(library.position.isFinite && library.position >= 0, "\(context): position invalid (\(library.position)).")
        try require(library.length.isFinite && library.length >= 0, "\(context): length invalid (\(library.length)).")
        if library.current == nil {
            try require(library.position == 0 && library.length == 0 && !library.playing,
                        "\(context): empty current must have position=0, length=0, playing=false.")
        }
    }

    @MainActor static func libraryPlaybackStateChecks(_ origin: URL) async throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let fileResource = DLNAResource(source: file, contentType: "audio/flac", suffix: "flac")
        let fakeServer = try FakeDLNARendererServer()
        let device = try await fakeServer.start()
        defer { fakeServer.stop() }

        // Counterexample 6a: adopting the next track must reset ListenTracker BEFORE updating position,
        // so the previous track's accumulated listening time cannot scrobble the new track at t=1s.
        do {
            let clock = TestClock()
            let subsonic = try Server(address: origin.absoluteString, username: "inv-scrobble",
                                      password: "fixture-password", allowLocalHTTP: true)
            let suiteName = "local.teacup.invariant.scrobble.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let trackA = Track(id: "inv-scrobble-a", title: "Track A", duration: 200)
            let trackB = Track(id: "inv-scrobble-b", title: "Track B", duration: 180)
            var seedQueue = PlaybackQueue()
            seedQueue.replace(with: [trackA, trackB], startingAt: 0, shuffle: false)
            let checkpoint = PlaybackCheckpoint(queue: seedQueue, serverID: subsonic.historyKey,
                                                position: 0, repeatMode: .off, shuffle: false)
            defaults.set(try JSONEncoder().encode(checkpoint), forKey: PlaybackCheckpoint.key)

            let library = Library(settings: Settings(defaults: defaults), persistsCheckpoint: true, clock: clock)
            defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
            library.autoplayEnabled = false
            library.reportsPlays = true
            try await library.connect(subsonic, remember: false)
            library.addDiscoveredOutput(device)
            library.selectOutput(device)
            try require(library.current?.id == trackA.id, "Checkpoint should restore trackA as current.")

            fakeServer.lock.withLock { fakeServer.state.durationSeconds = 200 }
            defer { fakeServer.lock.withLock { fakeServer.state.durationSeconds = 30 } }

            library.toggle()
            let relayPrepared = try await waitUntil(timeout: .seconds(5)) { library.dlna.relay != nil || library.notice != nil }
            try require(relayPrepared && library.dlna.relay != nil,
                        "Track A relay did not prepare (notice=\(library.notice ?? "nil")).")
            let startedTrackA = try await drive(clock, maxVirtual: .seconds(12)) {
                library.playing && library.dlna.relay != nil && library.current?.id == trackA.id
            }
            try require(startedTrackA, "Track A did not start playing on fake DLNA renderer (playing=\(library.playing), relay=\(library.dlna.relay != nil), notice=\(library.notice ?? "nil")).")
            let currentURI = fakeServer.lock.withLock { fakeServer.state.trackURI }
            guard let activeToken = library.playback.activeToken else { throw CheckFailure("Missing active token.") }
            library.dlna.clearUpcoming()
            library.dlna.prepareUpcoming(library.queue[1], resource: fileResource, device: device)
            let armedReady = try await waitUntil(timeout: .seconds(5)) { library.dlna.hasQueueUpdate }
            try require(armedReady,
                        "Track B did not prepare (relay=\(library.dlna.relay != nil), upcoming=\(library.dlna.upcoming != nil), upRelay=\(library.dlna.upcoming?.relay != nil), armed=\(library.dlna.armed != nil)).")
            await library.dlna.updateQueue(on: device)
            guard let armed = library.dlna.armed else {
                throw CheckFailure("Track B did not arm on fake renderer (relay=\(library.dlna.relay != nil), upcoming=\(library.dlna.upcoming != nil), upRelay=\(library.dlna.upcoming?.relay != nil)).")
            }
            let nextStream = armed.stream

            // Accumulate 99.5s on trackA's listenTracker via real outputSampled events, then jump back to 0.5s
            // (still unsubmitted: 99.5 < 100).
            var p = library.position
            for _ in 0..<19 {
                p += 5.0
                let tick = DLNAPlaybackSample(state: "PLAYING", trackURI: currentURI, position: p, duration: 200, sampledAt: clock.now)
                library.dispatch(.outputSampled(token: activeToken, sample: tick, armedEntry: armed.entry,
                                                armedStream: nextStream, hasQueueUpdate: false))
            }
            let almostHalf = DLNAPlaybackSample(state: "PLAYING", trackURI: currentURI, position: p + 4.5, duration: 200, sampledAt: clock.now)
            library.dispatch(.outputSampled(token: activeToken, sample: almostHalf, armedEntry: armed.entry,
                                            armedStream: nextStream, hasQueueUpdate: false))
            let rewound = DLNAPlaybackSample(state: "PLAYING", trackURI: currentURI, position: 0.5, duration: 200, sampledAt: clock.now)
            library.dispatch(.outputSampled(token: activeToken, sample: rewound, armedEntry: armed.entry,
                                            armedStream: nextStream, hasQueueUpdate: false))
            try require(!library.listenTracker.isSubmitted && abs(library.listenTracker.listened - 99.5) < 1e-6,
                        "Precondition: trackA listenTracker must be at 99.5s and unsubmitted (got \(library.listenTracker.listened)).")

            // Receiver hands off natively to trackB at 1.0s.
            let sample = DLNAPlaybackSample(state: "PLAYING", trackURI: nextStream.absoluteString,
                                            position: 1.0, duration: 180, sampledAt: clock.now)
            library.dispatch(.outputSampled(token: activeToken, sample: sample, armedEntry: armed.entry,
                                            armedStream: nextStream, hasQueueUpdate: false))
            try require(library.current?.id == trackB.id, "Track B should be adopted.")
            // Wait until the legitimate now-playing (submission=false) request for trackB lands on the fixture server.
            let sawNowPlaying = try await waitUntil(timeout: .seconds(3)) {
                let (body, _) = try await URLSession.shared.data(from: origin.appendingPathComponent("scrobbles"))
                let sent = try JSONDecoder().decode([String].self, from: body)
                return sent.contains { $0.contains("id=inv-scrobble-b") && $0.contains("submission=false") }
            }
            try require(sawNowPlaying, "Expected now-playing scrobble for adopted trackB.")
            let (body, _) = try await URLSession.shared.data(from: origin.appendingPathComponent("scrobbles"))
            let badScrobbles = try JSONDecoder().decode([String].self, from: body)
                .filter { $0.contains("id=inv-scrobble-b") && $0.contains("submission=true") }
            try require(badScrobbles.isEmpty,
                        "Adopting trackB at 1.0s must never scrobble trackB using trackA's ListenTracker.")
            try assertLibraryInvariants(library, context: "after adoptReceiverTrack")
            library.selectOutput(nil)
            _ = try await waitUntil(timeout: .seconds(2)) { !library.outputBusy }
        }

        // Counterexample 6b: manual toggle() or switching output to Mac after systemWillSleep()
        // must clear sleepPause so a later systemDidWake(displayAwake: true) cannot resume playback
        // or leave sleepPause != nil while renderer == nil.
        do {
            let clock = TestClock()
            let library = Library(clock: clock)
            defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
            library.addDiscoveredOutput(device)
            library.selectOutput(device)
            let localTrack = Track(id: file.absoluteString, title: "Sleep Track", duration: 30)
            library.files = [localTrack]
            library.play(library.files)
            let started = try await drive(clock) { library.playing && !library.outputBusy }
            try require(started, "Track must be playing on DLNA before systemWillSleep.")
            try assertLibraryInvariants(library, context: "before systemWillSleep")

            library.systemWillSleep()
            try require(!library.playing && library.sleepPause != nil, "systemWillSleep must pause and record sleepPause.")
            try assertLibraryInvariants(library, allowSleepWakeLockReleased: true, context: "after systemWillSleep")

            // User manually resumes and then manually pauses before screensDidWake arrives.
            library.toggle()
            let resumed = try await drive(clock) { library.playing && !library.outputBusy }
            try require(resumed, "Manual toggle() should resume.")
            library.toggle()
            let repaused = try await drive(clock) { !library.playing && !library.outputBusy }
            try require(repaused, "Second manual toggle() should pause.")
            try require(library.sleepPause == nil, "Manual toggle() must clear sleepPause.")

            // A subsequent systemDidWake(displayAwake: true) must NOT unpause the manually paused track.
            library.systemDidWake(displayAwake: true)
            await clock.advance(by: .seconds(5))
            try require(!library.playing, "Wake notification must not unpause a track the user manually paused.")

            // Also verify switching output to Mac clears sleepPause (invariant: renderer == nil => sleepPause == nil).
            library.toggle()
            _ = try await drive(clock) { library.playing && !library.outputBusy }
            library.systemWillSleep()
            try require(library.sleepPause != nil, "Second sleep must set sleepPause.")
            library.selectOutput(nil)
            let switchedToMac = try await drive(clock) { library.renderer == nil && !library.outputBusy }
            try require(switchedToMac, "Should switch back to Mac output.")
            try assertLibraryInvariants(library, context: "after switching from DLNA sleepPause to Mac")
        }

        // Expected transport/seek state & revert invariants, deferred skip counting, and
        // seeded randomized Library playback walk (50 operations across DLNA & Mac).
        do {
            let clock = TestClock()
            let library = Library(clock: clock)
            defer { library.selectOutput(nil); library.stopRelay(); library.dlna.clearUpcoming() }
            library.autoplayEnabled = false
            let t1 = Track(id: file.absoluteString, title: "One", duration: 30)
            let t2 = Track(id: file.absoluteString + "#2", title: "Two", duration: 30)
            let t3 = Track(id: file.absoluteString + "#3", title: "Three", duration: 30)
            library.files = [t1, t2, t3]
            library.addDiscoveredOutput(device)
            library.selectOutput(device)
            library.play([t1, t2, t3])
            try require(library.preparingCast && library.outputBusy && !library.playing,
                        "Immediately after DLNA play, preparingCast & outputBusy must hold.")
            try assertLibraryInvariants(library, context: "during preparingCast")
            let started = try await drive(clock) { library.playing && !library.outputBusy }
            try require(started, "Track 1 should start playing on DLNA.")
            try assertLibraryInvariants(library, context: "playing track 1")

            // Pause failure must revert playing=true and clear expectedTransportState.
            fakeServer.lock.withLock { fakeServer.state.failPause = true }
            library.toggle()
            try require(library.outputBusy && library.outputCommandQuiet && library.deferringPlaybackRequests
                        && library.expectedTransportState?.playing == false,
                        "Optimistic DLNA Pause must set outputBusy, outputCommandQuiet, deferring, and expectedTransportState.")
            try assertLibraryInvariants(library, context: "mid-Pause command")
            let pauseReverted = try await waitUntil(timeout: .seconds(5)) { !library.outputBusy }
            fakeServer.lock.withLock { fakeServer.state.failPause = false }
            try require(pauseReverted && library.playing && library.expectedTransportState == nil,
                        "Failed DLNA Pause must revert playing=true and clear expectedTransportState.")
            try assertLibraryInvariants(library, context: "after Pause revert")

            // Seek failure must revert position and clear expectedSeekPosition.
            let posBeforeSeek = library.position
            fakeServer.lock.withLock { fakeServer.state.failSeek = true }
            library.seek(18)
            try require(library.outputBusy && library.expectedSeekPosition?.target == 18,
                        "Optimistic DLNA Seek must set expectedSeekPosition.")
            try assertLibraryInvariants(library, context: "mid-Seek command")
            let seekReverted = try await waitUntil(timeout: .seconds(5)) { !library.outputBusy }
            fakeServer.lock.withLock { fakeServer.state.failSeek = false }
            try require(seekReverted && library.position == posBeforeSeek && library.expectedSeekPosition == nil,
                        "Failed DLNA Seek must revert position and clear expectedSeekPosition.")
            try assertLibraryInvariants(library, context: "after Seek revert")

            // Deferred rapid skip accumulation: gate SetNextAVTransportURI so deferringPlaybackRequests == true,
            // press next() twice -> pendingSkipCount advances to 2 and lands on Track 3!
            library.cancelAllPlaybackTimers()
            _ = try await waitUntil(timeout: .seconds(5)) { !library.outputBusy }
            library.dlna.clearUpcoming()
            library.dlna.prepareUpcoming(library.queue[1], resource: fileResource, device: device)
            _ = try await waitUntil(timeout: .seconds(5)) {
                library.dlna.upcoming?.relay != nil && library.dlna.hasQueueUpdate && !library.outputBusy
            }
            let nextLoadsBefore = fakeServer.lock.withLock { () -> Int in
                fakeServer.state.gateNextLoad = true
                return fakeServer.state.nextLoads
            }
            let queueUpdateTask = Task { @MainActor in await library.updateReceiverQueue(device) }
            let hitGate = try await waitUntil(timeout: .seconds(5)) {
                fakeServer.lock.withLock { fakeServer.state.nextLoads > nextLoadsBefore }
            }
            try require(hitGate && library.deferringPlaybackRequests && library.outputBusy && library.canRequestPlayback,
                        "updateReceiverQueue must set deferringPlaybackRequests & outputBusy.")
            try assertLibraryInvariants(library, context: "during updateReceiverQueue")
            library.next()
            try require(library.canAdvance, "After 1st deferred skip, Track 3 should still be reachable.")
            library.next()
            try require(!library.canAdvance, "After 2nd deferred skip (at tail of 3-track queue with repeat off), canAdvance must be false.")
            fakeServer.releaseGate()
            await queueUpdateTask.value
            let landedOnThird = try await drive(clock) {
                library.current?.id == t3.id && library.playing && !library.outputBusy
            }
            try require(landedOnThird && !library.deferringPlaybackRequests && library.pendingPlaybackRequest == nil,
                        "Two deferred skips must land cleanly on Track 3.")
            try assertLibraryInvariants(library, context: "after deferred double skip")

            // Seeded randomized Library playback walk (50 operations mixing DLNA & Mac controls).
            let seed: UInt64 = 0x51A7_B006_2026_0006
            var rng = SplitMix64(seed: seed)
            let tracks = [t1, t2, t3]
            for step in 0..<50 {
                let ctx = "seed=\(seed) step=\(step)"
                switch rng.nextInt(in: 0...9) {
                case 0:
                    let idx = rng.nextInt(in: 0...2)
                    library.play(tracks, at: idx)
                case 1:
                    library.toggle()
                case 2:
                    library.seek(rng.nextDouble(in: -5...35))
                case 3:
                    library.next()
                case 4:
                    library.previous()
                case 5:
                    library.enqueue([tracks[rng.nextInt(in: 0...2)]], next: rng.nextBool())
                case 6:
                    library.clearUpcomingQueue()
                case 7:
                    library.cycleRepeat()
                case 8:
                    library.toggleShuffle()
                default:
                    if library.canSelectOutput {
                        if library.renderer == nil {
                            library.addDiscoveredOutput(device)
                            library.selectOutput(device)
                        } else {
                            library.selectOutput(nil)
                        }
                    }
                }
                try assertLibraryInvariants(library, context: "\(ctx) immediate")
                if library.outputBusy {
                    _ = try await drive(clock, maxVirtual: .seconds(4)) { !library.outputBusy }
                }
                try assertLibraryInvariants(library, context: "\(ctx) settled")
            }
        }
    }
}
