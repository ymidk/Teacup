import Foundation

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
}
