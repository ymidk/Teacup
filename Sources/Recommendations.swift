import Foundation

struct RelatedTrack: Identifiable, Sendable {
    enum Source: String, Sendable {
        case sonic = "Similar sound"
        case artist = "Related artist"
        case genre = "Genre match"
        case catalog = "Same artist"
    }
    let track: Track
    let source: Source
    var id: String { track.id }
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

    static func genreQueries(for seed: Track, library: [LibraryGenre]) -> [String] {
        let raw = genreTags(seed)
        var seen = Set<String>()
        let keys = raw.map(genreKey).filter { seen.insert($0).inserted }
        let ordered = keys.filter { !broad.contains($0) } + keys.filter { broad.contains($0) }
        let selected = Array(ordered.prefix(3))
        let aliases = library.sorted { ($0.songCount ?? 0) > ($1.songCount ?? 0) }.map(\.value)
        var queries = selected.compactMap { key in raw.first { genreKey($0) == key } }
        var spellings = Set(queries.map { $0.lowercased() })
        for tag in (raw + aliases) where selected.contains(genreKey(tag)) {
            if spellings.insert(tag.lowercased()).inserted { queries.append(tag) }
            if queries.count >= 5 { break }
        }
        return queries
    }

    private static func artistKey(_ track: Track) -> String {
        let name = track.artist.map(textKey) ?? ""
        return name.isEmpty ? (track.artistId ?? "") : name
    }

    private static func albumKey(_ track: Track) -> String {
        track.albumId ?? ([artistKey(track), track.album.map(textKey) ?? ""].joined(separator: "|"))
    }

    private static func songKey(_ track: Track) -> String {
        let base = track.title.replacingOccurrences(
            of: #"(?i)\s*(?:[-–—]|\(|\[)\s*(?:\d{4}\s+)?(?:remaster(?:ed)?|radio edit|live|acoustic|instrumental|remix|alternate take|demo)\b.*$"#,
            with: "", options: .regularExpression)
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

    static func select(_ pool: [RelatedTrack], seed: Track, recent: [Track], queued: [Track], limit: Int) -> [RelatedTrack] {
        guard limit > 0 else { return [] }
        let seedTags = Set(genreTags(seed).map(genreKey))
        let lastTracks = Array(recent.suffix(12))
        let blocked = Set((queued + [seed] + lastTracks.suffix(2)).map(songKey))
        let recentKeys = Set(lastTracks.map(songKey))
        var artistCounts: [String: Int] = [:]
        var albumCounts: [String: Int] = [:]
        for track in queued.suffix(10) {
            artistCounts[artistKey(track), default: 0] += 1
            if track.albumId != nil || track.album != nil { albumCounts[albumKey(track), default: 0] += 1 }
        }
        var previous = (queued.last ?? lastTracks.last).map(artistKey)
        var seenIDs = Set(queued.map(\.id))
        var candidates = pool.enumerated().compactMap { index, item -> (RelatedTrack, String, String, String?, Double, Bool)? in
            let track = item.track
            let song = songKey(track)
            guard track.localURL == nil, track.isVideo != true, !blocked.contains(song),
                  seenIDs.insert(track.id).inserted else { return nil }
            let artist = artistKey(track)
            let album = track.albumId != nil || track.album != nil ? albumKey(track) : nil
            let genre = genreScore(Set(genreTags(track).map(genreKey)), seed: seedTags)
            let score: Double
            switch item.source {
            case .sonic: score = 90 - Double(index) * 0.65
            case .artist: score = 5 + genre
            case .genre: score = 1 + genre
            case .catalog: score = genre
            }
            return (item, song, artist, album, score + tempoScore(track.bpm, seed: seed.bpm), recentKeys.contains(song))
        }
        var picked: [RelatedTrack] = []
        while picked.count < limit, !candidates.isEmpty {
            func priority(_ item: (RelatedTrack, String, String, String?, Double, Bool)) -> Double {
                let (_, _, artist, album, score, recent) = item
                let artists = artist.isEmpty ? 0 : artistCounts[artist, default: 0]
                let albums = album.map { albumCounts[$0, default: 0] } ?? 0
                return score - Double(artists * 3 + albums * 5) -
                    (artist.isEmpty || artist != previous ? 0 : 5) - (recent ? 120 : 0)
            }
            let index = candidates.indices.max { priority(candidates[$0]) < priority(candidates[$1]) }!
            let (item, song, artist, album, _, _) = candidates.remove(at: index)
            picked.append(item)
            candidates.removeAll { $0.1 == song }
            artistCounts[artist, default: 0] += 1
            if let album { albumCounts[album, default: 0] += 1 }
            previous = artist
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

        if !RecommendationRanking.genreQueries(for: seed, library: []).isEmpty {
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
        if pool.isEmpty, let failure { throw failure }
        return choose()
    }
}
