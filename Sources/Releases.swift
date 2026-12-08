import Foundation

struct ReleaseDate: Decodable, Comparable, Hashable, Sendable {
    let year: Int?
    let month: Int?
    let day: Int?

    init(year: Int?, month: Int? = nil, day: Int? = nil) {
        self.year = year
        self.month = month
        self.day = day
    }

    init(_ isoDate: String) {
        let parts = isoDate.split(separator: "-", omittingEmptySubsequences: false)
        let values = parts.compactMap { Int($0) }
        guard (1...3).contains(parts.count), values.count == parts.count else {
            self.init(year: nil)
            return
        }
        self.init(year: values[0], month: values.count > 1 ? values[1] : nil,
                  day: values.count > 2 ? values[2] : nil)
    }

    private static var calendar: Calendar { Calendar(identifier: .gregorian) }

    var isValid: Bool { date != nil }

    private var date: Date? {
        guard let year, year > 0, year <= 9999,
              let date = Self.calendar.date(from: DateComponents(year: year, month: month ?? 1, day: day ?? 1)),
              Self.calendar.component(.year, from: date) == year,
              Self.calendar.component(.month, from: date) == month ?? 1,
              Self.calendar.component(.day, from: date) == day ?? 1 else { return nil }
        return date
    }

    var label: String? {
        guard let date, let year else { return nil }
        if day != nil { return date.formatted(date: .abbreviated, time: .omitted) }
        if month != nil { return date.formatted(.dateTime.month(.wide).year()) }
        return String(year)
    }

    func isRecent(asOf now: Date = .now) -> Bool {
        guard let date, let cutoff = Self.calendar.date(byAdding: .year, value: -1, to: now) else { return false }
        return date >= Self.calendar.startOfDay(for: cutoff) && date <= now
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        let left = lhs.date ?? .distantPast
        let right = rhs.date ?? .distantPast
        if left != right { return left < right }
        return (lhs.year ?? 0, lhs.month ?? 0, lhs.day ?? 0) < (rhs.year ?? 0, rhs.month ?? 0, rhs.day ?? 0)
    }
}

struct ArtistRelease: Codable, Identifiable, Sendable {
    struct Edition: Codable, Sendable { let id: UUID }
    struct Credit: Codable, Sendable {
        struct Artist: Codable, Sendable { let id: UUID; let name: String }
        let artist: Artist
        let name: String?
        let joinphrase: String?
    }

    let id: UUID
    let title: String
    let format: String?
    let firstReleaseDate: String?
    let releases: [Edition]?
    let credits: [Credit]?

    enum CodingKeys: String, CodingKey {
        case id, title, releases
        case credits = "artist-credit"
        case format = "primary-type"
        case firstReleaseDate = "first-release-date"
    }

    var date: ReleaseDate { ReleaseDate(firstReleaseDate ?? "") }
    var isAlbum: Bool { format?.localizedCaseInsensitiveCompare("album") == .orderedSame }

    var url: URL {
        URL(string: "https://musicbrainz.org")!.appendingPathComponent("release-group")
            .appendingPathComponent(id.uuidString.lowercased())
    }

    var artistName: String? {
        guard let credits, !credits.isEmpty else { return nil }
        return credits.map { ($0.name ?? $0.artist.name) + ($0.joinphrase ?? "") }.joined()
    }

    func libraryAlbum(in albums: [Album], matchArtist: Bool = false) -> Album? {
        let editionIDs = Set((releases ?? []).map(\.id))
        if let tagged = albums.first(where: { $0.musicBrainzId.flatMap(UUID.init(uuidString:)).map(editionIDs.contains) == true }) {
            return tagged
        }
        let names = Set(([artistName].compactMap { $0 } + (credits ?? []).map { $0.artist.name })
            .map(ReleaseCatalog.normalizedName))
        return albums.first {
            (!$0.hasReleaseType || $0.isAlbum == isAlbum) &&
                $0.name.compare(title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame &&
                $0.releaseDate.year == date.year &&
                (!matchArtist || $0.artist.map { names.contains(ReleaseCatalog.normalizedName($0)) } == true)
        }
    }
}

struct HomeRelease: Identifiable, Sendable {
    let album: Album?
    let catalog: ArtistRelease?

    var id: String { catalog?.id.uuidString ?? album?.id ?? "" }
    var date: ReleaseDate { catalog?.date ?? album?.releaseDate ?? ReleaseDate(year: nil) }
    var title: String { catalog?.title ?? album?.name ?? "" }
    var artist: String? { catalog?.artistName ?? album?.artist }

    static func saved(for artist: Artist, in home: [Self]) -> [Self] {
        let name = ReleaseCatalog.normalizedName(artist.name)
        let taggedID = artist.musicBrainzId.flatMap(UUID.init(uuidString:))
        let catalogIDs = Set(home.flatMap { release in
            (release.catalog?.credits ?? []).compactMap { credit in
                !name.isEmpty && ReleaseCatalog.normalizedName(credit.artist.name) == name ? credit.artist.id : nil
            }
        })
        let catalogID = taggedID ?? (catalogIDs.count == 1 ? catalogIDs.first : nil)
        return home.filter { release in
            guard release.date.isRecent() else { return false }
            if let catalogID, release.catalog?.credits?.contains(where: { $0.artist.id == catalogID }) == true {
                return true
            }
            guard let album = release.album else { return false }
            return album.artistId == artist.id || album.artists?.contains { $0.id == artist.id } == true
        }
    }

    static func refreshed(_ catalog: [ArtistRelease], saved: [Self], albums: [Album]) -> [Self] {
        let owned = albums + saved.compactMap(\.album)
        let releases = catalog.map { release in
            Self(album: release.libraryAlbum(in: owned), catalog: release)
        }
        var represented = Set(releases.compactMap { $0.album?.id })
        let localOnly = owned.filter {
            $0.isAlbum && $0.releaseDate.isRecent() && represented.insert($0.id).inserted
        }.map { Self(album: $0, catalog: nil) }
        return (releases + localOnly).sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    static func merge(albums: [Album], catalog: [ArtistRelease]) -> [Self] {
        var matchedAlbums = Set<String>()
        var seenReleases = Set<UUID>()
        var items = catalog.filter { $0.isAlbum && seenReleases.insert($0.id).inserted }.map { release in
            let album = release.libraryAlbum(in: albums, matchArtist: true)
            if let album { matchedAlbums.insert(album.id) }
            return Self(album: album, catalog: release)
        }
        items += albums.filter { $0.isAlbum && !matchedAlbums.contains($0.id) }.map { Self(album: $0, catalog: nil) }
        return items.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

actor ReleaseCatalog {
    static let shared = ReleaseCatalog()

    enum Result: Sendable {
        case releases([ArtistRelease]), unmatched
    }

    private struct ArtistMatches: Decodable {
        struct Match: Decodable {
            let id: UUID
            let name: String
        }
        let count: Int
        let artists: [Match]
    }

    private struct ReleaseGroups: Decodable {
        let count: Int
        let groups: [ArtistRelease]
        enum CodingKeys: String, CodingKey { case count; case groups = "release-groups" }
    }

    private struct ResolvedName {
        let ids: Set<UUID>
        let savedAt: Date
    }

    private let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private let clock = ContinuousClock()
    private var nextRequest = ContinuousClock.now
    private var cache: [String: (result: Result, savedAt: Date)] = [:]
    private var names: [String: ResolvedName] = [:]

    nonisolated static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private func quoted(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func resolveNames(_ artistNames: [String]) async throws -> [String: Set<UUID>] {
        let missing = artistNames.filter { name in
            names[Self.normalizedName(name)].map { Date.now.timeIntervalSince($0.savedAt) >= 3600 } ?? true
        }
        if !missing.isEmpty { try await searchNames(missing) }
        return artistNames.reduce(into: [:]) { matches, name in
            let key = Self.normalizedName(name)
            matches[key] = names[key]?.ids ?? []
        }
    }

    private func searchNames(_ artistNames: [String]) async throws {
        let query = "artist:(" + artistNames.map(quoted).joined(separator: " OR ") + ")"
        let first: ArtistMatches = try await lookup("artist", query: query, limit: 100)
        if first.count > 200, artistNames.count > 1 {
            // A broad name can swamp the batch. Split it so the other names still resolve.
            let middle = artistNames.count / 2
            try await searchNames(Array(artistNames.prefix(middle)))
            try await searchNames(Array(artistNames.suffix(from: middle)))
            return
        }
        var matches = first.artists
        if first.count > matches.count, first.count <= 200 {
            let next: ArtistMatches = try await lookup("artist", query: query, limit: 100, offset: matches.count)
            matches += next.artists
        }
        let byName = Dictionary(grouping: matches) { Self.normalizedName($0.name) }
        for name in artistNames {
            let name = Self.normalizedName(name)
            let exact = Set((byName[name] ?? []).map(\.id))
            names[name] = ResolvedName(ids: matches.count >= first.count ? exact : [], savedAt: .now)
        }
    }

    func recentReleases(for artists: [Artist], on server: Server, ownedAlbums: [Album]) async throws -> [ArtistRelease] {
        let tagged = Set(artists.compactMap { $0.musicBrainzId.flatMap(UUID.init(uuidString:)) })
        let untagged = artists.filter { $0.musicBrainzId.flatMap(UUID.init(uuidString:)) == nil }
        let byName = Dictionary(grouping: untagged) { Self.normalizedName($0.name) }
        let fields = tagged.map { "arid:" + $0.uuidString.lowercased() }.sorted()
            + byName.values.compactMap { $0.first?.name }.sorted().map { "artistname:" + quoted($0) }
        guard !fields.isEmpty else { return [] }

        let groups = try await recentAlbums(matching: "(" + fields.joined(separator: " OR ") + ")")
        let creditedNames = Set(groups.flatMap { ($0.credits ?? []).map { Self.normalizedName($0.artist.name) } })
        let candidates = untagged.filter { creditedNames.contains(Self.normalizedName($0.name)) }
        let verified = try await verifiedArtists(candidates, on: server, ownedAlbums: ownedAlbums)
        let ids = tagged.union(verified)
        return groups.filter { $0.credits?.contains { ids.contains($0.artist.id) } == true }
    }

    private func verifiedArtists(_ artists: [Artist], on server: Server, ownedAlbums: [Album]) async throws -> Set<UUID> {
        var identifiers = Set<UUID>()
        let byName = Dictionary(grouping: artists) { Self.normalizedName($0.name) }
        let candidates = try await resolveNames(byName.values.compactMap { $0.first?.name }.sorted())
        let owned = Dictionary(grouping: ownedAlbums) { Self.normalizedName($0.artist ?? "") }
        var unresolved: [(artist: Artist, name: String, ids: Set<UUID>)] = []
        for (name, matches) in candidates.sorted(by: { $0.key < $1.key }) {
            if matches.count == 1 {
                identifiers.formUnion(matches)
            } else if matches.count > 1, let artist = byName[name]?.first {
                unresolved.append((artist, name, matches))
            }
        }

        var ambiguous: [(ids: Set<UUID>, albums: [Album])] = []
        for offset in stride(from: 0, to: unresolved.count, by: 4) {
            try Task.checkCancellation()
            let group = unresolved[offset..<min(offset + 4, unresolved.count)]
            let details = await withTaskGroup(of: (String, Reply.ArtistDetail?).self) { tasks in
                for (artist, name, _) in group {
                    tasks.addTask {
                        let detail = try? await server.request("getArtist", ["id": artist.id], timeout: 4).artist
                        return (name, detail)
                    }
                }
                var details: [String: Reply.ArtistDetail] = [:]
                for await (name, detail) in tasks { details[name] = detail }
                return details
            }
            for (_, name, matches) in group {
                let detail = details[name]
                if let tagged = detail?.musicBrainzId.flatMap(UUID.init(uuidString:)), matches.contains(tagged) {
                    identifiers.insert(tagged)
                } else {
                    let libraryAlbums = (owned[name] ?? []) + (detail?.album ?? [])
                    var seen = Set<String>()
                    let samples = libraryAlbums.filter { seen.insert(Self.normalizedName($0.name)).inserted }
                    if !samples.isEmpty { ambiguous.append((matches, Array(samples.prefix(3)))) }
                }
            }
        }
        for offset in stride(from: 0, to: ambiguous.count, by: 4) {
            let artists = ambiguous[offset..<min(offset + 4, ambiguous.count)]
            let query = artists.map { artist in
                let titles = artist.albums.map { "releasegroup:" + quoted($0.name) }.joined(separator: " OR ")
                return "(" + artistFilter(artist.ids) + " AND (" + titles + "))"
            }.joined(separator: " OR ")
            let response = try await releaseGroups(query)
            for (ids, albums) in artists {
                var evidence: [UUID: Set<String>] = [:]
                for release in response where release.libraryAlbum(in: albums) != nil {
                    let credited = Set((release.credits ?? []).map { $0.artist.id }).intersection(ids)
                    if credited.count == 1, let id = credited.first {
                        evidence[id, default: []].insert(Self.normalizedName(release.title))
                    }
                }
                let ranked = evidence.sorted { $0.value.count > $1.value.count }
                if let match = ranked.first, ranked.count == 1 || match.value.count > ranked[1].value.count {
                    identifiers.insert(match.key)
                }
            }
        }
        return identifiers
    }

    func recentReleases(artist name: String, id: String?) async throws -> Result {
        let knownID = id.flatMap(UUID.init(uuidString:))
        let cacheKey = knownID?.uuidString ?? name
        if let entry = cache[cacheKey], Date.now.timeIntervalSince(entry.savedAt) < 3600 { return entry.result }
        let artistID: UUID?
        if let knownID { artistID = knownID }
        else {
            let matches = try await resolveNames([name])[Self.normalizedName(name)] ?? []
            artistID = matches.count == 1 ? matches.first : nil
        }

        let result: Result
        if let artistID { result = .releases(try await recentReleases(by: [artistID])) }
        else { result = .unmatched }
        cache[cacheKey] = (result, .now)
        return result
    }

    private func artistFilter(_ ids: Set<UUID>) -> String {
        "(" + ids.map { "arid:" + $0.uuidString.lowercased() }.sorted().joined(separator: " OR ") + ")"
    }

    private func recentReleases(by ids: Set<UUID>) async throws -> [ArtistRelease] {
        guard !ids.isEmpty else { return [] }
        return try await recentAlbums(matching: artistFilter(ids)).filter {
            $0.credits?.contains { ids.contains($0.artist.id) } == true
        }
    }

    private func recentAlbums(matching filter: String) async throws -> [ArtistRelease] {
        let now = Date.now
        let cutoff = Calendar.current.date(byAdding: .year, value: -1, to: now) ?? now
        let iso = Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash)
        let query = "\(filter) AND firstreleasedate:[\(cutoff.formatted(iso)) TO \(now.formatted(iso))] AND status:official AND primarytype:album"
        let groups = try await releaseGroups(query)
        return groups.filter { $0.isAlbum && $0.date.isRecent(asOf: now) }
            .sorted { $0.date == $1.date ? $0.title < $1.title : $0.date > $1.date }
    }

    private func releaseGroups(_ query: String) async throws -> [ArtistRelease] {
        var groups: [ArtistRelease] = []
        var offset = 0
        while true {
            let response: ReleaseGroups = try await lookup("release-group", query: query, limit: 100, offset: offset)
            groups += response.groups
            offset += response.groups.count
            guard offset < response.count, !response.groups.isEmpty else { return groups }
        }
    }

    private func lookup<T: Decodable>(_ entity: String, query: String, limit: Int, offset: Int = 0) async throws -> T {
        try await request(path: "/ws/2/\(entity)", items: [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset))
        ])
    }

    private func request<T: Decodable>(path: String, items: [URLQueryItem]) async throws -> T {
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = "musicbrainz.org"
        endpoint.path = path
        endpoint.queryItems = items + [URLQueryItem(name: "fmt", value: "json")]
        endpoint.percentEncodedQuery = endpoint.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = endpoint.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 9)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.10"
        request.setValue("SoundShelf/\(version)", forHTTPHeaderField: "User-Agent")
        let retryDelays = [2, 5, 10]
        for attempt in 0...retryDelays.count {
            while clock.now < nextRequest { try await clock.sleep(until: nextRequest) }
            try Task.checkCancellation()
            nextRequest = clock.now.advanced(by: .milliseconds(1100))
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 200 { return try JSONDecoder().decode(T.self, from: data) }
                if [429, 503].contains(http.statusCode), retryDelays.indices.contains(attempt) {
                    let advisedDelay = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0
                    let delay = min(30, max(retryDelays[attempt], advisedDelay))
                    let retryAt = clock.now.advanced(by: .seconds(delay))
                    if http.statusCode == 429 || advisedDelay > 0 { nextRequest = max(nextRequest, retryAt) }
                    try await clock.sleep(until: retryAt)
                    continue
                }
            }
            break
        }
        throw URLError(.badServerResponse)
    }
}
