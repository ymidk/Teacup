import Foundation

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
    private struct Entry: Decodable {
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

    static func lookup(_ song: Track) async throws -> Result {
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let artist = song.artist?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, !artist.isEmpty else { return .notFound }
        let album = song.album?.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = song.duration.flatMap { (1...3600).contains($0) ? $0 : nil }
        let signature = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist)]
        var exact = signature
        if let album, !album.isEmpty { exact.append(URLQueryItem(name: "album_name", value: album)) }
        if let duration { exact.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }

        let keyTitle = normalized(title)
        let keyArtist = normalized(artist)
        func matches(_ entry: Entry) -> Bool {
            guard normalized(entry.trackName) == keyTitle, normalized(entry.artistName) == keyArtist else { return false }
            if let duration { return entry.duration.map { abs($0 - duration) <= 2 } ?? false }
            return true
        }

        if let entry: Entry = try await request("get-cached", query: exact), matches(entry) {
            return result(entry)
        }

        let catalog: [Entry] = try await request("search", query: signature) ?? []
        let candidates = catalog.filter(matches)
        let keyAlbum = normalized(album ?? "")
        let sameAlbum = candidates.filter { normalized($0.albumName ?? "") == keyAlbum }
        let eligible = sameAlbum.isEmpty ? candidates : sameAlbum
        if eligible.count == 1, let entry = eligible.first { return result(entry) }
        if duration != nil, !sameAlbum.isEmpty,
           let entry = sameAlbum.first(where: { $0.syncedLyrics?.isEmpty == false }) ?? sameAlbum.first {
            return result(entry)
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
        request.setValue("SoundShelf/\(version)", forHTTPHeaderField: "User-Agent")
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200, body.count <= 1_000_000 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: body)
    }
}
