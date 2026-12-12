import Foundation

struct RelatedTrack: Identifiable, Sendable {
    enum Source: Sendable {
        case sonic, song, artist, genre, catalog, library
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

private actor GenreListCache {
    static let shared = GenreListCache()
    private var entries: [String: (genres: [LibraryGenre], fetchedAt: ContinuousClock.Instant)] = [:]

    func genres(for key: String, load: @Sendable () async throws -> [LibraryGenre]?) async throws -> [LibraryGenre] {
        if let cached = entries[key], cached.fetchedAt.duration(to: .now) < .seconds(900) {
            return cached.genres
        }
        guard let loaded = try await load() else { return entries[key]?.genres ?? [] }
        entries[key] = (loaded, .now)
        return loaded
    }
}

enum RecommendationRanking {
    private static let broad: Set<String> = ["alternative", "dance", "edm", "electronic", "hip hop",
                                             "indie", "jazz", "pop", "rock", "r b", "soundtrack"]
    private static let genreFamilies: [Set<String>] = [
        ["dance", "edm", "electronic", "house", "techno", "trance", "downtempo", "drum and bass",
         "synthpop", "ambient", "idm", "trip hop", "uk garage", "breakbeat", "electro", "dubstep"],
        ["indie", "indie rock", "indie pop", "alternative", "alternative rock", "shoegaze",
         "dream pop", "post punk", "britpop", "garage rock", "lo fi", "grunge", "math rock", "emo"],
        ["rock", "classic rock", "hard rock", "blues rock", "psychedelic rock", "progressive rock",
         "punk", "punk rock", "metal", "heavy metal", "stoner rock"],
        ["hip hop", "r b", "soul", "neo soul", "funk", "trap", "boom bap", "contemporary r b", "quiet storm"],
        ["jazz", "smooth jazz", "nu jazz", "bebop", "fusion", "jazz fusion", "bossa nova", "swing", "soul jazz"],
        ["folk", "indie folk", "singer songwriter", "acoustic", "americana", "country", "alt country", "bluegrass"],
        ["classical", "modern classical", "neoclassical", "ambient", "minimalism", "instrumental", "soundtrack", "score"]
    ]
    private static let genreAliases = [
        "electronica": "electronic",
        "electronique": "electronic",
        "electronic music": "electronic",
        "electronic dance music": "edm",
        "drum n bass": "drum and bass",
        "dnb": "drum and bass",
        "rnb": "r b",
        "r and b": "r b",
        "rhythm and blues": "r b",
        "hiphop": "hip hop",
        "rap": "hip hop",
        "alt rock": "alternative rock",
        "lofi": "lo fi",
        "synth pop": "synthpop",
        "shoegazing": "shoegaze",
        "dreampop": "dream pop",
        "triphop": "trip hop",
        "kpop": "k pop",
        "jpop": "j pop"
    ]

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

    static func hasGenreTags(for seed: Track, context: [Track] = []) -> Bool {
        ([seed] + context).contains { !genreTags($0).isEmpty }
    }

    /// Picks the best primary seed from the tail of the queue, skipping very short intros/skits when
    /// another server track is available, plus up to two additional distinct-artist context tracks.
    static func queueSeeds(current: Track, upcoming: [Track], earlier: [Track] = []) -> (seed: Track, context: [Track]) {
        let tail = ([current] + upcoming).filter { $0.localURL == nil }
        let ordered = Array(tail.reversed())
        let primary = ordered.first { track in
            let longEnough = track.duration.map { $0 >= 60 } ?? true
            return longEnough && (!genreTags(track).isEmpty || !(track.artistId ?? "").isEmpty)
        } ?? ordered.first { $0.duration.map { $0 >= 60 } ?? true } ?? ordered.first ?? current

        var seenArtists = Set<String>()
        let primaryArtist = artistKey(primary)
        if !primaryArtist.isEmpty { seenArtists.insert(primaryArtist) }
        var context: [Track] = []
        for track in (ordered + earlier) where track.localURL == nil && track.id != primary.id {
            let artist = artistKey(track)
            if !artist.isEmpty && !seenArtists.insert(artist).inserted { continue }
            context.append(track)
            if context.count >= 2 { break }
        }
        return (primary, context)
    }

    static func genreQueries(for seed: Track, context: [Track] = [], library: [LibraryGenre]) -> [String] {
        let raw = genreTags(seed) + context.flatMap(genreTags)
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

    static func targetYear(seed: Track, context: [Track] = []) -> Int? {
        if let year = seed.year, (1900...2100).contains(year) { return year }
        let years = context.compactMap(\.year).filter { (1900...2100).contains($0) }.sorted()
        guard !years.isEmpty else { return nil }
        return years[years.count / 2]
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

    private static func genreScore(_ tags: Set<String>, seed: Set<String>, context: Set<String> = []) -> Double {
        guard !tags.isEmpty else { return 0 }
        func scoreAgainst(_ target: Set<String>) -> Double {
            guard !target.isEmpty else { return 0 }
            let overlap = tags.intersection(target)
            // Broad or synonymous tags are weak evidence even when several overlap.
            let specific = overlap.filter { !broad.contains($0) }.count
            if specific > 0 { return Double(min(specific, 3)) * 3.0 + (specific == overlap.count ? 0 : 0.75) }
            if !overlap.isEmpty { return 1.5 }
            if genreFamilies.contains(where: { !tags.isDisjoint(with: $0) && !target.isDisjoint(with: $0) }) {
                return 1.0
            }
            return 0
        }
        let primary = scoreAgainst(seed)
        if primary > 0 { return primary }
        let secondary = scoreAgainst(context)
        return seed.isEmpty ? secondary : secondary * 0.65
    }

    private static func tempoScore(_ candidate: Double?, seed: Double?) -> Double {
        guard let candidate, let seed, (50...240).contains(candidate), (50...240).contains(seed) else { return 0 }
        let ratio = candidate / seed
        let distance = min(abs(log2(ratio)), abs(log2(ratio) - 1), abs(log2(ratio) + 1))
        return max(0, 2.0 - distance * 13)
    }

    private static func yearScore(_ candidate: Int?, target: Int?) -> Double {
        guard let candidate, let target, (1900...2100).contains(candidate), (1900...2100).contains(target) else { return 0 }
        let distance = abs(candidate - target)
        if distance <= 3 { return 2.5 }
        if distance <= 8 { return 1.5 }
        if distance <= 15 { return 0.5 }
        if distance <= 25 { return 0 }
        return -1.5
    }

    private static func durationScore(_ candidate: Double?, seed: Double?) -> Double {
        guard let candidate, candidate > 0 else { return 0 }
        if candidate < 45 { return -10.0 }
        if candidate < 75 { return -6.0 }
        let seedLong = (seed ?? 0) > 600
        if candidate > 720, !seedLong { return -4.0 }
        return 0
    }

    private static func preferenceScore(_ track: Track) -> Double {
        var score = 0.0
        if track.starred != nil { score += 1.5 }
        if let rating = track.userRating {
            switch rating {
            case 1: score -= 12.0
            case 2: score -= 4.0
            case 4: score += 0.75
            case 5: score += 1.5
            default: break
            }
        }
        return score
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

    static func select(_ pool: [RelatedTrack], seed: Track, context: [Track] = [], recent: [Track],
                       queued: [Track], limit: Int) -> [RelatedTrack] {
        guard limit > 0 else { return [] }
        let seedTags = Set(genreTags(seed).map(genreKey))
        let contextTags = Set(context.flatMap(genreTags).map(genreKey))
        let eraYear = targetYear(seed: seed, context: context)
        var cooldown = Cooldown(seed: seed, recent: recent, queued: queued)
        var artistCounts: [String: Int] = [:]
        // Count recently played artists (capped so one artist block doesn't push matches below random library tracks)
        // as well as upcoming queued tracks to keep autoplay varied after finishing an album.
        var recentArtistCounts: [String: Int] = [:]
        for track in recent.prefix(8) {
            let artist = artistKey(track)
            guard !artist.isEmpty else { continue }
            recentArtistCounts[artist] = min(3, recentArtistCounts[artist, default: 0] + 1)
        }
        artistCounts = recentArtistCounts
        for track in queued.suffix(10) {
            let artist = artistKey(track)
            guard !artist.isEmpty else { continue }
            artistCounts[artist, default: 0] += 1
        }
        var previous = (queued.last ?? recent.first).map(artistKey)
        var seenIDs = Set<String>()
        var candidates = pool.enumerated().compactMap { index, item -> (item: RelatedTrack, artist: String, song: String, albums: [String], score: Double)? in
            let track = item.track
            guard track.localURL == nil, track.isVideo != true else { return nil }
            let song = songKey(track)
            let albums = albumKeys(track)
            guard cooldown.permits(id: track.id, song: song, albums: albums),
                  seenIDs.insert(track.id).inserted else { return nil }
            let genre = genreScore(Set(genreTags(track).map(genreKey)), seed: seedTags, context: contextTags)
            let score: Double
            switch item.source {
            case .sonic: score = 90 - Double(index) * 0.65
            case .song: score = 14 - Double(min(index, 30)) * 0.15 + genre * 0.5
            case .artist: score = 5 + genre
            case .genre: score = 1 + genre
            case .catalog: score = genre
            case .library: score = genre - 12
            }
            let total = score
                + tempoScore(track.bpm, seed: seed.bpm)
                + yearScore(track.year, target: eraYear)
                + durationScore(track.duration, seed: seed.duration)
                + preferenceScore(track)
            return (item, artistKey(track), song, albums, total)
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
            if !candidate.artist.isEmpty {
                artistCounts[candidate.artist, default: 0] += 1
                previous = candidate.artist
            }
        }
        return picked
    }
}

extension Server {
    func relatedTracks(to seed: Track, context: [Track] = [], recentlyPlayed: [Track], excluding queued: [Track],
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
            RecommendationRanking.select(pool, seed: seed, context: context, recent: recentlyPlayed,
                                         queued: queued, limit: limit)
        }

        let sonic = try await recommendation("getSonicSimilarTracks", ["id": seed.id, "count": "30"])
        add(sonic?.sonicMatch?.map(\.entry) ?? [], source: .sonic)
        let sonicPicks = choose()
        if sonicPicks.count >= limit { return sonicPicks }

        // Song-level similarity (supported by Navidrome/OpenSubsonic via Last.fm/Spotify).
        let songSimilar = try await recommendation("getSimilarSongs", ["id": seed.id, "count": "30"])
        add(songSimilar?.similarSongs?.song ?? [], source: .song)

        // Artist-level similarity across the primary seed and up to two distinct context artists in the queue.
        var seenArtistIDs = Set<String>()
        let artistIDs = ([seed] + context)
            .compactMap(\.artistId)
            .filter { !$0.isEmpty && seenArtistIDs.insert($0).inserted }
            .prefix(3)
        if !artistIDs.isEmpty {
            let artistGroups = try await withThrowingTaskGroup(of: (Int, [Track]).self, returning: [[Track]].self) { group in
                for (index, id) in artistIDs.enumerated() {
                    group.addTask {
                        do {
                            let result = try await request("getSimilarSongs2", ["id": id, "count": "30"], timeout: 5)
                            return (index, result.similarSongs2?.song ?? [])
                        } catch {
                            try Task.checkCancellation()
                            return (index, [])
                        }
                    }
                }
                var result = Array(repeating: [Track](), count: artistIDs.count)
                for try await (index, tracks) in group { result[index] = tracks }
                return result
            }
            for tracks in artistGroups { add(tracks, source: .artist) }
        }

        if RecommendationRanking.hasGenreTags(for: seed, context: context) {
            let genres = try await GenreListCache.shared.genres(for: historyKey) {
                do { return try await self.request("getGenres", [:], timeout: 5).genres?.genre }
                catch {
                    try Task.checkCancellation()
                    return nil
                }
            }
            let queries = RecommendationRanking.genreQueries(for: seed, context: context, library: genres)
            let eraYear = RecommendationRanking.targetYear(seed: seed, context: context)
            let requests: [(genre: String, fromYear: String?, toYear: String?)] = queries.flatMap { genre in
                if let eraYear {
                    return [
                        (genre, String(max(1900, eraYear - 12)), String(eraYear + 12)),
                        (genre, nil, nil)
                    ]
                }
                return [(genre, nil, nil)]
            }
            let groups = try await withThrowingTaskGroup(of: (Int, [Track]).self, returning: [[Track]].self) { group in
                for (index, item) in requests.enumerated() {
                    group.addTask {
                        do {
                            var params = ["genre": item.genre, "size": "45"]
                            if let from = item.fromYear, let to = item.toYear {
                                params["fromYear"] = from
                                params["toYear"] = to
                            }
                            let result = try await request("getRandomSongs", params, timeout: 5)
                            return (index, result.randomSongs?.song ?? [])
                        } catch {
                            try Task.checkCancellation()
                            return (index, [])
                        }
                    }
                }
                var result = Array(repeating: [Track](), count: requests.count)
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
