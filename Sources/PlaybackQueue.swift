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
    var currentIndex: Int? { currentID.flatMap(index(of:)) }
    var firstUpcoming: Int { currentIndex.map { $0 + 1 } ?? 0 }
    var current: Entry? { currentIndex.map { entries[$0] } }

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
        if shuffle { shuffleUpcoming() }
    }

    mutating func insert(_ new: [Entry], next: Bool) {
        entries.insert(contentsOf: new, at: next ? firstUpcoming : entries.count)
    }

    @discardableResult
    mutating func select(_ id: UUID) -> Bool {
        guard index(of: id) != nil else { return false }
        currentID = id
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

    mutating func shuffleUpcoming() {
        let boundary = firstUpcoming
        entries.replaceSubrange(boundary..., with: entries.dropFirst(boundary).shuffled())
    }

    mutating func removeUnavailable(_ available: (Track) -> Bool) {
        var seen = Set<UUID>()
        entries = entries.filter { available($0.track) && seen.insert($0.id).inserted }
        if currentIndex == nil { currentID = nil }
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
