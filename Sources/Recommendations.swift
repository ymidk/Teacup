import Foundation

struct RelatedTrack: Identifiable, Sendable {
    enum Source: Sendable {
        case sonic, artist, genre, catalog, library
    }
    let entry: PlaybackQueue.Entry
    let source: Source
    var id: String { entry.track.id }
    var track: Track { entry.track }

    init(track: Track, source: Source) {
        entry = PlaybackQueue.Entry(track: track)
        self.source = source
    }
}

enum RecommendationRanking {
    private static let broad: Set<String> = ["alternative", "dance", "edm", "electronic", "hip hop",
                                            "indie", "jazz", "pop", "rock", "r b", "soundtrack"]
    private static let electronicFamily: Set<String> = ["dance", "edm", "electronic", "house", "techno",
                                                        "trance", "downtempo", "drum and bass", "synthpop"]
    private static let genreAliases = ["electronica": "electronic", "electronique": "electronic",
                                       "electronic music": "electronic", "electronic dance music": "edm",
                                       "drum n bass": "drum and bass", "dnb": "drum and bass"]

    private static func textKey(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func genreKey(_ value: String) -> String {
        let key = textKey(value)
        return genreAliases[key] ?? key
    }

    private static func genreTags(_ track: Track) -> [String] {
        ((track.genres?.map(\.name) ?? []) + [track.genre].compactMap { $0 })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !genreKey($0).isEmpty }
    }

    static func hasGenreTags(for seed: Track) -> Bool {
        !genreTags(seed).isEmpty
    }

    static func genreQueries(for seed: Track, library: [LibraryGenre]) -> [String] {
        let raw = genreTags(seed)
        let rawKeyed = raw.map { ($0, genreKey($0)) }
        var seen = Set<String>()
        let keys = rawKeyed.map(\.1).filter { seen.insert($0).inserted }
        let ordered = keys.filter { !broad.contains($0) } + keys.filter { broad.contains($0) }
        let selected = Array(ordered.prefix(3))
        let selectedSet = Set(selected)
        let aliases = library.sorted { ($0.songCount ?? 0) > ($1.songCount ?? 0) }.map(\.value)
        var queries = selected.compactMap { key in rawKeyed.first { $0.1 == key }?.0 }
        var spellings = Set(queries.map { $0.lowercased() })
        for (tag, key) in rawKeyed where selectedSet.contains(key) {
            if spellings.insert(tag.lowercased()).inserted { queries.append(tag) }
            if queries.count >= 5 { return queries }
        }
        for tag in aliases where selectedSet.contains(genreKey(tag)) {
            if spellings.insert(tag.lowercased()).inserted { queries.append(tag) }
            if queries.count >= 5 { break }
        }
        return queries
    }

    private static func artistKey(_ track: Track) -> String {
        let name = track.artist.map(textKey) ?? ""
        return name.isEmpty ? (track.artistId ?? "") : name
    }

    private static func albumKeys(_ track: Track) -> [String] {
        var keys: [String] = []
        if let id = track.albumId, !id.isEmpty { keys.append("id|" + id) }
        if let name = track.album.map(textKey), !name.isEmpty {
            keys.append("name|" + artistKey(track) + "|" + name)
        }
        return keys
    }

    private static func songKey(_ track: Track) -> String {
        let suffix = /(?i)\s*(?:[-–—]|\(|\[)\s*(?:\d{4}\s+)?(?:remaster(?:ed)?|radio edit|live|acoustic|instrumental|remix|alternate take|demo)\b.*$/
        let base = track.title.replacing(suffix, with: "")
        return artistKey(track) + "|" + textKey(base.isEmpty ? track.title : base)
    }

    private static func genreScore(_ tags: Set<String>, seed: Set<String>) -> Double {
        let overlap = tags.intersection(seed)
        // Broad or synonymous tags are weak evidence even when several overlap.
        let specific = overlap.filter { !broad.contains($0) }.count
        if specific > 0 { return Double(min(specific, 3)) * 3.0 + (specific == overlap.count ? 0 : 0.75) }
        if !overlap.isEmpty { return 1.5 }
        if !tags.isDisjoint(with: electronicFamily), !seed.isDisjoint(with: electronicFamily) { return 0.5 }
        return 0
    }

    private static func tempoScore(_ candidate: Double?, seed: Double?) -> Double {
        guard let candidate, let seed, (50...240).contains(candidate), (50...240).contains(seed) else { return 0 }
        let ratio = candidate / seed
        let distance = min(abs(log2(ratio)), abs(log2(ratio) - 1), abs(log2(ratio) + 1))
        return max(0, 2.0 - distance * 13)
    }

    private struct Cooldown {
        var ids: Set<String>
        var songs: Set<String>
        var albums: Set<String>

        init(seed: Track, recent: [Track], queued: [Track]) {
            let tracks = queued + [seed] + recent
            ids = Set(tracks.map(\.id))
            songs = Set(tracks.map(songKey))
            albums = Set((queued + recent.prefix(12)).flatMap(albumKeys))
        }

        func permits(id: String, song: String, albums albumList: [String]) -> Bool {
            !ids.contains(id) && !songs.contains(song) && albums.isDisjoint(with: albumList)
        }

        func permits(_ track: Track) -> Bool {
            permits(id: track.id, song: songKey(track), albums: albumKeys(track))
        }

        mutating func reserve(id: String, song: String, albums albumList: [String]) {
            ids.insert(id)
            songs.insert(song)
            albums.formUnion(albumList)
        }

        mutating func reserve(_ track: Track) {
            reserve(id: track.id, song: songKey(track), albums: albumKeys(track))
        }
    }

    static func withoutRepeats(_ picks: [RelatedTrack], seed: Track, recent: [Track], queued: [Track]) -> [RelatedTrack] {
        var cooldown = Cooldown(seed: seed, recent: recent, queued: queued)
        return picks.filter { item in
            guard cooldown.permits(item.track) else { return false }
            cooldown.reserve(item.track)
            return true
        }
    }

    static func select(_ pool: [RelatedTrack], seed: Track, recent: [Track], queued: [Track], limit: Int) -> [RelatedTrack] {
        guard limit > 0 else { return [] }
        let seedTags = Set(genreTags(seed).map(genreKey))
        var cooldown = Cooldown(seed: seed, recent: recent, queued: queued)
        var artistCounts: [String: Int] = [:]
        for track in queued.suffix(10) { artistCounts[artistKey(track), default: 0] += 1 }
        var previous = (queued.last ?? recent.first).map(artistKey)
        var seenIDs = Set<String>()
        var candidates = pool.enumerated().compactMap { index, item -> (item: RelatedTrack, artist: String, song: String, albums: [String], score: Double)? in
            let track = item.track
            guard track.localURL == nil, track.isVideo != true else { return nil }
            let song = songKey(track)
            let albums = albumKeys(track)
            guard cooldown.permits(id: track.id, song: song, albums: albums),
                  seenIDs.insert(track.id).inserted else { return nil }
            let genre = genreScore(Set(genreTags(track).map(genreKey)), seed: seedTags)
            let score: Double
            switch item.source {
            case .sonic: score = 90 - Double(index) * 0.65
            case .artist: score = 5 + genre
            case .genre: score = 1 + genre
            case .catalog: score = genre
            case .library: score = genre - 12
            }
            return (item, artistKey(track), song, albums, score + tempoScore(track.bpm, seed: seed.bpm))
        }
        var picked: [RelatedTrack] = []
        while picked.count < limit, !candidates.isEmpty {
            func priority(_ candidate: (item: RelatedTrack, artist: String, song: String, albums: [String], score: Double)) -> Double {
                let artist = candidate.artist
                guard !artist.isEmpty else { return candidate.score }
                return candidate.score - Double(artistCounts[artist, default: 0] * 3) - (artist == previous ? 5 : 0)
            }
            guard let index = candidates.indices.max(by: { priority(candidates[$0]) < priority(candidates[$1]) }) else { break }
            let candidate = candidates.remove(at: index)
            picked.append(candidate.item)
            cooldown.reserve(id: candidate.item.track.id, song: candidate.song, albums: candidate.albums)
            candidates.removeAll { !cooldown.permits(id: $0.item.track.id, song: $0.song, albums: $0.albums) }
            artistCounts[candidate.artist, default: 0] += 1
            previous = candidate.artist
        }
        return picked
    }
}

extension Server {
    func relatedTracks(to seed: Track, recentlyPlayed: [Track], excluding queued: [Track],
                       limit: Int) async throws -> [RelatedTrack] {
        var pool: [RelatedTrack] = []
        var failure: Error?
        func recommendation(_ endpoint: String, _ parameters: [String: String]) async throws -> Reply? {
            do { return try await request(endpoint, parameters, timeout: 5) }
            catch {
                try Task.checkCancellation()
                if !(error is MusicError), failure == nil { failure = error }
                return nil
            }
        }
        func add(_ items: [Track], source: RelatedTrack.Source) {
            pool += items.map { RelatedTrack(track: $0, source: source) }
        }
        func choose() -> [RelatedTrack] {
            RecommendationRanking.select(pool, seed: seed, recent: recentlyPlayed, queued: queued, limit: limit)
        }

        let sonic = try await recommendation("getSonicSimilarTracks", ["id": seed.id, "count": "30"])
        add(sonic?.sonicMatch?.map(\.entry) ?? [], source: .sonic)
        let sonicPicks = choose()
        if sonicPicks.count >= limit { return sonicPicks }

        if let id = seed.artistId, !id.isEmpty {
            let similar = try await recommendation("getSimilarSongs2", ["id": id, "count": "30"])
            add(similar?.similarSongs2?.song ?? [], source: .artist)
        }

        if RecommendationRanking.hasGenreTags(for: seed) {
            let genres = try await recommendation("getGenres", [:])?.genres?.genre ?? []
            let queries = RecommendationRanking.genreQueries(for: seed, library: genres)
            let groups = try await withThrowingTaskGroup(of: (Int, [Track]).self, returning: [[Track]].self) { group in
                for (index, genre) in queries.enumerated() {
                    group.addTask {
                        do {
                            let result = try await request("getRandomSongs", ["genre": genre, "size": "45"], timeout: 5)
                            return (index, result.randomSongs?.song ?? [])
                        } catch {
                            try Task.checkCancellation()
                            return (index, [])
                        }
                    }
                }
                var result = Array(repeating: [Track](), count: queries.count)
                for try await (index, tracks) in group { result[index] = tracks }
                return result
            }
            for tracks in groups { add(tracks, source: .genre) }
        }

        let ranked = choose()
        if ranked.count >= limit { return ranked }
        if let artist = seed.artist, !artist.isEmpty {
            let search = try await recommendation("search3", [
                "query": artist, "artistCount": "0", "albumCount": "0", "songCount": "60"
            ])
            let sameArtist = search?.searchResult3?.song?.filter { track in
                if let id = seed.artistId, let otherID = track.artistId { return id == otherID }
                return track.artist?.caseInsensitiveCompare(artist) == .orderedSame
            } ?? []
            add(sameArtist, source: .catalog)
        }
        let catalogPicks = choose()
        if catalogPicks.count >= limit { return catalogPicks }
        let libraryPicks = try await recommendation("getRandomSongs", ["size": "100"])
        add(libraryPicks?.randomSongs?.song ?? [], source: .library)
        if pool.isEmpty, let failure { throw failure }
        return choose()
    }
}
