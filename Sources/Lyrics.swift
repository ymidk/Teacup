import Foundation
import os

struct SongLyrics: Sendable {
    struct Line: Sendable {
        let start: Double?
        let value: String
    }
    let synced: Bool
    let lines: [Line]

    func activeLine(at seconds: Double) -> Int? {
        guard synced, !lines.isEmpty else { return nil }
        let ms = seconds * 1000
        var low = 0
        var high = lines.count - 1
        var result: Int?
        while low <= high {
            let mid = low + (high - low) / 2
            if let start = lines[mid].start, start <= ms {
                result = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result
    }
}

enum LyricsCatalog {
    struct Entry: Decodable, Sendable {
        let trackName: String
        let artistName: String
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    enum Result: Sendable {
        case lyrics(SongLyrics), instrumental, notFound
    }

    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    private struct CacheState {
        var entries: [String: Result] = [:]
        var order: [String] = []
    }

    private static let cacheCapacity = 64
    private static let cache = OSAllocatedUnfairLock<CacheState>(initialState: CacheState())

    static func cacheKey(for song: Track, directory: ArtistDirectory = .empty) -> String {
        let candidates = artistQueryCandidates(for: song, directory: directory).joined(separator: "\u{1F}")
        return "\(song.id)\u{1E}\(candidates)"
    }

    static func cachedResult(for song: Track, directory: ArtistDirectory = .empty) -> Result? {
        let key = cacheKey(for: song, directory: directory)
        return cache.withLock { $0.entries[key] }
    }

    static func storeCachedResult(_ result: Result, for song: Track, directory: ArtistDirectory = .empty) {
        let key = cacheKey(for: song, directory: directory)
        cache.withLock { state in
            if state.entries[key] == nil {
                state.order.append(key)
                if state.order.count > cacheCapacity {
                    let evicted = state.order.removeFirst()
                    state.entries[evicted] = nil
                }
            }
            state.entries[key] = result
        }
    }

    static func clearCache() {
        cache.withLock { state in
            state.entries.removeAll()
            state.order.removeAll()
        }
    }

    static func artistQueryCandidates(for song: Track, directory: ArtistDirectory = .empty) -> [String] {
        var candidates: [String] = []
        var seen = Set<String>()
        func append(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted { candidates.append(trimmed) }
        }
        let credited = song.creditedArtists(using: directory).map(\.name)
        for name in credited { append(name) }
        if credited.count > 1 {
            append(credited.joined(separator: ", "))
        }
        append(song.artist)
        return candidates
    }

    static func artistMatches(entryArtist: String, for song: Track, directory: ArtistDirectory = .empty) -> Bool {
        let candidates = artistQueryCandidates(for: song, directory: directory)
        let entryNorm = normalized(entryArtist)
        guard !entryNorm.isEmpty else { return false }
        if candidates.contains(where: { normalized($0) == entryNorm }) { return true }
        let creditedNorms = Set(song.creditedArtists(using: directory).map { normalized($0.name) }.filter { !$0.isEmpty })
        guard creditedNorms.count > 1 else { return false }
        let entryParts = Set(
            ArtistCredits.splitDisplay(entryArtist, allowAmbiguous: true)
                .flatMap { ArtistDirectory.splitCollaboration($0) }
                .map { normalized($0) }
                .filter { !$0.isEmpty }
        )
        return !entryParts.isEmpty && entryParts.isSubset(of: creditedNorms)
    }

    static func lookup(_ song: Track, directory: ArtistDirectory = .empty, forceRefresh: Bool = false) async throws -> Result {
        if !forceRefresh, let cached = cachedResult(for: song, directory: directory) {
            return cached
        }
        let result = try await lookup(
            song,
            directory: directory,
            fetchExact: { query in try await request("get-cached", query: query) },
            fetchSearch: { query in try await request("search", query: query) ?? [] }
        )
        storeCachedResult(result, for: song, directory: directory)
        return result
    }

    static func lookup(
        _ song: Track,
        directory: ArtistDirectory = .empty,
        fetchExact: ([URLQueryItem]) async throws -> Entry?,
        fetchSearch: ([URLQueryItem]) async throws -> [Entry]
    ) async throws -> Result {
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artistCandidates = artistQueryCandidates(for: song, directory: directory)
        guard !title.isEmpty, !artistCandidates.isEmpty else { return .notFound }
        let album = song.album?.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = song.duration.flatMap { (1...3600).contains($0) ? $0 : nil }

        let keyTitle = normalized(title)
        let keyAlbum = normalized(album ?? "")
        func matches(_ entry: Entry) -> Bool {
            guard normalized(entry.trackName) == keyTitle,
                  artistMatches(entryArtist: entry.artistName, for: song, directory: directory) else { return false }
            if let duration { return entry.duration.map { abs($0 - duration) <= 2 } ?? false }
            return true
        }

        for artist in artistCandidates {
            var exact = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist)]
            if let album, !album.isEmpty { exact.append(URLQueryItem(name: "album_name", value: album)) }
            if let duration { exact.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
            if let entry = try await fetchExact(exact), matches(entry) {
                let outcome = result(entry)
                if case .notFound = outcome { continue }
                return outcome
            }
        }

        var searchedNormalized = Set<String>()
        for artist in artistCandidates {
            let norm = normalized(artist)
            guard !norm.isEmpty, searchedNormalized.insert(norm).inserted else { continue }
            let signature = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist)]
            let catalog = try await fetchSearch(signature)
            let matched = catalog.filter(matches)
            let sameAlbum = matched.filter { normalized($0.albumName ?? "") == keyAlbum }
            let eligible = sameAlbum.isEmpty ? matched : sameAlbum
            if eligible.count == 1, let entry = eligible.first {
                let outcome = result(entry)
                if case .notFound = outcome { continue }
                return outcome
            }
            if duration != nil, !sameAlbum.isEmpty,
               let entry = sameAlbum.first(where: { $0.syncedLyrics?.isEmpty == false }) ?? sameAlbum.first {
                let outcome = result(entry)
                if case .notFound = outcome { continue }
                return outcome
            }
        }
        return .notFound
    }

    private static func normalized(_ text: String) -> String {
        ReleaseCatalog.normalizedName(text).replacingOccurrences(of: "&", with: " and ")
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private static func result(_ entry: Entry) -> Result {
        if entry.instrumental == true { return .instrumental }
        if let synced = entry.syncedLyrics {
            let lines = timedLines(synced)
            if lines.contains(where: { !$0.value.isEmpty }) {
                return .lyrics(SongLyrics(synced: true, lines: lines))
            }
        }
        if let plain = entry.plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines), !plain.isEmpty {
            return .lyrics(SongLyrics(synced: false, lines: plain.components(separatedBy: .newlines).map {
                SongLyrics.Line(start: nil, value: $0)
            }))
        }
        return .notFound
    }

    static func timedLines(_ lyrics: String) -> [SongLyrics.Line] {
        let timestamp = /\[([0-9]{1,4}):([0-5][0-9])(?:\.([0-9]{1,3}))?\]/
        return lyrics.components(separatedBy: .newlines).flatMap { raw -> [SongLyrics.Line] in
            var text = raw[...]
            var starts: [Double] = []
            while let match = text.prefixMatch(of: timestamp),
                  let minutes = Double(match.1), let seconds = Double(match.2) {
                let fraction = match.3.flatMap { Double("0." + $0) } ?? 0
                starts.append((minutes * 60 + seconds) * 1000 + (fraction * 1000).rounded())
                text = text[match.range.upperBound...]
            }
            let verse = text.trimmingCharacters(in: .whitespaces)
            return starts.map { SongLyrics.Line(start: $0, value: verse) }
        }.sorted { ($0.start ?? 0) < ($1.start ?? 0) }
    }

    private static func request<T: Decodable>(_ endpoint: String, query: [URLQueryItem]) async throws -> T? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "lrclib.net"
        components.path = "/api/" + endpoint
        components.queryItems = query
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 8)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        request.setValue("Teacup/\(version)", forHTTPHeaderField: "User-Agent")
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200, body.count <= 1_000_000 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: body)
    }
}
