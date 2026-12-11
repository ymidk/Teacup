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
    private(set) var currentID: UUID?
    private var cachedCurrentIndex: Int?
    var currentIndex: Int? { cachedCurrentIndex }
    var firstUpcoming: Int { cachedCurrentIndex.map { $0 + 1 } ?? 0 }
    var current: Entry? { cachedCurrentIndex.map { entries[$0] } }

    enum CodingKeys: String, CodingKey { case entries, currentID }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entries = try container.decode([Entry].self, forKey: .entries)
        currentID = try container.decodeIfPresent(UUID.self, forKey: .currentID)
        cachedCurrentIndex = currentID.flatMap { id in entries.firstIndex { $0.id == id } }
    }

    private mutating func refreshCurrentIndex() {
        cachedCurrentIndex = currentID.flatMap(index(of:))
    }

    func index(of id: UUID) -> Int? { entries.firstIndex { $0.id == id } }

    func next(repeatMode: RepeatMode, automatic: Bool, skipping offset: Int = 0, autoplay: [Entry]) -> Entry? {
        if automatic && repeatMode == .one { return current }
        let upcoming = firstUpcoming + offset
        if entries.indices.contains(upcoming) { return entries[upcoming] }
        if repeatMode == .all, !entries.isEmpty { return entries[upcoming % entries.count] }
        let suggestion = upcoming - entries.count
        return repeatMode == .off && autoplay.indices.contains(suggestion) ? autoplay[suggestion] : nil
    }

    mutating func replace(with tracks: [Track], startingAt index: Int, shuffle: Bool) {
        entries = tracks.map { Entry(track: $0) }
        currentID = entries[index].id
        cachedCurrentIndex = index
        if shuffle { shuffleUpcoming() }
    }

    mutating func insert(_ new: [Entry], next: Bool) {
        entries.insert(contentsOf: new, at: next ? firstUpcoming : entries.count)
    }

    @discardableResult
    mutating func select(_ id: UUID) -> Bool {
        guard let idx = index(of: id) else { return false }
        currentID = id
        cachedCurrentIndex = idx
        return true
    }

    @discardableResult
    mutating func changeUpcoming(_ id: UUID, by offset: Int?) -> Bool {
        let boundary = firstUpcoming
        guard let source = index(of: id), source >= boundary else { return false }
        if let offset {
            let destination = source + offset
            guard destination >= boundary, entries.indices.contains(destination), destination != source else { return false }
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
        var seen = Set<UUID>()
        entries = entries.filter { available($0.track) && seen.insert($0.id).inserted }
        refreshCurrentIndex()
        if cachedCurrentIndex == nil { currentID = nil }
    }
}

struct PlaybackCheckpoint: Codable, Sendable {
    static let key = "playback-checkpoint"
    var queue: PlaybackQueue
    let serverID: String?
    let position: Double
    let repeatMode: PlaybackQueue.RepeatMode
    let shuffle: Bool
}
