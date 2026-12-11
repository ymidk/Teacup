import AppKit
import AVFoundation
import AVKit
import CoreAudio
import CryptoKit
import Darwin
import ImageIO
import OSLog
import Security
import SwiftUI
import UniformTypeIdentifiers

struct Track: Codable, Identifiable, Sendable {
    struct Genre: Codable, Sendable { let name: String }
    struct ReplayGain: Codable, Sendable {
        let trackGain: Double?
        let trackPeak: Double?

        var multiplier: Double {
            guard let trackGain, trackGain.isFinite else { return 1 }
            let requested = pow(10, min(30, max(-30, trackGain)) / 20)
            guard let trackPeak, trackPeak.isFinite, trackPeak > 0 else { return requested }
            return min(requested, 1 / trackPeak)
        }
    }
    let id: String
    let title: String
    var artist: String? = nil
    var album: String? = nil
    var albumId: String? = nil
    var duration: Double? = nil
    var coverArt: String? = nil
    var contentType: String? = nil
    var suffix: String? = nil
    var artistId: String? = nil
    var genre: String? = nil
    var genres: [Genre]? = nil
    var bpm: Double? = nil
    var isVideo: Bool? = nil
    var starred: String? = nil
    var userRating: Int? = nil
    var playCount: Int? = nil
    var artists: [Artist]? = nil
    var isDir: Bool? = nil
    var bitRate: Int? = nil
    var bitDepth: Int? = nil
    var samplingRate: Int? = nil
    var channelCount: Int? = nil
    var replayGain: ReplayGain? = nil
    var track: Int? = nil

    var localURL: URL? {
        guard id.hasPrefix("file:") else { return nil }
        return URL(string: id)
    }
}

struct AudioStreamDetails {
    let format: String?
    let kilobitsPerSecond: Int?

    var text: String? {
        let parts = [format, kilobitsPerSecond.map { "\($0) kbps" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func kbps(_ bitsPerSecond: Double) -> Int? {
        guard bitsPerSecond.isFinite, (500...1_000_000_000).contains(bitsPerSecond) else { return nil }
        return Int((bitsPerSecond / 1000).rounded())
    }

    static func codec(_ value: FourCharCode) -> String? {
        switch value {
        case kAudioFormatFLAC: return "FLAC"
        case kAudioFormatAppleLossless: return "ALAC"
        case kAudioFormatMPEGLayer3: return "MP3"
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: return "AAC"
        case kAudioFormatOpus: return "Opus"
        case kAudioFormatLinearPCM: return "PCM"
        default: return nil
        }
    }
}

struct Album: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let artist: String?
    let artistId: String?
    let artists: [Artist]?
    let coverArt: String?
    let genre: String?
    let year: Int?
    let originalReleaseDate: ReleaseDate?
    let musicBrainzId: String?
    private let releaseTypes: [String]?
    private let releaseDateTag: ReleaseDate?

    init?(stubFrom track: Track) {
        guard let albumID = track.albumId, let albumName = track.album else { return nil }
        id = albumID
        name = albumName
        artist = track.artist
        artistId = track.artistId
        artists = track.artists
        coverArt = track.coverArt
        genre = track.genre
        year = nil
        originalReleaseDate = nil
        musicBrainzId = nil
        releaseTypes = nil
        releaseDateTag = nil
    }

    enum CodingKeys: String, CodingKey {
        case id, name, artist, artistId, artists, coverArt, genre, year, originalReleaseDate, musicBrainzId, releaseTypes
        case releaseDateTag = "releaseDate"
    }

    var hasReleaseType: Bool { releaseTypes?.isEmpty == false }
    var isAlbum: Bool { releaseTypes?.contains { $0.localizedCaseInsensitiveCompare("album") == .orderedSame } == true }

    enum ArtistSection: String, CaseIterable, Identifiable {
        case album = "Albums", ep = "EPs", single = "Singles", featured = "Featured On"
        var id: Self { self }
    }

    func section(for artist: Artist) -> ArtistSection {
        if let credits = artists, !credits.isEmpty {
            if !credits.contains(where: { $0.id == artist.id }) { return .featured }
        } else if let artistId, !artistId.isEmpty, artistId != artist.id {
            return .featured
        } else if artistId == nil, let credited = self.artist,
                  ReleaseCatalog.normalizedName(credited) != ReleaseCatalog.normalizedName(artist.name) {
            return .featured
        }
        if releaseTypes?.contains(where: { $0.caseInsensitiveCompare("EP") == .orderedSame }) == true { return .ep }
        if releaseTypes?.contains(where: { $0.caseInsensitiveCompare("single") == .orderedSame }) == true { return .single }
        return .album
    }

    var releaseDate: ReleaseDate {
        if let original = originalReleaseDate, original.isValid {
            if original.day == nil, let tagged = releaseDateTag, tagged.isValid, tagged.year == original.year,
               original.month == nil || tagged.month == original.month, tagged > original {
                return tagged
            }
            return original
        }
        if let released = releaseDateTag, released.isValid { return released }
        return ReleaseDate(year: year)
    }
}

struct Artist: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let coverArt: String?
    let albumCount: Int?
    let musicBrainzId: String?
}

struct MusicPlaylist: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let songCount: Int?
    let owner: String?
}

struct LibraryGenre: Decodable, Identifiable, Hashable, Sendable {
    let value: String
    let songCount: Int?
    var id: String { value }
}

struct Reply: Decodable, Sendable {
    struct Directory: Decodable, Sendable { let child: [Track]? }
    struct Playlists: Decodable, Sendable { let playlist: [MusicPlaylist]? }
    struct PlaylistDetail: Decodable, Sendable { let entry: [Track]? }
    struct Genres: Decodable, Sendable { let genre: [LibraryGenre]? }
    struct ArtistIndex: Decodable, Sendable {
        struct Group: Decodable, Sendable { let artist: [Artist] }
        let index: [Group]?
    }
    struct ArtistDetail: Decodable, Sendable {
        let album: [Album]?
        let musicBrainzId: String?
        let name: String?
        let coverArt: String?
        let albumCount: Int?
    }
    struct ArtistInfo: Decodable, Sendable {
        let musicBrainzId: String?
        let similarArtist: [Artist]?
    }
    struct AlbumList: Decodable, Sendable { let album: [Album]? }
    struct AlbumDetail: Decodable, Sendable {
        let record: Album?
        let song: [Track]?

        private enum CodingKeys: String, CodingKey { case song }

        init(from decoder: Decoder) throws {
            record = try? Album(from: decoder)
            song = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent([Track].self, forKey: .song)
        }
    }
    struct Search: Decodable, Sendable {
        let song: [Track]?
        let album: [Album]?
        let artist: [Artist]?
    }
    struct SongList: Decodable, Sendable { let song: [Track]? }
    struct SonicMatch: Decodable, Sendable { let entry: Track }
    struct ServerError: Decodable, Sendable { let code: Int }
    let status: String
    let type: String?
    let error: ServerError?
    let albumList2: AlbumList?
    let artists: ArtistIndex?
    let artist: ArtistDetail?
    let artistInfo2: ArtistInfo?
    let album: AlbumDetail?
    let song: Track?
    let searchResult3: Search?
    let sonicMatch: [SonicMatch]?
    let similarSongs2: SongList?
    let topSongs: SongList?
    let randomSongs: SongList?
    let playlists: Playlists?
    let playlist: PlaylistDetail?
    let starred2: SongList?
    let genres: Genres?
    let songsByGenre: SongList?
    let indexes: ArtistIndex?
    let directory: Directory?
}

struct Envelope: Decodable {
    let response: Reply
    enum CodingKeys: String, CodingKey { case response = "subsonic-response" }
}

struct MusicError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct ServerTransportError: LocalizedError {
    let code: URLError.Code

    var canRetry: Bool {
        switch code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .timedOut:
            true
        default:
            false
        }
    }

    var errorDescription: String? {
        "Couldn’t reach the server. Check that it is running and that SoundShelf has Local Network access."
    }
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private final class DecodedImageBox: @unchecked Sendable {
    let cgImage: CGImage
    init(_ cgImage: CGImage) { self.cgImage = cgImage }
}

private actor CoverCache {
    static let shared = CoverCache()
    private let images = NSCache<NSString, NSData>()
    private let decoded = NSCache<NSString, DecodedImageBox>()
    private var pending: [String: Task<Data?, Never>] = [:]
    private var misses: [String: ContinuousClock.Instant] = [:]

    init() {
        images.totalCostLimit = 48 * 1024 * 1024
        decoded.totalCostLimit = 64 * 1024 * 1024
    }

    func data(for key: String, load: @escaping @Sendable () async -> Data?) async -> Data? {
        if let cached = images.object(forKey: key as NSString) { return cached as Data }
        if let missedAt = misses[key], missedAt.duration(to: .now) < .seconds(60) { return nil }
        if let request = pending[key] { return await request.value }
        let request = Task { await load() }
        pending[key] = request
        let result = await request.value
        pending[key] = nil
        if let result {
            misses[key] = nil
            images.setObject(result as NSData, forKey: key as NSString, cost: result.count)
        } else {
            if misses.count >= 512 { misses.removeAll(keepingCapacity: true) }
            misses[key] = .now
        }
        return result
    }

    func cgImage(for key: String, maxPixels: Int, load: @escaping @Sendable () async -> Data?) async -> CGImage? {
        let decodedKey = "\(key)#\(maxPixels)" as NSString
        if let cached = decoded.object(forKey: decodedKey) { return cached.cgImage }
        guard let bytes = await data(for: key, load: load) else { return nil }
        let cgImage: CGImage? = await Task.detached(priority: .userInitiated) {
            Self.decodeThumbnail(bytes, maxPixels: maxPixels)
        }.value
        guard let cgImage else { return nil }
        let cost = cgImage.width * cgImage.height * 4
        decoded.setObject(DecodedImageBox(cgImage), forKey: decodedKey, cost: cost)
        return cgImage
    }

    nonisolated private static func decodeThumbnail(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixels),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private actor AlbumDetailCache {
    static let shared = AlbumDetailCache()
    private var saved: [String: (value: Reply.AlbumDetail, time: ContinuousClock.Instant)] = [:]
    private var pending: [String: Task<Reply.AlbumDetail?, Error>] = [:]

    func detail(on server: Server, id: String) async throws -> Reply.AlbumDetail? {
        let key = server.historyKey + "|" + id
        if let entry = saved[key], entry.time.duration(to: .now) < .seconds(90) { return entry.value }
        if let task = pending[key] { return try await task.value }
        let task = Task { try await server.request("getAlbum", ["id": id], timeout: 5).album }
        pending[key] = task
        defer { pending[key] = nil }
        let detail = try await task.value
        if let detail {
            if saved.count >= 24, let oldest = saved.min(by: { $0.value.time < $1.value.time })?.key {
                saved[oldest] = nil
            }
            saved[key] = (detail, .now)
        }
        return detail
    }
}

struct Server: Codable, Sendable {
    private static let session = URLSession(
        configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil
    )
    private static let coverSession = URLSession(
        configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil
    )
    let root: URL
    let username: String
    let password: String
    let historyKey: String
    private let endpointValid: Bool

    enum CodingKeys: String, CodingKey { case root, username, password }

    private static func computeHistoryKey(root: URL, username: String) -> String {
        let digest = SHA256.hash(data: Data((root.absoluteString + "\n" + username).utf8))
        return "server-history-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        root = try container.decode(URL.self, forKey: .root)
        username = try container.decode(String.self, forKey: .username)
        password = try container.decode(String.self, forKey: .password)
        historyKey = Self.computeHistoryKey(root: root, username: username)
        endpointValid = Self.validEndpoint(root)
    }

    init(address: String, username: String, password: String, allowLocalHTTP: Bool = false) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = address.contains("://") ? address : "https://" + address
        guard let parts = URLComponents(string: withScheme), let root = parts.url,
              Self.validEndpoint(root) else {
            throw MusicError(message: "Enter an HTTPS server URL or an HTTP URL with a private network IP address.")
        }
        if root.scheme?.lowercased() == "http", !allowLocalHTTP {
            throw MusicError(message: "Enable unencrypted HTTP for this local server to continue.")
        }
        guard !username.isEmpty, !password.isEmpty else {
            throw MusicError(message: "Enter your server username and password.")
        }
        self.root = root
        self.username = username
        self.password = password
        self.historyKey = Self.computeHistoryKey(root: root, username: username)
        self.endpointValid = true
    }

    private static func validEndpoint(_ root: URL) -> Bool {
        guard let parts = URLComponents(url: root, resolvingAgainstBaseURL: false),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return false }
        if parts.scheme?.lowercased() == "https" { return true }
        guard parts.scheme?.lowercased() == "http" else { return false }
        if ["localhost", "[::1]", "::1"].contains(host) { return true }
        // Require numeric private IPv4 addresses to avoid trusting DNS for plaintext credentials.
        var ip = in_addr()
        guard inet_pton(AF_INET, host, &ip) == 1 else { return false }
        let bytes = UInt32(bigEndian: ip.s_addr)
        let first = bytes >> 24
        let second = (bytes >> 16) & 255
        return first == 10 || first == 127 || (first == 172 && (16...31).contains(second))
            || (first == 192 && second == 168) || (first == 169 && second == 254)
    }

    func url(_ endpoint: String, _ parameters: [String: String] = [:]) -> URL? {
        guard endpointValid else { return nil }
        let salt = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let token = Insecure.MD5.hash(data: Data((password + salt).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let path = root.appendingPathComponent("rest").appendingPathComponent(endpoint + ".view")
        guard var parts = URLComponents(url: path, resolvingAgainstBaseURL: false) else { return nil }
        let auth = ["u": username, "t": token, "s": salt, "v": "1.16.1", "c": "SoundShelf", "f": "json"]
        parts.queryItems = auth.merging(parameters) { original, _ in original }
            .sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }

    func pingForReconnect() async throws -> Reply {
        let delays: [Duration] = [.milliseconds(700), .seconds(2), .seconds(4)]
        for delay in delays {
            do {
                return try await request("ping", timeout: 4)
            } catch let error as ServerTransportError where error.canRetry {
                try await Task.sleep(for: delay)
            }
        }
        return try await request("ping", timeout: 4)
    }

    func request(_ endpoint: String, _ parameters: [String: String] = [:],
                 timeout: TimeInterval = 15, form: [URLQueryItem]? = nil) async throws -> Reply {
        guard let url = url(endpoint, parameters) else { throw MusicError(message: "Invalid server URL.") }
        var request = URLRequest(url: url)
        if let form, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            parts.queryItems = (parts.queryItems ?? []) + form
            let body = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            parts.query = nil
            request.url = parts.url
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = body.map { Data($0.utf8) }
        }
        request.timeoutInterval = timeout
        let result: (Data, URLResponse)
        do {
            result = try await Self.session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw ServerTransportError(code: error.code)
        }
        guard let response = result.1 as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw MusicError(message: "The server did not accept the request. Check the address, including any server subpath.")
        }
        guard let reply = try? JSONDecoder().decode(Envelope.self, from: result.0).response else {
            throw MusicError(message: "That address did not return an OpenSubsonic response.")
        }
        guard reply.status == "ok" else {
            throw MusicError(message: "The server rejected the request (code \(reply.error?.code ?? 0)).")
        }
        return reply
    }

    func newLibraryReleases() async throws -> [Album] {
        let now = Date.now
        let year = Calendar(identifier: .gregorian).component(.year, from: now)
        let pageSize = 500
        var offset = 0
        var albums: [Album] = []
        var seen = Set<String>()
        while true {
            let reply = try await request("getAlbumList2", [
                "type": "byYear", "fromYear": String(year), "toYear": String(year - 1),
                "size": String(pageSize), "offset": String(offset)
            ])
            let rows = reply.albumList2?.album ?? []
            let unique = rows.filter { seen.insert($0.id).inserted }
            albums.append(contentsOf: unique.filter { $0.releaseDate.isRecent(asOf: now) })
            guard rows.count == pageSize, !unique.isEmpty else { break }
            offset += rows.count
        }
        return albums.sorted {
            $0.releaseDate == $1.releaseDate
                ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                : $0.releaseDate > $1.releaseDate
        }
    }

    func savePlaylist(_ name: String, tracks: [Track]) async throws {
        guard !tracks.isEmpty, tracks.allSatisfy({ $0.localURL == nil }) else {
            throw MusicError(message: "Server playlists can only contain songs from the connected library.")
        }
        let fields = [URLQueryItem(name: "name", value: name)] +
            tracks.map { URLQueryItem(name: "songId", value: $0.id) }
        _ = try await request("createPlaylist", form: fields)
    }

    func recentlyPlayedAlbums(from history: [Track]) async -> [Album] {
        var seenAlbums = Set<String>()
        var albums: [Album] = []
        let tracks = Array(history.prefix(48))
        for offset in stride(from: 0, to: tracks.count, by: 6) {
            if Task.isCancelled { return [] }
            let batch = tracks[offset..<min(offset + 6, tracks.count)]
            let matches = await withTaskGroup(of: (Int, String?).self, returning: [String].self) { group in
                for (index, track) in batch.enumerated() {
                    group.addTask {
                        if let albumID = track.albumId, !albumID.isEmpty { return (index, albumID) }
                        let result = try? await request("getSong", ["id": track.id], timeout: 4)
                        return (index, result?.song?.albumId)
                    }
                }
                var ordered = Array<String?>(repeating: nil, count: batch.count)
                for await (index, id) in group { ordered[index] = id }
                return ordered.compactMap { $0 }.filter { !$0.isEmpty }
            }
            let fresh = matches.filter { seenAlbums.insert($0).inserted }
            let details = await withTaskGroup(of: (Int, Album?).self, returning: [Album].self) { group in
                for (index, id) in fresh.enumerated() {
                    group.addTask {
                        let detail = try? await AlbumDetailCache.shared.detail(on: self, id: id)
                        return (index, detail?.record)
                    }
                }
                var ordered = Array<Album?>(repeating: nil, count: fresh.count)
                for await (index, album) in group { ordered[index] = album }
                return ordered.compactMap { $0 }
            }
            albums.append(contentsOf: details)
            if albums.count >= 8 { break }
        }
        return Array(albums.prefix(8))
    }

    func featuredAlbums(for artist: Artist, beside existing: [Album]) async -> [Album] {
        let result = try? await request("search3", [
            "query": artist.name, "artistCount": "0", "albumCount": "0", "songCount": "120"
        ], timeout: 6)
        var seen = Set(existing.map(\.id))
        let name = ReleaseCatalog.normalizedName(artist.name)
        let ids = (result?.searchResult3?.song ?? []).compactMap { track -> String? in
            guard let id = track.albumId,
                  (track.artistId == artist.id || track.artists?.contains { $0.id == artist.id } == true ||
                    (track.artistId == nil && track.artist.map(ReleaseCatalog.normalizedName) == name)),
                  seen.insert(id).inserted else { return nil }
            return id
        }
        return await withTaskGroup(of: Album?.self, returning: [Album].self) { group in
            for id in ids.prefix(12) {
                group.addTask { try? await AlbumDetailCache.shared.detail(on: self, id: id)?.record }
            }
            var albums: [Album] = []
            for await result in group {
                if let result, result.section(for: artist) == .featured { albums.append(result) }
            }
            return albums
        }
    }

    func catalogTracks(from albums: [Album]) async throws -> [Track] {
        var tracks: [Track] = []
        var seen = Set<String>()
        for offset in stride(from: 0, to: albums.count, by: 4) {
            let count = min(4, albums.count - offset)
            let group = try await withThrowingTaskGroup(of: (Int, [Track]).self) { group in
                for relativeIndex in 0..<count {
                    let albumID = albums[offset + relativeIndex].id
                    group.addTask {
                        let response = try await request("getAlbum", ["id": albumID])
                        guard let album = response.album else {
                            throw MusicError(message: "The server didn’t return one of the artist’s albums.")
                        }
                        return (relativeIndex, album.song ?? [])
                    }
                }
                var ordered = Array(repeating: [Track](), count: count)
                for try await (relativeIndex, songs) in group { ordered[relativeIndex] = songs }
                return ordered.flatMap { $0 }
            }
            tracks.append(contentsOf: group.filter { $0.isVideo != true && seen.insert($0.id).inserted })
        }
        return tracks
    }

    func coverData(_ id: String, size: Int?) async -> Data? {
        let key = historyKey + "|" + id + "|" + (size.map(String.init) ?? "original")
        return await CoverCache.shared.data(for: key) {
            var parameters = ["id": id]
            if let size { parameters["size"] = String(size) }
            guard let url = url("getCoverArt", parameters) else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            guard let (bytes, response) = try? await Self.coverSession.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200, bytes.count < 24_000_000,
                  CGImageSourceCreateWithData(bytes as CFData, nil) != nil else { return nil }
            return bytes
        }
    }

    func artwork(_ id: String, size: Int) async -> NSImage? {
        let key = historyKey + "|" + id + "|" + String(size)
        guard let cgImage = await CoverCache.shared.cgImage(for: key, maxPixels: size, load: {
            let parameters = ["id": id, "size": String(size)]
            guard let url = url("getCoverArt", parameters) else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            guard let (bytes, response) = try? await Self.coverSession.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200, bytes.count < 24_000_000,
                  CGImageSourceCreateWithData(bytes as CFData, nil) != nil else { return nil }
            return bytes
        }) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

enum SavedServer {
    private static func identity(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "local.soundshelf.dev") + ".server",
            kSecAttrAccount as String: account
        ]
    }

    static func read() throws -> Server? {
        try read(Server.self, account: "selected-server")
    }

    static func additional() throws -> [Server] {
        try read([Server].self, account: "other-servers") ?? []
    }

    private static func read<Value: Decodable>(_ type: Value.Type, account: String) throws -> Value? {
        var query = identity(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else {
            throw MusicError(message: "SoundShelf couldn’t read the saved server from Keychain.")
        }
        return try JSONDecoder().decode(type, from: data)
    }

    static func save(_ server: Server) throws {
        if let selected = try read(), selected.historyKey != server.historyKey {
            var others = try additional()
            others.removeAll { $0.historyKey == selected.historyKey }
            others.insert(selected, at: 0)
            try write(others, account: "other-servers")
        }
        try write(server, account: "selected-server")
    }

    private static func write<Value: Encodable>(_ value: Value, account: String) throws {
        let data = try JSONEncoder().encode(value)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(identity(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var query = identity(account)
            query[kSecValueData as String] = data
            query[kSecAttrLabel as String] = "SoundShelf Music Servers"
            try check(SecItemAdd(query as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    static func forget(_ server: Server) throws {
        let others = try additional()
        let remaining = others.filter { $0.historyKey != server.historyKey }
        if remaining.count != others.count {
            try write(remaining, account: "other-servers")
        }
        if try read()?.historyKey == server.historyKey {
            let status = SecItemDelete(identity("selected-server") as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
        }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw MusicError(message: "SoundShelf couldn’t access Keychain (\(status)).")
        }
    }
}

@MainActor private final class PlaybackPosition: ObservableObject {
    @Published var seconds = 0.0
}

@MainActor final class Library: ObservableObject {
    enum MacTransition: String, CaseIterable, Identifiable {
        case standard = "Standard", gapless = "Gapless", crossfade = "Crossfade"
        var id: Self { self }
    }

    typealias RepeatMode = PlaybackQueue.RepeatMode

    enum Page: String, CaseIterable, Identifiable {
        case home = "Home", search = "Search", artists = "Artists", albums = "Albums"
        case songs = "Songs", files = "Local Files", settings = "Settings"
        case genres = "Genres", playlists = "Playlists", favorites = "Favorites", history = "History"
        case decades = "Decades", folders = "Folders"
        var id: Self { self }
        var icon: String {
            switch self {
            case .home: "house"
            case .search: "magnifyingglass"
            case .artists: "person.2"
            case .albums: "square.stack"
            case .songs: "music.note"
            case .genres: "guitars"
            case .playlists: "music.note.list"
            case .favorites: "heart"
            case .history: "clock.arrow.circlepath"
            case .decades: "calendar"
            case .folders: "folder.fill"
            case .files: "folder"
            case .settings: "gearshape"
            }
        }
    }

    enum Route: Hashable {
        case page(Page), album(Album), artist(Artist), playlist(MusicPlaylist), genre(LibraryGenre)
        case decade(Int), directory(id: String, title: String), newReleases

        enum Key: Hashable {
            case page(Page), album(String), artist(String), playlist(String), genre(String), decade(Int), directory(String), newReleases
        }

        var key: Key {
            switch self {
            case .page(let page): .page(page)
            case .album(let album): .album(album.id)
            case .artist(let artist): .artist(artist.id)
            case .playlist(let playlist): .playlist(playlist.id)
            case .genre(let genre): .genre(genre.id)
            case .decade(let year): .decade(year)
            case .directory(let id, _): .directory(id)
            case .newReleases: .newReleases
            }
        }

        var title: String {
            switch self {
            case .page(let page): page.rawValue
            case .album(let album): album.name
            case .artist(let artist): artist.name
            case .playlist(let playlist): playlist.name
            case .genre(let genre): genre.value
            case .decade(let year): "\(year)s"
            case .directory(_, let title): title
            case .newReleases: "New Releases"
            }
        }

        var needsServer: Bool {
            switch self {
            case .page(.home), .page(.search), .page(.files), .page(.settings): false
            default: true
            }
        }
    }

    @Published private(set) var route = Route.page(.home)
    @Published private(set) var recentRoutes: [Route] = [.page(.home)]
    @Published private(set) var backStack: [Route] = []
    @Published private(set) var forwardStack: [Route] = []
    @Published private(set) var profile: Server?
    @Published private(set) var otherServers: [Server] = []
    @Published private(set) var restoring = false
    @Published private(set) var readingSavedPassword = false
    var connectionStatus: String { readingSavedPassword ? "Reading saved password…" : "Connecting…" }
    @Published private(set) var revision = 0
    @Published private(set) var playlistRevision = 0
    @Published private(set) var history: [Track] = []
    @Published private(set) var homeReleases: [HomeRelease] = []
    @Published private(set) var checkingHomeReleases = false
    @Published private(set) var homeReleasesIncomplete = false
    @Published private(set) var homeReleaseProgress: (checked: Int, total: Int)?
    private var homeReleaseScan: UUID?

    private struct ReleaseSnapshot: Codable, Sendable {
        struct Progress: Codable, Sendable {
            let remaining: Set<String>
            let matches: [ArtistRelease]
        }

        let artists: [String]
        let savedAt: Date
        let releases: [ArtistRelease]
        let progress: Progress?
    }

    typealias ReleaseLookup = @Sendable ([Artist], Server, [Album]) async throws -> [ArtistRelease]

    @Published private(set) var favoriteOverrides: [String: Bool] = [:]
    @Published private(set) var favoriteRevision = 0
    @Published private(set) var ratingOverrides: [String: Int] = [:]
    private var songMutations = Set<String>()
    @Published var files: [Track] = []
    @Published var searchText = ""
    @Published private(set) var searchFocusRequest = 0
    @Published var notice: String?
    @Published var dropoutCapture: Result<URL, Error>?
    @Published private(set) var capturingDropout = false
    private var pendingDropoutReports: Set<PlaybackDiagnostics.Trigger> = []
    var canMarkDropout: Bool { renderer != nil && current != nil && !capturingDropout }
    @Published var server: Server?
    @Published private(set) var serverName: String?
    @Published private(set) var playbackQueue = PlaybackQueue()
    var queue: [PlaybackQueue.Entry] { playbackQueue.entries }
    private var index: Int? { playbackQueue.currentIndex }
    @Published var playing = false
    // Position changes frequently during playback. Only displays of the playback clock subscribe.
    fileprivate let playbackPosition = PlaybackPosition()
    var position: Double {
        get { playbackPosition.seconds }
        set {
            guard newValue != playbackPosition.seconds else { return }
            playbackPosition.seconds = newValue
            if current != nil { savePlaybackCheckpoint(force: false) }
        }
    }
    @Published var length = 0.0
    @Published var volume = 0.8 { didSet { updateMacVolume() } }
    @Published var replayGainEnabled = UserDefaults.standard.bool(forKey: "mac-replay-gain") {
        didSet {
            UserDefaults.standard.set(replayGainEnabled, forKey: "mac-replay-gain")
            updateMacVolume()
        }
    }
    @Published var showQueue = false
    @Published var autoplayEnabled: Bool = UserDefaults.standard.object(forKey: "autoplay-enabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoplayEnabled, forKey: "autoplay-enabled")
            if autoplayEnabled {
                prepareAutoplay()
            } else {
                resetAutoplay()
            }
            prepareNextCast()
            prepareMacUpcoming()
        }
    }
    @Published var repeatMode: RepeatMode = .off {
        didSet {
            prepareAutoplay()
            prepareNextCast()
            prepareMacUpcoming()
            savePlaybackCheckpoint()
        }
    }
    @Published var macTransition = MacTransition(rawValue: UserDefaults.standard.string(forKey: "mac-transition") ?? "") ?? .gapless {
        didSet {
            UserDefaults.standard.set(macTransition.rawValue, forKey: "mac-transition")
            clearMacUpcoming()
            prepareMacUpcoming()
        }
    }
    @Published var equalizerEnabled = UserDefaults.standard.bool(forKey: "equalizer-enabled") {
        didSet {
            UserDefaults.standard.set(equalizerEnabled, forKey: "equalizer-enabled")
            applyEqualizer()
        }
    }
    @Published var equalizerGains: [Double] = {
        let gains = UserDefaults.standard.array(forKey: "equalizer-bands") as? [Double] ?? []
        return gains.count == EqualizerTap.frequencies.count ? gains : Array(repeating: 0, count: EqualizerTap.frequencies.count)
    }()
    private var equalizerRevision = 0
    @Published var crossfadeSeconds = UserDefaults.standard.object(forKey: "mac-crossfade") as? Double ?? 4 {
        didSet { UserDefaults.standard.set(crossfadeSeconds, forKey: "mac-crossfade") }
    }
    @Published private(set) var shuffleEnabled = false
    @Published private(set) var autoplayTracks: [RelatedTrack] = []
    @Published private(set) var autoplayLoading = false
    private var autoplaySeed: Track?
    private var autoplayTask: Task<Void, Never>?
    private var waitingForAutoplay = false

    private static let selectedOutputKey = "selected-dlna-output"
    private static let selectedOutputAddressKey = "selected-dlna-description"
    private var preferredOutput = UserDefaults.standard.string(forKey: Library.selectedOutputKey)
    @Published private(set) var restoringOutput = false
    @Published private(set) var renderer: DLNARenderer?
    @Published private var verifiedOutputs: [DLNARenderer] = []
    private static let knownOutputKey = "known-dlna-output-addresses"
    private var outputVerifiedAt: [String: ContinuousClock.Instant] = [:]

    var outputs: [DLNARenderer] {
        let now = ContinuousClock.now
        return verifiedOutputs.filter { device in
            outputVerifiedAt[device.rememberedID].map { $0.duration(to: now) < .seconds(8) } ?? false
        }
    }
    @Published private(set) var scanningOutputs = false
    private var lastOutputScan: ContinuousClock.Instant?
    @Published private(set) var outputError: String?
    @Published private(set) var outputBusy = false
    private var deferringPlaybackRequests = false
    private var pendingPlaybackRequest: PlaybackRequest?

    enum PlaybackRequest {
        case catalog([Track], index: Int, openQueue: Bool)
        case current(UUID, pause: Bool)
        case next(skipping: Int)
        case history(Track)
        case queued(UUID)
        case autoplay(PlaybackQueue.Entry)
    }
    @Published private(set) var preparingCast = false
    private let dlna = DLNAPlaybackSession()
    @Published private(set) var receiverVolume: Double?
    private var receiverVolumeRange: DLNAVolumeRange?
    private var confirmedReceiverVolume: Int?
    private var pendingReceiverVolume: Int?
    private var volumeMonitor: Task<Void, Never>?
    private var volumeWriter: Task<Void, Never>?
    private var player = AVQueuePlayer()
    private struct MacUpcoming {
        let entry: PlaybackQueue.Entry
        let item: AVPlayerItem
        let overlap: AVQueuePlayer?
    }
    private var macUpcoming: MacUpcoming?
    private var macCurrentItem: AVPlayerItem?
    @Published private var macStreamDetails: AudioStreamDetails?
    private var fadeBeginning: Double?
    private var fadeDuration = 0.0
    private var currentItemObserver: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var itemObserver: NSKeyValueObservation?
    @Published private var audioLevels: (request: WaveformRequest, trace: AudioLevelTrace, complete: Bool)?
    private var waveformCache: [WaveformRequest: AudioLevelTrace] = [:]
    private var waveformCacheOrder: [WaveformRequest] = []
    private let persistenceQueue = DispatchQueue(label: "local.soundshelf.persistence", qos: .utility)
    private var playbackObserver: NSKeyValueObservation?

    fileprivate struct WaveformRequest: Hashable {
        let trackID: String
        let serverID: String?
    }

    fileprivate var waveformRequest: WaveformRequest? {
        guard let current, renderer == nil ? macCurrentItem != nil : dlna.relay != nil else { return nil }
        if current.localURL != nil { return WaveformRequest(trackID: current.id, serverID: nil) }
        guard let server else { return nil }
        return WaveformRequest(trackID: current.id, serverID: server.historyKey)
    }

    fileprivate var currentAudioLevels: AudioLevelTrace? {
        guard let audioLevels, waveformRequest == audioLevels.request else { return nil }
        return audioLevels.trace
    }

    fileprivate func prepareAudioLevels(for request: WaveformRequest) async {
        guard waveformRequest == request, let track = current,
              audioLevels?.request != request || audioLevels?.complete != true else { return }
        if let cached = waveformCache[request] {
            publishAudioLevels(cached, for: request, complete: true)
            return
        }
        let publish: @Sendable (AudioLevelTrace) async -> Void = { [weak self] trace in
            await self?.publishAudioLevels(trace, for: request)
        }
        var usedBufferedOpening = false
        if let relay = dlna.relay {
            let buffered = await relay.waveform(publishPreview: publish)
            if let trace = buffered.trace {
                publishAudioLevels(trace, for: request, complete: buffered.complete)
                if buffered.complete { return }
                usedBufferedOpening = true
            }
        }
        guard !Task.isCancelled, waveformRequest == request else { return }
        let trace: AudioLevelTrace?
        if let url = track.localURL {
            trace = await AudioLevelTrace.sample(url)
        } else {
            guard let duration = track.duration, duration > 0, duration <= AudioLevelTrace.maximumDuration,
                  let url = server?.url("stream", ["id": track.id, "format": "raw"]) else { return }
            if let bitRate = track.bitRate,
               Double(bitRate) * 125 * duration > Double(AudioLevelTrace.maximumBytes) { return }
            let initial = await AudioLevelTrace.sampleStream(url, publishPreview: usedBufferedOpening ? nil : publish)
            if let initial { trace = initial }
            else {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard waveformRequest == request else { return }
                trace = await AudioLevelTrace.sampleStream(url)
            }
        }
        if let trace {
            if waveformCache[request] == nil {
                waveformCacheOrder.append(request)
                if waveformCacheOrder.count > 64 {
                    let evicted = waveformCacheOrder.removeFirst()
                    waveformCache[evicted] = nil
                }
            }
            waveformCache[request] = trace
            publishAudioLevels(trace, for: request, complete: true)
        }
    }

    private func publishAudioLevels(_ trace: AudioLevelTrace, for request: WaveformRequest, complete: Bool = false) {
        guard !Task.isCancelled, waveformRequest == request,
              complete || audioLevels?.request != request || audioLevels?.complete != true else { return }
        audioLevels = (request, trace, complete)
    }
    private let checkpointDefaults: UserDefaults?
    private var pendingCheckpoint: PlaybackCheckpoint?
    private var restoringCheckpoint = false
    private var lastCheckpointWrite: ContinuousClock.Instant?
    private var attemptedRestore = false
    private var recordedCurrentTrack = false
    var current: Track? { playbackQueue.current?.track }
    var sourceDetails: AudioStreamDetails? {
        guard let current else { return nil }
        return AudioStreamDetails(
            format: current.suffix?.uppercased() ?? current.contentType?.replacingOccurrences(of: "audio/", with: "").uppercased(),
            kilobitsPerSecond: current.bitRate.flatMap { $0 > 0 ? $0 : nil }
        )
    }

    var streamDetails: AudioStreamDetails? {
        if renderer != nil {
            guard let relay = dlna.relay, let current else { return nil }
            let rate = current.duration.flatMap { AudioStreamDetails.kbps(Double(relay.byteCount) * 8 / $0) }
            return AudioStreamDetails(format: sourceDetails?.format, kilobitsPerSecond: rate)
        }
        return macCurrentItem == nil ? nil : macStreamDetails
    }

    var firstUpcoming: Int { playbackQueue.firstUpcoming }

    var autoplayPreview: ArraySlice<RelatedTrack> {
        guard repeatMode == .off else { return [] }
        return autoplayTracks.prefix(max(0, 10 - (queue.count - firstUpcoming)))
    }
    var macAudioPlayer: AVPlayer { player }
    var canStartPlayback: Bool { (!outputBusy || preparingCast) && !restoringOutput }
    var canSelectOutput: Bool { !outputBusy || preparingCast }
    var canRequestPlayback: Bool { canStartPlayback || deferringPlaybackRequests }
    private var pendingSkipCount: Int {
        if case let .next(skipping) = pendingPlaybackRequest { return skipping + 1 }
        return 0
    }
    var canAdvance: Bool {
        canRequestPlayback && nextPlaybackEntry(automatic: false, skipping: pendingSkipCount) != nil
    }

    init(checkpointDefaults: UserDefaults? = nil) {
        self.checkpointDefaults = checkpointDefaults
        pendingCheckpoint = checkpointDefaults?.data(forKey: PlaybackCheckpoint.key)
            .flatMap { try? JSONDecoder().decode(PlaybackCheckpoint.self, from: $0) }
        restoringOutput = preferredOutput != nil
        if let data = UserDefaults.standard.data(forKey: "local-library"),
           let tracks = try? JSONDecoder().decode([Track].self, from: data) { files = tracks }
        updateMacVolume()
        attachMacObservers()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] event in
            guard let item = event.object as? AVPlayerItem else { return }
            let finished = ObjectIdentifier(item)
            MainActor.assumeIsolated {
                guard let self, self.renderer == nil, !self.outputBusy, let current = self.macCurrentItem,
                      ObjectIdentifier(current) == finished else { return }
                self.endMacTrack()
            }
        }
        restorePlaybackCheckpoint()
    }

    private func restorePlaybackCheckpoint() {
        guard playbackQueue.entries.isEmpty, var snapshot = pendingCheckpoint,
              snapshot.serverID == server?.historyKey else { return }
        pendingCheckpoint = nil
        restoringCheckpoint = true
        defer { restoringCheckpoint = false }
        let imported = Set(files.map(\.id))
        let includesServerTracks = snapshot.serverID != nil
        snapshot.queue.removeUnavailable { track in
            if let local = track.localURL {
                return imported.contains(track.id) && FileManager.default.isReadableFile(atPath: local.path)
            }
            return includesServerTracks
        }
        playbackQueue = snapshot.queue
        length = current?.duration ?? 0
        let restoredPosition = PlaybackDiagnostics.validPosition(snapshot.position) ?? 0
        position = current == nil ? 0 : (length > 0 ? min(length, restoredPosition) : restoredPosition)
        repeatMode = snapshot.repeatMode
        shuffleEnabled = snapshot.shuffle
    }

    func savePlaybackCheckpoint(force: Bool = true) {
        guard let checkpointDefaults, !restoringCheckpoint,
              pendingCheckpoint == nil || !queue.isEmpty else { return }
        let now = ContinuousClock.now
        if !force, let lastCheckpointWrite, lastCheckpointWrite.duration(to: now) < .seconds(5) { return }
        let containsServerTracks = queue.contains { $0.track.localURL == nil }
        guard !containsServerTracks || server != nil else { return }
        let snapshot = PlaybackCheckpoint(queue: playbackQueue, serverID: containsServerTracks ? server?.historyKey : nil,
            position: PlaybackDiagnostics.validPosition(position) ?? 0, repeatMode: repeatMode, shuffle: shuffleEnabled)
        pendingCheckpoint = nil
        lastCheckpointWrite = now
        if force {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            checkpointDefaults.set(data, forKey: PlaybackCheckpoint.key)
        } else {
            let defaultsBox = UncheckedSendableBox(checkpointDefaults)
            persistenceQueue.async {
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                defaultsBox.value.set(data, forKey: PlaybackCheckpoint.key)
            }
        }
    }

    private func attachMacObservers() {
        currentItemObserver = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.adoptGaplessItem() }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.06, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.renderer == nil, !self.outputBusy, self.macCurrentItem != nil else { return }
                self.adoptGaplessItem()
                let time = self.player.currentTime().seconds
                if time.isFinite { self.position = max(0, time) }
                self.applyCrossfade(at: time)
                if let duration = self.player.currentItem?.duration.seconds,
                   duration.isFinite, duration > 0, duration != self.length {
                    self.length = duration
                }
            }
        }
        playbackObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.renderer == nil, !self.outputBusy else { return }
                let status = self.player.timeControlStatus
                if self.playing != (status != .paused) { self.playing = status != .paused }
                if status == .playing { self.recordListening() }
            }
        }
    }

    func importFiles(_ urls: [URL]) async {
        var additions: [Track] = []
        var known = Set(files.map(\.id))
        for url in urls {
            let url = url.standardizedFileURL
            guard known.insert(url.absoluteString).inserted else { continue }
            let asset = AVURLAsset(url: url)
            guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { continue }
            let metadata = (try? await asset.load(.commonMetadata)) ?? []
            var tags: [AVMetadataKey: String] = [:]
            for item in metadata {
                if let key = item.commonKey, let value = try? await item.load(.stringValue) {
                    tags[key] = value
                }
            }
            let duration = (try? await asset.load(.duration))?.seconds
            additions.append(Track(
                id: url.absoluteString, title: tags[.commonKeyTitle] ?? url.deletingPathExtension().lastPathComponent,
                artist: tags[.commonKeyArtist], album: tags[.commonKeyAlbumName],
                duration: duration.flatMap { $0.isFinite ? $0 : nil }
            ))
        }
        let existing = Set(files.map(\.id))
        files.append(contentsOf: additions.filter { !existing.contains($0.id) })
        saveFiles()
        if urls.count > 0 && additions.isEmpty { notice = "No new playable audio files were added." }
        navigate(.page(.files))
    }

    func removeLocal(_ track: Track) {
        files.removeAll { $0.id == track.id }
        saveFiles()
    }

    private func saveFiles() {
        if let data = try? JSONEncoder().encode(files) { UserDefaults.standard.set(data, forKey: "local-library") }
    }

    var section: Page {
        for candidate in [route] + backStack.reversed() {
            if case .page(let page) = candidate { return page }
        }
        return .home
    }

    func navigate(_ next: Route) {
        guard next.key != route.key else { return }
        backStack.append(route)
        forwardStack = []
        show(next)
    }

    private func show(_ next: Route) {
        recentRoutes.removeAll { $0.key == next.key }
        recentRoutes.append(next)
        if recentRoutes.count > 8 { recentRoutes.removeFirst() }
        route = next
    }

    func focusSearch() {
        searchFocusRequest += 1
        navigate(.page(.search))
    }

    func openArtist(_ name: String, id: String? = nil, catalogID: UUID? = nil) async {
        let origin = server
        let from = route
        if let id, !id.isEmpty, origin != nil {
            let artist = Artist(id: id, name: name, coverArt: nil, albumCount: nil, musicBrainzId: catalogID?.uuidString)
            if case .artist(let current) = route, current.id == artist.id { return }
            navigate(.artist(artist))
            return
        }

        if let origin {
            let results = try? await origin.request("search3", [
                "query": name, "artistCount": "50", "albumCount": "0", "songCount": "0"
            ], timeout: 5).searchResult3?.artist
            guard !Task.isCancelled, server?.historyKey == origin.historyKey, route == from else { return }
            let matchingID = catalogID.flatMap { id in
                results?.first { $0.musicBrainzId.flatMap(UUID.init(uuidString:)) == id }
            }
            let target = ReleaseCatalog.normalizedName(name)
            let exact = results?.filter { ReleaseCatalog.normalizedName($0.name) == target } ?? []
            let artists = exact.filter { artist in
                guard let catalogID, let linked = artist.musicBrainzId.flatMap(UUID.init(uuidString:)) else { return true }
                return linked == catalogID
            }
            if let artist = matchingID ?? (artists.count == 1 ? artists.first : nil) {
                if case .artist(let current) = route, current.id == artist.id { return }
                navigate(.artist(artist))
                return
            }
        }
        if let catalogID {
            let url = URL(string: "https://musicbrainz.org/artist/" + catalogID.uuidString.lowercased())!
            NSWorkspace.shared.open(url)
        } else {
            searchText = name
            focusSearch()
        }
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(route)
        show(previous)
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(route)
        show(next)
    }

    func restore() async {
        guard !attemptedRestore else { return }
        attemptedRestore = true
        restoring = true
        readingSavedPassword = true
        do {
            let saved = try await Task.detached { try SavedServer.read() }.value
            if server == nil { profile = saved }
        } catch {
            if server == nil { notice = error.localizedDescription }
        }
        readingSavedPassword = false
        restoring = false
        if !Task.isCancelled { await reconnectSavedServer() }
    }

    func reconnectSavedServer() async {
        guard let profile, server == nil, !restoring else { return }
        restoring = true
        notice = nil
        defer { restoring = false }
        do {
            let ping = try await profile.pingForReconnect()
            try Task.checkCancellation()
            apply(profile, name: ping.type)
        } catch is CancellationError {
            return
        } catch {
            notice = "Couldn’t reconnect to the saved server. \(error.localizedDescription)"
        }
    }

    func connect(_ candidate: Server, remember: Bool) async throws {
        guard !restoring else { throw MusicError(message: "Wait for the current server connection to finish.") }
        restoring = true
        defer { restoring = false }
        let ping = try await candidate.request("ping")
        try Task.checkCancellation()
        guard !outputBusy else { throw MusicError(message: "Wait for the current playback change to finish.") }
        if remember {
            try await Task.detached { try SavedServer.save(candidate) }.value
            profile = candidate
        }
        apply(candidate, name: ping.type)
        navigate(.page(.home))
    }

    func loadOtherServers() async {
        do {
            let servers = try await Task.detached { try SavedServer.additional() }.value
            otherServers = servers.filter { $0.historyKey != profile?.historyKey }
        } catch {
            notice = "Couldn’t load the other saved servers. \(error.localizedDescription)"
        }
    }

    func switchServer(_ selected: Server) async {
        guard !restoring, !outputBusy else { return }
        restoring = true
        defer { restoring = false }
        do {
            let ping = try await selected.pingForReconnect()
            try Task.checkCancellation()
            guard !outputBusy else { throw MusicError(message: "Wait for the current playback change to finish.") }
            try await Task.detached { try SavedServer.save(selected) }.value
            profile = selected
            apply(selected, name: ping.type)
            navigate(.page(.home))
        } catch {
            notice = "Couldn’t switch music servers. \(error.localizedDescription)"
        }
    }

    func forget(_ selected: Server) async throws {
        guard !restoring else { throw MusicError(message: "Wait for the current server connection to finish.") }
        restoring = true
        defer { restoring = false }
        try await Task.detached { try SavedServer.forget(selected) }.value
        if profile?.historyKey == selected.historyKey { profile = nil }
        otherServers.removeAll { $0.historyKey == selected.historyKey }
    }

    func disconnect() {
        guard server != nil, !outputBusy else { return }
        server = nil
        serverName = nil
        clearHomeReleases()
        history = []
        favoriteOverrides = [:]
        ratingOverrides = [:]
        clearRemotePlayback()
        resetNavigation()
        revision += 1
    }

    private func apply(_ candidate: Server, name: String?) {
        if server != nil {
            clearRemotePlayback()
            resetNavigation()
        }
        serverName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if serverName?.isEmpty == true { serverName = nil }
        server = candidate
        clearHomeReleases()
        history = UserDefaults.standard.data(forKey: candidate.historyKey)
            .flatMap { try? JSONDecoder().decode([Track].self, from: $0) } ?? []
        favoriteOverrides = [:]
        ratingOverrides = [:]
        notice = nil
        restorePlaybackCheckpoint()
        revision += 1
    }

    private func clearHomeReleases() {
        homeReleaseScan = nil
        homeReleases = []
        checkingHomeReleases = false
        homeReleasesIncomplete = false
        homeReleaseProgress = nil
    }

    func loadHomeReleases(refresh: Bool = false, defaults: UserDefaults = .standard,
                          lookup: @escaping ReleaseLookup = { artists, server, albums in
        try await ReleaseCatalog.shared.recentReleases(for: artists, on: server, ownedAlbums: albums)
    }) async {
        guard let server, !checkingHomeReleases else { return }
        let scan = UUID()
        homeReleaseScan = scan
        checkingHomeReleases = true
        homeReleasesIncomplete = false
        homeReleaseProgress = nil
        defer {
            if homeReleaseScan == scan {
                if Task.isCancelled { homeReleasesIncomplete = true }
                checkingHomeReleases = false
                homeReleaseProgress = nil
            }
        }

        let cacheKey = "new-release-albums:" + server.historyKey
        let cached = defaults.data(forKey: cacheKey)
            .flatMap { try? JSONDecoder().decode(ReleaseSnapshot.self, from: $0) }
        let savedReleases = cached?.releases.filter { $0.date.isRecent() } ?? []
        if homeReleases.isEmpty {
            homeReleases = HomeRelease.merge(albums: [], catalog: savedReleases)
        }

        async let owned = try? server.newLibraryReleases()
        async let index = try? server.request("getArtists")
        let local = await owned
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        if let local {
            let visibleCatalog = homeReleases.compactMap(\.catalog)
            homeReleases = HomeRelease.merge(albums: local, catalog: visibleCatalog)
        }
        guard let reply = await index else {
            if homeReleaseScan == scan && !Task.isCancelled { homeReleasesIncomplete = true }
            return
        }
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        let artists = (reply.artists?.index?.flatMap(\.artist) ?? []).filter {
            let name = ReleaseCatalog.normalizedName($0.name)
            return !name.isEmpty && name != "various artists" && name != "[unknown]"
        }
        func key(_ artist: Artist) -> String { "\(artist.id)|\(artist.musicBrainzId ?? artist.name)" }
        let artistKeys = Set(artists.map(key)).sorted()
        let sameArtists = cached?.artists == artistKeys
        let former = sameArtists ? savedReleases : []
        let progress = sameArtists ? cached?.progress : nil
        if cached != nil && !sameArtists {
            let visibleAlbums = local ?? homeReleases.compactMap(\.album).filter { $0.releaseDate.isRecent() }
            homeReleases = HomeRelease.merge(albums: visibleAlbums, catalog: [])
        }
        if !refresh, let cached, sameArtists, progress == nil, Date.now.timeIntervalSince(cached.savedAt) < 21600 {
            homeReleasesIncomplete = local == nil
            return
        }

        let priority = Set(history.prefix(30).compactMap(\.artist).map(ReleaseCatalog.normalizedName))
            .union((local ?? []).compactMap(\.artist).map(ReleaseCatalog.normalizedName))
        let ordered = artists
            .map { ($0, priority.contains(ReleaseCatalog.normalizedName($0.name))) }
            .sorted {
                if $0.1 != $1.1 { return $0.1 }
                return $0.0.name.localizedStandardCompare($1.0.name) == .orderedAscending
            }
            .map(\.0)

        let scanStarted = Date.now
        let albums = local ?? homeReleases.compactMap(\.album).filter { $0.releaseDate.isRecent() }
        var remaining = (progress?.remaining ?? Set(artistKeys)).intersection(artistKeys)
        var planned = remaining
        let outstanding = ordered.filter { planned.remove(key($0)) != nil }
        let batchSize = 40
        let batches = stride(from: 0, to: outstanding.count, by: batchSize).map {
            Array(outstanding[$0..<min($0 + batchSize, outstanding.count)])
        }
        var releases = progress?.matches.filter { $0.date.isRecent() } ?? []
        homeReleaseProgress = (artistKeys.count - remaining.count, artistKeys.count)

        func saveProgress() {
            var seen = Set<UUID>()
            releases = releases.filter { seen.insert($0.id).inserted }
            let visible = (remaining.isEmpty ? releases : releases + former)
            homeReleases = HomeRelease.merge(albums: albums, catalog: visible)
            seen.removeAll()
            let snapshot = ReleaseSnapshot(artists: artistKeys, savedAt: .now,
                releases: visible.filter { seen.insert($0.id).inserted },
                progress: remaining.isEmpty ? nil : .init(remaining: remaining, matches: releases))
            let defaultsBox = UncheckedSendableBox(defaults)
            persistenceQueue.async {
                if let data = try? JSONEncoder().encode(snapshot) { defaultsBox.value.set(data, forKey: cacheKey) }
            }
        }

        func collect(_ batches: [[Artist]]) async -> [[Artist]] {
            var failed: [[Artist]] = []
            await withTaskGroup(of: ([Artist], [ArtistRelease]?).self) { group in
                var pending = batches.makeIterator()
                func submit(_ batch: [Artist]) {
                    group.addTask {
                        let entries = try? await lookup(batch, server, albums)
                        return (batch, entries)
                    }
                }
                for _ in 0..<2 { if let batch = pending.next() { submit(batch) } }
                for await (batch, entries) in group {
                    guard homeReleaseScan == scan, !Task.isCancelled else {
                        group.cancelAll()
                        return
                    }
                    if let entries {
                        releases += entries
                        remaining.subtract(batch.map(key))
                        homeReleaseProgress = (artistKeys.count - remaining.count, artistKeys.count)
                        saveProgress()
                    } else {
                        failed.append(batch)
                    }
                    if let next = pending.next() { submit(next) }
                }
            }
            return failed
        }

        saveProgress()
        let failed = await collect(batches)
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        if !failed.isEmpty, failed.count < batches.count {
            // Retry only the unfinished part, in smaller queries.
            let retryBatches = failed.flatMap { batch -> [[Artist]] in
                let middle = max(1, batch.count / 2)
                return [Array(batch.prefix(middle)), Array(batch.dropFirst(middle))].filter { !$0.isEmpty }
            }
            _ = await collect(retryBatches)
        }
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        homeReleasesIncomplete = !remaining.isEmpty || local == nil
        let coveredArtists = artistKeys.count - remaining.count
        let seconds = Date.now.timeIntervalSince(scanStarted)
        Logger(subsystem: "local.soundshelf.player", category: "releases").notice(
            "Release scan covered \(coveredArtists, privacy: .public)/\(artistKeys.count, privacy: .public) artists in \(seconds, privacy: .public) seconds"
        )
    }

    private func resetNavigation() {
        backStack = []
        forwardStack = []
        recentRoutes = [.page(.home)]
        route = .page(.home)
    }

    var savableQueue: [Track] {
        let active = queue.dropFirst(index ?? 0).map(\.track)
        return server != nil && active.allSatisfy { $0.localURL == nil } ? active : []
    }

    func saveQueue(_ tracks: [Track], as name: String) async {
        guard let server else { return }
        do {
            try await createPlaylist(tracks, as: name, on: server)
            notice = "Saved “\(name)” to Playlists."
        } catch {
            notice = "Couldn’t save the playlist. \(error.localizedDescription)"
        }
    }

    func createPlaylist(_ tracks: [Track], as name: String, on server: Server) async throws {
        guard self.server?.historyKey == server.historyKey else {
            throw MusicError(message: "Reconnect to the playlist’s music server.")
        }
        try await server.savePlaylist(name, tracks: tracks)
        if self.server?.historyKey == server.historyKey { playlistRevision += 1 }
    }

    func addToPlaylist(_ track: Track, playlist: MusicPlaylist) async throws {
        guard let server, track.localURL == nil else {
            throw MusicError(message: "Connect to the song’s music server to add it to a playlist.")
        }
        _ = try await server.request("updatePlaylist", form: [
            URLQueryItem(name: "playlistId", value: playlist.id),
            URLQueryItem(name: "songIdToAdd", value: track.id)
        ])
        if self.server?.historyKey == server.historyKey { playlistRevision += 1 }
    }

    func setFavorite(_ track: Track, to value: Bool) async {
        await annotate(track, endpoint: value ? "star" : "unstar", parameters: ["id": track.id]) {
            favoriteOverrides[track.id] = value
            favoriteRevision += 1
        }
    }

    func setRating(_ track: Track, to value: Int) async {
        await annotate(track, endpoint: "setRating", parameters: ["id": track.id, "rating": String(value)]) {
            ratingOverrides[track.id] = value
        }
    }

    private func annotate(_ track: Track, endpoint: String, parameters: [String: String],
                          update: @MainActor () -> Void) async {
        guard let server, track.localURL == nil else { return }
        let key = server.historyKey + track.id
        guard songMutations.insert(key).inserted else { return }
        defer { songMutations.remove(key) }
        do {
            _ = try await server.request(endpoint, parameters)
            if self.server?.historyKey == server.historyKey { update() }
        } catch {
            notice = "Couldn’t update the song. \(error.localizedDescription)"
        }
    }

    private func recordListening() {
        guard !recordedCurrentTrack, let track = current, track.localURL == nil, let server else { return }
        recordedCurrentTrack = true
        history.removeAll { $0.id == track.id }
        history.insert(track, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: server.historyKey)
        }
    }

    private func clearRemotePlayback() {
        guard queue.contains(where: { $0.track.localURL == nil }) else { return }
        resetAutoplay()
        clearNextCast()
        stopRelay()
        if let renderer {
            outputBusy = true
            Task {
                _ = try? await renderer.call("Stop")
                outputBusy = false
            }
        }
        clearMacUpcoming()
        player.pause()
        playing = false
        player.removeAllItems()
        macCurrentItem = nil
        playbackQueue = PlaybackQueue()
        position = 0
        length = 0
        savePlaybackCheckpoint()
    }

    func play(_ tracks: [Track], at index: Int = 0) {
        requestPlayback(.catalog(tracks, index: index, openQueue: false))
    }

    func enqueue(_ tracks: [Track], next: Bool = false) {
        guard !tracks.isEmpty else { return }
        let shouldStart = waitingForAutoplay
        resetAutoplay()
        let additions = shuffleEnabled && !next ? tracks.shuffled() : tracks
        playbackQueue.insert(additions.map { PlaybackQueue.Entry(track: $0) }, next: next)
        savePlaybackCheckpoint()
        showQueue = true
        if shouldStart { advanceQueue(automatic: false) }
        else {
            prepareAutoplay()
            prepareNextCast()
            prepareMacUpcoming()
        }
    }

    func addNext(_ track: Track) {
        enqueue([track], next: true)
    }

    func changeUpcoming(_ id: UUID, by offset: Int?) {
        guard playbackQueue.changeUpcoming(id, by: offset) else { return }
        savePlaybackCheckpoint()
        resetAutoplay()
        prepareAutoplay()
        prepareNextCast()
        prepareMacUpcoming()
    }

    func moveUpcoming(_ id: UUID, before targetID: UUID) {
        guard playbackQueue.moveUpcoming(id, before: targetID) else { return }
        savePlaybackCheckpoint()
        resetAutoplay()
        prepareAutoplay()
        prepareNextCast()
        prepareMacUpcoming()
    }

    func clearUpcomingQueue() {
        guard playbackQueue.clearUpcoming() else { return }
        savePlaybackCheckpoint()
        resetAutoplay()
        prepareAutoplay()
        prepareNextCast()
        prepareMacUpcoming()
    }

    func toggleAutoplay() {
        autoplayEnabled.toggle()
    }

    func cycleRepeat() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    func toggleShuffle() {
        shuffleEnabled.toggle()
        if shuffleEnabled { playbackQueue.shuffleUpcoming() }
        savePlaybackCheckpoint()
        guard shuffleEnabled else { return }
        resetAutoplay()
        prepareNextCast()
        prepareMacUpcoming()
    }

    func startRadio(_ seed: Track) {
        guard seed.localURL == nil, server != nil else { return }
        requestPlayback(.catalog([seed], index: 0, openQueue: true))
    }

    func requestPlayback(_ choice: PlaybackRequest) {
        if deferringPlaybackRequests {
            pendingPlaybackRequest = choice
            return
        }
        guard canStartPlayback else { return }
        switch choice {
        case .catalog(let tracks, let index, let openQueue):
            guard tracks.indices.contains(index), let url = playableURL(for: tracks[index]) else { return }
            resetAutoplay()
            playbackQueue.replace(with: tracks, startingAt: index, shuffle: shuffleEnabled)
            start(queue[index], url: url)
            if openQueue { showQueue = true }
        case .current(let id, let pause):
            guard playbackQueue.currentID == id, (playing || preparingCast) != pause else { return }
            toggle()
        case .next(let offset):
            advanceQueue(automatic: false, skipping: offset)
        case .history(let track):
            replayFromHistory(track)
        case .queued(let id):
            guard let target = playbackQueue.index(of: id) else { return }
            if id != playbackQueue.currentID { start(queue[target]) }
            else if !playing && !preparingCast { toggle() }
        case .autoplay(let entry):
            if let offset = autoplayTracks.firstIndex(where: { $0.entry.id == entry.id }) {
                playAutoplayTrack(at: offset)
            } else if playbackQueue.index(of: entry.id) != nil {
                requestPlayback(.queued(entry.id))
            } else {
                replayFromHistory(entry.track)
            }
        }
    }

    private func replayFromHistory(_ track: Track) {
        guard canStartPlayback, let url = playableURL(for: track) else { return }
        resetAutoplay()
        let entry = PlaybackQueue.Entry(track: track)
        playbackQueue.insert([entry], next: true)
        start(entry, url: url)
    }

    private func start(_ entry: PlaybackQueue.Entry) {
        guard canStartPlayback, let url = playableURL(for: entry.track) else { return }
        start(entry, url: url)
    }

    private func playableURL(for track: Track) -> URL? {
        if let file = track.localURL {
            guard files.contains(where: { $0.id == track.id }),
                  FileManager.default.isReadableFile(atPath: file.path) else {
                notice = "This audio file is no longer available."
                return nil
            }
            return file
        }
        return server?.url("stream", ["id": track.id])
    }

    private func start(_ entry: PlaybackQueue.Entry, url: URL) {
        guard playbackQueue.select(entry.id) else { return }
        position = 0
        length = entry.track.duration ?? 0
        savePlaybackCheckpoint()
        recordedCurrentTrack = false
        waitingForAutoplay = false
        if let renderer {
            cast(entry.track, origin: url, to: renderer)
        } else {
            startMac(url, at: 0)
        }
        prepareAutoplay()
    }

    func setEqualizerBand(_ index: Int, gain: Double) {
        guard equalizerGains.indices.contains(index), gain.isFinite else { return }
        equalizerGains[index] = min(12, max(-12, gain))
    }

    func selectEqualizerPreset(_ preset: EqualizerPreset) {
        equalizerGains = preset.gains
        if equalizerEnabled { applyEqualizer() }
        else { equalizerEnabled = true }
    }

    func applyEqualizer() {
        UserDefaults.standard.set(equalizerGains, forKey: "equalizer-bands")
        equalizerRevision += 1
        if let macCurrentItem { configureEqualizer(for: macCurrentItem) }
        if let pending = macUpcoming { configureEqualizer(for: pending.item) }
    }

    private func configureEqualizer(for item: AVPlayerItem) {
        let gains = equalizerGains
        let revision = equalizerRevision
        guard equalizerEnabled, gains.contains(where: { $0 != 0 }) else {
            item.audioMix = nil
            return
        }
        Task { @MainActor in
            guard let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
                  equalizerRevision == revision, !tracks.isEmpty else { return }
            let inputs = tracks.compactMap { track -> AVAudioMixInputParameters? in
                guard let tap = EqualizerTap(gains).makeTap() else { return nil }
                let input = AVMutableAudioMixInputParameters(track: track)
                input.audioTapProcessor = tap
                return input
            }
            guard !inputs.isEmpty else { return }
            let mix = AVMutableAudioMix()
            mix.inputParameters = inputs
            item.audioMix = mix
        }
    }

    private func macGain(_ track: Track?) -> Float {
        let gain = replayGainEnabled ? track?.replayGain?.multiplier ?? 1 : 1
        return Float(min(1, max(0, volume * gain)))
    }

    private func updateMacVolume() {
        if let fadeBeginning, let overlap = macUpcoming?.overlap, let upcoming = macUpcoming {
            let progress = min(1, max(0, (position - fadeBeginning) / fadeDuration))
            player.volume = macGain(current) * Float(cos(progress * .pi / 2))
            overlap.volume = macGain(upcoming.entry.track)
                * Float(sin(progress * .pi / 2))
        } else {
            player.volume = macGain(current)
        }
    }

    private func clearMacUpcoming() {
        if let pending = macUpcoming {
            if let overlap = pending.overlap {
                overlap.pause()
                overlap.removeAllItems()
            } else if player.currentItem !== pending.item {
                player.remove(pending.item)
            }
        }
        macUpcoming = nil
        fadeBeginning = nil
        player.actionAtItemEnd = .pause
        updateMacVolume()
    }

    private func prepareMacUpcoming() {
        guard renderer == nil, let macCurrentItem, player.currentItem === macCurrentItem,
              macTransition != .standard else { return }
        let next = nextPlaybackEntry(automatic: true)
        let crossfade = macTransition == .crossfade && !player.isExternalPlaybackActive
        if let next, let pending = macUpcoming, pending.entry.id == next.id,
           (pending.overlap != nil) == crossfade { return }
        clearMacUpcoming()
        guard let next, let url = playableURL(for: next.track) else { return }
        let item = AVPlayerItem(url: url)
        configureEqualizer(for: item)
        if crossfade {
            let overlap = AVQueuePlayer(items: [item])
            overlap.actionAtItemEnd = .pause
            overlap.allowsExternalPlayback = false
            overlap.volume = 0
            macUpcoming = MacUpcoming(entry: next, item: item, overlap: overlap)
        } else if player.canInsert(item, after: player.currentItem) {
            player.insert(item, after: player.currentItem)
            player.actionAtItemEnd = .advance
            macUpcoming = MacUpcoming(entry: next, item: item, overlap: nil)
        }
    }

    private func applyCrossfade(at time: Double) {
        guard current != nil, let pending = macUpcoming, let overlap = pending.overlap, time.isFinite else { return }
        if player.isExternalPlaybackActive {
            prepareMacUpcoming()
            return
        }
        guard player.timeControlStatus == .playing else { return }
        if fadeBeginning == nil {
            let remaining = length - time
            let fade = min(max(1, crossfadeSeconds), max(1, length / 2))
            guard length > 0, remaining <= fade, remaining > 0.25, pending.item.status == .readyToPlay else { return }
            fadeBeginning = time
            fadeDuration = remaining
            overlap.play()
        }
        if overlap.timeControlStatus == .playing { updateMacVolume() }
    }

    private func adoptGaplessItem() {
        guard renderer == nil, let pending = macUpcoming, pending.overlap == nil, player.currentItem === pending.item else { return }
        adoptMacItem(pending)
    }

    private func adoptMacItem(_ pending: MacUpcoming) {
        macUpcoming = nil
        fadeBeginning = nil
        guard adoptUpcomingEntry(pending.entry) else {
            finishTrack()
            return
        }
        macCurrentItem = pending.item
        position = pending.item.currentTime().seconds.isFinite ? pending.item.currentTime().seconds : 0
        length = current?.duration ?? 0
        savePlaybackCheckpoint()
        recordedCurrentTrack = false
        observeMacItem(pending.item)
        updateMacVolume()
        if player.timeControlStatus == .playing { recordListening() }
        prepareMacUpcoming()
        prepareAutoplay()
    }

    private func endMacTrack() {
        if let pending = macUpcoming {
            if pending.overlap == nil {
                if pending.item.status != .failed { return }
            } else if let overlap = pending.overlap, fadeBeginning != nil, overlap.timeControlStatus == .playing {
                if let timeObserver { player.removeTimeObserver(timeObserver) }
                player.pause()
                player.removeAllItems()
                player = overlap
                player.allowsExternalPlayback = true
                attachMacObservers()
                adoptMacItem(pending)
                return
            }
        }
        clearMacUpcoming()
        finishTrack()
    }

    private func startMac(_ url: URL, at time: Double, autoplay: Bool = true) {
        clearMacUpcoming()
        notice = nil
        updateMacVolume()
        let item = AVPlayerItem(url: url)
        configureEqualizer(for: item)
        macCurrentItem = item
        observeMacItem(item)
        player.removeAllItems()
        player.insert(item, after: nil)
        if time > 0 { player.seek(to: CMTime(seconds: time, preferredTimescale: 600)) }
        if autoplay { player.play() }
        else { player.pause() }
        prepareMacUpcoming()
    }

    private func observeMacItem(_ item: AVPlayerItem) {
        macStreamDetails = nil
        itemObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            guard status == .readyToPlay || status == .failed else { return }
            Task { @MainActor in
                guard let self, self.macCurrentItem === observed, self.renderer == nil else { return }
                if status == .failed {
                    guard self.player.currentItem === observed else { return }
                    self.player.pause()
                    self.playing = false
                    self.notice = "Couldn’t play this track. Check the file format or server connection."
                } else if let audio = try? await observed.asset.loadTracks(withMediaType: .audio).first {
                    let descriptions = try? await audio.load(.formatDescriptions)
                    let estimatedRate = try? await audio.load(.estimatedDataRate)
                    guard self.macCurrentItem === observed, self.renderer == nil else { return }
                    let codec = descriptions?.first.flatMap { AudioStreamDetails.codec(CMFormatDescriptionGetMediaSubType($0)) }
                    let local = self.current?.localURL
                    let format = local == nil ? codec : self.sourceDetails?.format ?? codec
                    var rate = estimatedRate.flatMap { AudioStreamDetails.kbps(Double($0)) }
                    if rate == nil, let local, let duration = self.current?.duration,
                       let bytes = try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        rate = AudioStreamDetails.kbps(Double(bytes) * 8 / duration)
                    }
                    self.macStreamDetails = AudioStreamDetails(format: format, kilobitsPerSecond: rate)
                }
            }
        }
    }

    func shuffle(_ tracks: [Track]) {
        play(tracks.shuffled())
    }

    func toggle() {
        if preparingCast { cancelCast(); return }
        guard canStartPlayback else { return }
        guard let current else {
            advanceQueue(automatic: false)
            return
        }
        if waitingForAutoplay { resetAutoplay() }
        if let renderer {
            if playing { sendOutput("Pause") { self.playing = false } }
            else if let interruptedPosition = dlna.interruptedPosition, let url = playableURL(for: current) {
                cast(current, origin: url, to: renderer, at: interruptedPosition)
            } else if dlna.relay != nil { sendOutput("Play", fields: [("Speed", "1")]) { self.playing = true } }
            else if let url = playableURL(for: current) { cast(current, origin: url, to: renderer, at: position) }
        } else if playing {
            player.pause()
            macUpcoming?.overlap?.pause()
        } else if macCurrentItem == nil || macCurrentItem?.status == .failed {
            if let url = playableURL(for: current) {
                startMac(url, at: position)
                prepareAutoplay()
            }
        } else {
            player.play()
            if fadeBeginning != nil { macUpcoming?.overlap?.play() }
        }
    }

    func previous() {
        guard let index else { return }
        if position > 3 || index == 0 { seek(0) } else { start(queue[index - 1]) }
    }

    func next() {
        guard canAdvance else { return }
        requestPlayback(.next(skipping: pendingSkipCount))
    }

    private func nextPlaybackEntry(automatic: Bool, skipping offset: Int = 0) -> PlaybackQueue.Entry? {
        playbackQueue.next(repeatMode: repeatMode, automatic: automatic, skipping: offset,
                           autoplay: autoplayTracks.map(\.entry))
    }

    private func advanceQueue(automatic: Bool, skipping offset: Int = 0) {
        guard (!automatic || !outputBusy), canStartPlayback,
              let next = nextPlaybackEntry(automatic: automatic, skipping: offset) else { return }
        if playbackQueue.index(of: next.id) != nil { start(next) }
        else if let offset = autoplayTracks.firstIndex(where: { $0.entry.id == next.id }) {
            playAutoplayTrack(at: offset)
        }
    }

    private func adoptUpcomingEntry(_ entry: PlaybackQueue.Entry) -> Bool {
        guard nextPlaybackEntry(automatic: true)?.id == entry.id else { return false }
        if let offset = autoplayTracks.firstIndex(where: { $0.entry.id == entry.id }) {
            autoplayTracks.remove(at: offset)
            playbackQueue.insert([entry], next: true)
        }
        return playbackQueue.select(entry.id)
    }

    func adjustVolume(by amount: Double) {
        if renderer != nil {
            if let receiverVolume { changeReceiverVolume(receiverVolume + amount) }
        } else {
            volume = min(1, max(0, volume + amount))
        }
    }

    private func finishTrack() {
        guard playbackQueue.currentID != nil else { return }
        if canStartPlayback, nextPlaybackEntry(automatic: true) != nil {
            advanceQueue(automatic: true)
            return
        }
        player.pause()
        stopRelay()
        position = 0
        if renderer == nil { seek(0) }
        playing = false
        savePlaybackCheckpoint()
        guard let current, current.localURL == nil, server != nil else { return }
        waitingForAutoplay = true
        prepareAutoplay()
    }

    @discardableResult
    func playAutoplayTrack(at offset: Int = 0) -> Bool {
        guard canStartPlayback, repeatMode == .off, autoplayTracks.indices.contains(offset),
              let url = playableURL(for: autoplayTracks[offset].track) else { return false }
        let chosen = autoplayTracks.remove(at: offset).entry
        playbackQueue.insert([chosen], next: true)
        start(chosen, url: url)
        return true
    }

    private func autoplayHistory(startingWith track: Track) -> [Track] {
        let earlierQueue = queue.prefix(index ?? 0).reversed().map(\.track)
        var seen = Set<String>()
        return ([track] + history + earlierQueue).filter { seen.insert($0.id).inserted }
    }

    private func prepareAutoplay() {
        guard autoplayEnabled, repeatMode == .off, let track = current, track.localURL == nil, let server else { return }
        let seed = autoplaySeed ?? track
        autoplaySeed = seed
        let recent = autoplayHistory(startingWith: track)
        let upcoming = queue.dropFirst(firstUpcoming).map(\.track)
        let validPreview = RecommendationRanking.withoutRepeats(autoplayTracks, seed: seed, recent: recent, queued: upcoming)
        if validPreview.count != autoplayTracks.count { autoplayTracks = validPreview }
        guard autoplayTask == nil, upcoming.count + autoplayTracks.count < 5 else { return }
        let excluded = upcoming + autoplayTracks.map(\.track)
        let limit = 10 - excluded.count
        autoplayLoading = true
        autoplayTask = Task {
            do {
                let suggestions = try await server.relatedTracks(to: seed, recentlyPlayed: recent,
                                                                excluding: excluded, limit: limit)
                guard !Task.isCancelled else { return }
                autoplayLoading = false
                autoplayTask = nil
                guard let current, current.localURL == nil else { return }
                let queued = queue.dropFirst(firstUpcoming).map(\.track) + autoplayTracks.map(\.track)
                let fresh = RecommendationRanking.withoutRepeats(suggestions, seed: seed,
                    recent: autoplayHistory(startingWith: current), queued: queued)
                autoplayTracks.append(contentsOf: fresh.prefix(max(0, 10 - queued.count)))
                prepareNextCast()
                prepareMacUpcoming()
                advanceWaitingAutoplay()
            } catch {
                guard !Task.isCancelled else { return }
                autoplayTask = nil
                autoplayLoading = false
                if waitingForAutoplay {
                    waitingForAutoplay = false
                    notice = "Autoplay couldn’t load related tracks. \(error.localizedDescription)"
                }
            }
        }
    }

    private func advanceWaitingAutoplay() {
        guard waitingForAutoplay, !outputBusy, !autoplayLoading else { return }
        if !playAutoplayTrack() {
            waitingForAutoplay = false
            notice = "There are no more related tracks in your library."
        }
    }

    private func resetAutoplay() {
        autoplayTask?.cancel()
        autoplayTask = nil
        autoplayLoading = false
        autoplayTracks = []
        autoplaySeed = nil
        waitingForAutoplay = false
        if firstUpcoming >= queue.count && repeatMode != .all { clearNextCast() }
    }

    func seek(_ seconds: Double) {
        guard current != nil, length.isFinite, length > 0, seconds.isFinite, !outputBusy else { return }
        let target = min(max(0, seconds), length)
        if renderer != nil {
            guard dlna.relay != nil else {
                position = target
                savePlaybackCheckpoint()
                return
            }
            sendOutput("Seek", fields: [("Unit", "REL_TIME"), ("Target", dlnaClock(target))]) {
                self.position = target
                if self.dlna.interruptedPosition != nil { self.dlna.interruptedPosition = target }
                self.savePlaybackCheckpoint()
            }
        } else {
            let midCrossfade = fadeBeginning != nil
            if midCrossfade { clearMacUpcoming() }
            position = target
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
            savePlaybackCheckpoint(force: true)
            if midCrossfade { prepareMacUpcoming() }
        }
    }
    func restoreOutput() async {
        await scanOutputs(reuseRecent: true, discoverNew: true)
    }

    func scanOutputs(reuseRecent: Bool = false, discoverNew: Bool = false) async {
        guard !scanningOutputs, !preparingCast else { return }
        if reuseRecent, !outputs.isEmpty, let lastOutputScan,
           lastOutputScan.duration(to: .now) < .seconds(6) { return }

        scanningOutputs = true
        outputError = nil
        outputVerifiedAt.removeAll(keepingCapacity: true)
        verifiedOutputs = []
        defer {
            scanningOutputs = false
            restoringOutput = false
        }

        let defaults = UserDefaults.standard
        var known = defaults.dictionary(forKey: Self.knownOutputKey) as? [String: String] ?? [:]
        if let preferredOutput, let address = defaults.url(forKey: Self.selectedOutputAddressKey) {
            known[preferredOutput] = address.absoluteString
        }
        if let renderer { known[renderer.rememberedID] = renderer.descriptionURL.absoluteString }
        let started = ContinuousClock.now
        await withTaskGroup(of: DLNARenderer?.self) { group in
            for (id, address) in known {
                guard let url = URL(string: address) else { continue }
                group.addTask {
                    guard let device = await DLNARenderer.reconnect(url, expectedID: id),
                          await device.isSelectable() else { return nil }
                    return device
                }
            }
            for await device in group {
                if let device {
                    addDiscoveredOutput(device)
                    let elapsed = String(describing: started.duration(to: .now))
                    playbackLog.notice("Verified saved DLNA output by address in \(elapsed, privacy: .public).")
                }
            }
        }

        guard !Task.isCancelled, !preparingCast else { return }
        lastOutputScan = .now
        if reuseRecent && !discoverNew && !outputs.isEmpty { return }
        do {
            _ = try await DLNARenderer.discover { [weak self] device in
                await self?.verifyDiscoveredOutput(device)
            }
            if !Task.isCancelled { lastOutputScan = .now }
        } catch {
            if !Task.isCancelled { outputError = error.localizedDescription }
        }
    }

    private func verifyDiscoveredOutput(_ device: DLNARenderer) async {
        guard !preparingCast, !outputs.contains(where: { $0.rememberedID == device.rememberedID }),
              await device.isSelectable() else { return }
        addDiscoveredOutput(device)
    }

    func addDiscoveredOutput(_ device: DLNARenderer) {
        guard !Task.isCancelled else { return }
        outputVerifiedAt[device.rememberedID] = .now
        var currentOutputs = verifiedOutputs.filter { $0.rememberedID != device.rememberedID }
        currentOutputs.append(device)
        verifiedOutputs = currentOutputs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if renderer == nil, !playing, !preparingCast, !outputBusy, preferredOutput == device.rememberedID {
            restoringOutput = false
            activateOutput(device, prewake: false)
        }
    }

    func selectOutput(_ destination: DLNARenderer?) {
        guard canSelectOutput else { return }
        if let destination {
            guard outputs.contains(destination) else { return }
            var known = UserDefaults.standard.dictionary(forKey: Self.knownOutputKey) as? [String: String] ?? [:]
            if known.count >= 8, known[destination.rememberedID] == nil, let cachedID = known.keys.sorted().first {
                known.removeValue(forKey: cachedID)
            }
            known[destination.rememberedID] = destination.descriptionURL.absoluteString
            UserDefaults.standard.set(known, forKey: Self.knownOutputKey)
        }
        preferredOutput = destination?.rememberedID
        UserDefaults.standard.set(preferredOutput, forKey: Self.selectedOutputKey)
        UserDefaults.standard.set(destination?.descriptionURL, forKey: Self.selectedOutputAddressKey)
        restoringOutput = false
        if renderer != destination { activateOutput(destination, prewake: true) }
        else if let destination { dlna.scheduleWake(destination) }
    }

    private func activateOutput(_ destination: DLNARenderer?, prewake: Bool) {
        let wasPreparing = preparingCast
        cancelCast()
        dlna.resetWake()
        let wasPlaying = playing
        let resumeAt = position
        let previous = renderer
        let playedHere = dlna.relay != nil && !wasPreparing
        renderer = destination
        if prewake, let destination { dlna.scheduleWake(destination) }
        monitorVolume(destination)
        clearNextCast()
        outputBusy = true
        clearMacUpcoming()
        player.pause()
        playing = false
        stopRelay()
        func applySelection() {
            outputBusy = false
            if waitingForAutoplay {
                advanceWaitingAutoplay()
                return
            }
            guard let current, let url = playableURL(for: current) else { return }
            if let destination {
                if wasPlaying { cast(current, origin: url, to: destination, at: resumeAt) }
            } else {
                startMac(url, at: resumeAt, autoplay: wasPlaying)
            }
        }
        if dlna.hasPendingCleanup || playedHere {
            Task {
                await dlna.whenIdle()
                if playedHere, let previous { _ = try? await previous.call("Stop") }
                applySelection()
            }
        } else {
            applySelection()
        }
    }

    private func cancelCast() {
        guard dlna.cancelStart() else { return }
        preparingCast = false
        outputBusy = false
    }

    private func monitorVolume(_ device: DLNARenderer?) {
        volumeMonitor?.cancel()
        volumeWriter?.cancel()
        volumeMonitor = nil
        volumeWriter = nil
        receiverVolumeRange = nil
        receiverVolume = nil
        confirmedReceiverVolume = nil
        pendingReceiverVolume = nil
        guard let device, device.supportsVolume else { return }
        volumeMonitor = Task {
            async let firstVolume = try? device.volume()
            guard let range = try? await device.volumeRange(), !Task.isCancelled else { return }
            receiverVolumeRange = range
            if let first = await firstVolume, !Task.isCancelled {
                confirmedReceiverVolume = first
                receiverVolume = range.fraction(for: first)
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(playing ? 3 : 8)) }
                catch { return }
                let lastConfirmed = confirmedReceiverVolume
                if volumeWriter == nil, let value = try? await device.volume(),
                   !Task.isCancelled, volumeWriter == nil, confirmedReceiverVolume == lastConfirmed {
                    confirmedReceiverVolume = value
                    let nextFraction = range.fraction(for: value)
                    if receiverVolume != nextFraction { receiverVolume = nextFraction }
                }
            }
        }
    }

    func changeReceiverVolume(_ fraction: Double) {
        guard let device = renderer, let range = receiverVolumeRange, confirmedReceiverVolume != nil,
              fraction.isFinite else { return }
        let value = range.value(at: fraction)
        guard receiverVolume != range.fraction(for: value) else { return }
        receiverVolume = range.fraction(for: value)
        pendingReceiverVolume = value
        guard volumeWriter == nil else { return }

        volumeWriter = Task {
            defer { if !Task.isCancelled { volumeWriter = nil } }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(110)) }
                catch { return }
                guard let next = pendingReceiverVolume else { return }
                pendingReceiverVolume = nil
                do {
                    try await device.setVolume(next)
                    guard !Task.isCancelled else { return }
                    confirmedReceiverVolume = next
                } catch {
                    guard !Task.isCancelled else { return }
                    if pendingReceiverVolume == nil {
                        receiverVolume = confirmedReceiverVolume.map { range.fraction(for: $0) }
                        notice = "Couldn’t change volume on \(device.name). \(error.localizedDescription)"
                    }
                }
                guard pendingReceiverVolume != nil else { return }
            }
        }
    }

    private func clearNextCast() {
        dlna.clearUpcoming()
    }

    private func castResource(_ song: Track, fallback: URL? = nil) -> DLNAResource? {
        let source: URL?
        if let local = song.localURL {
            guard files.contains(where: { $0.id == song.id }) else { return nil }
            source = local
        } else {
            source = server?.url("stream", ["id": song.id, "format": "raw"]) ?? fallback
        }
        guard let source else { return nil }
        return DLNAResource(source: source, contentType: song.contentType, suffix: song.suffix)
    }

    private func prepareNextCast() {
        guard let renderer, dlna.relay != nil else { return }
        guard let next = nextPlaybackEntry(automatic: true), let resource = castResource(next.track) else {
            clearNextCast()
            return
        }
        dlna.prepareUpcoming(next, resource: resource, device: renderer)
    }

    private func updateReceiverQueue(_ device: DLNARenderer) async {
        guard dlna.hasQueueUpdate else { return }
        deferringPlaybackRequests = true
        outputBusy = true
        await dlna.updateQueue(on: device)
        finishDeferredReceiverCommand()
    }

    private func finishDeferredReceiverCommand() {
        deferringPlaybackRequests = false
        let choice = pendingPlaybackRequest
        pendingPlaybackRequest = nil
        guard !Task.isCancelled else { return }
        outputBusy = false
        if let choice { requestPlayback(choice) }
    }

    private func adoptReceiverTrack(_ armed: DLNAPlaybackSession.Upcoming, sample: DLNAPlaybackSample) -> Bool {
        guard dlna.upcoming === armed, armed.relay != nil,
              adoptUpcomingEntry(armed.entry), dlna.adopt(armed) else { return false }
        position = sample.position ?? 0
        length = sample.duration.flatMap { $0 > 0 ? $0 : nil } ?? armed.entry.track.duration ?? 0
        savePlaybackCheckpoint()
        playing = sample.state == "PLAYING"
        dlna.interruptedPosition = nil
        recordedCurrentTrack = false
        waitingForAutoplay = false
        if playing || position > 0 { recordListening() }
        prepareAutoplay()
        prepareNextCast()
        return true
    }

    private func cast(_ track: Track, origin: URL, to device: DLNARenderer, at resumeAt: Double = 0) {
        guard let entry = playbackQueue.current, entry.track.id == track.id,
              let resource = castResource(track, fallback: origin) else { return }
        outputBusy = true
        preparingCast = true
        playing = false
        notice = nil
        dlna.start(entry, resource: resource, on: device, at: resumeAt) { [weak self] result in
            guard let self else { return }
            outputBusy = false
            preparingCast = false
            switch result {
            case let .success(confirmed):
                position = confirmed.sample.position ?? 0
                if let duration = confirmed.sample.duration, duration > 0 { length = duration }
                if !confirmed.resumed {
                    notice = "\(device.name) is playing, but couldn’t resume at \(clock(resumeAt))."
                }
                playing = true
                dlna.relay?.noteReceiverProgress()
                recordListening()
                beginPolling(device, stream: confirmed.stream)
                savePlaybackCheckpoint()
                prepareNextCast()
                prepareAutoplay()
            case let .failure(error):
                notice = error.localizedDescription
            }
        }
    }

    private func stopRelay() {
        dlna.stopTransport()
    }

    private func dropoutMark(at time: Date = .now) -> PlaybackDiagnostics.Mark? {
        guard let current, let renderer else { return nil }
        return PlaybackDiagnostics.Mark(time: time, title: current.title, artist: current.artist,
            output: renderer.name, positionSeconds: PlaybackDiagnostics.validPosition(position),
            playing: playing, stream: dlna.relay?.traceID)
    }

    private func captureDropout(_ trigger: PlaybackDiagnostics.Trigger, at time: Date = .now) {
        guard let mark = dropoutMark(at: time), pendingDropoutReports.insert(trigger).inserted else { return }
        Task { [weak self] in
            defer { self?.pendingDropoutReports.remove(trigger) }
            do {
                try await Task.sleep(for: .seconds(3))
                let report = PlaybackDiagnostics.shared.report(for: mark, trigger: trigger)
                _ = try await Task.detached(priority: .utility) { try PlaybackDiagnostics.save(report) }.value
            } catch {
                playbackLog.error("Couldn’t save automatic dropout report. Error \((error as NSError).code).")
            }
        }
    }

    func markDropout(directory: URL? = nil) async {
        guard canMarkDropout, let mark = dropoutMark() else { return }
        capturingDropout = true
        defer { capturingDropout = false }
        do {
            try await Task.sleep(for: .seconds(3))
            let report = PlaybackDiagnostics.shared.report(for: mark)
            let file = try await Task.detached(priority: .utility) {
                try PlaybackDiagnostics.save(report, to: directory)
            }.value
            dropoutCapture = .success(file)
        } catch is CancellationError {
            return
        } catch {
            dropoutCapture = .failure(error)
        }
    }

    private func beginPolling(_ device: DLNARenderer, stream: URL) {
        let receiverName = device.name
        dlna.observe { [weak self] in
            var stream = stream
            var missed = 0
            var stoppedSamples = 0
            var lastPositionSample = ContinuousClock.now
            var recordedAdvance = false
            var lastObservedTransferFault = Date.distantPast
            var loggedPositionReset = false
            var unconfirmedHandoffSince: ContinuousClock.Instant?
            let controlWarning = "Playback controls couldn’t reach \(receiverName). SoundShelf is still serving the track."
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await Task.sleep(for: .seconds(missed >= 3 ? 3 : (playing || dlna.armed != nil ? 1 : 3)))
                    guard !outputBusy else { continue }
                    if playing, let relay = dlna.relay,
                       let fault = PlaybackDiagnostics.shared.recentTransferFault(stream: relay.traceID,
                                                                                since: lastObservedTransferFault) {
                        lastObservedTransferFault = fault.time
                        captureDropout(fault.trigger, at: fault.time)
                    }
                    let sample = try await device.playbackSample()
                    guard !Task.isCancelled else { return }
                    guard !outputBusy else { continue }
                    missed = 0
                    let queued = dlna.armed.flatMap { item in
                        item.stream.flatMap { sample.belongs(to: $0) ? item : nil }
                    }
                    PlaybackDiagnostics.shared.record(.receiverSample, stream: queued?.relay?.traceID ?? dlna.relay?.traceID,
                        sample: sample, expected: queued?.stream ?? stream)
                    if notice == controlWarning { notice = nil }
                    if let armedCast = dlna.armed, let nextStream = armedCast.stream, sample.belongs(to: nextStream) {
                        let pausedAtStart = playing && sample.pausedBeforeProgress
                        if pausedAtStart {
                            let began = unconfirmedHandoffSince ?? .now
                            unconfirmedHandoffSince = began
                            if began.duration(to: .now) < .seconds(2) { continue }
                        }
                        if sample.confirmsNativeHandoff(to: nextStream) {
                            guard adoptReceiverTrack(armedCast, sample: sample) else {
                                finishTrack()
                                return
                            }
                            stream = nextStream
                            stoppedSamples = 0
                            lastPositionSample = .now
                            recordedAdvance = false
                            loggedPositionReset = false
                            unconfirmedHandoffSince = nil
                            if pausedAtStart {
                                captureDropout(.receiverPaused)
                                dlna.interruptedPosition = 0
                                notice = "\(receiverName) paused before starting this track. Press Play to retry."
                                playbackLog.notice("Receiver paused before the queued track advanced.")
                            }
                        } else if sample.state == "PLAYING" {
                            let began = unconfirmedHandoffSince ?? .now
                            unconfirmedHandoffSince = began
                            if playing, began.duration(to: .now) >= .seconds(5) {
                                playbackLog.notice("Receiver reported the queued stream playing without progress. Starting it explicitly.")
                                finishTrack()
                                return
                            }
                            continue
                        }
                    } else {
                        unconfirmedHandoffSince = nil
                    }
                    if sample.state == "STOPPED" || sample.state == "NO_MEDIA_PRESENT" {
                        let nearEnd = length > 0 && position >= max(0.5, length - 3)
                        let stoppedOnNext = sample.confirmsStoppedHandoff(to: dlna.armed?.stream,
                            nearEnd: nearEnd || unconfirmedHandoffSince != nil)
                        guard sample.belongs(to: stream) || sample.state == "NO_MEDIA_PRESENT" || stoppedOnNext else { continue }
                        stoppedSamples += 1
                        if nearEnd && dlna.armed != nil && stoppedSamples < 3 { continue }
                        guard nearEnd || stoppedSamples >= 2 else { continue }
                        let wasPlaying = playing
                        playing = false
                        if wasPlaying {
                            let lastKnown = sample.belongs(to: stream)
                                ? sample.stoppedPosition(lastKnown: position, elapsed: lastPositionSample.duration(to: .now))
                                : position
                            if stoppedOnNext || (length > 0 && lastKnown >= max(0.5, length - 3)) {
                                if stoppedOnNext {
                                    playbackLog.notice("Receiver loaded the queued stream but stayed stopped. Starting it explicitly.")
                                }
                                finishTrack()
                                return
                            }
                            let traceID = dlna.relay?.traceID ?? "unknown"
                            let reportedPosition = sample.position.map { clock($0) } ?? "missing"
                            let trackMatch = sample.belongs(to: stream)
                            playbackLog.notice("Stream \(traceID, privacy: .public) interrupted: state=\(sample.state ?? "missing", privacy: .public), position=\(reportedPosition, privacy: .public), expected URI matches=\(trackMatch, privacy: .public), resume position=\(clock(lastKnown), privacy: .public).")
                            dlna.interruptedPosition = lastKnown
                            position = lastKnown
                            captureDropout(.receiverStopped)
                            notice = "\(device.name) stopped at \(clock(lastKnown)). Press Play to resume."
                        }
                    } else if sample.belongs(to: stream) {
                        stoppedSamples = 0
                        if let seconds = sample.position {
                            if seconds == 0, position >= 3 {
                                // The Denon can clear the clock before reporting that the current stream stopped.
                                if !loggedPositionReset {
                                    let priorPosition = clock(position)
                                    playbackLog.notice("Receiver reset its clock to zero on the same stream at \(priorPosition, privacy: .public). Holding the last position.")
                                    loggedPositionReset = true
                                }
                            } else {
                                loggedPositionReset = false
                                if sample.state == "PLAYING", seconds > position, let relay = dlna.relay {
                                    relay.noteReceiverProgress()
                                    if !recordedAdvance {
                                        playbackLog.notice("Stream \(relay.traceID, privacy: .public) playback advanced to \(seconds, privacy: .public)s.")
                                        recordedAdvance = true
                                    }
                                }
                                position = seconds
                                lastPositionSample = .now
                            }
                        }
                        if let duration = sample.duration, duration > 0, duration != length { length = duration }
                        if sample.state == "PLAYING" {
                            dlna.interruptedPosition = nil
                            if !playing { playing = true }
                        } else if sample.state == "PAUSED_PLAYBACK", playing {
                            captureDropout(.receiverPaused)
                            playing = false
                        }
                        await updateReceiverQueue(device)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    missed += 1
                    PlaybackDiagnostics.shared.record(.receiverPollFailed, stream: dlna.relay?.traceID)
                    if missed == 3 { notice = controlWarning }
                }
            }
        }
    }

    private func sendOutput(_ action: String, fields: [(String, String)] = [],
                            update: @escaping @MainActor () -> Void) {
        guard let renderer, !outputBusy else { return }
        deferringPlaybackRequests = true
        outputBusy = true
        Task {
            defer { finishDeferredReceiverCommand() }
            do {
                try await dlna.control(action, fields: fields, on: renderer)
                update()
            } catch {
                notice = error.localizedDescription
            }
        }
    }

}

func clock(_ time: Double?) -> String {
    guard let time, time.isFinite, time >= 0 else { return "–:––" }
    let seconds = Int(min(time, 86_400_000))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}


// SoundShelf dark palette.
private let canvas = Color(red: 0x29 / 255.0, green: 0x25 / 255.0, blue: 0x24 / 255.0)
private let surface = Color(red: 0x40 / 255.0, green: 0x3B / 255.0, blue: 0x36 / 255.0)
private let chrome = Color(red: 0x38 / 255.0, green: 0x2B / 255.0, blue: 0x24 / 255.0)
private let textColor = Color(red: 0xFD / 255.0, green: 0xF1 / 255.0, blue: 0xE1 / 255.0)
private let mutedText = Color(red: 0xD4 / 255.0, green: 0xBA / 255.0, blue: 0xA7 / 255.0)
private let selection = Color(red: 0xBB / 255.0, green: 0x84 / 255.0, blue: 0xFD / 255.0)

private let navigationHeight: CGFloat = 49
private let playerClearance: CGFloat = 96

private extension View {
    func frostedSurface<S: Shape>(in shape: S, shade: Color = canvas.opacity(0.28)) -> some View {
        background {
            shape.fill(.regularMaterial)
                .overlay { shape.fill(shade) }
        }
        .overlay {
            shape.stroke(
                LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.05)],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 0.75
            )
            .allowsHitTesting(false)
        }
    }

    func verticalEdgeFade(_ edge: CGFloat = 18) -> some View {
        mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: edge)
                Rectangle().fill(.black)
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: edge)
            }
        }
    }
}

private enum CatalogCover {
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    static func artwork(_ id: UUID, maxPixels: Int = 250) async -> NSImage? {
        let key = "cover-art-archive|\(id.uuidString)"
        guard let cgImage = await CoverCache.shared.cgImage(for: key, maxPixels: maxPixels, load: { await download(id) }) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private static func download(_ id: UUID, thumbnail: Bool = true) async -> Data? {
        let file = thumbnail ? "front-250" : "front"
        guard var url = URL(string: "https://coverartarchive.org/release-group/\(id.uuidString.lowercased())/\(file)") else { return nil }
        for _ in 0..<5 {
            let request = URLRequest(url: url, timeoutInterval: 6)
            guard let (bytes, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 200 {
                guard bytes.count <= 8_000_000, CGImageSourceCreateWithData(bytes as CFData, nil) != nil else { return nil }
                return bytes
            }
            if http.statusCode == 404, thumbnail, url.host != "coverartarchive.org" {
                return await download(id, thumbnail: false)
            }
            guard [301, 302, 303, 307, 308].contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let target = URL(string: location, relativeTo: url)?.absoluteURL,
                  var parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
                  let host = parts.host?.lowercased(),
                  host == "coverartarchive.org" || host == "archive.org" || host.hasSuffix(".archive.org"),
                  parts.user == nil, parts.password == nil, parts.port == nil,
                  parts.scheme == "https" || parts.scheme == "http" else { return nil }
            parts.scheme = "https"
            guard let destination = parts.url else { return nil }
            url = destination
        }
        return nil
    }
}

private struct HoverZoomModifier: ViewModifier {
    let enabled: Bool
    let reduceMotion: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        if enabled {
            content
                .scaleEffect(hovering && !reduceMotion ? 1.035 : 1)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: hovering)
                .onHover { hovering = $0 }
        } else {
            content
        }
    }
}

struct RecordArt: View {
    let id: String?
    let server: Server?
    var pixels = 360
    var release: HomeRelease? = nil
    var zoomsOnHover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artwork: NSImage?

    private var artworkKey: String? {
        let local = server.flatMap { server in id.map { server.root.absoluteString + "|" + server.username + "|" + $0 + "|\(pixels)" } }
        let parts = [local, release?.id].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "|")
    }

    var body: some View {
        LinearGradient(colors: [chrome, surface],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                if let artwork {
                    Image(nsImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .modifier(HoverZoomModifier(enabled: zoomsOnHover, reduceMotion: reduceMotion))
                } else {
                    GeometryReader { geometry in
                        let size = min(geometry.size.width, geometry.size.height)
                        ZStack {
                            ForEach(0..<6) { ring in
                                Circle()
                                    .stroke(selection.opacity(ring == 0 ? 0.4 : 0.15), lineWidth: 1)
                                    .frame(width: size * (0.22 + Double(ring) * 0.13))
                            }
                            Circle().fill(selection).frame(width: size * 0.085)
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(.white.opacity(0.09), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
            .task(id: artworkKey) {
                artwork = nil
                if let id, let server, let local = await server.artwork(id, size: pixels), !Task.isCancelled {
                    artwork = local
                    return
                }
                guard !Task.isCancelled, let catalog = release?.catalog,
                      let archived = await CatalogCover.artwork(catalog.id, maxPixels: pixels), !Task.isCancelled else { return }
                artwork = archived
            }
    }
}

@MainActor private struct ArtistCredit: View {
    let library: Library
    let name: String
    var id: String? = nil
    var catalogID: UUID? = nil
    var color = mutedText
    var beforeOpening: () -> Void = {}

    var body: some View {
        Button {
            beforeOpening()
            Task { await library.openArtist(name, id: id, catalogID: catalogID) }
        } label: {
            Text(name).lineLimit(1)
        }
        .buttonStyle(TextLinkButton())
        .foregroundStyle(color)
        .accessibilityLabel("Open artist \(name)")
        .help("Open artist \(name)")
    }
}

struct AudioLevelTrace: Sendable {
    static let samplesPerSecond = 40.0
    static let maximumDuration = 1_200.0
    static let maximumBytes = 96 * 1_024 * 1_024
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()
    private static let previewBytes = 1024 * 1024
    struct Window: Sendable {
        let bands: SIMD4<Float>
        let overall: Float
    }

    private let levels: [Window]
    private let windowsPerSecond: Double

    static func sample(_ url: URL) async -> Self? {
        let task = Task.detached(priority: .utility) {
            read(url, preview: false, cancelled: { Task.isCancelled })
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func sampleStream(_ source: URL, publishPreview: (@Sendable (Self) async -> Void)? = nil) async -> Self? {
        if let publishPreview, let initial = await download(source, preview: true) {
            if initial.complete { return initial.trace }
            await publishPreview(initial.trace)
        }
        guard !Task.isCancelled else { return nil }
        return await download(source, preview: false)?.trace
    }

    private static func download(_ source: URL, preview: Bool) async -> (trace: Self, complete: Bool)? {
        let download = AudioDownload()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var request = URLRequest(url: source, timeoutInterval: 10)
                if preview {
                    request.setValue("bytes=0-\(previewBytes - 1)", forHTTPHeaderField: "Range")
                    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                }
                let task = session.downloadTask(with: request) { url, response, error in
                    guard error == nil, let url, let response = response as? HTTPURLResponse,
                          let mime = response.mimeType, mime.hasPrefix("audio/") || mime == "application/octet-stream",
                          let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                          size > 0, size <= maximumBytes, !download.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let range = response.value(forHTTPHeaderField: "Content-Range") ?? ""
                    let isPrefix = preview && response.statusCode == 206 && range.hasPrefix("bytes 0-") && size <= previewBytes
                    let complete = response.statusCode == 200 || (isPrefix && range == "bytes 0-\(size - 1)/\(size)")
                    guard complete || isPrefix,
                          let trace = read(url, preview: !complete, cancelled: { download.isCancelled }) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: (trace, complete))
                }
                task.priority = URLSessionTask.lowPriority
                download.start(task)
            }
        } onCancel: {
            download.cancel()
        }
    }

    static func read(_ url: URL, preview: Bool, sampleLimit: Int? = nil, cancelled: () -> Bool) -> Self? {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        else { return nil }
        let format = file.processingFormat
        let rate = format.sampleRate
        guard (8_000...384_000).contains(rate), file.length > 0,
              Double(file.length) / rate <= maximumDuration else { return nil }
        let framesPerSample = max(1, Int((rate / samplesPerSecond).rounded()))
        let capacity = AVAudioFrameCount(framesPerSample * (preview || sampleLimit != nil ? 8 : 24))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        let step = max(1, Int(rate / 32_000))
        let cutoffs: SIMD4<Float> = [130, 550, 2_200, 0]
        let scale = Float(2 * Double.pi * Double(step) / rate)
        let smoothing = SIMD4<Float>(1 - exp(-cutoffs[0] * scale), 1 - exp(-cutoffs[1] * scale),
                                     1 - exp(-cutoffs[2] * scale), 0)
        let channelCount = Int(format.channelCount)
        var filters = Array(repeating: SIMD4<Float>.zero, count: channelCount)
        var levels: [Window] = []
        do {
            while file.framePosition < file.length, sampleLimit.map({ levels.count < $0 }) ?? true {
                if cancelled() { return nil }
                try file.read(into: buffer, frameCount: capacity)
                let count = Int(buffer.frameLength)
                guard count > 0, let channels = buffer.floatChannelData else { break }
                for first in stride(from: 0, to: count, by: framesPerSample) {
                    let end = min(count, first + framesPerSample)
                    var energy = SIMD4<Float>.zero
                    var totalEnergy: Float = 0
                    var samples = 0
                    for channel in 0..<channelCount {
                        var filter = filters[channel]
                        for frame in stride(from: first, to: end, by: step) {
                            let amplitude = channels[channel][frame]
                            filter += (SIMD4(repeating: amplitude) - filter) * smoothing
                            let bands = SIMD4(filter[0], filter[1] - filter[0],
                                              filter[2] - filter[1], amplitude - filter[2])
                            energy += bands * bands
                            totalEnergy += amplitude * amplitude
                            samples += 1
                        }
                        filters[channel] = filter
                    }
                    let divisor = Float(max(1, samples))
                    let average = energy / divisor
                    let bands = SIMD4(visibleLevel(average[0]), visibleLevel(average[1]),
                                      visibleLevel(average[2]), visibleLevel(average[3]))
                    let decibels = 10 * log10(max(1e-8, totalEnergy / divisor))
                    let overall = min(1, max(0, (decibels + 36) / 31))
                    levels.append(Window(bands: bands, overall: overall * overall))
                }
            }
        } catch {
            guard preview else { return nil }
        }
        return levels.isEmpty ? nil : Self(levels: levels, windowsPerSecond: rate / Double(framesPerSample))
    }

    private static func visibleLevel(_ energy: Float) -> Float {
        let decibels = 10 * log10(max(1e-8, energy))
        return min(1, max(0, (decibels + 46) / 43))
    }

    func window(at seconds: Double) -> Window? {
        guard seconds.isFinite, seconds >= 0, seconds < Self.maximumDuration else { return nil }
        let sample = seconds * windowsPerSecond
        let index = Int(sample)
        guard levels.indices.contains(index) else { return nil }
        let current = levels[index]
        let next = levels[min(index + 1, levels.count - 1)]
        let fraction = Float(sample - Double(index))
        return Window(bands: current.bands + (next.bands - current.bands) * fraction,
                      overall: current.overall + (next.overall - current.overall) * fraction)
    }
}

struct PlayingIndicatorClock {
    private var sampledAt = ContinuousClock.now
    private var sample = 0.0
    private var correction = 0.0

    mutating func sync(to position: Double, at now: ContinuousClock.Instant, easing: Bool) {
        let difference = self.position(at: now) - position
        correction = easing && abs(difference) <= 0.5 ? difference : 0
        sample = position
        sampledAt = now
    }

    func position(at now: ContinuousClock.Instant) -> Double {
        let elapsed = sampledAt.duration(to: now).components
        let seconds = max(0, Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
        return max(0, sample + min(seconds, 1.5) + correction * max(0, 1 - seconds / 0.65))
    }
}

enum PlayingIndicatorLevels {
    static func bars(trace: AudioLevelTrace?, position: Double, animationTime: Double) -> [Float] {
        if let trace, let current = trace.window(at: position) {
            // Smooth over roughly one sample on each side of the interpolated playhead.
            let early = trace.window(at: position - 0.025) ?? current
            let late = trace.window(at: position + 0.025) ?? current
            let bands = (early.bands + current.bands * 2 + late.bands) / 4
            let center = (early.overall + current.overall * 2 + late.overall) / 4
            return [center * (0.25 + 0.25 * bands[0]),
                    center * (0.48 + 0.29 * bands[1]),
                    center,
                    center * (0.48 + 0.29 * bands[2]),
                    center * (0.25 + 0.25 * bands[3])]
        }
        // A subdued pulse indicates playback while decoded samples are unavailable.
        func pulse(_ phase: Double) -> Float {
            Float(0.18 + 0.09 * sin(animationTime * 4.3 + phase))
        }
        return [pulse(0) * 0.5, pulse(0.9) * 0.7, pulse(1.35) * 1.25, pulse(1.8) * 0.7, pulse(2.7) * 0.5]
    }
}

@MainActor private struct PlaybackPositionReader<Content: View>: View {
    @ObservedObject var clock: PlaybackPosition
    @ViewBuilder let content: (Double) -> Content

    var body: some View { content(clock.seconds) }
}

private struct PlayingIndicator: View {
    let playing: Bool
    let visible: Bool
    let clock: PlaybackPosition
    let trace: AudioLevelTrace?
    var tint = selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playhead = PlayingIndicatorClock()

    private var animating: Bool { playing && visible && !reduceMotion }

    var body: some View {
        Group {
            if animating {
                PlaybackPositionReader(clock: clock) { position in
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                        let bars = PlayingIndicatorLevels.bars(trace: trace, position: playhead.position(at: .now),
                            animationTime: timeline.date.timeIntervalSinceReferenceDate)
                        Canvas { context, size in
                            let width = 1.8
                            let gap = 1.6
                            let totalWidth = Double(bars.count) * width + Double(bars.count - 1) * gap
                            var x = (size.width - totalWidth) / 2
                            for bar in bars {
                                let height = 2 + 16 * Double(bar)
                                let rect = CGRect(x: x, y: (size.height - height) / 2, width: width, height: height)
                                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .foreground)
                                x += width + gap
                            }
                        }
                    }
                    .onChange(of: position, initial: true) { old, new in
                        playhead.sync(to: new, at: .now, easing: old != new)
                    }
                }
            } else {
                Image(systemName: "waveform").font(.system(size: 14, weight: .medium))
            }
        }
        .foregroundStyle(tint.opacity(playing ? 1 : 0.70))
        .frame(width: 19, height: 19)
        .accessibilityHidden(true)
    }
}

private struct SubtleRow: ViewModifier {
    var fill: Color = .clear
    var pressed = false
    var showsKeyboardFocus = false
    var hoverColor = Color.white
    var cornerRadius: CGFloat = 10
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    private var highlight: Double {
        guard isEnabled else { return 0 }
        if pressed { return 0.56 }
        return hovered || showsKeyboardFocus && focused ? 0.34 : 0
    }

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: fill)
            }
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(hoverColor.opacity(highlight * 0.45))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: highlight)
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

struct SubtleButton: ButtonStyle {
    var row = false
    var prominent = false
    var framed = false
    var hoverColor = selection
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if row {
            configuration.label
                .modifier(SubtleRow(pressed: configuration.isPressed, showsKeyboardFocus: true, hoverColor: .white))
                .opacity(isEnabled ? 1 : 0.36)
        } else {
            configuration.label
                .padding(.horizontal, prominent || framed ? 12 : 0)
                .padding(.vertical, prominent || framed ? 5 : 0)
                .fontWeight(prominent ? .semibold : nil)
                .contentShape(Rectangle())
                .modifier(ButtonFeedback(pressed: configuration.isPressed,
                                         hoverColor: prominent ? .white : hoverColor,
                                         container: framed ? surface : nil))
        }
    }
}

private struct PrefetchAlbumOnHover: ViewModifier {
    let server: Server?
    let albumID: String
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering = $0 }
            .task(id: hovering) {
                guard hovering, let server else { return }
                do {
                    try await Task.sleep(for: .milliseconds(150))
                    _ = try await AlbumDetailCache.shared.detail(on: server, id: albumID)
                } catch {}
            }
    }
}

private struct TextLinkButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(ButtonFeedback(pressed: configuration.isPressed, underlined: true))
    }
}

private struct ButtonFeedback: ViewModifier {
    var pressed = false
    var underlined = false
    var hoverColor = selection
    var container: Color? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    func body(content: Content) -> some View {
        let active = isEnabled && (hovered || focused)
        content
            .underline(underlined && active)
            .opacity(isEnabled ? (pressed ? 0.72 : 1) : 0.38)
            .background {
                if let container {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(pressed ? textColor.opacity(0.24) : active ? textColor.opacity(0.14) : container)
                } else if !underlined {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(pressed ? Color.white.opacity(0.18) : active ? Color.white.opacity(0.10) : .clear)
                }
            }
            .scaleEffect(pressed && !reduceMotion && isEnabled ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: pressed)
            .onHover { hovered = $0 }
    }
}

private struct ControlTooltip: ViewModifier {
    let label: String
    var alignment: Alignment = .bottom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: alignment) {
                if visible {
                    Text(label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(textColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(surface, in: RoundedRectangle(cornerRadius: 5))
                        .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                        .fixedSize()
                        .alignmentGuide(.bottom) { _ in -4 }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
            }
            .onHover { value in
                hovered = value
                if !value {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.09)) { visible = false }
                }
            }
            .task(id: hovered) {
                guard hovered else { return }
                do {
                    try await Task.sleep(for: .milliseconds(450))
                    if hovered && !Task.isCancelled {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { visible = true }
                    }
                } catch {}
            }
    }
}

private struct MacOutput: Equatable {
    let name: String
    let symbol: String

    static func current() -> Self {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let device = number(kAudioHardwarePropertyDefaultOutputDevice, on: system), device != kAudioObjectUnknown else {
            return Self(name: "This Mac", symbol: "laptopcomputer")
        }
        var property = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: result))
        let status = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &result)
        let name = status == noErr ? (result?.takeRetainedValue() as String? ?? "This Mac") : "This Mac"
        let transport = number(kAudioDevicePropertyTransportType, on: device)
        let words = name.lowercased()
        if words.contains("airpods") {
            return Self(name: name, symbol: words.contains("max") ? "airpods.max" : "airpods")
        }
        if ["headphone", "headset", "earphone", "earbud", "buds"].contains(where: words.contains) ||
            number(kAudioDevicePropertyJackIsConnected, on: device, scope: kAudioDevicePropertyScopeOutput) == 1 {
            return Self(name: name, symbol: "headphones")
        }
        if transport == kAudioDeviceTransportTypeAirPlay { return Self(name: name, symbol: "airplay.audio") }
        if transport == kAudioDeviceTransportTypeBuiltIn {
            return Self(name: name, symbol: words.contains("macbook") ? "laptopcomputer" : "desktopcomputer")
        }
        return Self(name: name, symbol: "hifispeaker")
    }

    private static func number(_ selector: AudioObjectPropertySelector, on object: AudioObjectID,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var property = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectHasProperty(object, &property),
              AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}

@MainActor struct Shelf: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var windowActive
    @ObservedObject var library: Library
    @State private var importing = false
    @State private var connectionMode: ServerConnectionMode?
    @State private var choosingOutput = false
    @State private var showingServer = false
    @State private var macOutput = MacOutput.current()
    @State private var airPlayActive = false
    @State private var railHovered = false

    private let railWidth: CGFloat = 56
    private let expandedRailWidth: CGFloat = 168
    private let railInset: CGFloat = 12

    private var selectedOutput: MacOutput {
        if let renderer = library.renderer { return MacOutput(name: renderer.name, symbol: "hifispeaker") }
        if airPlayActive && macOutput.symbol != "airplay.audio" { return MacOutput(name: "AirPlay", symbol: "airplay.audio") }
        return macOutput
    }
    @State private var showingNowPlaying = false
    @State private var showingPlaylistBuilder = false
    @State private var namingPlaylist = false
    @State private var playlistName = ""
    @State private var playlistDraft: [Track] = []
    @State private var movingPlayhead = false
    @State private var playhead = 0.0
    @FocusState private var queueFocus: QueueFocus?

    private var libraryMotionVisible: Bool {
        windowActive && !showingNowPlaying && connectionMode == nil && !showingPlaylistBuilder
    }

    private var waveformAnalysisRequest: Library.WaveformRequest? {
        windowActive && library.playing && !reduceMotion ? library.waveformRequest : nil
    }

    private enum QueueRow: Hashable {
        case history(String), queued(UUID), autoplay(UUID)
    }

    private struct QueueFocus: Hashable {
        let row: QueueRow
        let expanded: Bool
    }


    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(library.recentRoutes, id: \.key) { route in
                    let active = route.key == library.route.key
                    LibraryPage(library: library, route: route, active: active,
                                motionVisible: active && libraryMotionVisible,
                                connect: { connectionMode = .existing }, addFiles: { importing = true },
                                buildPlaylist: { showingPlaylistBuilder = true })
                        .id(library.revision)
                        .opacity(active ? 1 : 0)
                        .zIndex(active ? 1 : 0)
                        .allowsHitTesting(active)
                        .disabled(!active)
                        .accessibilityElement(children: active ? .contain : .ignore)
                        .accessibilityHidden(!active)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.19), value: library.route.key)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) { header }
            .padding(.leading, railWidth + railInset * 2)
            .overlay(alignment: .leading) {
                sidebar
                    .padding(.leading, railInset)
                    .padding(.vertical, railInset)
            }
            .clipped()
        }
        .overlay(alignment: .bottomTrailing) {
            if let notice = library.notice {
                let shape = RoundedRectangle(cornerRadius: 14)
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(notice)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { library.notice = nil } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Dismiss notice")
                    .help("Dismiss")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 420, alignment: .leading)
                .frostedSurface(in: shape, shade: chrome.opacity(0.68))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
                .padding(.trailing, library.showQueue ? queueWidth + 28 : 18)
                .padding(.bottom, playerClearance + 10)
                .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            transport.padding(.bottom, 14)
        }
        .overlay(alignment: .trailing) {
            ZStack(alignment: .trailing) {
                if library.showQueue {
                    let shape = RoundedRectangle(cornerRadius: 22)
                    queuePanel(expanded: false) { library.showQueue = false }
                        .frostedSurface(in: shape, shade: chrome.opacity(0.55))
                        .shadow(color: .black.opacity(0.24), radius: 13, y: 5)
                        .padding(.trailing, 14)
                        .padding(.top, 12)
                        .padding(.bottom, playerClearance + 8)
                        .transition(reduceMotion ? .identity : .offset(x: 8, y: 0).combined(with: .opacity))
                }
            }
            .allowsHitTesting(library.showQueue)
            .accessibilityHidden(!library.showQueue)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.19), value: library.showQueue)
        }
        .allowsHitTesting(!showingNowPlaying && connectionMode == nil)
        .disabled(showingNowPlaying || connectionMode != nil)
        .accessibilityHidden(showingNowPlaying || connectionMode != nil)
        .foregroundStyle(textColor)
        .background(canvas)
        .preferredColorScheme(.dark)
        .tint(selection)
        .frame(minWidth: 900, minHeight: 590)
        .overlay {
            if let connectionMode {
                ConnectionSheet(library: library, mode: connectionMode) { self.connectionMode = nil }
            }
        }
        .sheet(isPresented: $showingPlaylistBuilder) {
            PlaylistBuilder(library: library).tint(selection).preferredColorScheme(.dark)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let audioURLs = urls.filter { $0.isFileURL }
            guard !audioURLs.isEmpty else { return false }
            Task { await library.importFiles(audioURLs) }
            return true
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await library.importFiles(urls) }
            case .failure: library.notice = "Couldn’t open the selected files."
            }
        }
        .overlay {
            if showingNowPlaying {
                ZStack {
                    Button(action: closePlayer) { Color.black.opacity(0.68) }
                        .buttonStyle(.plain)
                        .accessibilityHidden(true)
                    NowPlaying(library: library, selectedOutput: selectedOutput, close: closePlayer,
                               motionVisible: windowActive && !showingPlaylistBuilder,
                               outputPicker: { dismiss in outputPicker(close: dismiss) },
                               queue: { queuePanel(expanded: true, close: {}) },
                               newPlaylist: { track in
                                   playlistDraft = [track]
                                   playlistName = ""
                                   namingPlaylist = true
                               })
                        .padding(.horizontal, 32)
                        .padding(.vertical, 22)
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showingNowPlaying)
        .alert("New Playlist", isPresented: $namingPlaylist) {
            TextField("Playlist name", text: $playlistName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                let snapshot = playlistDraft
                Task { await library.saveQueue(snapshot, as: name) }
            }
            .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Save \(playlistDraft.count) \(playlistDraft.count == 1 ? "song" : "songs") to your music server.")
        }
        .alert("Dropout Report", isPresented: Binding(
            get: { library.dropoutCapture != nil },
            set: { if !$0 { library.dropoutCapture = nil } }
        )) {
            if case .success(let file) = library.dropoutCapture {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            }
            Button("Done", role: .cancel) {}
        } message: {
            if case .failure(let error) = library.dropoutCapture {
                Text("Couldn’t save the dropout report. \(error.localizedDescription)")
            } else {
                Text("Saved playback details. You can find the report in Finder.")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            library.savePlaybackCheckpoint()
        }
        .onChange(of: library.playbackQueue.currentID) { movingPlayhead = false }
        .task(id: waveformAnalysisRequest) {
            if let request = waveformAnalysisRequest {
                await library.prepareAudioLevels(for: request)
            }
        }
        .task { await library.restore() }
        .task { await library.restoreOutput() }
        .task(id: windowActive) {
            guard windowActive else { return }
            while !Task.isCancelled {
                let current = MacOutput.current()
                if macOutput != current { macOutput = current }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
        .onReceive(library.macAudioPlayer.publisher(for: \.isExternalPlaybackActive, options: [.initial, .new])) {
            airPlayActive = $0
        }
        .task(id: library.revision) { await library.loadHomeReleases() }
        .buttonStyle(SubtleButton())
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 25))
                .foregroundStyle(selection)
                .frame(width: 40)
                .accessibilityHidden(true)
                .padding(.bottom, 8)
            link(.home)
            link(.search).keyboardShortcut("f")
                .padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    link(.artists)
                    link(.albums)
                    link(.songs)
                    link(.genres)
                    link(.decades)
                    link(.folders)
                    link(.playlists)
                    link(.favorites)
                    link(.history)
                    link(.files)
                }
            }
            .scrollIndicators(.automatic)
            link(.settings).keyboardShortcut(",")
            serverStatusButton
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .frame(width: railHovered ? expandedRailWidth : railWidth, alignment: .leading)
        .clipShape(.rect(cornerRadius: 19))
        .background {
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .fill(chrome)
                .overlay {
                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .stroke(
                            LinearGradient(colors: [.white.opacity(0.12), .white.opacity(0.04)],
                                           startPoint: .top, endPoint: .bottom),
                            lineWidth: 0.75
                        )
                }
                .shadow(color: .black.opacity(0.35), radius: 13, y: 5)
        }
        .contentShape(.rect(cornerRadius: 19))
        .onHover { railHovered = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: railHovered)
    }

    private var serverStatusButton: some View {
        let connected = library.server != nil
        let name = library.serverName ?? library.server?.root.host ?? "Music Server"
        let status = connected ? "Connected" : library.restoring ? library.connectionStatus : "Disconnected"
        return Button {
            if connected { showingServer.toggle() }
            else { connectionMode = .existing }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(connected ? selection : Color.gray)
                    .frame(width: 7, height: 7)
                    .frame(width: 40, height: 25)
                Text(connected ? name : status)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .frame(width: 106, alignment: .leading)
                    .opacity(railHovered ? 1 : 0)
            }
            .frame(width: railHovered ? expandedRailWidth - 16 : 40, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(row: true))
        .accessibilityLabel("Music server")
        .accessibilityValue(connected ? "\(name), connected" : status)
        .help(connected ? "\(name) · Connected" : status)
        .popover(isPresented: $showingServer, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 8) {
                Text(name).font(.headline)
                Text(status).foregroundStyle(mutedText)
                if let address = library.server?.root.absoluteString {
                    Text(address).font(.callout).foregroundStyle(mutedText).textSelection(.enabled)
                }
                Button {
                    showingServer = false
                    connectionMode = .newUser
                } label: {
                    Text("Add User").frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 6)
                }
                .buttonStyle(SubtleButton(row: true))
                Button {
                    showingServer = false
                    connectionMode = .newServer
                } label: {
                    Text("Add Server").frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 6)
                }
                .buttonStyle(SubtleButton(row: true))
                Button {
                    showingServer = false
                    library.navigate(.page(.settings))
                } label: {
                    Text("Server Settings").frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 6)
                }
                .buttonStyle(SubtleButton(row: true))
            }
            .padding(15)
            .frame(minWidth: 215, maxWidth: 300, alignment: .leading)
        }
    }

    private func link(_ page: Library.Page) -> some View {
        let selected = library.section == page
        return Button {
            if page == .search { library.focusSearch() }
            else { library.navigate(.page(page)) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: page.icon)
                    .font(.system(size: 16, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? selection : textColor)
                    .frame(width: 40, height: 28)
                    .overlay(alignment: .leading) {
                        if selected {
                            Capsule()
                                .fill(selection)
                                .frame(width: 3, height: 15)
                                .padding(.leading, 2)
                        }
                    }
                Text(page.rawValue)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .fixedSize()
                    .opacity(railHovered ? 1 : 0)
            }
            .frame(width: railHovered ? expandedRailWidth - 16 : 40, alignment: .leading)
            .foregroundStyle(textColor)
            .background(selected ? selection.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(row: true))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selected)
        .accessibilityLabel(page.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(railHovered ? "" : page.rawValue)
    }

    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: 1) {
                chevron("chevron.left", label: "Back", action: library.goBack)
                    .disabled(library.backStack.isEmpty)
                    .keyboardShortcut("[")
                chevron("chevron.right", label: "Forward", action: library.goForward)
                    .disabled(library.forwardStack.isEmpty)
                    .keyboardShortcut("]")
                Text(library.route.title)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: library.route.title)
                    .font(.headline)
                    .lineLimit(1)
                    .padding(.leading, 4)
                    .padding(.trailing, 10)
            }
            .padding(.horizontal, 3)
            .frostedSurface(in: Capsule())

            Spacer()
            if library.route == .page(.files) {
                Button { importing = true } label: { Label("Add Files", systemImage: "plus") }
                    .keyboardShortcut("o")
            }
            Button { library.showQueue.toggle() } label: {
                Label("Queue", systemImage: "list.bullet.rectangle")
                    .foregroundStyle(textColor)
                    .padding(.horizontal, 13)
                    .frame(minHeight: 36)
                    .contentShape(Capsule())
            }
            .buttonStyle(SubtleButton(hoverColor: .white))
            .frostedSurface(in: Capsule())
            .keyboardShortcut("k")
            .accessibilityLabel("Show Queue")
            .modifier(ControlTooltip(label: "Show Queue", alignment: .bottomTrailing))
            .opacity(library.showQueue ? 0 : 1)
            .allowsHitTesting(!library.showQueue)
            .accessibilityHidden(library.showQueue)
        }
        .buttonStyle(SubtleButton())
        .padding(.horizontal, 24)
        .padding(.leading, railHovered ? expandedRailWidth - railWidth : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: railHovered)
        .frame(height: navigationHeight)
    }

    private func chevron(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 44, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton())
        .accessibilityLabel(label)
        .help(label)
    }

    private let queueWidth: CGFloat = 298

    private func queuePanel(expanded: Bool, close: @escaping () -> Void) -> some View {
        let queuedIDs = Set(library.queue.map { $0.track.id })
        let recent = Array(library.history.lazy.filter { !queuedIDs.contains($0.id) }.prefix(6))
        let rows = recent.reversed().map { QueueRow.history($0.id) }
            + library.queue.map { QueueRow.queued($0.id) }
            + library.autoplayPreview.map { QueueRow.autoplay($0.entry.id) }
        func revealCurrent(_ scroll: ScrollViewProxy, moveFocus: Bool = true) {
            let row = library.playbackQueue.currentID.map(QueueRow.queued) ?? rows.first
            if let row {
                scroll.scrollTo(row, anchor: .top)
                if moveFocus { queueFocus = QueueFocus(row: row, expanded: expanded) }
            }
        }

        let firstUpcoming = library.firstUpcoming
        let currentIndex = library.playbackQueue.currentIndex
        let hasUpcoming = firstUpcoming < library.queue.count
        let firstQueuedPlayedIndex = currentIndex.map { $0 > 0 ? 0 : nil } ?? nil
        let firstAutoplayID = library.autoplayPreview.first?.entry.id
        let firstUpcomingID = hasUpcoming ? library.queue[firstUpcoming].id : nil
        let firstHistoryID = recent.last?.id

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                if !expanded { QueueModeControls(library: library) }
                Spacer(minLength: 0)
                if hasUpcoming {
                    Button { library.clearUpcomingQueue() } label: {
                        Text("Clear").font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Clear Up Next")
                    .help("Clear Up Next")
                }
                if !library.savableQueue.isEmpty {
                    Button {
                        playlistDraft = library.savableQueue
                        playlistName = ""
                        namingPlaylist = true
                    } label: {
                        Image(systemName: "text.badge.plus").frame(width: 34, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Save Queue as Playlist")
                    .modifier(ControlTooltip(label: "Save Queue as Playlist", alignment: .bottomTrailing))
                }
                if !expanded && library.showQueue { closeQueueButton(close) }
            }
            .zIndex(1)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 11) {
                        ForEach(rows, id: \.self) { row in
                            let focus = QueueFocus(row: row, expanded: expanded)
                            switch row {
                            case .history(let id):
                                if id == firstHistoryID {
                                    queueSectionLabel("Played")
                                }
                                if let track = recent.first(where: { $0.id == id }) {
                                    queueTrackRow(track, focus: focus, played: true) { library.requestPlayback(.history(track)) }
                                }
                            case .queued(let id):
                                if let idx = library.playbackQueue.index(of: id) {
                                    if recent.isEmpty && idx == firstQueuedPlayedIndex {
                                        queueSectionLabel("Played")
                                    } else if idx == currentIndex {
                                        queueSectionLabel("Now Playing")
                                    } else if id == firstUpcomingID {
                                        queueSectionLabel("Up Next")
                                    }
                                    queueItem(at: idx, focus: focus)
                                }
                            case .autoplay(let id):
                                if id == firstAutoplayID {
                                    queueSectionLabel("Autoplay")
                                }
                                if let pick = library.autoplayPreview.first(where: { $0.entry.id == id }) {
                                    queueTrackRow(pick.track, focus: focus) {
                                        library.requestPlayback(.autoplay(pick.entry))
                                    }
                                }
                            }
                        }
                        if library.autoplayLoading && library.autoplayEnabled && library.repeatMode == .off {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Finding related songs…").font(.caption).foregroundStyle(mutedText)
                            }
                            .padding(.top, 4)
                        } else if library.queue.isEmpty && recent.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "music.note")
                                    .font(.title2)
                                Text("Queue is empty")
                                    .font(.callout)
                            }
                            .foregroundStyle(mutedText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 34)
                        }
                    }
                }
                .onAppear { if expanded || library.showQueue { revealCurrent(scroll) } }
                .onChange(of: library.playbackQueue.currentID) { _, _ in
                    if expanded || library.showQueue && !showingNowPlaying {
                        revealCurrent(scroll, moveFocus: queueFocus?.expanded == expanded)
                    }
                }
                .onChange(of: library.showQueue) { _, visible in
                    guard !expanded else { return }
                    if visible && !showingNowPlaying { revealCurrent(scroll) }
                    else if queueFocus?.expanded == false { queueFocus = nil }
                }
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { key in
                    let shortcuts: EventModifiers = [.command, .option, .control, .shift]
                    guard key.modifiers.isDisjoint(with: shortcuts), let focus = queueFocus, focus.expanded == expanded,
                          let index = rows.firstIndex(of: focus.row) else { return .ignored }
                    let destination = index + (key.key == .upArrow ? -1 : 1)
                    if rows.indices.contains(destination) {
                        let row = rows[destination]
                        scroll.scrollTo(row)
                        queueFocus = QueueFocus(row: row, expanded: expanded)
                    }
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard !expanded, library.showQueue else { return .ignored }
                    close()
                    return .handled
                }
            }
        }
        .padding(expanded ? 0 : 17)
        .frame(width: expanded ? nil : queueWidth)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func queueSectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(mutedText)
            .textCase(.uppercase)
            .padding(.top, 4)
    }

    private func queueItem(at row: Int, focus: QueueFocus) -> some View {
        let entry = library.queue[row]
        let current = entry.id == library.playbackQueue.currentID
        let upcoming = row >= library.firstUpcoming
        let track = entry.track
        return queueTrackRow(track, focus: focus, current: current, played: !current && !upcoming,
                             onRemove: upcoming ? { library.changeUpcoming(entry.id, by: nil) } : nil) {
            if current {
                library.requestPlayback(.current(entry.id, pause: library.playing || library.preparingCast))
            } else {
                library.requestPlayback(.queued(entry.id))
            }
        }
        .draggable(upcoming ? entry.id.uuidString : "")
        .dropDestination(for: String.self) { items, _ in
            guard upcoming, let raw = items.first, let draggedID = UUID(uuidString: raw) else { return false }
            library.moveUpcoming(draggedID, before: entry.id)
            return true
        }
        .contextMenu {
            if upcoming {
                Button("Move Up") { library.changeUpcoming(entry.id, by: -1) }
                    .disabled(row == library.firstUpcoming)
                Button("Move Down") { library.changeUpcoming(entry.id, by: 1) }
                    .disabled(row + 1 == library.queue.count)
                Divider()
                Button("Remove from Queue") { library.changeUpcoming(entry.id, by: nil) }
            }
        }
    }

    private func closeQueueButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark").frame(width: 34, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton())
        .accessibilityLabel("Close Queue")
        .modifier(ControlTooltip(label: "Close Queue", alignment: .bottomTrailing))
    }

    private func queueTrackRow(_ track: Track, focus: QueueFocus, current: Bool = false, played: Bool = false,
                               onRemove: (() -> Void)? = nil, play: @escaping () -> Void) -> some View {
        let action = current && library.playing ? "Pause" : "Play"
        let artSize: CGFloat = current ? 60 : 49
        return QueueRowHoverContainer(trackTitle: track.title, onRemove: onRemove) {
            Button(action: play) {
                RecordArt(id: track.coverArt, server: library.server, pixels: 120, zoomsOnHover: true)
                    .frame(width: artSize, height: artSize)
                    .overlay {
                        if current {
                            ZStack {
                                RoundedRectangle(cornerRadius: 9).fill(.black.opacity(0.59))
                                PlayingIndicator(playing: library.playing,
                                                 visible: focus.expanded
                                                    ? windowActive && !showingPlaylistBuilder
                                                    : library.showQueue && libraryMotionVisible,
                                                 clock: library.playbackPosition, trace: library.currentAudioLevels, tint: .white)
                                    .scaleEffect(1.12)
                            }
                            .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(SubtleButton())
            .accessibilityHidden(true)
            .disabled(!library.canRequestPlayback)
            VStack(alignment: .leading, spacing: 4) {
                Button(action: play) {
                    Text(track.title)
                        .font(current ? .headline : .callout.weight(.medium))
                        .underline(queueFocus == focus)
                        .foregroundStyle(current ? selection : textColor)
                        .lineLimit(current ? 2 : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TextLinkButton())
                .accessibilityLabel("\(action) \(track.title)")
                .accessibilityAddTraits(current ? .isSelected : [])
                .disabled(!library.canRequestPlayback)
                .focusable(library.canRequestPlayback)
                .focused($queueFocus, equals: focus)
                .focusEffectDisabled()
                .onKeyPress(.return) {
                    guard library.canRequestPlayback else { return .ignored }
                    play()
                    return .handled
                }
                if let artist = track.artist {
                    ArtistCredit(library: library, name: artist, id: track.artistId,
                                 color: mutedText)
                        .font(.caption)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .opacity(played ? 0.55 : 1)
        .modifier(SubtleRow(hoverColor: .white, cornerRadius: 12))
        .onTapGesture {
            if library.canRequestPlayback { play() }
        }
    }

    private func outputPicker(close: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Audio Output").font(.headline)
                Spacer()
                Button { Task { await library.scanOutputs() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(SubtleButton())
                .accessibilityLabel("Scan for DLNA Devices")
                .disabled(library.scanningOutputs)
            }
            outputRow(macOutput.name, systemImage: macOutput.symbol, destination: nil, close: close)
            if library.renderer == nil {
                HStack {
                    Text(airPlayActive ? "AirPlay (selected)" : "AirPlay")
                    Spacer()
                    AirPlayPicker(player: library.macAudioPlayer)
                        .frame(width: 26, height: 24)
                        .modifier(ButtonFeedback())
                }
            }
            Divider()
            Text("DLNA Speakers & Receivers").font(.caption.weight(.semibold)).foregroundStyle(mutedText)
            let available = library.outputs
            if available.isEmpty {
                if library.scanningOutputs {
                    ProgressView("Looking for devices…").controlSize(.small)
                } else if let error = library.outputError {
                    Text(error).font(.callout).foregroundStyle(mutedText)
                } else {
                    Text("No DLNA receivers found.")
                        .font(.callout).foregroundStyle(mutedText)
                }
            }
            ForEach(available) { device in
                outputRow(device.name, systemImage: "hifispeaker", destination: device, close: close)
            }
            if library.renderer != nil && library.receiverVolume == nil {
                Text("Receiver volume unavailable.").font(.caption).foregroundStyle(mutedText)
            }
        }
        .padding(16)
        .frame(width: 290)
        .task { await library.scanOutputs(reuseRecent: true) }
    }

    private func outputRow(_ name: String, systemImage: String, destination: DLNARenderer?, close: @escaping () -> Void) -> some View {
        let selected = library.renderer?.id == destination?.id && (destination != nil || !airPlayActive)
        return Button {
            library.selectOutput(destination)
            close()
        } label: {
            HStack {
                Label(name, systemImage: systemImage)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(selection) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(row: true))
        .disabled(!library.canSelectOutput)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func openPlayer(openingLyrics: Bool = false) {
        if openingLyrics {
            UserDefaults.standard.set("lyrics", forKey: "expanded-player-panel")
        }
        showingNowPlaying = true
    }

    private func closePlayer() {
        showingNowPlaying = false
    }

    private var transport: some View {
        let busyLabel: String? = library.preparingCast
            ? "Preparing audio…"
            : (library.restoringOutput ? "Connecting output…" : (library.outputBusy ? "Sending to \(selectedOutput.name)…" : nil))
        return HStack(spacing: 16) {
            HStack(spacing: 10) {
                Button { openPlayer() } label: {
                    RecordArt(id: library.current?.coverArt, server: library.server, pixels: 120, zoomsOnHover: true)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(SubtleButton())
                .disabled(library.current == nil)
                .accessibilityLabel("Open Now Playing")
                .help("Open Now Playing")
                VStack(alignment: .leading, spacing: 3) {
                    Button { openPlayer() } label: {
                        Text(library.current?.title ?? "No track").fontWeight(.semibold).lineLimit(1)
                    }
                    .buttonStyle(SubtleButton())
                    .disabled(library.current == nil)
                    .help(library.current?.title ?? "")
                    if let busyLabel {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text(busyLabel).font(.caption).foregroundStyle(mutedText).lineLimit(1)
                        }
                    } else if let track = library.current, let artist = track.artist {
                        ArtistCredit(library: library, name: artist, id: track.artistId).font(.caption)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minWidth: 178, maxWidth: 260, alignment: .leading)
            VStack(spacing: 5) {
                PlayerTransport(library: library, expanded: false)
                PlaybackPositionReader(clock: library.playbackPosition) { position in
                    HStack(spacing: 8) {
                        Text(clock(movingPlayhead ? playhead : position))
                            .frame(width: 44, alignment: .trailing)
                        AccentSlider(value: Binding(
                            get: { movingPlayhead ? playhead : position },
                            set: { value in
                                if movingPlayhead { playhead = value }
                                else { library.seek(value) }
                            }
                        ), range: 0...max(library.length, 1), label: "Playback Position", step: 1,
                           smoothing: library.playing ? (library.renderer == nil ? 0.20 : 0.88) : 0) { editing in
                            if editing { playhead = library.position }
                            else { library.seek(playhead) }
                            movingPlayhead = editing
                        }
                        .id(library.current?.id)
                        .disabled(library.length <= 0 || library.outputBusy)
                        Text(clock(library.length > 0 ? library.length : nil))
                            .frame(width: 44, alignment: .leading)
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(mutedText)
                if let details = library.streamDetails?.text ?? library.sourceDetails?.text {
                    Text(library.streamDetails?.text == nil ? "Source \(details)" : details)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(mutedText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.07), in: Capsule())
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
            HStack(spacing: 14) {
                Button { openPlayer(openingLyrics: true) } label: {
                    Image(systemName: "quote.bubble")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubtleButton())
                .accessibilityLabel("Lyrics")
                .help("Lyrics")
                .disabled(library.current == nil)
                HStack(spacing: 8) {
                    PlayerVolume(library: library).frame(width: 62)
                    Button {
                        choosingOutput.toggle()
                    } label: {
                        Image(systemName: selectedOutput.symbol)
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 36, height: 36)
                            .foregroundStyle(library.renderer == nil ? textColor : selection)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Audio Output: \(selectedOutput.name)")
                    .help(library.restoringOutput ? "Restoring audio output…" : selectedOutput.name)
                    .popover(isPresented: $choosingOutput, arrowEdge: .top) { outputPicker { choosingOutput = false } }
                }
                .frame(width: 106)
            }
            .frame(width: 178, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .frame(minWidth: 650, maxWidth: 820)
        .padding(.horizontal, 20)
        .frostedSurface(in: RoundedRectangle(cornerRadius: 23), shade: chrome.opacity(0.22))
        .contentShape(RoundedRectangle(cornerRadius: 23))
    }
}

private struct QueueRowHoverContainer<Content: View>: View {
    let trackTitle: String
    let onRemove: (() -> Void)?
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rowHovered = false
    @State private var removeHovered = false

    var body: some View {
        HStack(spacing: 11) {
            content()
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(removeHovered ? textColor : mutedText)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(removeHovered ? Color.white.opacity(0.18) : Color.white.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .scaleEffect(removeHovered && !reduceMotion ? 1.08 : 1)
                .opacity(rowHovered ? 1 : 0)
                .allowsHitTesting(rowHovered)
                .onHover { removeHovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: rowHovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: removeHovered)
                .accessibilityLabel("Remove \(trackTitle) from Queue")
                .help("Remove from Queue")
            }
        }
        .onHover { rowHovered = $0 }
    }
}

private struct QueueOutsideClickRegion: NSViewRepresentable {
    let dismiss: () -> Void

    func makeNSView(context: Context) -> QueueOutsideClickView { QueueOutsideClickView() }

    func updateNSView(_ view: QueueOutsideClickView, context: Context) {
        view.dismiss = dismiss
    }

    static func dismantleNSView(_ view: QueueOutsideClickView, coordinator: ()) {
        view.stopMonitoring()
    }
}

private final class QueueOutsideClickView: NSView {
    var dismiss: (() -> Void)?
    private var clickMonitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stopMonitoring()
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // Observe clicks without laying a hit target over the scrollable page.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, let window, window === event.window, let content = window.contentView,
                  content.bounds.contains(content.convert(event.locationInWindow, from: nil)),
                  !bounds.contains(convert(event.locationInWindow, from: nil)),
                  let dismiss else { return event }
            dismiss()
            return event
        }
    }

    func stopMonitoring() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
    }
}

private struct JumpRailTrackingRegion: NSViewRepresentable {
    let rowHeight: CGFloat
    let rowCount: Int
    let active: Bool
    let onHover: (Int?) -> Void

    func makeNSView(context: Context) -> JumpRailTrackingView { JumpRailTrackingView() }

    func updateNSView(_ view: JumpRailTrackingView, context: Context) {
        view.rowHeight = rowHeight
        view.rowCount = rowCount
        view.onHover = onHover
        view.setActive(active)
    }

    static func dismantleNSView(_ view: JumpRailTrackingView, coordinator: ()) {
        view.stopMonitoring()
    }
}

final class JumpRailTrackingView: NSView {
    var rowHeight: CGFloat = 0
    var rowCount = 0
    var onHover: ((Int?) -> Void)?
    private var pointerArea: NSTrackingArea?
    private var moveMonitor: Any?
    private var isActive = false
    private var lastHover: Int?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            startMonitoringIfNeeded()
        } else {
            stopMonitoring()
            if lastHover != nil {
                lastHover = nil
                onHover?(nil)
            }
        }
    }

    func stopMonitoring() {
        if let moveMonitor {
            NSEvent.removeMonitor(moveMonitor)
            self.moveMonitor = nil
        }
    }

    private func startMonitoringIfNeeded() {
        guard isActive, moveMonitor == nil, let window else { return }
        window.acceptsMouseMovedEvents = true
        // Observe the window’s moves even when a SwiftUI button owns the hit region.
        moveMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            if let self, self.isActive, self.window === event.window { self.updateHover(with: event) }
            return event
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        stopMonitoring()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        startMonitoringIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerArea { removeTrackingArea(pointerArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerArea = area
    }

    override func mouseEntered(with event: NSEvent) { if isActive { updateHover(with: event) } }
    override func mouseExited(with event: NSEvent) {
        if lastHover != nil {
            lastHover = nil
            onHover?(nil)
        }
    }

    private func updateHover(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let next: Int?
        if rowHeight > 0, bounds.contains(point) {
            let index = Int((point.y - bounds.minY) / rowHeight)
            next = (0..<rowCount).contains(index) ? index : nil
        } else {
            next = nil
        }
        if lastHover != next {
            lastHover = next
            onHover?(next)
        }
    }

}

struct JumpRailLayout {
    let heights: [CGFloat]
    let fontSizes: [CGFloat]

    init(rowHeight: CGFloat, count: Int, hovered: Int?) {
        var heights = Array(repeating: rowHeight, count: count)
        let baseFontSize = min(11, rowHeight * 0.91)
        let weights: [CGFloat] = (0..<count).map { index in
            guard let hovered else { return 1 }
            switch abs(index - hovered) {
            case 0: return 2.65
            case 1: return 2.05
            case 2: return 1.62
            case 3: return 1.28
            default: return 1
            }
        }
        if let hovered, heights.indices.contains(hovered) {
            let above = 0..<hovered
            let below = (hovered + 1)..<count
            let total = rowHeight * CGFloat(count)
            let focusHeight = rowHeight * weights[hovered]
            let half = focusHeight / 2
            let center = rowHeight * (CGFloat(hovered) + 0.5)
            // Keep the focused letter aligned with its resting position when there is room.
            let spaceAbove = min(max(center - half, rowHeight * 0.55 * CGFloat(above.count)),
                                 total - focusHeight - rowHeight * 0.55 * CGFloat(below.count))
            heights[hovered] = focusHeight
            for (indices, space) in [(above, spaceAbove), (below, total - focusHeight - spaceAbove)] {
                let weight = weights[indices].reduce(0, +)
                for index in indices { heights[index] = space * weights[index] / weight }
            }
        }
        self.heights = heights
        fontSizes = zip(weights, heights).map { weight, height in
            min(28, baseFontSize * weight, height * 0.96)
        }
    }
}

private enum AlphabeticalIndex {
    struct Entry<Item: Identifiable & Sendable>: Sendable {
        let item: Item
        let letter: String
        let searchable: String
    }

    static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ#").map(String.init)
    static let alphabetSet = Set(alphabet)

    static func folded(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    static func build<Item: Identifiable & Sendable>(_ snapshot: [(Item, String, String)]) -> [Entry<Item>] {
        snapshot.sorted {
            $0.1.localizedStandardCompare($1.1) == .orderedAscending
        }.map { item, title, extra in
            let normalized = folded(title)
            let first = normalized.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1).uppercased()
            let letter = alphabetSet.contains(first) ? first : "#"
            return Entry(item: item, letter: letter, searchable: normalized + " " + folded(extra))
        }
    }
}

@MainActor private struct AlphabeticalBrowser<Item: Identifiable & Sendable, Rows: View>: View {
    let title: String
    let items: [Item]
    let name: KeyPath<Item, String>
    let detail: (Item) -> String
    let active: Bool
    let loading: Bool
    let failure: String?
    let retry: () -> Void
    @ViewBuilder let rows: ([Item], [Item], Int) -> Rows

    private struct Section: Identifiable {
        let id: String
        let items: [Item]
        let offset: Int
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveringLetter: Int?
    @State private var query = ""
    @State private var index: [AlphabeticalIndex.Entry<Item>] = []
    @State private var sections: [Section] = []
    @State private var ordered: [Item] = []
    @State private var letters = Set<String>()
    @State private var filterRevision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(mutedText)
                    .accessibilityHidden(true)
                TextField("Search \(title.lowercased())", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(SubtleButton())
                        .accessibilityLabel("Clear Search")
                }
            }
            .padding(10)
            .background(surface, in: RoundedRectangle(cornerRadius: 9))

            if let failure {
                HStack {
                    Label(failure, systemImage: "exclamationmark.circle")
                    Button("Retry", action: retry).buttonStyle(SubtleButton())
                }
            }
            if loading {
                ProgressView(items.isEmpty ? "Loading \(title.lowercased())…" : "Loading more \(title.lowercased())…")
                    .controlSize(.small)
            }
            if !sections.isEmpty {
                results
            } else if !loading && failure == nil {
                Text(query.isEmpty ? "No \(title.lowercased())" : "No matches")
                    .foregroundStyle(mutedText)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 29)
        .padding(.top, 27 + navigationHeight)
        .padding(.bottom, 12)
        .frame(maxWidth: 1200, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity)
        .task(id: items.count) {
            let snapshot = items.map { ($0, $0[keyPath: name], detail($0)) }
            let built = await Task.detached(priority: .userInitiated) {
                AlphabeticalIndex.build(snapshot)
            }.value
            guard !Task.isCancelled else { return }
            index = built
            filter()
        }
        .task(id: query) {
            if !query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            filter()
        }
    }

    private var results: some View {
        ScrollViewReader { proxy in
            HStack(alignment: .top, spacing: 10) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(sections) { section in
                            LazyVStack(alignment: .leading, spacing: 5) {
                                Text(section.id)
                                    .font(.headline)
                                    .foregroundStyle(mutedText)
                                    .accessibilityAddTraits(.isHeader)
                                rows(section.items, ordered, section.offset)
                            }
                            .id(section.id)
                        }
                    }
                }
                .contentMargins(.bottom, playerClearance, for: .scrollContent)
                .onChange(of: filterRevision) {
                    if !query.isEmpty, let first = sections.first { proxy.scrollTo(first.id, anchor: .top) }
                }
                GeometryReader { geometry in
                    let height = min(17, geometry.size.height / CGFloat(AlphabeticalIndex.alphabet.count))
                    let effectiveHover = hoveringLetter.flatMap {
                        AlphabeticalIndex.alphabet.indices.contains($0) && letters.contains(AlphabeticalIndex.alphabet[$0]) ? $0 : nil
                    }
                    let layout = JumpRailLayout(rowHeight: height, count: AlphabeticalIndex.alphabet.count, hovered: effectiveHover)
                    VStack(spacing: 0) {
                        ForEach(AlphabeticalIndex.alphabet.indices, id: \.self) { index in
                            let letter = AlphabeticalIndex.alphabet[index]
                            let available = letters.contains(letter)
                            Button {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.30)) {
                                    proxy.scrollTo(letter, anchor: .top)
                                }
                            } label: {
                                Text(letter)
                                    .font(.system(size: layout.fontSizes[index], weight: .semibold, design: .monospaced))
                                    .foregroundStyle(letterColor(at: index, available: available))
                                    .frame(width: 40, height: layout.heights[index])
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(SubtleButton())
                            .disabled(!available)
                            .accessibilityLabel(letter == "#" ? "Jump to numbers and symbols" : "Jump to \(letter)")
                        }
                    }
                    .background {
                        JumpRailTrackingRegion(rowHeight: height, rowCount: AlphabeticalIndex.alphabet.count, active: active) { target in
                            if hoveringLetter != target { hoveringLetter = target }
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { drag in
                                guard height > 0 else { return }
                                let idx = max(0, min(AlphabeticalIndex.alphabet.count - 1, Int(drag.location.y / height)))
                                if hoveringLetter != idx { hoveringLetter = idx }
                                let letter = AlphabeticalIndex.alphabet[idx]
                                if letters.contains(letter) {
                                    proxy.scrollTo(letter, anchor: .top)
                                }
                            }
                            .onEnded { _ in hoveringLetter = nil }
                    )
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: effectiveHover)
                }
                .frame(width: 40)
                .padding(.bottom, playerClearance)
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                    hoveringLetter = nil
                }
            }
        }
    }

    private func letterColor(at index: Int, available: Bool) -> Color {
        guard available else { return mutedText.opacity(0.5) }
        return hoveringLetter == index ? textColor : selection
    }

    private func filter() {
        let needle = AlphabeticalIndex.folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let found = index.filter { needle.isEmpty || $0.searchable.contains(needle) }
        let groups = Dictionary(grouping: found, by: \.letter)
        var offset = 0
        sections = AlphabeticalIndex.alphabet.compactMap { letter in
            guard let group = groups[letter] else { return nil }
            let entries = group.map(\.item)
            let section = Section(id: letter, items: entries, offset: offset)
            offset += entries.count
            return section
        }
        ordered = sections.flatMap(\.items)
        letters = Set(groups.keys)
        filterRevision += 1
    }
}

@MainActor private struct AlbumCard: View {
    let album: Album
    let server: Server?
    let canPlay: Bool
    let onOpen: () -> Void
    let onPlay: () -> Void
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Button(action: onOpen) {
                    RecordArt(id: album.coverArt, server: server, zoomsOnHover: true)
                        .aspectRatio(1, contentMode: .fit)
                }
                .buttonStyle(.plain)
                .help(album.name)
                if hovered && canPlay {
                    Button(action: onPlay) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(selection, in: Circle())
                            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                    }
                    .buttonStyle(SubtleButton())
                    .padding(8)
                    .accessibilityLabel("Play \(album.name)")
                    .help("Play \(album.name)")
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .onHover { hovered = $0 }
            Button(action: onOpen) {
                Text(album.name).font(.callout.weight(.semibold)).foregroundStyle(textColor).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(TextLinkButton())
            .help(album.name)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

@MainActor private struct LibraryPage: View {
    @Environment(\.appearsActive) private var windowActive
    @ObservedObject var library: Library
    let route: Library.Route
    let active: Bool
    let motionVisible: Bool
    let connect: () -> Void
    let addFiles: () -> Void
    let buildPlaylist: () -> Void
    @State private var detailArtist: Artist?
    @State private var detailArtists: [Artist] = []
    @State private var detailArtwork: NSImage?
    @State private var detailCoverID: String?
    @State private var genreShowsSongs = false
    @State private var playlistTargetTrack: Track?

    private var backdropCoverID: String? {
        switch route {
        case .album(let album): album.coverArt ?? detailCoverID
        case .artist(let artist): artist.coverArt ?? detailArtist?.coverArt
        default: nil
        }
    }
    private enum ArtistAction { case play, shuffle, queue, radio }
    @State private var artistAction: ArtistAction?
    @State private var releaseCatalog: ReleaseCatalog.Result?
    @State private var checkingArtistReleases = false
    @State private var artistCatalogLoaded = false
    @State private var topArtistSongs: [Track] = []
    @State private var mostPlayedArtistSongs: [Track] = []
    @State private var featuredArtistAlbums: [Album] = []
    @State private var similarArtists: [Artist] = []
    @State private var similarFromGenres = false
    @State private var albums: [Album] = []
    @State private var playlists: [MusicPlaylist] = []
    @State private var recentAlbums: [Album] = []
    @State private var homePlaylistError = false
    @State private var homePlaylistRetry = 0
    @State private var genres: [LibraryGenre] = []
    @State private var directories: [Artist] = []
    @State private var folderEntries: [Track] = []
    @State private var artists: [Artist] = []
    @State private var songs: [Track] = []
    @State private var offset = 0
    @State private var more = false
    @State private var busy = false
    @State private var hasLoadedPage = false
    @State private var failure: String?
    @FocusState private var searchFocused: Bool
    @State private var searchSubmission = 0
    @State private var immediateSearch = false
    @State private var resultsQuery: String?
    private let batch = 60

    private var searchQuery: String {
        library.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct SearchRequest: Equatable {
        let query: String
        let submission: Int
    }

    private var loadingPage: Bool {
        if route == .page(.home) { return !hasLoadedPage && library.server != nil }
        return busy || (!hasLoadedPage && library.server != nil && route.needsServer)
    }

    var body: some View {
        pageScroll
        .background(alignment: .top) {
            switch route {
            case .album, .artist: detailBackdrop
            default: EmptyView()
            }
        }
        .background(canvas)
        .task(id: backdropCoverID) {
            guard let server = library.server, let cover = backdropCoverID else { return }
            if let preview = await server.artwork(cover, size: 360), !Task.isCancelled {
                detailArtwork = preview
            }
        }
        .task(id: hasLoadedPage ? backdropCoverID : nil) {
            guard hasLoadedPage, let server = library.server, let cover = backdropCoverID,
                  let artwork = await server.artwork(cover, size: 1000), !Task.isCancelled else { return }
            detailArtwork = artwork
        }
        .task(id: similarArtists.compactMap(\.coverArt)) {
            guard let server = library.server else { return }
            let covers = Set(similarArtists.compactMap(\.coverArt))
            await withTaskGroup(of: Void.self) { group in
                for cover in covers {
                    group.addTask { _ = await server.coverData(cover, size: 180) }
                }
            }
        }
        .task { await loadArtistHighlights() }
        .task { await loadArtistTopSongs() }
        .task(id: artistCatalogLoaded ? albums.map(\.id) : nil) {
            guard artistCatalogLoaded else { return }
            await loadSimilarArtistsFromGenres()
        }
        .task(id: artistCatalogLoaded ? albums.map(\.id) : nil) {
            guard artistCatalogLoaded else { return }
            await loadArtistLibrarySections()
        }
        .task(id: route == .page(.search) ? SearchRequest(query: searchQuery, submission: searchSubmission) : nil) {
            if route == .page(.search) { await runSearch(searchQuery) }
        }
        .sheet(item: $playlistTargetTrack) { song in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Add “\(song.title)” to Playlist").font(.headline).lineLimit(1)
                    Spacer()
                    Button("Done") { playlistTargetTrack = nil }
                        .buttonStyle(SubtleButton())
                        .keyboardShortcut(.cancelAction)
                }
                PlaylistChooser(library: library, song: song) { name in
                    library.notice = "Added “\(song.title)” to \(name)."
                    playlistTargetTrack = nil
                }
            }
            .padding(16)
            .frame(minWidth: 300)
            .tint(selection)
            .preferredColorScheme(.dark)
        }
    }

    private var pageScroll: some View {
        Group {
            if library.server != nil {
                switch route {
                case .page(.artists):
                    indexed(artists, name: \.name) { section, _, _ in
                        ForEach(section) { artist in
                            Button { library.navigate(.artist(artist)) } label: {
                                indexRow(title: artist.name, subtitle: artist.albumCount.map { "\($0) \($0 == 1 ? "album" : "albums")" },
                                         cover: artist.coverArt)
                            }
                            .buttonStyle(SubtleButton(row: true))
                        }
                    }
                case .page(.albums):
                    indexed(albums, name: \.name, detail: { $0.artist ?? "" }) { section, _, _ in
                        ForEach(section) { album in
                            HStack(spacing: 12) {
                                Button { library.navigate(.album(album)) } label: {
                                    RecordArt(id: album.coverArt, server: library.server, pixels: 120, zoomsOnHover: true)
                                        .frame(width: 42, height: 42)
                                }
                                .buttonStyle(SubtleButton())
                                .accessibilityLabel("Open album \(album.name)")
                                VStack(alignment: .leading, spacing: 3) {
                                    Button { library.navigate(.album(album)) } label: {
                                        Text(album.name).font(.callout.weight(.semibold)).lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(TextLinkButton())
                                    albumCreditLinks(album).font(.caption)
                                }
                                Button { library.navigate(.album(album)) } label: {
                                    Image(systemName: "chevron.right").font(.caption)
                                        .foregroundStyle(mutedText)
                                        .frame(width: 18, height: 28)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(SubtleButton())
                                .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .modifier(SubtleRow(cornerRadius: 11))
                            .modifier(PrefetchAlbumOnHover(server: library.server, albumID: album.id))
                            .onTapGesture { library.navigate(.album(album)) }
                            .contextMenu { albumContextMenu(album) }
                        }
                    }
                case .page(.songs):
                    indexed(songs, name: \.title, detail: { [$0.artist, $0.album].compactMap { $0 }.joined(separator: " ") }) {
                        section, ordered, start in tracks(section, allTracks: ordered, sectionOffset: start)
                    }
                default: standardPageScroll
                }
            } else {
                standardPageScroll
            }
        }
        .task(id: route == .page(.home) ? library.history.prefix(48).map(\.id) : []) {
            guard route == .page(.home), let server = library.server else { return }
            let albums = await server.recentlyPlayedAlbums(from: library.history)
            if !Task.isCancelled { recentAlbums = albums }
        }
        .task(id: route == .page(.home) ? [library.playlistRevision, homePlaylistRetry] : []) {
            guard route == .page(.home), let server = library.server else { return }
            homePlaylistError = false
            do {
                let available = try await server.request("getPlaylists").playlists?.playlist ?? []
                if !Task.isCancelled { playlists = available }
            } catch {
                if !Task.isCancelled { homePlaylistError = true }
            }
        }
        .task(id: artistAction) {
            if let artistAction { await performArtistAction(artistAction) }
        }
        .task(id: active ? windowActive : nil) {
            guard route == .page(.home), active, library.server != nil else { return }
            repeat {
                while busy && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                guard !Task.isCancelled else { return }
                await refreshRecentlyAdded()
                guard windowActive else { return }
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
            } while !Task.isCancelled
        }
        .task(id: pageLoadKey) {
            guard route != .page(.search), route != .page(.home) else { return }
            while busy && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(25))
            }
            if !Task.isCancelled { await loadPage(more: false) }
        }
        .onChange(of: active) {
            if !active { searchFocused = false }
        }
    }

    private var pageLoadKey: Int {
        switch route {
        case .genre: return genreShowsSongs ? 1 : 0
        case .playlist, .page(.playlists): return library.playlistRevision
        case .page(.favorites): return library.favoriteRevision
        default: return 0
        }
    }

    private func indexed<Item: Identifiable & Sendable, Rows: View>(
        _ items: [Item], name: KeyPath<Item, String>, detail: @escaping (Item) -> String = { _ in "" },
        @ViewBuilder rows: @escaping ([Item], [Item], Int) -> Rows
    ) -> some View {
        AlphabeticalBrowser(title: route.title, items: items, name: name, detail: detail, active: active,
                            loading: loadingPage, failure: failure, retry: { Task { await refresh() } }, rows: rows)
    }

    private func indexRow(title: String, subtitle: String?, cover: String?) -> some View {
        HStack(spacing: 12) {
            RecordArt(id: cover, server: library.server, pixels: 120, zoomsOnHover: true)
                .frame(width: 42, height: 42)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.semibold)).lineLimit(1)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(mutedText).lineLimit(1) }
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(mutedText).accessibilityHidden(true)
        }
        .padding(7)
        .contentShape(Rectangle())
    }

    private var standardPageScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                if let failure {
                    HStack {
                        Label(failure, systemImage: "exclamationmark.circle")
                            .font(.callout)
                        Spacer()
                        if route != .page(.settings) {
                            Button("Retry") { Task { await refresh() } }.buttonStyle(SubtleButton())
                        }
                    }
                    .padding(12)
                    .background(selection.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
                if route.needsServer && library.server == nil {
                    pageTitle(route.title)
                    if library.restoring {
                        serverConnectionButton
                    } else {
                        empty("Connect your library", text: "Browse your music from a Navidrome or Subsonic server.", icon: "externaldrive")
                        serverConnectionButton
                    }
                } else {
                    content
                }
            }
            .padding(.horizontal, 29)
            .padding(.vertical, 27)
            .frame(maxWidth: 1200, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .contentMargins(.top, navigationHeight, for: .scrollContent)
        .contentMargins(.bottom, playerClearance, for: .scrollContent)
    }

    @ViewBuilder private var content: some View {
        switch route {
        case .page(.home):
            if library.server == nil {
                disconnectedLibrary
            } else if albums.isEmpty && !loadingPage && failure == nil {
                empty("No albums yet", text: nil, icon: "square.stack")
                Button("Browse Albums") { library.navigate(.page(.albums)) }.buttonStyle(SubtleButton(framed: true))
            }
            if !recentAlbums.isEmpty {
                HStack(alignment: .center) {
                    groupHeading("Recently Played", destination: .history)
                    Spacer()
                    let remoteSeeds = library.history.prefix(6).filter { $0.localURL == nil }
                    if !remoteSeeds.isEmpty {
                        Button {
                            if let seed = remoteSeeds.randomElement() { library.startRadio(seed) }
                        } label: {
                            Label("Discovery Mix", systemImage: "sparkles")
                                .font(.callout)
                        }
                        .buttonStyle(SubtleButton(framed: true))
                        .disabled(!library.canRequestPlayback)
                    }
                }
                albumGrid(recentAlbums)
            }
            if !albums.isEmpty {
                groupHeading("Recently Added", destination: .albums)
                albumGrid(albums)
            } else if loadingPage && library.server != nil {
                ProgressView("Loading library…").controlSize(.small)
            }
            if library.server != nil { newReleases(preview: true) }
            if library.server != nil {
                HStack(alignment: .center) {
                    groupHeading("Playlists", destination: .playlists)
                    Spacer()
                    Button(action: buildPlaylist) {
                        Label("Build Playlist…", systemImage: "plus")
                            .font(.callout)
                    }
                    .buttonStyle(SubtleButton(framed: true))
                }
                if homePlaylistError {
                    Button("Retry Playlists") { homePlaylistRetry += 1 }.buttonStyle(SubtleButton())
                }
                collectionLinks(Array(playlists.prefix(6)), title: \.name, icon: "music.note.list") {
                    library.navigate(.playlist($0))
                }
            }
            if !library.files.isEmpty {
                groupHeading("Local Files", destination: .files)
                tracks(Array(library.files.prefix(5)))
            }
        case .newReleases:
            newReleases(preview: false)
        case .page(.search):
            pageTitle("Search")
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(mutedText).accessibilityHidden(true)
                TextField("Song, artist, or album", text: $library.searchText)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .task(id: active ? library.searchFocusRequest : nil) {
                        guard active else { return }
                        do { try await Task.sleep(for: .milliseconds(45)) }
                        catch { return }
                        searchFocused = true
                    }
                    .onSubmit { submitSearch() }
                if library.server != nil && !searchQuery.isEmpty && resultsQuery != searchQuery && failure == nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Searching")
                }
                if !library.searchText.isEmpty {
                    Button {
                        library.searchText = ""
                        searchFocused = true
                    } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Clear Search")
                    .help("Clear Search")
                }
                Button("Search", action: submitSearch).buttonStyle(SubtleButton(framed: true))
                    .disabled(searchQuery.isEmpty)
            }
            .defaultFocus($searchFocused, true)
            .padding(10)
            .background(surface, in: RoundedRectangle(cornerRadius: 9))
            if searchQuery.isEmpty {
                Text(library.server == nil ? "Search your local files." : "Search your local files and connected server.")
                    .foregroundStyle(mutedText)
            } else {
                let matches = library.files.filter {
                    [$0.title, $0.artist ?? "", $0.album ?? ""].contains { $0.localizedCaseInsensitiveContains(searchQuery) }
                }
                if !matches.isEmpty { Text("Local Files").font(.title3.bold()); tracks(matches) }
                if !artists.isEmpty { Text("Artists").font(.title3.bold()); artistList }
                if !albums.isEmpty { Text("Albums").font(.title3.bold()); albumGrid(albums) }
                if !songs.isEmpty { Text("Server Tracks").font(.title3.bold()); tracks(songs) }
                if resultsQuery == searchQuery && matches.isEmpty && songs.isEmpty && artists.isEmpty && albums.isEmpty && failure == nil {
                    empty("No matches", text: "Try another song, artist, or album.", icon: "magnifyingglass")
                } else if resultsQuery != searchQuery && matches.isEmpty && songs.isEmpty && artists.isEmpty && albums.isEmpty && library.server != nil && failure == nil {
                    ProgressView("Searching…").controlSize(.small)
                }
            }
        case .page(.artists), .page(.albums), .page(.songs):
            EmptyView()
        case .page(.decades):
            pageTitle("Decades")
            let currentYear = Calendar.current.component(.year, from: Date())
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(Array(stride(from: currentYear - currentYear % 10, through: 1900, by: -10)), id: \.self) { year in
                    Button { library.navigate(.decade(year)) } label: {
                        HStack {
                            Label("\(year)s", systemImage: "calendar")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(mutedText)
                        }
                        .padding(9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton(row: true))
                }
            }
        case .decade:
            pageTitle(route.title)
            if albums.isEmpty && !loadingPage && failure == nil { empty("No albums in this decade", text: nil, icon: "calendar") }
            albumGrid(albums)
            loadMore
        case .page(.folders):
            pageTitle("Folders")
            if directories.isEmpty && !loadingPage && failure == nil { empty("No folders", text: nil, icon: "folder") }
            collectionLinks(directories, title: \.name, icon: "folder") {
                library.navigate(.directory(id: $0.id, title: $0.name))
            }
        case .directory:
            pageTitle(route.title)
            collectionLinks(folderEntries, title: \.title, icon: "folder") {
                library.navigate(.directory(id: $0.id, title: $0.title))
            }
            if folderEntries.isEmpty && songs.isEmpty && !loadingPage && failure == nil { empty("This folder is empty", text: nil, icon: "folder") }
            if !songs.isEmpty {
                Button("Queue Songs") { library.enqueue(songs) }
                tracks(songs)
            }
        case .page(.genres):
            pageTitle("Genres")
            if genres.isEmpty && !loadingPage && failure == nil { empty("No genres", text: nil, icon: "guitars") }
            collectionLinks(genres, title: \.value, icon: "guitars") { library.navigate(.genre($0)) }
        case .genre(let genre):
            pageTitle(genre.value)
            Picker("Browse Genre", selection: $genreShowsSongs) {
                Text("Albums").tag(false)
                Text("Songs").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 220)
            .disabled(busy)
            if genreShowsSongs {
                if songs.isEmpty && !loadingPage && failure == nil { empty("No songs in this genre", text: nil, icon: "music.note") }
                tracks(songs)
            } else {
                if albums.isEmpty && !loadingPage && failure == nil { empty("No albums in this genre", text: nil, icon: "square.stack") }
                albumGrid(albums)
            }
            loadMore
        case .page(.playlists):
            pageTitle("Playlists")
            Button(action: buildPlaylist) { Label("Build Playlist…", systemImage: "plus") }
                .buttonStyle(SubtleButton(prominent: true))
            if playlists.isEmpty && !loadingPage && failure == nil { empty("No playlists", text: "Save a queue to create one.", icon: "music.note.list") }
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(playlists) { playlist in
                    Button { library.navigate(.playlist(playlist)) } label: {
                        HStack {
                            Label(playlist.name, systemImage: "music.note.list")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(mutedText)
                        }
                        .padding(9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton(row: true))
                    .contextMenu { playlistContextMenu(playlist) }
                }
            }
        case .playlist(let playlist):
            pageTitle(playlist.name)
            HStack {
                Button("Play Playlist") { library.play(songs) }.buttonStyle(SubtleButton(prominent: true))
                    .disabled(!library.canRequestPlayback)
                Button("Shuffle") { library.shuffle(songs) }
                    .disabled(!library.canRequestPlayback)
                Button("Queue Songs") { library.enqueue(songs) }
            }
            .disabled(songs.isEmpty)
            if songs.isEmpty && !loadingPage && failure == nil { empty("This playlist is empty", text: nil, icon: "music.note.list") }
            tracks(songs, numbered: true)
        case .page(.favorites):
            pageTitle("Favorite Songs")
            let favorites = songs.filter { library.favoriteOverrides[$0.id] != false }
            if favorites.isEmpty && !loadingPage && failure == nil { empty("No favorite songs", text: nil, icon: "heart") }
            tracks(favorites)
        case .page(.history):
            pageTitle("Recently Played")
            if library.history.isEmpty { empty("No listening history", text: "Songs you play in SoundShelf will appear here.", icon: "clock.arrow.circlepath") }
            tracks(library.history)
        case .page(.files):
            pageTitle("Local Files")
            if library.files.isEmpty {
                empty("Your local library is empty", text: "Add audio files from this Mac to start listening.", icon: "folder")
                Button("Add Files", action: addFiles).buttonStyle(SubtleButton(prominent: true))
            } else { tracks(library.files) }
        case .page(.settings):
            VStack(alignment: .leading, spacing: 28) {
                settings
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Mac Track Transitions", selection: $library.macTransition) {
                        ForEach(Library.MacTransition.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    .modifier(ButtonFeedback())
                    if library.macTransition == .crossfade {
                        Slider(value: $library.crossfadeSeconds, in: 1...10, step: 1) {
                            Text("Overlap: \(Int(library.crossfadeSeconds)) seconds")
                        }
                    }
                    EqualizerPanel(library: library)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle("ReplayGain for Mac Playback", isOn: $library.replayGainEnabled)
                        .help("Use track loudness tags for playback through this Mac, including AirPlay.")
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .album(let album):
            albumTitle(album)
            if loadingPage && songs.isEmpty {
                ProgressView("Loading tracks…").controlSize(.small)
            } else if songs.isEmpty && failure == nil {
                empty("No tracks in this album", text: nil, icon: "music.note")
            }
            tracks(songs, numbered: true)
        case .artist(let reference):
            let artist = detailArtist ?? reference
            VStack(alignment: .leading, spacing: 10) {
                Text(artist.name)
                    .font(.system(size: 42, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                    .lineLimit(3)
                if let count = artist.albumCount {
                    Text("\(count) \(count == 1 ? "album" : "albums")")
                        .font(.callout)
                        .foregroundStyle(mutedText)
                }
                HStack(spacing: 10) {
                    Button { artistAction = .play } label: { Label("Play Artist", systemImage: "play.fill") }
                        .buttonStyle(SubtleButton(prominent: true, framed: true))
                        .disabled(albums.isEmpty || artistAction != nil || !library.canRequestPlayback)
                    Button { artistAction = .shuffle } label: { Label("Shuffle Artist", systemImage: "shuffle") }
                        .buttonStyle(SubtleButton(framed: true))
                        .disabled(albums.isEmpty || artistAction != nil || !library.canRequestPlayback)
                    Menu {
                        Button("Start Artist Radio") { artistAction = .radio }
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 36, height: 28)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .modifier(ButtonFeedback())
                    .accessibilityLabel("Artist Actions")
                    .help("Artist Actions")
                    .disabled(albums.isEmpty || artistAction != nil || !library.canRequestPlayback)
                    if artistAction != nil {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading artist catalog")
                    }
                }
            }
            .foregroundStyle(textColor)
            .shadow(color: .black.opacity(0.62), radius: 5, y: 1)
            .frame(maxWidth: 550, minHeight: 262, alignment: .bottomLeading)
            .frame(maxWidth: .infinity, alignment: .leading)
            artistSongSection("Top Songs", songs: topArtistSongs)
            artistNewReleases
            artistDiscography(artist)
            artistSongSection("Most Played", songs: mostPlayedArtistSongs)
            artistSimilarSection
        }
        if loadingPage && route != .page(.search) {
            switch route {
            case .album, .newReleases, .page(.home): EmptyView()
            default: ProgressView("Loading…").controlSize(.small)
            }
        }
    }

    @ViewBuilder private func artistSongSection(_ title: String, songs: [Track]) -> some View {
        if !songs.isEmpty {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            tracks(songs, numbered: true, showsArtwork: true)
        }
    }

    @ViewBuilder private func artistDiscography(_ artist: Artist) -> some View {
        let sections = Dictionary(grouping: albums + featuredArtistAlbums) { $0.section(for: artist) }
        ForEach(Album.ArtistSection.allCases) { section in
            if let entries = sections[section], !entries.isEmpty {
                HStack {
                    Text(section.rawValue).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if section == .album {
                        Button("Queue Songs") { artistAction = .queue }.disabled(artistAction != nil)
                    }
                }
                albumGrid(entries.sorted {
                    $0.releaseDate == $1.releaseDate
                        ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                        : $0.releaseDate > $1.releaseDate
                })
            }
        }
        if albums.isEmpty && featuredArtistAlbums.isEmpty && !loadingPage && failure == nil {
            empty("No releases in your library", text: nil, icon: "square.stack")
        }
    }

    @ViewBuilder private var artistSimilarSection: some View {
        if !similarArtists.isEmpty {
            Text("Similar Artists").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if similarFromGenres {
                Text("Based on shared genres").font(.caption).foregroundStyle(mutedText)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 16, alignment: .top)], spacing: 14) {
                ForEach(similarArtists) { artist in
                    Button { library.navigate(.artist(artist)) } label: {
                        VStack(spacing: 8) {
                            RecordArt(id: artist.coverArt, server: library.server, pixels: 180, zoomsOnHover: true)
                                .frame(width: 82, height: 82)
                                .clipShape(Circle())
                            Text(artist.name).font(.callout.weight(.medium)).lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .top)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TextLinkButton())
                    .accessibilityLabel("Open artist \(artist.name)")
                }
            }
        }
    }

    private func loadArtistLibrarySections() async {
        guard case .artist(let artist) = route, let server = library.server else { return }
        async let guest = server.featuredAlbums(for: artist, beside: albums)
        let owned = albums.filter { $0.section(for: artist) != .featured }
        let catalog = (try? await server.catalogTracks(from: owned)) ?? []
        guard !Task.isCancelled else { return }
        mostPlayedArtistSongs = Array(catalog.filter { ($0.playCount ?? 0) > 0 }.sorted {
            ($0.playCount ?? 0) == ($1.playCount ?? 0)
                ? $0.title.localizedStandardCompare($1.title) == .orderedAscending
                : ($0.playCount ?? 0) > ($1.playCount ?? 0)
        }.prefix(5))
        let featured = await guest
        if !Task.isCancelled { featuredArtistAlbums = featured }
    }

    private func loadSimilarArtistsFromGenres() async {
        guard case .artist(let artist) = route, let server = library.server, similarArtists.isEmpty else { return }
        let owned = albums.filter { $0.section(for: artist) != .featured }
        var genres = owned.compactMap(\.genre).filter { !$0.isEmpty }
        if genres.isEmpty {
            let tracks = (try? await server.catalogTracks(from: Array(owned.prefix(2)))) ?? []
            genres = tracks.compactMap(\.genre).filter { !$0.isEmpty }
        }
        let counts = Dictionary(grouping: genres, by: { $0 }).mapValues(\.count)
        guard !Task.isCancelled, similarArtists.isEmpty,
              let genre = counts.max(by: { $0.value < $1.value })?.key else { return }
        let response = try? await server.request("getRandomSongs", ["genre": genre, "size": "60"], timeout: 5)
        let candidates = (response?.randomSongs?.song ?? []).flatMap { track -> [Artist] in
            if let artists = track.artists, !artists.isEmpty { return artists }
            if let id = track.artistId, let name = track.artist {
                return [Artist(id: id, name: name, coverArt: nil, albumCount: nil, musicBrainzId: nil)]
            }
            return []
        }
        var seen: Set<String> = [artist.id]
        let references = Array(candidates.filter { seen.insert($0.id).inserted }.prefix(8))
        guard !Task.isCancelled, similarArtists.isEmpty, !references.isEmpty else { return }
        similarFromGenres = true
        similarArtists = references
        await fillMissingArtistCovers(references, server: server, forGenreMatches: true)
    }

    private func fillMissingArtistCovers(_ artists: [Artist], server: Server, forGenreMatches: Bool) async {
        await withTaskGroup(of: Artist?.self) { group in
            for artist in artists where artist.coverArt == nil {
                group.addTask {
                    guard let detail = try? await server.request("getArtist", ["id": artist.id], timeout: 4).artist,
                          let cover = detail.coverArt else { return nil }
                    return Artist(id: artist.id, name: artist.name, coverArt: cover,
                                  albumCount: detail.albumCount, musicBrainzId: detail.musicBrainzId ?? artist.musicBrainzId)
                }
            }
            for await artist in group {
                guard !Task.isCancelled, similarFromGenres == forGenreMatches, let artist,
                      let index = similarArtists.firstIndex(where: { $0.id == artist.id }) else { continue }
                similarArtists[index] = artist
            }
        }
    }

    private func performArtistAction(_ action: ArtistAction) async {
        defer { artistAction = nil }
        guard let server = library.server else { return }
        do {
            let catalog = try await server.catalogTracks(from: albums)
            try Task.checkCancellation()
            guard action == .queue || library.canRequestPlayback else {
                library.notice = "Wait for the current playback change to finish, then try again."
                return
            }
            guard !catalog.isEmpty else {
                library.notice = "This artist has no playable tracks."
                return
            }
            switch action {
            case .play: library.play(catalog)
            case .shuffle: library.shuffle(catalog)
            case .queue: library.enqueue(catalog)
            case .radio: library.startRadio(catalog.randomElement() ?? catalog[0])
            }
        } catch {
            if !Task.isCancelled { library.notice = "Couldn’t load the artist’s catalog. \(error.localizedDescription)" }
        }
    }

    private func newReleases(preview: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if preview {
                    Text("New Releases").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                }
                Spacer()
                if preview && !library.homeReleases.isEmpty {
                    seeAll(.newReleases)
                }
                if library.checkingHomeReleases {
                    if let progress = library.homeReleaseProgress, progress.total > 0 {
                        Text("\(progress.checked) of \(progress.total) artists checked")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(mutedText)
                    }
                    ProgressView().controlSize(.small).accessibilityLabel("Checking new releases")
                } else {
                    Button {
                        Task { await library.loadHomeReleases(refresh: true) }
                    } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Refresh New Releases")
                    .help("Refresh New Releases")
                }
            }
            releaseGrid(preview ? Array(library.homeReleases.prefix(12)) : library.homeReleases)
            if library.homeReleasesIncomplete {
                Text("Some releases couldn’t load. Try refreshing.").font(.callout).foregroundStyle(mutedText)
            } else if library.homeReleases.isEmpty {
                Text(library.checkingHomeReleases ? "Checking artists in your library…" : "No new releases found in the past year.")
                    .font(.callout).foregroundStyle(mutedText)
            }
        }
    }

    private var artistNewReleases: some View {
        let saved: [HomeRelease]
        if case .artist(let artist) = route {
            saved = HomeRelease.saved(for: detailArtist ?? artist, in: library.homeReleases)
        } else {
            saved = []
        }
        let owned: [Album]
        if case .artist(let artist) = route {
            owned = albums.filter { $0.section(for: detailArtist ?? artist) == .album }
        } else {
            owned = []
        }
        let visible: [HomeRelease]
        if case .releases(let items) = releaseCatalog {
            visible = HomeRelease.refreshed(items, saved: saved, albums: owned)
        } else {
            visible = HomeRelease.refreshed(saved.compactMap(\.catalog), saved: saved, albums: owned)
        }
        return Group {
            if !visible.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("New Releases").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        if checkingArtistReleases {
                            ProgressView().controlSize(.small).accessibilityLabel("Refreshing new releases")
                        }
                    }
                    releaseGrid(visible)
                }
            }
        }
    }

    private func releaseGrid(_ items: [HomeRelease]) -> some View {
        coverGrid(items) { item in
            VStack(alignment: .leading, spacing: 6) {
                if let album = item.album {
                    Button { library.navigate(.album(album)) } label: { releaseTile(item) }
                        .buttonStyle(TextLinkButton())
                        .modifier(PrefetchAlbumOnHover(server: library.server, albumID: album.id))
                        .help(item.title)
                    albumCreditLinks(album).font(.caption)
                } else if let release = item.catalog {
                    Link(destination: release.url) {
                        releaseTile(item)
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(5)
                                    .background(.black.opacity(0.65), in: Circle())
                                    .padding(7)
                                    .accessibilityHidden(true)
                            }
                    }
                        .buttonStyle(SubtleButton())
                        .help("View \(item.title) on MusicBrainz (opens in browser)")
                    HStack(spacing: 5) {
                        ForEach(release.credits ?? [], id: \.artist.id) { credit in
                            ArtistCredit(library: library, name: credit.name ?? credit.artist.name,
                                         catalogID: credit.artist.id)
                        }
                    }
                    .font(.caption)
                }
                if let date = item.date.label { Text(date).font(.caption).foregroundStyle(mutedText).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func releaseTile(_ release: HomeRelease) -> some View {
        albumTile(title: release.title, cover: release.album?.coverArt, release: release)
    }

    private func loadArtistTopSongs() async {
        guard case .artist(let artist) = route, let server = library.server else { return }
        let ranked = try? await server.request("getTopSongs",
                                              ["artist": artist.name, "id": artist.id, "count": "5"], timeout: 6).topSongs?.song
        guard !Task.isCancelled else { return }
        var seen = Set<String>()
        topArtistSongs = Array((ranked ?? []).filter { $0.isVideo != true && seen.insert($0.id).inserted }.prefix(5))
    }

    private func loadArtistHighlights() async {
        guard case .artist(let artist) = route, let server = library.server else { return }
        checkingArtistReleases = true
        defer { checkingArtistReleases = false }
        let artistInfo = try? await server.request("getArtistInfo2",
                                                   ["id": artist.id, "count": "12", "includeNotPresent": "false"],
                                                   timeout: 5).artistInfo2
        guard !Task.isCancelled else { return }
        var seen: Set<String> = [artist.id]
        let related = (artistInfo?.similarArtist ?? []).filter { !$0.id.isEmpty && $0.id != "-1" && seen.insert($0.id).inserted }
        if !related.isEmpty {
            similarArtists = related
            similarFromGenres = false
        }
        async let artwork: Void = fillMissingArtistCovers(related, server: server, forGenreMatches: false)
        let knownID = detailArtist?.musicBrainzId ?? artist.musicBrainzId
        let id = knownID.flatMap(UUID.init(uuidString:)) == nil ? artistInfo?.musicBrainzId : knownID
        let result = try? await ReleaseCatalog.shared.recentReleases(artist: artist.name, id: id)
        if !Task.isCancelled { releaseCatalog = result }
        await artwork
    }

    private var detailBackdrop: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            ZStack(alignment: .topTrailing) {
                LinearGradient(colors: [canvas, chrome],
                               startPoint: .leading, endPoint: .trailing)
                if let detailArtwork {
                    let side = max(height, width * 0.83)
                    Image(nsImage: detailArtwork)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: side, height: side)
                        .clipped()
                        .mask {
                            LinearGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.27)
                            ], startPoint: .leading, endPoint: .trailing)
                        }
                        .frame(width: width, height: height, alignment: .trailing)
                }
                LinearGradient(stops: [
                    .init(color: canvas, location: 0),
                    .init(color: canvas.opacity(0.72), location: 0.37),
                    .init(color: canvas.opacity(0.08), location: 0.80)
                ], startPoint: .leading, endPoint: .trailing)
                LinearGradient(stops: [
                    .init(color: canvas.opacity(0.09), location: 0),
                    .init(color: canvas.opacity(0.30), location: 0.48),
                    .init(color: canvas, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .frame(width: width, height: height)
            .clipped()
        }
        .frame(height: 479)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func albumCredits(_ album: Album) -> some View {
        let explicit = !detailArtists.isEmpty ? detailArtists : album.artists ?? []
        let credits = explicit.isEmpty ? [detailArtist, album.artistId.flatMap { id in
            album.artist.map { Artist(id: id, name: $0, coverArt: nil, albumCount: nil, musicBrainzId: nil) }
        }].compactMap { $0 }.prefix(1) : explicit.prefix(explicit.count)
        return HStack(spacing: 8) {
            if credits.isEmpty {
                if album.artist == nil { Text("Unknown artist").foregroundStyle(mutedText) }
                albumCreditLinks(album)
            } else {
                ForEach(credits) { artist in
                    ArtistCredit(library: library, name: artist.name, id: artist.id,
                                 catalogID: artist.musicBrainzId.flatMap(UUID.init(uuidString:)))
                }
            }
        }
        .font(.title3)
    }

    private func albumCreditLinks(_ album: Album) -> some View {
        HStack(spacing: 5) {
            if let artists = album.artists, !artists.isEmpty {
                ForEach(artists) { artist in
                    ArtistCredit(library: library, name: artist.name, id: artist.id,
                                 catalogID: artist.musicBrainzId.flatMap(UUID.init(uuidString:)))
                }
            } else if let artist = album.artist {
                ArtistCredit(library: library, name: artist, id: album.artistId)
            }
        }
    }

    private func albumTitle(_ album: Album) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(album.name)
                .foregroundStyle(textColor)
                .font(.system(size: 42, weight: .bold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
                .lineLimit(3)
            albumCredits(album)
            if !songs.isEmpty {
                Text("\(songs.count) \(songs.count == 1 ? "song" : "songs")")
                    .font(.callout).foregroundStyle(mutedText)
            }
            HStack(spacing: 10) {
                Button { library.play(songs) } label: { Label("Play Album", systemImage: "play.fill") }
                    .buttonStyle(SubtleButton(prominent: true, framed: true))
                    .disabled(!library.canRequestPlayback)
                Button { library.shuffle(songs) } label: { Label("Shuffle", systemImage: "shuffle") }
                    .buttonStyle(SubtleButton(framed: true))
                    .disabled(!library.canRequestPlayback)
                Menu {
                    Button("Queue Songs") { library.enqueue(songs) }
                    Button("Start Album Radio") {
                        if let seed = songs.randomElement() { library.startRadio(seed) }
                    }
                    .disabled(!library.canRequestPlayback)
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 36, height: 28)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .modifier(ButtonFeedback())
                .accessibilityLabel("Album Actions")
                .help("Album Actions")
            }
            .controlSize(.large)
            .disabled(songs.isEmpty)
            .padding(.top, 6)
        }
        .foregroundStyle(textColor)
        .frame(maxWidth: 550, minHeight: 262, alignment: .bottomLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pageTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 34, weight: .bold, design: .rounded)).accessibilityAddTraits(.isHeader)
    }

    private func groupHeading(_ title: String, destination: Library.Page) -> some View {
        HStack {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Spacer()
            seeAll(.page(destination))
        }
    }

    private func seeAll(_ destination: Library.Route) -> some View {
        Button("See All") { library.navigate(destination) }
            .buttonStyle(SubtleButton())
            .accessibilityLabel("See all \(destination.title)")
    }

    private func empty(_ title: String, text: String?, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon).font(.title2).foregroundStyle(selection).accessibilityHidden(true)
            Text(title).font(.headline)
            if let text { Text(text).foregroundStyle(mutedText) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surface, in: RoundedRectangle(cornerRadius: 10))
    }

    private var disconnectedLibrary: some View {
        HStack(alignment: .center, spacing: 21) {
            RecordArt(id: nil, server: nil, pixels: 640)
                .frame(width: 164, height: 164)
            VStack(alignment: .leading, spacing: 9) {
                Text("Your music library")
                    .foregroundStyle(textColor)
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                Text("Play from your server or add audio files from this Mac.")
                    .font(.callout).foregroundStyle(mutedText).lineLimit(3)
                HStack(spacing: 8) {
                    serverConnectionButton
                    Button("Add Files", action: addFiles).buttonStyle(SubtleButton(framed: true))
                }
                .padding(.top, 5)
            }
            Spacer(minLength: 0)
        }
        .padding(19)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 15).fill(.regularMaterial)
                .overlay { RoundedRectangle(cornerRadius: 15).fill(canvas.opacity(0.28)) }
        }
    }

    private func collectionLinks<Item: Identifiable>(_ items: [Item], title: KeyPath<Item, String>,
                                                     icon: String, open: @escaping (Item) -> Void) -> some View {
        LazyVStack(alignment: .leading, spacing: 5) {
            ForEach(items) { item in
                Button { open(item) } label: {
                    HStack {
                        Label(item[keyPath: title], systemImage: icon)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(mutedText)
                    }
                    .padding(9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SubtleButton(row: true))
            }
        }
    }

    private func coverGrid<Item: Identifiable, Tile: View>(
        _ items: [Item], @ViewBuilder tile: @escaping (Item) -> Tile
    ) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 19, alignment: .topLeading)], alignment: .leading, spacing: 20) {
            ForEach(items, content: tile)
        }
    }

    private func albumTile(title: String, cover: String?, release: HomeRelease? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            RecordArt(id: cover, server: library.server, release: release, zoomsOnHover: true)
                .aspectRatio(1, contentMode: .fit)
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(textColor).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func albumGrid(_ items: [Album]) -> some View {
        coverGrid(items) { album in
            VStack(alignment: .leading, spacing: 6) {
                AlbumCard(album: album, server: library.server, canPlay: library.canRequestPlayback,
                          onOpen: { library.navigate(.album(album)) },
                          onPlay: { Task { await playAlbum(album, shuffle: false) } })
                    .modifier(PrefetchAlbumOnHover(server: library.server, albumID: album.id))
                    .contextMenu { albumContextMenu(album) }
                albumCreditLinks(album).font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func playAlbum(_ album: Album, shuffle: Bool, queueOnly: Bool = false) async {
        guard let server = library.server else { return }
        guard let songs = try? await AlbumDetailCache.shared.detail(on: server, id: album.id)?.song?.filter({ $0.isVideo != true }),
              !songs.isEmpty else { return }
        if queueOnly { library.enqueue(songs) }
        else if shuffle { library.shuffle(songs) }
        else { library.play(songs) }
    }

    private func playPlaylist(_ playlist: MusicPlaylist, shuffle: Bool, queueOnly: Bool = false) async {
        guard let server = library.server else { return }
        guard let songs = try? await server.request("getPlaylist", ["id": playlist.id]).playlist?.entry?.filter({ $0.isVideo != true }),
              !songs.isEmpty else { return }
        if queueOnly { library.enqueue(songs) }
        else if shuffle { library.shuffle(songs) }
        else { library.play(songs) }
    }

    @ViewBuilder private func albumContextMenu(_ album: Album) -> some View {
        Button("Play Album") { Task { await playAlbum(album, shuffle: false) } }
            .disabled(!library.canRequestPlayback)
        Button("Shuffle Album") { Task { await playAlbum(album, shuffle: true) } }
            .disabled(!library.canRequestPlayback)
        Button("Add to Queue") { Task { await playAlbum(album, shuffle: false, queueOnly: true) } }
        if let artist = album.artist {
            Divider()
            Button("Go to Artist") {
                library.navigate(.artist(Artist(id: album.artistId ?? artist, name: artist, coverArt: nil, albumCount: nil, musicBrainzId: nil)))
            }
        }
    }

    @ViewBuilder private func playlistContextMenu(_ playlist: MusicPlaylist) -> some View {
        Button("Play Playlist") { Task { await playPlaylist(playlist, shuffle: false) } }
            .disabled(!library.canRequestPlayback)
        Button("Shuffle Playlist") { Task { await playPlaylist(playlist, shuffle: true) } }
            .disabled(!library.canRequestPlayback)
        Button("Add to Queue") { Task { await playPlaylist(playlist, shuffle: false, queueOnly: true) } }
    }

    private var artistList: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 15, alignment: .topLeading)], alignment: .leading, spacing: 12) {
            ForEach(artists) { artist in
                Button { library.navigate(.artist(artist)) } label: {
                    HStack(spacing: 10) {
                        RecordArt(id: artist.coverArt, server: library.server, zoomsOnHover: true).frame(width: 45, height: 45)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(artist.name).font(.callout.weight(.semibold)).lineLimit(1)
                            if let count = artist.albumCount {
                                Text("\(count) \(count == 1 ? "album" : "albums")")
                                    .font(.caption).foregroundStyle(mutedText)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(mutedText)
                    }
                    .padding(8)
                    .contentShape(Rectangle())
                    .background(surface, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(SubtleButton(row: true))
            }
        }
    }

    private func tracks(_ items: [Track], numbered: Bool = false, showsArtwork: Bool = false, allTracks: [Track]? = nil,
                        sectionOffset: Int = 0) -> some View {
        let isAlbumPage: Bool
        if case .album = route { isAlbumPage = true } else { isAlbumPage = false }
        return LazyVStack(spacing: 1) {
            ForEach(0..<items.count, id: \.self) { index in
                let track = items[index]
                let current = library.current?.id == track.id
                let play = {
                    if current { library.toggle() }
                    else { library.play(allTracks ?? items, at: sectionOffset + index) }
                }
                let trackNumber = isAlbumPage ? (track.track ?? (index + 1)) : (index + 1)
                let playVerb = current && library.playing ? "Pause" : "Play"
                HStack(alignment: .center, spacing: 13) {
                    Button(action: play) {
                        Group {
                            if current {
                                PlayingIndicator(playing: library.playing, visible: motionVisible,
                                                 clock: library.playbackPosition, trace: library.currentAudioLevels)
                            } else if numbered {
                                Text(String(trackNumber)).font(.caption.monospacedDigit()).foregroundStyle(mutedText)
                            } else {
                                Image(systemName: "play.circle")
                                    .font(.body).foregroundStyle(mutedText)
                            }
                        }
                        .frame(width: 22, height: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityHidden(true)
                    .disabled(!library.canRequestPlayback)

                    if showsArtwork {
                        RecordArt(id: track.coverArt, server: library.server, pixels: 120)
                            .frame(width: 36, height: 36)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Button(action: play) {
                            Text(track.title).font(.callout.weight(.medium)).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(TextLinkButton())
                        .accessibilityLabel("\(playVerb) \(track.title)\(track.artist.map { " by \($0)" } ?? "")")
                        .help("\(playVerb) \(track.title)")
                        .disabled(!library.canRequestPlayback)
                        if showsArtwork, let name = track.album {
                            Text(name).font(.caption).foregroundStyle(mutedText).lineLimit(1)
                        } else if !numbered {
                            if let artist = track.artist {
                                ArtistCredit(library: library, name: artist, id: track.artistId).font(.caption)
                            } else if let album = track.album {
                                Text(album).font(.caption).foregroundStyle(mutedText).lineLimit(1)
                            }
                        }
                    }
                    let durationText = clock(track.duration)
                    Text(durationText).font(.caption.monospacedDigit()).foregroundStyle(mutedText)
                        .frame(width: 52)
                        .accessibilityLabel("Duration \(durationText)")
                    Button { library.addNext(track) } label: {
                        Image(systemName: "text.line.first.and.arrowtriangle.forward")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Play \(track.title) Next")
                    .help("Play Next")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .modifier(SubtleRow(fill: current ? selection.opacity(0.12) : (index.isMultiple(of: 2) ? .white.opacity(0.035) : .clear), cornerRadius: 10))
                .onTapGesture {
                    if library.canRequestPlayback { play() }
                }
                .contextMenu {
                    Button("Play Next") { library.addNext(track) }
                    Button("Add to Queue") { library.enqueue([track]) }
                    if track.localURL != nil {
                        Divider()
                        Button("Remove from Library") { library.removeLocal(track) }
                    } else {
                        Button("Add to Playlist…") { playlistTargetTrack = track }
                            .disabled(library.server == nil)
                        Button("Start Song Radio") { library.startRadio(track) }
                            .disabled(!library.canRequestPlayback)
                        let favorite = library.favoriteOverrides[track.id] ?? (track.starred != nil || route == .page(.favorites))
                        Button(favorite ? "Remove Favorite" : "Favorite Song") {
                            Task { await library.setFavorite(track, to: !favorite) }
                        }
                        Menu("Rating") {
                            ForEach(1...5, id: \.self) { rating in
                                Button {
                                    Task { await library.setRating(track, to: rating) }
                                } label: {
                                    if (library.ratingOverrides[track.id] ?? track.userRating) == rating {
                                        Label("\(rating) stars", systemImage: "checkmark")
                                    } else { Text("\(rating) stars") }
                                }
                            }
                            Button("Clear Rating") { Task { await library.setRating(track, to: 0) } }
                        }
                        if track.albumId != nil || track.artistId != nil {
                            Divider()
                            if let stubAlbum = Album(stubFrom: track) {
                                Button("Go to Album") {
                                    library.navigate(.album(stubAlbum))
                                }
                            }
                            if let artistID = track.artistId, let artistName = track.artist {
                                Button("Go to Artist") {
                                    library.navigate(.artist(Artist(id: artistID, name: artistName, coverArt: nil,
                                                                    albumCount: nil, musicBrainzId: nil)))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var loadMore: some View {
        if more {
            Button("Load More") { Task { await loadPage(more: true) } }
                .buttonStyle(SubtleButton(framed: true))
                .disabled(busy)
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let server = library.server {
                Text("Connected to \(server.root.host ?? "music server") as \(server.username).")
            } else if let server = library.profile {
                Text("Saved server: \(server.root.host ?? "music server")")
            } else {
                Text("Connect a Navidrome or Subsonic server to stream your music.")
            }
            HStack {
                Button(library.server == nil ? "Connect Server" : "Add or Edit Server", action: connect)
                    .buttonStyle(SubtleButton(prominent: true))
                if library.server != nil {
                    Button("Disconnect") { library.disconnect() }.disabled(library.outputBusy)
                } else if library.profile != nil {
                    Button("Reconnect") { Task { await library.reconnectSavedServer() } }
                }
                if let profile = library.profile {
                    Button("Forget Saved Password") {
                        Task {
                            failure = nil
                            do { try await library.forget(profile) }
                            catch { failure = error.localizedDescription }
                        }
                    }
                }
            }
            .disabled(library.restoring)
            if !library.otherServers.isEmpty {
                Text("Saved Servers and Users")
                    .font(.caption.weight(.semibold)).foregroundStyle(mutedText)
                    .padding(.top, 3)
                ForEach(library.otherServers, id: \.historyKey) { server in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(server.root.host ?? server.root.absoluteString)
                            Text(server.username).font(.caption).foregroundStyle(mutedText)
                        }
                        Spacer()
                        Button("Switch") { Task { await library.switchServer(server) } }
                        Menu("More") {
                            Button("Forget Saved Password", role: .destructive) {
                                Task {
                                    do { try await library.forget(server) }
                                    catch { failure = error.localizedDescription }
                                }
                            }
                        }
                        .modifier(ButtonFeedback())
                    }
                    .disabled(library.restoring || library.outputBusy)
                }
            }
        }
        .buttonStyle(SubtleButton())
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await library.loadOtherServers() }
    }

    @ViewBuilder private var serverConnectionButton: some View {
        if library.restoring {
            ProgressView(library.connectionStatus).controlSize(.small)
            if library.readingSavedPassword {
                Button("Connect Manually", action: connect).buttonStyle(SubtleButton(framed: true))
            }
        } else if library.profile != nil {
            Button("Reconnect") { Task { await library.reconnectSavedServer() } }
                .buttonStyle(SubtleButton(prominent: true))
        } else {
            Button("Connect Server", action: connect)
                .buttonStyle(SubtleButton(prominent: true))
        }
    }

    private func submitSearch() {
        guard !searchQuery.isEmpty else { return }
        immediateSearch = true
        searchSubmission += 1
    }

    private func runSearch(_ query: String) async {
        guard !Task.isCancelled else { return }
        let submitNow = immediateSearch
        immediateSearch = false
        failure = nil
        guard !query.isEmpty, let server = library.server else {
            artists = []
            albums = []
            songs = []
            resultsQuery = query
            return
        }
        do {
            if !submitNow { try await Task.sleep(for: .milliseconds(250)) }
            let reply = try await server.request("search3", [
                "query": query, "artistCount": "12", "albumCount": "12", "songCount": "60"
            ])
            try Task.checkCancellation()
            artists = reply.searchResult3?.artist ?? []
            albums = reply.searchResult3?.album ?? []
            songs = reply.searchResult3?.song ?? []
            resultsQuery = query
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func refresh() async {
        switch route {
        case .page(.search): submitSearch()
        case .page(.home): await refreshRecentlyAdded()
        default: await loadPage(more: false)
        }
    }

    private func refreshRecentlyAdded() async {
        guard let server = library.server, !busy else { return }
        busy = true
        defer {
            busy = false
            if !Task.isCancelled { hasLoadedPage = true }
        }
        do {
            let reply = try await server.request("getAlbumList2", ["type": "newest", "size": "9"], timeout: 5)
            try Task.checkCancellation()
            let latest = reply.albumList2?.album ?? []
            if latest != albums { albums = latest }
            if failure != nil { failure = nil }
        } catch {
            if !Task.isCancelled, albums.isEmpty { failure = error.localizedDescription }
        }
    }

    private func readCatalog<Item: Identifiable>(
        onPage: ([Item]) -> Void,
        _ page: (Int, Int) async throws -> [Item]
    ) async throws {
        var items: [Item] = []
        var seen = Set<Item.ID>()
        var position = 0
        while true {
            try Task.checkCancellation()
            let rows = try await page(position, 500)
            try Task.checkCancellation()
            let fresh = rows.filter { seen.insert($0.id).inserted }
            guard !fresh.isEmpty else { return }
            items.append(contentsOf: fresh)
            onPage(items)
            position += rows.count
        }
    }

    private func loadPage(more append: Bool) async {
        guard !busy else { return }
        failure = nil
        if !append {
            offset = 0
            more = false
            switch route {
            case .genre:
                albums = []
                songs = []
            case .decade:
                albums = []
            default: break
            }
        }
        guard let server = library.server else { return }
        busy = true
        defer {
            busy = false
            if !Task.isCancelled { hasLoadedPage = true }
        }
        do {
            switch route {
            case .page(.albums):
                try await readCatalog(onPage: { albums = $0 }) { position, count in
                    let reply = try await server.request("getAlbumList2", [
                        "type": "alphabeticalByName", "size": String(count), "offset": String(position)
                    ])
                    return reply.albumList2?.album ?? []
                }
            case .page(.artists):
                let reply = try await server.request("getArtists")
                artists = reply.artists?.index?.flatMap(\.artist) ?? []
            case .page(.songs):
                try await readCatalog(onPage: { songs = $0 }) { position, count in
                    let reply = try await server.request("search3", [
                        "query": "", "artistCount": "0", "albumCount": "0",
                        "songCount": String(count), "songOffset": String(position)
                    ])
                    return reply.searchResult3?.song ?? []
                }
            case .page(.search): break
            case .album(let album):
                let detail = try await AlbumDetailCache.shared.detail(on: server, id: album.id)
                try Task.checkCancellation()
                songs = detail?.song ?? []
                detailCoverID = detail?.record?.coverArt ?? songs.first?.coverArt
                var seen = Set<String>()
                detailArtists = (detail?.record?.artists ?? []).filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
                if let id = detail?.record?.artistId ?? album.artistId,
                   let name = detail?.record?.artist ?? album.artist, !id.isEmpty {
                    detailArtist = Artist(id: id, name: name, coverArt: nil, albumCount: nil, musicBrainzId: nil)
                }
            case .artist(let artist):
                let reply = try await server.request("getArtist", ["id": artist.id])
                albums = reply.artist?.album ?? []
                artistCatalogLoaded = true
                if let detail = reply.artist {
                    detailArtist = Artist(id: artist.id, name: detail.name ?? artist.name,
                                          coverArt: detail.coverArt ?? artist.coverArt,
                                          albumCount: detail.albumCount ?? artist.albumCount,
                                          musicBrainzId: detail.musicBrainzId ?? artist.musicBrainzId)
                }
            case .page(.playlists):
                playlists = try await server.request("getPlaylists").playlists?.playlist ?? []
            case .playlist(let playlist):
                songs = try await server.request("getPlaylist", ["id": playlist.id]).playlist?.entry ?? []
            case .page(.decades): break
            case .decade(let year):
                let reply = try await server.request("getAlbumList2", [
                    "type": "byYear", "fromYear": String(year + 9), "toYear": String(year),
                    "size": String(batch), "offset": String(offset)
                ])
                let rows = reply.albumList2?.album ?? []
                let known = Set(albums.map(\.id))
                albums.append(contentsOf: rows.filter { !known.contains($0.id) })
                offset += rows.count
                more = rows.count == batch
            case .page(.folders):
                directories = try await server.request("getIndexes").indexes?.index?.flatMap(\.artist) ?? []
            case .directory(let id, _):
                let entries = try await server.request("getMusicDirectory", ["id": id]).directory?.child ?? []
                folderEntries = entries.filter { $0.isDir == true }
                songs = entries.filter { $0.isDir != true && $0.isVideo != true }
            case .page(.genres):
                genres = try await server.request("getGenres").genres?.genre ?? []
            case .genre(let genre):
                let page = ["genre": genre.value, "offset": String(offset)]
                if genreShowsSongs {
                    let reply = try await server.request("getSongsByGenre", page.merging(["count": String(batch)]) { _, new in new })
                    let rows = reply.songsByGenre?.song ?? []
                    let known = Set(songs.map(\.id))
                    songs.append(contentsOf: rows.filter { !known.contains($0.id) })
                    offset += rows.count
                    more = rows.count == batch
                } else {
                    let reply = try await server.request("getAlbumList2", page.merging(["type": "byGenre", "size": String(batch)]) { _, new in new })
                    let rows = reply.albumList2?.album ?? []
                    let known = Set(albums.map(\.id))
                    albums.append(contentsOf: rows.filter { !known.contains($0.id) })
                    offset += rows.count
                    more = rows.count == batch
                }
            case .page(.favorites):
                songs = try await server.request("getStarred2").starred2?.song ?? []
            case .page(.home), .page(.files), .page(.settings), .page(.history), .newReleases: break
            }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

private struct MovingCover: View {
    let id: String?
    let server: Server?
    let playing: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frame: CGImage?

    var body: some View {
        ZStack {
            RecordArt(id: id, server: server)
            if let frame {
                Image(decorative: frame, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            }
        }
        .accessibilityHidden(true)
        .task(id: playing && !reduceMotion ? id.map { "\(server?.historyKey ?? "")|\($0)" } : nil) {
            frame = nil
            guard playing, !reduceMotion, let id, let server, let data = await server.coverData(id, size: nil) else { return }
            let frames: [(CGImage, Double)] = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
                let count = CGImageSourceGetCount(source)
                guard count > 1, count <= 180 else { return [] }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 350,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ]
                var decoded: [(CGImage, Double)] = []
                decoded.reserveCapacity(count)
                for index in 0..<count {
                    guard !Task.isCancelled,
                          let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { return [] }
                    let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
                    let delay = ["{GIF}", "{WebP}", "{PNG}"].lazy.compactMap { key -> Double? in
                        guard let values = props?[key] as? [String: Any] else { return nil }
                        return values["UnclampedDelayTime"] as? Double ?? values["DelayTime"] as? Double
                    }.first ?? 0.10
                    decoded.append((image, delay.isFinite ? min(5, max(0.05, delay)) : 0.10))
                }
                return decoded
            }.value
            guard !frames.isEmpty, !Task.isCancelled else { return }
            while !Task.isCancelled {
                for (image, delay) in frames {
                    guard !Task.isCancelled else { return }
                    frame = image
                    do { try await Task.sleep(for: .seconds(delay)) }
                    catch { return }
                }
            }
        }
    }
}

private struct AirPlayPicker: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.player = player
        view.setAccessibilityLabel("Choose an AirPlay Output")
        return view
    }

    func updateNSView(_ view: AVRoutePickerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

@MainActor private struct EqualizerPanel: View {
    @ObservedObject var library: Library
    @State private var draggingBand: Int?
    private let travel = 116.0

    var body: some View {
        let selected = EqualizerPreset.allCases.first { $0.gains == library.equalizerGains }
        let usingDLNA = library.renderer != nil
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("Equalizer", isOn: $library.equalizerEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Spacer()
                Menu {
                    ForEach(EqualizerPreset.allCases) { preset in
                        Button {
                            library.selectEqualizerPreset(preset)
                        } label: {
                            if preset == selected { Label(preset.rawValue, systemImage: "checkmark") }
                            else { Text(preset.rawValue) }
                        }
                    }
                } label: {
                    Text(selected?.rawValue ?? "Custom")
                }
                .menuStyle(.borderlessButton)
                .modifier(ButtonFeedback())
                .fixedSize()
                .accessibilityLabel("Equalizer Preset")
                .accessibilityValue(selected?.rawValue ?? "Custom")
            }
            .disabled(usingDLNA)
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 5) {
                    Text("dB").frame(height: 15)
                    VStack {
                        Text("+12")
                        Spacer()
                        Text("0")
                        Spacer()
                        Text("−12")
                    }
                    .frame(height: travel)
                }
                .font(.caption.monospacedDigit()).foregroundStyle(mutedText)
                .accessibilityHidden(true)
                ZStack(alignment: .top) {
                    Rectangle().fill(.white.opacity(0.11))
                        .frame(height: 1)
                        .padding(.top, 20 + travel / 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    HStack(spacing: 9) {
                        ForEach(EqualizerTap.frequencies.indices, id: \.self) { band in
                            fader(band)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .disabled(usingDLNA)
            .opacity(usingDLNA ? 0.45 : 1)
            Text(usingDLNA
                 ? "Equalizer is unavailable while playing on \(library.renderer?.name ?? "DLNA"). Switch output to This Mac or AirPlay to use it."
                 : "Applies to Mac playback and AirPlay. Double-click a band to reset to 0 dB.")
                .font(.caption).foregroundStyle(mutedText)
        }
        .frame(maxWidth: 450, alignment: .leading)
        .padding(.top, 9)
    }

    private func fader(_ band: Int) -> some View {
        let frequency = Int(EqualizerTap.frequencies[band])
        let gain = Int(library.equalizerGains[band].rounded())
        let label = frequency < 1_000 ? "\(frequency) Hz" : String(format: "%g kHz", Double(frequency) / 1_000)
        return VStack(spacing: 5) {
            Text(gain > 0 ? "+\(gain)" : "\(gain)")
                .font(.caption.monospacedDigit()).frame(height: 15)
                .accessibilityHidden(true)
            AccentSlider(value: Binding(
                get: { library.equalizerGains[band] },
                set: {
                    library.setEqualizerBand(band, gain: $0.rounded())
                    if draggingBand != band { library.applyEqualizer() }
                }
            ), range: -12...12, label: "\(frequency) Hz, gain in decibels", step: 1, neutral: 0) { editing in
                draggingBand = editing ? band : nil
                if !editing { library.applyEqualizer() }
            }
            .frame(width: travel)
            .rotationEffect(.degrees(-90))
            .frame(width: 30, height: travel)
            .disabled(!library.equalizerEnabled)
            .onTapGesture(count: 2) {
                guard library.equalizerEnabled else { return }
                library.setEqualizerBand(band, gain: 0)
                library.applyEqualizer()
            }
            Text(label).font(.caption).foregroundStyle(mutedText)
                .accessibilityHidden(true)
        }
    }
}

@MainActor private struct AccentSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let label: String
    var step = 0.01
    var smoothing = 0.0
    var neutral: Double?
    var onEditingChanged: (Bool) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var dragging = false
    @State private var position = 0.0

    private func clamped(_ input: Double) -> Double {
        min(range.upperBound, max(range.lowerBound, input))
    }

    var body: some View {
        GeometryReader { geometry in
            let inset = 6.0
            let width = max(1, geometry.size.width - inset * 2)
            let fraction = (clamped(position) - range.lowerBound) / (range.upperBound - range.lowerBound)
            let base = neutral.map { (clamped($0) - range.lowerBound) / (range.upperBound - range.lowerBound) } ?? 0
            let active = enabled && (hovered || focused || dragging)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.15))
                    .frame(width: width, height: 3)
                    .offset(x: inset)
                Capsule().fill(selection)
                    .frame(width: width * abs(fraction - base), height: 3)
                    .offset(x: inset + width * min(fraction, base))
                Circle().fill(selection.opacity(active ? 0.25 : 0))
                    .overlay {
                        if focused {
                            Circle().stroke(selection, lineWidth: 2)
                        }
                    }
                    .frame(width: 18, height: 18)
                    .offset(x: inset + width * fraction - 9)
                Circle().fill(selection)
                    .frame(width: 10, height: 10)
                    .offset(x: inset + width * fraction - 5)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .opacity(enabled ? 1 : 0.40)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: active)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { change in
                    guard enabled else { return }
                    if !dragging {
                        focused = true
                        dragging = true
                        onEditingChanged(true)
                    }
                    let target = clamped(range.lowerBound + (change.location.x - inset) / width *
                                         (range.upperBound - range.lowerBound))
                    position = target
                    value = target
                }
                .onEnded { _ in
                    guard dragging else { return }
                    onEditingChanged(false)
                    dragging = false
                })
        }
        .frame(height: 19)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { adjust(-step) }
        .onKeyPress(.downArrow) { adjust(-step) }
        .onKeyPress(.rightArrow) { adjust(step) }
        .onKeyPress(.upArrow) { adjust(step) }
        .accessibilityRepresentation {
            Slider(value: $value, in: range, step: step)
                .accessibilityLabel(label)
        }
        .onChange(of: value, initial: true) { previous, next in
            let interpolate = !dragging && !reduceMotion && smoothing > 0 && next > previous && next - previous <= 2
            withAnimation(interpolate ? .linear(duration: smoothing) : nil) {
                position = clamped(next)
            }
        }
    }

    private func adjust(_ amount: Double) -> KeyPress.Result {
        guard enabled else { return .ignored }
        value = clamped(value + amount)
        return .handled
    }
}

@MainActor private struct PlayerVolume: View {
    @ObservedObject var library: Library

    var body: some View {
        if let device = library.renderer {
            if library.receiverVolume != nil {
                AccentSlider(value: Binding(
                    get: { library.receiverVolume ?? 0 },
                    set: { library.changeReceiverVolume($0) }
                ), range: 0...1, label: "Volume for \(device.name)")
                .help("Volume for \(device.name)")
            } else {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(mutedText)
                    .accessibilityLabel("Receiver volume not yet available")
                    .help("Volume control isn’t available for \(device.name)")
            }
        } else {
            AccentSlider(value: $library.volume, range: 0...1, label: "Volume")
        }
    }
}

@MainActor private struct PlayerTransport: View {
    @ObservedObject var library: Library
    let expanded: Bool

    var body: some View {
        HStack(spacing: expanded ? 19 : 10) {
            control("backward.fill", "Previous Track", size: expanded ? 25 : 14, width: 44) {
                library.previous()
            }
            .disabled(library.current == nil || !library.canStartPlayback)
            let pausable = library.playing || library.preparingCast
            control(pausable ? "pause.fill" : "play.fill", pausable ? "Pause" : "Play",
                    size: expanded ? 37 : 23, width: expanded ? 57 : 44) {
                library.toggle()
            }
            .disabled(library.queue.isEmpty || !library.canStartPlayback)
            control("forward.fill", "Next Track", size: expanded ? 25 : 14, width: 44) {
                library.next()
            }
            .disabled(!library.canAdvance)
        }
        .buttonStyle(SubtleButton(hoverColor: .white))
    }

    private func control(_ symbol: String, _ name: String, size: CGFloat, width: CGFloat,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(symbol == "play.fill" || symbol == "pause.fill" ? Color.white : textColor)
                .frame(width: width, height: expanded ? 50 : 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(name)
        .help(name)
    }
}

@MainActor private struct QueueModeControls: View {
    @ObservedObject var library: Library

    var body: some View {
        HStack(spacing: 4) {
            modeButton("shuffle", library.shuffleEnabled ? "Shuffle On" : "Shuffle Off",
                       active: library.shuffleEnabled, action: library.toggleShuffle)
            modeButton(library.repeatMode == .one ? "repeat.1" : "repeat", library.repeatMode.rawValue,
                       active: library.repeatMode != .off, action: library.cycleRepeat)
            let repeatOff = library.repeatMode == .off
            let autoplayActive = repeatOff && library.autoplayEnabled
            modeButton("infinity",
                       repeatOff ? (library.autoplayEnabled ? "Autoplay On" : "Autoplay Off") : "Autoplay paused by repeat",
                       active: autoplayActive, action: library.toggleAutoplay)
                .disabled(!repeatOff)
        }
    }

    private func modeButton(_ symbol: String, _ label: String, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 32)
                .foregroundStyle(active ? textColor : mutedText)
                .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(hoverColor: .white))
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
        .modifier(ControlTooltip(label: label))
    }
}

@MainActor private struct NowPlaying<Outputs: View, Queue: View>: View {
    @ObservedObject var library: Library
    let selectedOutput: MacOutput
    let close: () -> Void
    let motionVisible: Bool
    @ViewBuilder let outputPicker: (@escaping () -> Void) -> Outputs
    @ViewBuilder let queue: () -> Queue
    let newPlaylist: (Track) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorContrast
    @AppStorage("expanded-player-volume") private var showsVolume = true
    @AppStorage("expanded-player-details") private var showsDetails = true
    @AppStorage("expanded-player-favorite") private var showsFavorite = true
    @AppStorage("expanded-player-lyrics") private var showsLyricsButton = true
    @AppStorage("expanded-player-queue") private var showsQueueButton = true
    @AppStorage("expanded-player-output") private var showsOutput = true
    @AppStorage("expanded-player-artwork") private var showsArtworkBackdrop = true
    @AppStorage("expanded-player-panel") private var panelRaw = Panel.lyrics.rawValue
    private var panel: Panel { Panel(rawValue: panelRaw) ?? .lyrics }
    @State private var lyricsResult: LyricsCatalog.Result?
    @State private var loading = false
    @State private var lyricsError = false
    @State private var lyricsRetry = 0
    @State private var movingPlayhead = false
    @State private var playhead = 0.0
    @State private var choosingOutput = false
    @State private var choosingPlaylist = false
    @State private var playlistFeedback: String?

    private enum Panel: String { case controls, lyrics, queue, equalizer }
    private struct LyricsRequest: Equatable {
        let songID: String?
        let retry: Int
    }

    var body: some View {
        GeometryReader { geometry in
            if let song = library.current {
                let size = min(360, geometry.size.width * 0.38, max(180, geometry.size.height - 182))
                HStack(spacing: 32) {
                    VStack(alignment: .leading, spacing: 7) {
                        MovingCover(id: song.coverArt, server: library.server,
                                    playing: library.playing && motionVisible, size: size)
                            .frame(width: size, height: size)
                            .shadow(color: .black.opacity(0.38), radius: 18, y: 8)
                        Text(song.title).font(.system(size: 29, weight: .bold))
                            .lineLimit(2).padding(.top, 9)
                        if let artist = song.artist {
                            ArtistCredit(library: library, name: artist, id: song.artistId, beforeOpening: close)
                                .font(.title3.weight(.medium))
                        }
                        if let album = song.album {
                            if let stubAlbum = Album(stubFrom: song) {
                                Button {
                                    close()
                                    library.navigate(.album(stubAlbum))
                                } label: {
                                    Text(album).foregroundStyle(mutedText).lineLimit(1)
                                }
                                .buttonStyle(TextLinkButton())
                                .help("Open album \(album)")
                            } else {
                                Text(album).foregroundStyle(mutedText).lineLimit(1)
                            }
                        }
                    }
                    .frame(width: size, alignment: .leading)
                    VStack(spacing: 10) {
                        utilityBar(song).zIndex(1)
                        if panel == .lyrics {
                            lyricPane
                        } else if panel == .queue {
                            queue()
                                .verticalEdgeFade(14)
                        } else if panel == .equalizer {
                            EqualizerPanel(library: library)
                                .frame(maxHeight: .infinity)
                        } else {
                            Spacer(minLength: 0)
                        }
                        progress(song)
                        PlayerTransport(library: library, expanded: true)
                        if showsVolume {
                            HStack(spacing: 10) {
                                Image(systemName: "speaker.fill")
                                PlayerVolume(library: library)
                                Image(systemName: "speaker.wave.3.fill")
                            }
                            .font(.caption).foregroundStyle(mutedText)
                            .frame(maxWidth: 245)
                        }
                        if panel == .controls { Spacer(minLength: 0) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(28)
                .background {
                    ZStack {
                        surface
                        if showsArtworkBackdrop {
                            RecordArt(id: song.coverArt, server: library.server, pixels: 120)
                                .scaleEffect(1.18)
                                .blur(radius: 52)
                                .opacity(0.28)
                                .drawingGroup()
                        }
                        LinearGradient(colors: [canvas.opacity(0.18), canvas.opacity(0.85)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                    .accessibilityHidden(true)
                }
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .stroke(
                            LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.05)],
                                           startPoint: .top, endPoint: .bottom),
                            lineWidth: 0.75
                        )
                        .allowsHitTesting(false)
                }
                .background {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(surface)
                        .shadow(color: .black.opacity(0.28), radius: 28, y: 12)
                }
                .contentShape(RoundedRectangle(cornerRadius: 26))
                .onTapGesture {}
            }
        }
        .frame(maxWidth: 1120, maxHeight: 780)
        .onExitCommand(perform: close)
        .onChange(of: library.current?.id) {
            movingPlayhead = false
            playlistFeedback = nil
        }
        .task(id: LyricsRequest(songID: panel == .lyrics ? library.current?.id : nil, retry: lyricsRetry)) {
            lyricsResult = nil
            lyricsError = false
            loading = false
            guard panel == .lyrics, let song = library.current else { return }
            loading = true
            do {
                let result = try await LyricsCatalog.lookup(song)
                try Task.checkCancellation()
                lyricsResult = result
            } catch {
                if !Task.isCancelled { lyricsError = true }
            }
            if !Task.isCancelled { loading = false }
        }
    }

    private func utilityBar(_ song: Track) -> some View {
        let favorite = library.favoriteOverrides[song.id] ?? (song.starred != nil)
        let canSave = song.localURL == nil && library.server != nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 3) {
                if showsLyricsButton || panel == .lyrics {
                    icon("quote.bubble", panel == .lyrics ? "Hide Lyrics" : "Show Lyrics",
                         active: panel == .lyrics) { toggle(.lyrics) }
                }
                if showsQueueButton || panel == .queue {
                    icon("list.bullet", panel == .queue ? "Hide Queue" : "Show Queue",
                         active: panel == .queue) { toggle(.queue) }
                        .keyboardShortcut("k")
                }
                icon("slider.horizontal.3", panel == .equalizer ? "Hide Equalizer" : "Show Equalizer",
                     active: panel == .equalizer) { toggle(.equalizer) }
                QueueModeControls(library: library)
                Spacer(minLength: 4)
                if showsFavorite && canSave {
                    icon(favorite ? "heart.fill" : "heart",
                         favorite ? "Remove from Favorites" : "Add to Favorites", active: favorite) {
                        Task { await library.setFavorite(song, to: !favorite) }
                    }
                }
                if showsOutput {
                    icon(selectedOutput.symbol, "Audio Output: \(selectedOutput.name)") { choosingOutput.toggle() }
                        .popover(isPresented: $choosingOutput) { outputPicker { choosingOutput = false } }
                }
                Menu {
                    Button("Add to Playlist…") { choosingPlaylist = true }.disabled(!canSave)
                    Button("New Playlist…") { newPlaylist(song) }.disabled(!canSave)
                    Button("Song Radio") { library.startRadio(song) }.disabled(!canSave || !library.canRequestPlayback)
                    Button(panel == .lyrics ? "Hide Lyrics" : "Show Lyrics") { toggle(.lyrics) }
                    if showsQueueButton || panel == .queue {
                        Button(panel == .queue ? "Hide Queue" : "Show Queue") { toggle(.queue) }
                    } else {
                        Button("Show Queue") { toggle(.queue) }.keyboardShortcut("k")
                    }
                    Menu("Show in Player") {
                        Toggle("Volume Slider", isOn: $showsVolume)
                        Toggle("Audio Quality Info", isOn: $showsDetails)
                        Toggle("Favorite Button", isOn: $showsFavorite)
                        Toggle("Lyrics Button", isOn: $showsLyricsButton)
                        Toggle("Queue Button", isOn: $showsQueueButton)
                        Toggle("Output Button", isOn: $showsOutput)
                        Toggle("Artwork Backdrop", isOn: $showsArtworkBackdrop)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 17))
                        .frame(width: 30, height: 32)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .modifier(ButtonFeedback())
                .fixedSize()
                .accessibilityLabel("Player Options")
                .modifier(ControlTooltip(label: "Player Options"))
                .popover(isPresented: $choosingPlaylist) {
                    PlaylistChooser(library: library, song: song) { name in
                        playlistFeedback = "Added to \(name)"
                        choosingPlaylist = false
                    }
                    .id(song.id)
                }
                icon("xmark", "Close Player", action: close).keyboardShortcut(.cancelAction)
            }
            if let playlistFeedback {
                Text(playlistFeedback).font(.caption).foregroundStyle(mutedText)
            }
            if let notice = library.notice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                    Text(notice).font(.caption).foregroundStyle(textColor)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    icon("xmark", "Dismiss Message") { library.notice = nil }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(surface.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func icon(_ symbol: String, _ label: String, active: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 30, height: 32)
                .foregroundStyle(active ? selection : textColor)
                .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton())
        .accessibilityLabel(label)
        .modifier(ControlTooltip(label: label))
    }

    private func toggle(_ selection: Panel) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            panelRaw = (panel == selection ? Panel.controls : selection).rawValue
        }
    }

    private func progress(_ song: Track) -> some View {
        let details = library.streamDetails?.text ?? library.sourceDetails?.text
        let helpText = showsDetails && details != nil ? audioDetails(song) : ""
        return PlaybackPositionReader(clock: library.playbackPosition) { position in
            VStack(spacing: 4) {
                AccentSlider(value: Binding(
                    get: { movingPlayhead ? playhead : position },
                    set: { if movingPlayhead { playhead = $0 } else { library.seek($0) } }
                ), range: 0...max(library.length, 1), label: "Playback Position", step: 1,
                   smoothing: library.playing ? (library.renderer == nil ? 0.20 : 0.88) : 0) { editing in
                    if editing { playhead = library.position }
                    else { library.seek(playhead) }
                    movingPlayhead = editing
                }
                .id(song.id)
                .disabled(library.length <= 0 || library.outputBusy)
                HStack {
                    Text(clock(movingPlayhead ? playhead : position))
                    Spacer(minLength: 8)
                    if library.preparingCast {
                        Text("Preparing audio…")
                    } else if showsDetails, let details {
                        Text(library.streamDetails?.text == nil ? "Source \(details)" : details)
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.08), in: Capsule())
                            .lineLimit(1)
                            .help(helpText)
                    }
                    Spacer(minLength: 8)
                    Text(clock(library.length > 0 ? library.length : nil))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(mutedText)
            }
        }
    }

    private func audioDetails(_ song: Track) -> String {
        var source = [library.sourceDetails?.text].compactMap { $0 }
        if let rate = song.samplingRate, rate > 0 { source.append("\(Double(rate) / 1000) kHz") }
        if let depth = song.bitDepth, depth > 0 { source.append("\(depth)-bit") }
        if let channels = song.channelCount, channels > 0 { source.append("\(channels) ch") }
        return "\(source.joined(separator: " · "))\nOutput: \(selectedOutput.name)"
    }

    private var lyricPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case .lyrics(let lyrics) = lyricsResult {
                PlaybackPositionReader(clock: library.playbackPosition) { position in
                    let active = lyrics.activeLine(at: position)
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 15) {
                                ForEach(lyrics.lines.indices, id: \.self) { index in
                                    lyricLine(lyrics.lines[index], synced: lyrics.synced, index: index, active: active)
                                }
                            }
                            .padding(.vertical, 16)
                            .padding(.trailing, 10)
                        }
                        .verticalEdgeFade(20)
                        .onChange(of: active, initial: true) { previous, index in
                            guard let index else {
                                if !lyrics.lines.isEmpty { scroll.scrollTo(0, anchor: .top) }
                                return
                            }
                            withAnimation(reduceMotion || previous == nil ? nil : .easeInOut(duration: 0.25)) {
                                scroll.scrollTo(index, anchor: UnitPoint(x: 0, y: 0.32))
                            }
                        }
                    }
                }
            } else if loading {
                ProgressView("Loading lyrics…").controlSize(.small)
            } else if lyricsError {
                Text("Couldn’t reach the lyrics catalog.").foregroundStyle(mutedText)
                Button("Retry Lyrics") { lyricsRetry += 1 }.buttonStyle(SubtleButton())
            } else if case .instrumental = lyricsResult {
                Text("Instrumental track").foregroundStyle(mutedText)
            } else {
                Text("No matching lyrics found.").foregroundStyle(mutedText)
            }
            Link("Lyrics from LRCLIB", destination: URL(string: "https://lrclib.net")!)
                .buttonStyle(TextLinkButton())
                .font(.caption2).foregroundStyle(mutedText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func lyricLine(_ line: SongLyrics.Line, synced: Bool, index: Int, active: Int?) -> some View {
        let distance = index - (active ?? -1)
        let minimum = colorContrast == .increased ? 0.72 : 0.32
        let opacity = !synced || distance == 0 ? 1 : distance < 0 ? minimum : max(minimum, 0.84 - 0.10 * Double(distance))
        let label = Text(line.value.isEmpty ? "♪" : line.value)
            .font(.system(size: synced ? 27 : 23, weight: .bold))
            .multilineTextAlignment(.leading)
            .foregroundStyle(textColor.opacity(opacity))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: opacity)
        if synced, let start = line.start {
            Button { library.seek(start / 1000) } label: { label }
                .buttonStyle(TextLinkButton())
                .accessibilityAddTraits(distance == 0 ? .isSelected : [])
        } else {
            label
        }
    }
}

@MainActor private struct PlaylistChooser: View {
    @ObservedObject var library: Library
    let song: Track
    let added: (String) -> Void
    @State private var playlists: [MusicPlaylist] = []
    @State private var working = true
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if working { ProgressView().controlSize(.small) }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(mutedText)
            } else if !working && playlists.isEmpty {
                Text("No editable playlists.").foregroundStyle(mutedText)
            }
            if !playlists.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(playlists) { playlist in
                            Button {
                                working = true
                                failure = nil
                                Task {
                                    defer { working = false }
                                    do {
                                        try await library.addToPlaylist(song, playlist: playlist)
                                        added(playlist.name)
                                    } catch {
                                        failure = error.localizedDescription
                                    }
                                }
                            } label: {
                                Label(playlist.name, systemImage: "music.note.list")
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(SubtleButton(row: true))
                            .disabled(working)
                        }
                    }
                }
                .frame(height: min(240, CGFloat(playlists.count) * 34))
            }
        }
        .padding(15)
        .frame(width: 255)
        .task {
            defer { working = false }
            guard let server = library.server else { return }
            do {
                let result = try await server.request("getPlaylists").playlists?.playlist ?? []
                try Task.checkCancellation()
                playlists = result.filter { $0.owner == nil || $0.owner == server.username }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}

private enum ServerConnectionMode {
    case existing, newServer, newUser
}

@MainActor private struct ConnectionSheet: View {
    @ObservedObject var library: Library
    let mode: ServerConnectionMode
    let close: () -> Void

    private enum ProtocolChoice: String, CaseIterable, Identifiable {
        case https, http
        var id: Self { self }
    }
    private enum Field: Hashable { case address, username, password }
    @FocusState private var focused: Field?
    @State private var scheme = ProtocolChoice.https
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var remember = false
    @State private var error: String?
    @State private var working = false

    var body: some View {
        ZStack {
            Button(action: close) { Color.black.opacity(0.54) }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
                .disabled(working)
            VStack(alignment: .leading, spacing: 18) {
                Text(mode == .newUser ? "Add User" : mode == .newServer ? "Add Server" : "Connect to a Music Server")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Grid(alignment: .leading, horizontalSpacing: 13, verticalSpacing: 9) {
                    GridRow {
                        fieldLabel("Server")
                        field {
                            HStack(spacing: 4) {
                                Menu {
                                    ForEach(ProtocolChoice.allCases) { choice in
                                        Button(choice.rawValue + "://") { scheme = choice }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(scheme.rawValue + "://")
                                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                                    }
                                    .font(.callout)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 4))
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .modifier(ButtonFeedback())
                                .accessibilityLabel("Protocol")
                                .accessibilityValue(scheme.rawValue + "://")
                                .fixedSize()
                                TextField("", text: $address, prompt: Text("music.example.com"))
                                    .textFieldStyle(.plain)
                                    .accessibilityLabel("Server Address")
                                    .focused($focused, equals: .address)
                                    .onSubmit { focused = .username }
                            }
                        }
                        .disabled(mode == .newUser)
                    }
                    GridRow {
                        fieldLabel("Username")
                        field {
                            TextField("", text: $username)
                                .textFieldStyle(.plain)
                                .accessibilityLabel("Username")
                                .focused($focused, equals: .username)
                                .onSubmit { focused = .password }
                        }
                    }
                    GridRow {
                        fieldLabel("Password")
                        field {
                            SecureField("", text: $password)
                                .textFieldStyle(.plain)
                                .accessibilityLabel("Password")
                                .focused($focused, equals: .password)
                                .onSubmit {
                                    guard !working, !address.isEmpty, !username.isEmpty, !password.isEmpty else { return }
                                    Task { await connect() }
                                }
                        }
                    }
                    GridRow {
                        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                        Toggle("Remember Password in Keychain", isOn: $remember)
                            .toggleStyle(.checkbox)
                    }
                }
                .disabled(working)
                if let error { Text(error).foregroundStyle(.red).font(.callout) }
                HStack {
                    if working { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Cancel", action: close)
                        .buttonStyle(SubtleButton())
                        .keyboardShortcut(.cancelAction)
                        .disabled(working)
                    Button(mode == .newUser ? "Add User" : "Connect") { Task { await connect() } }
                        .buttonStyle(SubtleButton(prominent: true, framed: true))
                        .keyboardShortcut(.defaultAction)
                        .disabled(working || address.isEmpty || username.isEmpty || password.isEmpty)
                }
            }
            .padding(24)
            .frame(width: 465)
            .foregroundStyle(textColor)
            .background(surface, in: RoundedRectangle(cornerRadius: 18))
            .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
            .accessibilityAddTraits(.isModal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: address) { usePastedProtocol(address) }
        .onAppear {
            if mode != .newServer, let server = library.server ?? library.profile {
                usePastedProtocol(server.root.absoluteString)
                if mode == .existing { username = server.username }
            }
            remember = mode == .newUser || (mode == .existing && library.profile != nil)
            focused = mode == .newUser ? .username : .address
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).font(.callout).foregroundStyle(mutedText).gridColumnAlignment(.trailing)
    }

    private func field<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 7))
    }

    private func usePastedProtocol(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = trimmed.range(of: "://"),
              let explicit = ProtocolChoice(rawValue: trimmed[..<separator.lowerBound].lowercased()) else { return }
        scheme = explicit
        address = String(trimmed[separator.upperBound...])
    }

    private func connect() async {
        working = true
        error = nil
        defer { working = false }
        do {
            let endpoint = address.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = endpoint.contains("://") ? endpoint : scheme.rawValue + "://" + endpoint
            let connection = try Server(address: url, username: username, password: password, allowLocalHTTP: scheme == .http)
            try await library.connect(connection, remember: remember)
            close()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

#if !SOUNDSHELF_TEST
@main struct SoundShelfApp: App {
    @StateObject private var library = Library(checkpointDefaults: .standard)
    var body: some Scene {
        Window("SoundShelf", id: "library") { Shelf(library: library) }
            .defaultSize(width: 1120, height: 720)
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("Add Files…") {
                        library.navigate(.page(.files))
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.audio]
                        panel.allowsMultipleSelection = true
                        panel.canChooseDirectories = false
                        if panel.runModal() == .OK, !panel.urls.isEmpty {
                            Task { await library.importFiles(panel.urls) }
                        }
                    }
                    .keyboardShortcut("o")
                }
                CommandMenu("Playback") {
                    Button("Play/Pause", action: library.toggle)
                        .keyboardShortcut(.space, modifiers: [])
                        .disabled(library.queue.isEmpty || !library.canStartPlayback)
                    Button("Previous Track", action: library.previous)
                        .keyboardShortcut(.leftArrow)
                        .disabled(library.current == nil || !library.canStartPlayback)
                    Button("Next Track", action: library.next)
                        .keyboardShortcut(.rightArrow)
                        .disabled(!library.canAdvance)
                    Divider()
                    Button("Back 10 Seconds") { library.seek(library.position - 10) }
                        .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                        .disabled(library.length <= 0 || library.outputBusy)
                    Button("Forward 10 Seconds") { library.seek(library.position + 10) }
                        .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                        .disabled(library.length <= 0 || library.outputBusy)
                    Divider()
                    Button("Volume Up") { library.adjustVolume(by: 0.05) }
                        .keyboardShortcut(.upArrow)
                        .disabled(library.renderer != nil && library.receiverVolume == nil)
                    Button("Volume Down") { library.adjustVolume(by: -0.05) }
                        .keyboardShortcut(.downArrow)
                        .disabled(library.renderer != nil && library.receiverVolume == nil)
                    Divider()
                    Button("Mark Dropout") { Task { await library.markDropout() } }
                        .keyboardShortcut("d", modifiers: [.command, .shift])
                        .disabled(!library.canMarkDropout)
                }
            }
    }
}
#endif
