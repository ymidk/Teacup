import Foundation

struct PlaybackQueue: Codable, Sendable {
    struct Entry: Codable, Identifiable, Sendable {
        let id: UUID
        let track: Track

        init(track: Track) {
            id = UUID()
            self.track = track
        }
    }

    enum RepeatMode: String, CaseIterable, Codable, Identifiable, Sendable {
        case off = "Repeat Off", all = "Repeat Queue", one = "Repeat Song"
        var id: Self { self }
    }

    private(set) var entries: [Entry] = []
    private(set) var currentIndex: Int?
    var currentID: UUID? { currentIndex.map { entries[$0].id } }
    var firstUpcoming: Int { currentIndex.map { $0 + 1 } ?? 0 }
    var current: Entry? { currentIndex.map { entries[$0] } }

    enum CodingKeys: String, CodingKey { case entries, currentID }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var seen = Set<UUID>()
        entries = try container.decode([Entry].self, forKey: .entries)
            .filter { seen.insert($0.id).inserted }
        let decodedID = try container.decodeIfPresent(UUID.self, forKey: .currentID)
        currentIndex = decodedID.flatMap { id in entries.firstIndex { $0.id == id } }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
        try container.encodeIfPresent(currentID, forKey: .currentID)
    }

    func index(of id: UUID) -> Int? { entries.firstIndex { $0.id == id } }

    func next(repeatMode: RepeatMode, automatic: Bool, skipping offset: Int = 0, autoplay: [Entry]) -> Entry? {
        guard offset >= 0 else { return nil }
        if automatic && repeatMode == .one { return current }
        let (upcoming, overflow) = firstUpcoming.addingReportingOverflow(offset)
        if !overflow, entries.indices.contains(upcoming) { return entries[upcoming] }
        if repeatMode == .all, !entries.isEmpty {
            let count = entries.count
            return entries[((firstUpcoming % count) + (offset % count)) % count]
        }
        guard !overflow else { return nil }
        let suggestion = upcoming - entries.count
        return repeatMode == .off && autoplay.indices.contains(suggestion) ? autoplay[suggestion] : nil
    }

    @discardableResult
    mutating func replace(with tracks: [Track], startingAt index: Int, shuffle: Bool) -> Bool {
        guard tracks.indices.contains(index) else { return false }
        entries = tracks.map { Entry(track: $0) }
        currentIndex = index
        if shuffle { shuffleUpcoming() }
        return true
    }

    mutating func insert(_ new: [Entry], next: Bool) {
        var seen = Set(entries.map(\.id))
        let unique = new.filter { seen.insert($0.id).inserted }
        guard !unique.isEmpty else { return }
        entries.insert(contentsOf: unique, at: next ? firstUpcoming : entries.count)
    }

    @discardableResult
    mutating func select(_ id: UUID) -> Bool {
        guard let idx = index(of: id) else { return false }
        currentIndex = idx
        return true
    }

    @discardableResult
    mutating func changeUpcoming(_ id: UUID, by offset: Int?) -> Bool {
        let boundary = firstUpcoming
        guard let source = index(of: id), source >= boundary else { return false }
        if let offset {
            let (destination, overflow) = source.addingReportingOverflow(offset)
            guard !overflow, destination >= boundary, entries.indices.contains(destination), destination != source else {
                return false
            }
            entries.insert(entries.remove(at: source), at: destination)
        } else {
            entries.remove(at: source)
        }
        return true
    }

    @discardableResult
    mutating func moveUpcoming(_ id: UUID, before targetID: UUID) -> Bool {
        let boundary = firstUpcoming
        guard id != targetID,
              let source = index(of: id), source >= boundary,
              let target = index(of: targetID), target >= boundary else { return false }
        let item = entries.remove(at: source)
        let destination = source < target ? target - 1 : target
        entries.insert(item, at: destination)
        return true
    }

    @discardableResult
    mutating func clearUpcoming() -> Bool {
        let boundary = firstUpcoming
        guard boundary < entries.count else { return false }
        entries.removeSubrange(boundary...)
        return true
    }

    mutating func shuffleUpcoming() {
        let boundary = firstUpcoming
        if boundary < entries.count {
            entries[boundary...].shuffle()
        }
    }

    mutating func removeUnavailable(_ available: (Track) -> Bool) {
        let activeID = currentID
        var seen = Set<UUID>()
        entries = entries.filter { available($0.track) && seen.insert($0.id).inserted }
        currentIndex = activeID.flatMap(index(of:))
    }
}

struct PlaybackCheckpoint: Codable, Sendable {
    static var key: String { Settings.Key.playbackCheckpoint }
    var queue: PlaybackQueue
    let serverID: String?
    let position: Double
    let repeatMode: PlaybackQueue.RepeatMode
    let shuffle: Bool
}
