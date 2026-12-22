import Foundation

struct ReleaseDate: Decodable, Comparable, Hashable, Sendable {
    private enum Value: Hashable, Sendable {
        case unknown
        case year(Int)
        case yearMonth(Int, Int)
        case day(Int, Int, Int)
    }

    private let value: Value

    var year: Int? {
        switch value {
        case .unknown: nil
        case .year(let y), .yearMonth(let y, _), .day(let y, _, _): y
        }
    }

    var month: Int? {
        switch value {
        case .unknown, .year: nil
        case .yearMonth(_, let m), .day(_, let m, _): m
        }
    }

    var day: Int? {
        switch value {
        case .unknown, .year, .yearMonth: nil
        case .day(_, _, let d): d
        }
    }

    init(year: Int?, month: Int? = nil, day: Int? = nil) {
        guard let year, (1...9999).contains(year) else {
            value = .unknown
            return
        }
        switch (month, day) {
        case (nil, nil):
            value = .year(year)
        case let (m?, nil) where (1...12).contains(m):
            value = .yearMonth(year, m)
        case let (m?, d?) where (1...12).contains(m) && (1...Self.daysInMonth(m, year: year)).contains(d):
            value = .day(year, m, d)
        default:
            value = .unknown
        }
    }

    init(_ isoDate: String) {
        let parts = isoDate.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
            self.init(year: nil)
            return
        }
        let values = parts.compactMap { Int($0) }
        guard values.count == parts.count else {
            self.init(year: nil)
            return
        }
        self.init(year: values[0], month: values.count > 1 ? values[1] : nil,
                  day: values.count > 2 ? values[2] : nil)
    }

    enum CodingKeys: String, CodingKey { case year, month, day }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let year = try container.decodeIfPresent(Int.self, forKey: .year)
        let month = try container.decodeIfPresent(Int.self, forKey: .month)
        let day = try container.decodeIfPresent(Int.self, forKey: .day)
        self.init(year: year, month: month, day: day)
    }

    private static let calendar = Calendar(identifier: .gregorian)

    private static func daysInMonth(_ month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return leap ? 29 : 28
        default: return 0
        }
    }

    var isValid: Bool {
        if case .unknown = value { return false }
        return true
    }

    var isoString: String? {
        switch value {
        case .unknown: nil
        case .year(let y): String(format: "%04d", y)
        case .yearMonth(let y, let m): String(format: "%04d-%02d", y, m)
        case .day(let y, let m, let d): String(format: "%04d-%02d-%02d", y, m, d)
        }
    }

    private var date: Date? {
        switch value {
        case .unknown: nil
        case .year(let y): Self.calendar.date(from: DateComponents(year: y, month: 1, day: 1))
        case .yearMonth(let y, let m): Self.calendar.date(from: DateComponents(year: y, month: m, day: 1))
        case .day(let y, let m, let d): Self.calendar.date(from: DateComponents(year: y, month: m, day: d))
        }
    }

    var label: String? {
        guard let date else { return nil }
        switch value {
        case .unknown: return nil
        case .year(let y): return String(y)
        case .yearMonth: return date.formatted(.dateTime.month(.wide).year())
        case .day: return date.formatted(date: .abbreviated, time: .omitted)
        }
    }

    func isRecent(asOf now: Date = .now) -> Bool {
        guard let date, let cutoff = Self.calendar.date(byAdding: .year, value: -1, to: now) else { return false }
        return date >= Self.calendar.startOfDay(for: cutoff) && date <= now
    }

    private var sortKey: (Int, Int, Int, Int, Int, Int) {
        switch value {
        case .unknown: (0, 0, 0, 0, 0, 0)
        case .year(let y): (1, y, 1, 1, 0, 0)
        case .yearMonth(let y, let m): (1, y, m, 1, m, 0)
        case .day(let y, let m, let d): (1, y, m, d, m, d)
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.sortKey < rhs.sortKey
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

    struct AlbumIndex {
        struct Entry {
            let album: Album
            let artistNames: Set<String>
            let artistMBIDs: Set<UUID>
        }
        let byMBID: [UUID: Album]
        let byTitleYear: [String: [Entry]]

        init(_ albums: [Album]) {
            var mbid: [UUID: Album] = [:]
            var titleYear: [String: [Entry]] = [:]
            for album in albums {
                if let id = album.musicBrainzId.flatMap(UUID.init(uuidString:)), mbid[id] == nil {
                    mbid[id] = album
                }
                let rawNames = [album.artist].compactMap { $0 } + (album.artists ?? []).map(\.name)
                let artistNames = Set(rawNames.flatMap { name -> [String] in
                    let norm = ReleaseCatalog.normalizedName(name)
                    let folded = ReleaseCatalog.normalizedTitle(name)
                    return [norm, folded].filter { !$0.isEmpty }
                })
                let artistMBIDs = Set((album.artists ?? []).compactMap {
                    $0.musicBrainzId.flatMap(UUID.init(uuidString:))
                })
                let entry = Entry(album: album, artistNames: artistNames, artistMBIDs: artistMBIDs)
                let key = Self.key(title: album.name, year: album.releaseDate.year)
                titleYear[key, default: []].append(entry)
            }
            byMBID = mbid
            byTitleYear = titleYear
        }

        static func key(title: String, year: Int?) -> String {
            ReleaseCatalog.normalizedTitle(title) + "|" + (year.map(String.init) ?? "")
        }
    }

    func libraryAlbum(in index: AlbumIndex, matchArtist: Bool = false, allowNearbyYear: Bool = false) -> Album? {
        if let tagged = index.byMBID[id] { return tagged }
        for edition in releases ?? [] {
            if let tagged = index.byMBID[edition.id] { return tagged }
        }
        let creditNames: Set<String>
        let creditArtistIDs: Set<UUID>
        if matchArtist {
            let rawNames = [artistName].compactMap { $0 }
                + (credits ?? []).flatMap { [$0.artist.name, $0.name].compactMap { $0 } }
            creditNames = Set(rawNames.flatMap { name -> [String] in
                let norm = ReleaseCatalog.normalizedName(name)
                let folded = ReleaseCatalog.normalizedTitle(name)
                return [norm, folded].filter { !$0.isEmpty }
            })
            creditArtistIDs = Set((credits ?? []).map { $0.artist.id })
        } else {
            creditNames = []
            creditArtistIDs = []
        }
        func match(in bucket: [AlbumIndex.Entry]?, requireImpreciseDate: Bool = false) -> Album? {
            bucket?.first { entry in
                guard !entry.album.hasReleaseType || entry.album.isAlbum == isAlbum else { return false }
                if requireImpreciseDate, entry.album.releaseDate.month != nil { return false }
                guard matchArtist else { return true }
                return !entry.artistMBIDs.isDisjoint(with: creditArtistIDs)
                    || !entry.artistNames.isDisjoint(with: creditNames)
            }?.album
        }
        if let exact = match(in: index.byTitleYear[AlbumIndex.key(title: title, year: date.year)]) {
            return exact
        }
        if allowNearbyYear, let year = date.year, let month = date.month {
            let adjacentYear: Int? = switch month {
            case 1: year - 1
            case 12: year + 1
            default: nil
            }
            if let adjacentYear,
               let nearby = match(in: index.byTitleYear[AlbumIndex.key(title: title, year: adjacentYear)],
                                  requireImpreciseDate: true) {
                return nearby
            }
        }
        return nil
    }

    func libraryAlbum(in albums: [Album], matchArtist: Bool = false, allowNearbyYear: Bool = false) -> Album? {
        libraryAlbum(in: AlbumIndex(albums), matchArtist: matchArtist, allowNearbyYear: allowNearbyYear)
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

    static func refreshed(_ catalog: [ArtistRelease], saved: [Self], albums: [Album],
                          additionalLibraryAlbums: [Album] = [], asOf now: Date = .now) -> [Self] {
        let owned = albums + saved.compactMap(\.album)
        let ownedIndex = ArtistRelease.AlbumIndex(owned)
        let additionalIndex = additionalLibraryAlbums.isEmpty ? nil : ArtistRelease.AlbumIndex(additionalLibraryAlbums)
        let releases = catalog.map { release in
            let album = release.libraryAlbum(in: ownedIndex, allowNearbyYear: true)
                ?? additionalIndex.flatMap { release.libraryAlbum(in: $0, matchArtist: true, allowNearbyYear: true) }
            return Self(album: album, catalog: release)
        }
        var represented = Set(releases.compactMap { $0.album?.id })
        let localOnly = owned.filter {
            $0.isAlbum && $0.releaseDate.isRecent(asOf: now) && represented.insert($0.id).inserted
        }.map { Self(album: $0, catalog: nil) }
        return (releases + localOnly)
            .map { ($0, $0.date, $0.title) }
            .sorted {
                if $0.1 != $1.1 { return $0.1 > $1.1 }
                return $0.2.localizedStandardCompare($1.2) == .orderedAscending
            }
            .map(\.0)
    }

    static func merge(albums: [Album], catalog: [ArtistRelease], asOf now: Date = .now) -> [Self] {
        let index = ArtistRelease.AlbumIndex(albums)
        var matchedAlbums = Set<String>()
        var seenReleases = Set<UUID>()
        var items = catalog.filter { $0.isAlbum && seenReleases.insert($0.id).inserted }.map { release in
            let album = release.libraryAlbum(in: index, matchArtist: true, allowNearbyYear: true)
            if let album { matchedAlbums.insert(album.id) }
            return Self(album: album, catalog: release)
        }
        items += albums.filter {
            $0.isAlbum && $0.releaseDate.isRecent(asOf: now) && !matchedAlbums.contains($0.id)
        }.map { Self(album: $0, catalog: nil) }
        return items
            .map { ($0, $0.date, $0.title, $0.id) }
            .sorted {
                if $0.1 != $1.1 { return $0.1 > $1.1 }
                let order = $0.2.localizedStandardCompare($1.2)
                return order == .orderedSame ? $0.3 < $1.3 : order == .orderedAscending
            }
            .map(\.0)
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
    private let decoder = JSONDecoder()
    private let clock = ContinuousClock()
    private var nextRequest = ContinuousClock.now
    private var cache: [String: (result: Result, savedAt: Date)] = [:]
    private var names: [String: ResolvedName] = [:]
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    nonisolated static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: posixLocale)
    }

    nonisolated static func normalizedTitle(_ title: String) -> String {
        let folded = title.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: posixLocale)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
        return folded.isEmpty ? normalizedName(title) : folded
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
                if let match = Self.disambiguateArtistID(candidates: ids, albums: albums, response: response) {
                    identifiers.insert(match)
                }
            }
        }
        return identifiers
    }

    nonisolated static func disambiguateArtistID(candidates ids: Set<UUID>, albums: [Album],
                                                 response: [ArtistRelease]) -> UUID? {
        let index = ArtistRelease.AlbumIndex(albums)
        var evidence: [UUID: Set<String>] = [:]
        for release in response where release.libraryAlbum(in: index) != nil {
            let credited = Set((release.credits ?? []).map { $0.artist.id }).intersection(ids)
            if credited.count == 1, let id = credited.first {
                evidence[id, default: []].insert(Self.normalizedName(release.title))
            }
        }
        let ranked = evidence.sorted { $0.value.count > $1.value.count }
        if let match = ranked.first, ranked.count == 1 || match.value.count > ranked[1].value.count {
            return match.key
        }
        return nil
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
        return groups
            .compactMap { release -> (ArtistRelease, ReleaseDate)? in
                let d = release.date
                return release.isAlbum && d.isRecent(asOf: now) ? (release, d) : nil
            }
            .sorted { $0.1 == $1.1 ? $0.0.title < $1.0.title : $0.1 > $1.1 }
            .map(\.0)
    }

    private func releaseGroups(_ query: String) async throws -> [ArtistRelease] {
        var groups: [ArtistRelease] = []
        var offset = 0
        let maxGroups = 2_000
        while groups.count < maxGroups {
            let response: ReleaseGroups = try await lookup("release-group", query: query, limit: 100, offset: offset)
            groups += response.groups
            offset += response.groups.count
            guard offset < response.count, !response.groups.isEmpty else { return groups }
        }
        return groups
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
        request.setValue("Teacup/\(version)", forHTTPHeaderField: "User-Agent")
        let retryDelays = [2, 5, 10]
        for attempt in 0...retryDelays.count {
            while clock.now < nextRequest { try await clock.sleep(until: nextRequest) }
            try Task.checkCancellation()
            nextRequest = clock.now.advanced(by: .milliseconds(1100))
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 200 { return try decoder.decode(T.self, from: data) }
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
