import AppKit
import CoreAudio
import CryptoKit
import Darwin
import ImageIO
import os
import Security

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
    var year: Int? = nil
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

    enum Source: Equatable, Hashable, Sendable {
        case remote(id: String)
        case local(URL)
    }

    var source: Source {
        if id.hasPrefix("file:"), let url = URL(string: id) { return .local(url) }
        return .remote(id: id)
    }

    var isLocal: Bool { if case .local = source { true } else { false } }
    var isRemote: Bool { !isLocal }

    var localURL: URL? {
        if case .local(let url) = source { url } else { nil }
    }

    var creditedArtists: [CreditedArtist] {
        creditedArtists(using: .empty)
    }

    func creditedArtists(using directory: ArtistDirectory) -> [CreditedArtist] {
        ArtistCredits.resolve(artists: artists, display: artist, artistId: artistId, directory: directory)
    }
}

struct AudioStreamDetails: Sendable {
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
    var creditedArtists: [CreditedArtist] {
        creditedArtists(using: .empty)
    }

    func creditedArtists(using directory: ArtistDirectory) -> [CreditedArtist] {
        ArtistCredits.resolve(artists: artists, display: artist, artistId: artistId, directory: directory)
    }

    enum ArtistSection: String, CaseIterable, Identifiable {
        case album = "Albums", ep = "EPs", single = "Singles", featured = "Featured On"
        var id: Self { self }
    }

    func section(for artist: Artist, directory: ArtistDirectory = .empty) -> ArtistSection {
        let sourceIDs = Set(directory.sourceIDs(for: artist))
        let artistNorm = ReleaseCatalog.normalizedName(artist.name)
        if let credits = artists, !credits.isEmpty {
            if !credits.contains(where: { sourceIDs.contains($0.id) }) { return .featured }
        } else if let artistId, !artistId.isEmpty {
            if !sourceIDs.contains(artistId) { return .featured }
        } else if artistId == nil, let credited = self.artist {
            let directMatch = ReleaseCatalog.normalizedName(credited) == artistNorm
            let creditMatch = !directMatch && !directory.isEmpty
                && ArtistCredits.resolve(artists: nil, display: credited, artistId: nil, directory: directory)
                    .contains { $0.artistID == artist.id || ReleaseCatalog.normalizedName($0.name) == artistNorm }
            if !directMatch && !creditMatch { return .featured }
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

struct CreditedArtist: Equatable, Hashable, Identifiable, Sendable {
    let artistID: String?
    let name: String
    let catalogID: UUID?

    var id: String { "\(artistID ?? "")|\(name)" }

    init(artistID: String? = nil, name: String, catalogID: UUID? = nil) {
        let trimmedID = artistID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.artistID = trimmedID?.isEmpty == false ? trimmedID : nil
        self.name = name
        self.catalogID = catalogID
    }
}

struct ArtistDirectory: Sendable, Equatable {
    static let empty = ArtistDirectory()
    static let syntheticIDPrefix = "teacup-artist:"

    let artists: [Artist]
    let sourceIDsByArtistID: [String: [String]]
    let creditsByCompoundID: [String: [CreditedArtist]]
    let creditsByNormalizedName: [String: [CreditedArtist]]
    let artistByNormalizedName: [String: Artist]
    let artistByID: [String: Artist]
    let compoundIDs: Set<String>

    var isEmpty: Bool { artists.isEmpty && compoundIDs.isEmpty }

    init() {
        artists = []
        sourceIDsByArtistID = [:]
        creditsByCompoundID = [:]
        creditsByNormalizedName = [:]
        artistByNormalizedName = [:]
        artistByID = [:]
        compoundIDs = []
    }

    static func isSyntheticID(_ id: String) -> Bool {
        id.hasPrefix(syntheticIDPrefix)
    }

    static func syntheticID(for name: String) -> String {
        syntheticIDPrefix + ReleaseCatalog.normalizedName(name)
    }

    static func splitCollaboration(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let separator = /(?i)(?:,\s+(?:(?:&|and)\s+)?|\s+(?:&|x|\+|vs\.?|with|and)\s+)/
        return trimmed.split(separator: separator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Splits like `splitCollaboration`, but keeps any run of adjacent pieces whose original text is a
    /// name in `known` together, preferring the longest run, so "Above & Beyond & Armin van Buuren"
    /// becomes ["Above & Beyond", "Armin van Buuren"] when "Above & Beyond" is in the library.
    /// The whole string never counts as a run, since every compound is its own library entry.
    static func splitCollaboration(_ raw: String, keeping known: Set<String>) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let separator = /(?i)(?:,\s+(?:(?:&|and)\s+)?|\s+(?:&|x|\+|vs\.?|with|and)\s+)/
        var ranges: [Range<String.Index>] = []
        var cursor = trimmed.startIndex
        for match in trimmed.matches(of: separator) {
            if match.range.lowerBound > cursor { ranges.append(cursor..<match.range.lowerBound) }
            cursor = match.range.upperBound
        }
        if cursor < trimmed.endIndex { ranges.append(cursor..<trimmed.endIndex) }
        guard ranges.count > 1 else { return ranges.isEmpty ? [] : [trimmed] }
        var pieces: [String] = []
        var i = 0
        while i < ranges.count {
            var end = i
            for j in stride(from: ranges.count - 1, to: i, by: -1) where !(i == 0 && j == ranges.count - 1) {
                let span = String(trimmed[ranges[i].lowerBound..<ranges[j].upperBound])
                if known.contains(ReleaseCatalog.normalizedName(span)) { end = j; break }
            }
            pieces.append(String(trimmed[ranges[i].lowerBound..<ranges[end].upperBound])
                .trimmingCharacters(in: .whitespacesAndNewlines))
            i = end + 1
        }
        return pieces.filter { !$0.isEmpty }
    }

    private static func mergeAlbumCount(_ lhs: Int?, _ rhs: Int?) -> Int? {
        switch (lhs, rhs) {
        case (nil, nil): nil
        case (let a?, nil): a
        case (nil, let b?): b
        case (let a?, let b?): a + b
        }
    }

    init(rawArtists: [Artist]) {
        // Pass 1: an artist is standalone unless its name splits into pieces, at least one of which is
        // another library artist. Multi-word names such as "Above & Beyond" stay standalone and can be
        // matched as a whole piece of a larger collaboration.
        let allNorms = Set(rawArtists.map { ReleaseCatalog.normalizedName($0.name) }.filter { !$0.isEmpty })
        var standaloneByNorm: [String: Artist] = [:]
        for artist in rawArtists {
            let norm = ReleaseCatalog.normalizedName(artist.name)
            guard !norm.isEmpty else { continue }
            let pieces = Self.splitCollaboration(artist.name, keeping: allNorms)
                .map(ReleaseCatalog.normalizedName)
            let isCompound = Set(pieces).count > 1 && pieces.contains { $0 != norm && allNorms.contains($0) }
            if !isCompound, standaloneByNorm[norm] == nil {
                standaloneByNorm[norm] = artist
            }
        }
        let standaloneNorms = Set(standaloneByNorm.keys)

        // Pass 2: detect collaborations whose pieces match at least one standalone artist.
        var hiddenIDs = Set<String>()
        var extraSources: [String: [String]] = [:]
        var extraCounts: [String: Int] = [:]
        var extraCovers: [String: String] = [:]

        struct SyntheticBuilder {
            let id: String
            let name: String
            var coverArt: String?
            var albumCount: Int?
            var sourceIDs: [String]
        }
        var syntheticsByNorm: [String: SyntheticBuilder] = [:]
        var creditsByID: [String: [CreditedArtist]] = [:]
        var creditsByNorm: [String: [CreditedArtist]] = [:]

        for artist in rawArtists {
            let pieces = Self.splitCollaboration(artist.name, keeping: standaloneNorms)
            guard pieces.count > 1 else { continue }
            var uniquePieces: [(name: String, norm: String)] = []
            var seenNorms = Set<String>()
            for piece in pieces {
                let norm = ReleaseCatalog.normalizedName(piece)
                guard !norm.isEmpty, seenNorms.insert(norm).inserted else { continue }
                uniquePieces.append((piece, norm))
            }
            guard uniquePieces.count > 1,
                  uniquePieces.contains(where: { standaloneByNorm[$0.norm] != nil }) else { continue }

            hiddenIDs.insert(artist.id)
            var credits: [CreditedArtist] = []
            for piece in uniquePieces {
                if let real = standaloneByNorm[piece.norm] {
                    if !extraSources[real.id, default: []].contains(artist.id) {
                        extraSources[real.id, default: []].append(artist.id)
                    }
                    if let count = artist.albumCount {
                        extraCounts[real.id, default: 0] += count
                    }
                    if extraCovers[real.id] == nil, let cover = artist.coverArt {
                        extraCovers[real.id] = cover
                    }
                    credits.append(CreditedArtist(
                        artistID: real.id,
                        name: piece.name,
                        catalogID: real.musicBrainzId.flatMap(UUID.init(uuidString:))
                    ))
                } else {
                    let synthID = Self.syntheticID(for: piece.name)
                    if var existing = syntheticsByNorm[piece.norm] {
                        if !existing.sourceIDs.contains(artist.id) {
                            existing.sourceIDs.append(artist.id)
                        }
                        if existing.coverArt == nil { existing.coverArt = artist.coverArt }
                        existing.albumCount = Self.mergeAlbumCount(existing.albumCount, artist.albumCount)
                        syntheticsByNorm[piece.norm] = existing
                    } else {
                        syntheticsByNorm[piece.norm] = SyntheticBuilder(
                            id: synthID,
                            name: piece.name,
                            coverArt: artist.coverArt,
                            albumCount: artist.albumCount,
                            sourceIDs: [artist.id]
                        )
                    }
                    credits.append(CreditedArtist(artistID: synthID, name: piece.name))
                }
            }
            creditsByID[artist.id] = credits
            let compoundNorm = ReleaseCatalog.normalizedName(artist.name)
            if !compoundNorm.isEmpty, creditsByNorm[compoundNorm] == nil {
                creditsByNorm[compoundNorm] = credits
            }
        }

        var visible: [Artist] = []
        var sources: [String: [String]] = [:]
        var byNorm: [String: Artist] = [:]
        var byID: [String: Artist] = [:]

        for artist in rawArtists where !hiddenIDs.contains(artist.id) {
            let extras = extraSources[artist.id] ?? []
            let mergedCount = Self.mergeAlbumCount(artist.albumCount, extraCounts[artist.id])
            let mergedArtist = Artist(
                id: artist.id,
                name: artist.name,
                coverArt: artist.coverArt ?? extraCovers[artist.id],
                albumCount: mergedCount,
                musicBrainzId: artist.musicBrainzId
            )
            visible.append(mergedArtist)
            sources[mergedArtist.id] = [mergedArtist.id] + extras
            byID[mergedArtist.id] = mergedArtist
            let norm = ReleaseCatalog.normalizedName(mergedArtist.name)
            if !norm.isEmpty, byNorm[norm] == nil {
                byNorm[norm] = mergedArtist
            }
        }

        for (norm, builder) in syntheticsByNorm {
            let synthetic = Artist(
                id: builder.id,
                name: builder.name,
                coverArt: builder.coverArt,
                albumCount: builder.albumCount,
                musicBrainzId: nil
            )
            visible.append(synthetic)
            sources[synthetic.id] = builder.sourceIDs
            byID[synthetic.id] = synthetic
            if byNorm[norm] == nil {
                byNorm[norm] = synthetic
            }
        }

        visible.sort {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }

        artists = visible
        sourceIDsByArtistID = sources
        creditsByCompoundID = creditsByID
        creditsByNormalizedName = creditsByNorm
        artistByNormalizedName = byNorm
        artistByID = byID
        compoundIDs = hiddenIDs
    }

    func artist(id: String) -> Artist? {
        artistByID[id]
    }

    func artist(named name: String) -> Artist? {
        let norm = ReleaseCatalog.normalizedName(name)
        guard !norm.isEmpty else { return nil }
        return artistByNormalizedName[norm]
    }

    func sourceIDs(for artist: Artist) -> [String] {
        if let mapped = sourceIDsByArtistID[artist.id] {
            return mapped
        }
        return Self.isSyntheticID(artist.id) ? [] : [artist.id]
    }

    func credits(forArtistID id: String?, name: String?) -> [CreditedArtist]? {
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
           let mapped = creditsByCompoundID[id] {
            return mapped
        }
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            let norm = ReleaseCatalog.normalizedName(name)
            if !norm.isEmpty, let mapped = creditsByNormalizedName[norm] {
                return mapped
            }
        }
        return nil
    }

    func resolvedSearchArtists(_ results: [Artist], matching query: String) -> [Artist] {
        guard !isEmpty else { return results }
        var resolved: [Artist] = []
        var seen = Set<String>()
        func append(_ artist: Artist) {
            if seen.insert(artist.id).inserted { resolved.append(artist) }
        }
        for raw in results {
            if let expanded = credits(forArtistID: raw.id, name: raw.name) {
                for credit in expanded {
                    if let targetID = credit.artistID, let known = artistByID[targetID] {
                        append(known)
                    } else if let known = artist(named: credit.name) {
                        append(known)
                    }
                }
            } else if let known = artistByID[raw.id] {
                append(known)
            } else {
                append(raw)
            }
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            for candidate in artists where Self.isSyntheticID(candidate.id)
                && candidate.name.localizedCaseInsensitiveContains(trimmedQuery) {
                append(candidate)
            }
        }
        return resolved
    }
}

enum ArtistCredits {
    /// Resolves individual credited artists from an OpenSubsonic `artists` array when present,
    /// otherwise splits combined display strings (e.g. `"GENER8ION; Yung Lean"`, `"A feat. B"`)
    /// without breaking single-ID artist names such as `"Simon & Garfunkel"`.
    static func resolve(artists: [Artist]?, display: String?, artistId: String?) -> [CreditedArtist] {
        resolve(artists: artists, display: display, artistId: artistId, directory: .empty)
    }

    static func resolve(
        artists: [Artist]?,
        display: String?,
        artistId: String?,
        directory: ArtistDirectory
    ) -> [CreditedArtist] {
        let trimmedID = artistId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validID = trimmedID?.isEmpty == false ? trimmedID : nil
        let trimmedDisplay = display?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validDisplay = trimmedDisplay?.isEmpty == false ? trimmedDisplay : nil

        if let artists, !artists.isEmpty {
            let cleaned = artists.compactMap { artist -> Artist? in
                let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return nil }
                return Artist(
                    id: artist.id.trimmingCharacters(in: .whitespacesAndNewlines),
                    name: name,
                    coverArt: artist.coverArt,
                    albumCount: artist.albumCount,
                    musicBrainzId: artist.musicBrainzId
                )
            }
            if cleaned.count > 1 {
                return deduplicated(cleaned.flatMap { artist -> [CreditedArtist] in
                    if let expanded = directory.credits(forArtistID: artist.id, name: artist.name) {
                        return expanded
                    }
                    return [CreditedArtist(artistID: artist.id, name: artist.name,
                                           catalogID: artist.musicBrainzId.flatMap(UUID.init(uuidString:)))]
                })
            }
            if let only = cleaned.first {
                // If a single `artists` entry contains an unambiguous multi-artist delimiter (e.g. ";"),
                // split it so each collaborator is navigable.
                let entryPieces = splitDisplay(only.name, allowAmbiguous: false)
                if entryPieces.count > 1 {
                    return deduplicated(entryPieces.flatMap { expandPiece($0, directory: directory) })
                }
                // If this single artist entry is a known library collaboration, expand it.
                if let expanded = directory.credits(forArtistID: only.id, name: only.name) {
                    if let validDisplay {
                        let displayPieces = splitDisplay(validDisplay, allowAmbiguous: false)
                        if displayPieces.count > 1 {
                            let onlyNorm = ReleaseCatalog.normalizedName(only.name)
                            return deduplicated(displayPieces.flatMap { piece -> [CreditedArtist] in
                                if ReleaseCatalog.normalizedName(piece) == onlyNorm { return expanded }
                                return expandPiece(piece, directory: directory)
                            })
                        }
                    }
                    return deduplicated(expanded)
                }
                // If the server only placed the primary artist in `artists` while `display` lists
                // additional collaborators via ";" or "feat.", preserve the primary ID and map the rest.
                if let validDisplay {
                    let displayPieces = splitDisplay(validDisplay, allowAmbiguous: false)
                    if displayPieces.count > 1 {
                        let primaryNorm = ReleaseCatalog.normalizedName(only.name)
                        return deduplicated(displayPieces.flatMap { piece -> [CreditedArtist] in
                            if ReleaseCatalog.normalizedName(piece) == primaryNorm {
                                return [CreditedArtist(artistID: only.id, name: piece,
                                                       catalogID: only.musicBrainzId.flatMap(UUID.init(uuidString:)))]
                            }
                            return expandPiece(piece, directory: directory)
                        })
                    }
                    if let displayExpanded = directory.credits(forArtistID: validID, name: validDisplay) {
                        return deduplicated(displayExpanded)
                    }
                }
                return [CreditedArtist(artistID: only.id, name: only.name,
                                       catalogID: only.musicBrainzId.flatMap(UUID.init(uuidString:)))]
            }
        }

        if let validDisplay {
            let unambiguous = splitDisplay(validDisplay, allowAmbiguous: false)
            if unambiguous.count > 1 {
                return deduplicated(unambiguous.flatMap { expandPiece($0, directory: directory) })
            }
            if let expanded = directory.credits(forArtistID: validID, name: validDisplay) {
                return deduplicated(expanded)
            }
            if validID == nil {
                let pieces = splitDisplay(validDisplay, allowAmbiguous: true)
                if pieces.count > 1 {
                    return deduplicated(pieces.flatMap { expandPiece($0, directory: directory) })
                }
            }
            return [CreditedArtist(artistID: validID, name: validDisplay)]
        }

        if let validID, let expanded = directory.credits(forArtistID: validID, name: nil) {
            return deduplicated(expanded)
        }
        return []
    }

    private static func expandPiece(_ name: String, directory: ArtistDirectory) -> [CreditedArtist] {
        if let expanded = directory.credits(forArtistID: nil, name: name) {
            return expanded
        }
        if let known = directory.artist(named: name) {
            return [CreditedArtist(artistID: known.id, name: name,
                                   catalogID: known.musicBrainzId.flatMap(UUID.init(uuidString:)))]
        }
        return [CreditedArtist(artistID: nil, name: name)]
    }

    static func splitDisplay(_ raw: String, allowAmbiguous: Bool) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // 1. Always split on semicolons (standard multi-artist delimiter, e.g. "GENER8ION; Yung Lean").
        var segments = trimmed.components(separatedBy: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let hadSemicolon = segments.count > 1

        // 2. Always split on explicit featuring markers ("feat.", "feat", "ft.", "ft", "featuring").
        let featPattern = #"(?i)\s*[\(\[]?\s*(?:\b(?:feat|ft)\b\.?|\bfeaturing\b)\s+"#
        var hadFeat = false
        if let regex = try? NSRegularExpression(pattern: featPattern) {
            segments = segments.flatMap { segment -> [String] in
                let ns = segment as NSString
                let matches = regex.matches(in: segment, range: NSRange(location: 0, length: ns.length))
                guard !matches.isEmpty else { return [segment] }
                hadFeat = true
                var parts: [String] = []
                var cursor = 0
                for match in matches {
                    if match.range.location > cursor {
                        parts.append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
                    }
                    cursor = match.range.location + match.range.length
                }
                if cursor < ns.length {
                    parts.append(ns.substring(from: cursor))
                }
                let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()[]"))
                return parts.map { $0.trimmingCharacters(in: trimSet) }.filter { !$0.isEmpty }
            }
        }

        let splitAmbiguous: (String) -> [String] = { text in
            text.components(separatedBy: ",")
                .flatMap { $0.components(separatedBy: " & ") }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        // 3. Only split on ambiguous separators (", ", " & ") when there is no single artist ID
        //    (or for featured guests following "feat." / "ft." when not semicolon-delimited).
        if allowAmbiguous {
            segments = segments.flatMap(splitAmbiguous)
        } else if hadFeat && !hadSemicolon && segments.count > 1 {
            segments = [segments[0]] + segments.dropFirst().flatMap(splitAmbiguous)
        }

        return segments
    }

    private static func deduplicated(_ items: [CreditedArtist]) -> [CreditedArtist] {
        var seen = Set<String>()
        return items.filter { item in
            let key = item.artistID.map { "id:\($0)" } ?? "name:\(ReleaseCatalog.normalizedName(item.name))"
            return seen.insert(key).inserted
        }
    }
}

struct MusicPlaylist: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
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
    let similarSongs: SongList?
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
        "Couldn’t reach the server. Check that it is running and that Teacup has Local Network access."
    }
}

private final class DecodedImageBox: Sendable {
    let cgImage: CGImage
    init(_ cgImage: CGImage) { self.cgImage = cgImage }
}

actor CoverCache {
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

@MainActor final class ArtworkMemoryCache {
    static let shared = ArtworkMemoryCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func image(for key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: NSImage, for key: String, cost: Int) {
        cache.setObject(image, forKey: key as NSString, cost: max(1, cost))
    }

    func clear() {
        cache.removeAllObjects()
    }
}

enum CatalogPageLoader {
    /// Reads paginated catalog batches while coalescing intermediate updates so fast loads publish once
    /// without repeated re-sorting, while slow or very large catalogs still stream progressively.
    static func load<Item: Identifiable & Sendable>(
        pageSize: Int = 500,
        clock: any AppClock = ContinuousClock(),
        publishDelay: Duration = .milliseconds(350),
        publishInterval: Duration = .milliseconds(450),
        onPage: @MainActor ([Item]) -> Void,
        fetchPage: @Sendable (Int, Int) async throws -> [Item]
    ) async throws -> [Item] {
        var items: [Item] = []
        var seen = Set<Item.ID>()
        var position = 0
        let startedAt = clock.now
        var lastPublishAt: ContinuousClock.Instant?
        var publishedCount = -1
        while true {
            try Task.checkCancellation()
            let rows = try await fetchPage(position, pageSize)
            try Task.checkCancellation()
            let fresh = rows.filter { seen.insert($0.id).inserted }
            guard !fresh.isEmpty else { break }
            items.append(contentsOf: fresh)
            position += rows.count
            let now = clock.now
            let shouldPublish: Bool
            if let lastPublishAt {
                shouldPublish = lastPublishAt.duration(to: now) >= publishInterval
            } else {
                shouldPublish = startedAt.duration(to: now) >= publishDelay
            }
            if shouldPublish && items.count != publishedCount {
                await onPage(items)
                lastPublishAt = now
                publishedCount = items.count
            }
        }
        try Task.checkCancellation()
        if items.count != publishedCount {
            await onPage(items)
        }
        return items
    }
}

actor AlbumDetailCache {
    static let shared = AlbumDetailCache()
    private static let ttl: Duration = .seconds(90)
    private static let capacity = 64
    private let fastCache = OSAllocatedUnfairLock<[String: (value: Reply.AlbumDetail, time: ContinuousClock.Instant)]>(initialState: [:])
    private var saved: [String: (value: Reply.AlbumDetail, time: ContinuousClock.Instant)] = [:]
    private var pending: [String: Task<Reply.AlbumDetail?, Error>] = [:]

    nonisolated func cachedDetail(on server: Server, id: String, now: ContinuousClock.Instant = .now) -> Reply.AlbumDetail? {
        let key = server.historyKey + "|" + id
        return fastCache.withLock { entries in
            guard let entry = entries[key], entry.time.duration(to: now) < Self.ttl else { return nil }
            return entry.value
        }
    }

    func clear() {
        saved.removeAll()
        fastCache.withLock { $0.removeAll() }
    }

    func detail(on server: Server, id: String) async throws -> Reply.AlbumDetail? {
        let key = server.historyKey + "|" + id
        if let entry = saved[key], entry.time.duration(to: .now) < Self.ttl { return entry.value }
        if let task = pending[key] { return try await task.value }
        let task = Task { try await server.request("getAlbum", ["id": id], timeout: 5).album }
        pending[key] = task
        defer { pending[key] = nil }
        let detail = try await task.value
        if let detail {
            let now = ContinuousClock.now
            if saved.count >= Self.capacity, let oldest = saved.min(by: { $0.value.time < $1.value.time })?.key {
                saved[oldest] = nil
            }
            saved[key] = (detail, now)
            fastCache.withLock { entries in
                if entries.count >= Self.capacity, let oldest = entries.min(by: { $0.value.time < $1.value.time })?.key {
                    entries[oldest] = nil
                }
                entries[key] = (detail, now)
            }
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
        let auth = ["u": username, "t": token, "s": salt, "v": "1.16.1", "c": "Teacup", "f": "json"]
        parts.queryItems = auth.merging(parameters) { original, _ in original }
            .sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }

    func pingForReconnect(clock: any AppClock = ContinuousClock()) async throws -> Reply {
        let delays: [Duration] = [.milliseconds(700), .seconds(2), .seconds(4)]
        for delay in delays {
            do {
                return try await request("ping", timeout: 4)
            } catch let error as ServerTransportError where error.canRetry {
                try await clock.sleep(for: delay)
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
            let batch = Array(tracks[offset..<min(offset + 6, tracks.count)])
            let matches = await concurrentMap(batch) { track -> String? in
                if let albumID = track.albumId, !albumID.isEmpty { return albumID }
                return (try? await request("getSong", ["id": track.id], timeout: 4))?.song?.albumId
            }.compactMap { $0 }.filter { !$0.isEmpty }
            let fresh = matches.filter { seenAlbums.insert($0).inserted }
            let details = await concurrentMap(fresh) { id in
                (try? await AlbumDetailCache.shared.detail(on: self, id: id))?.record
            }.compactMap { $0 }
            albums.append(contentsOf: details)
            if albums.count >= 8 { break }
        }
        return Array(albums.prefix(8))
    }

    struct ArtistPageContent: Sendable {
        let artist: Artist
        let albums: [Album]
    }

    func artistPage(for artist: Artist, directory: ArtistDirectory = .empty) async throws -> ArtistPageContent {
        let canonical = directory.artist(id: artist.id) ?? artist
        let sourceIDs = directory.sourceIDs(for: canonical)
        guard !sourceIDs.isEmpty else {
            return ArtistPageContent(artist: canonical, albums: [])
        }
        let fetched = await withTaskGroup(of: (Int, Result<Reply.ArtistDetail?, Error>).self) { group in
            for (index, sourceID) in sourceIDs.enumerated() {
                group.addTask {
                    do {
                        let detail = try await self.request("getArtist", ["id": sourceID]).artist
                        return (index, .success(detail))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var ordered = Array<Result<Reply.ArtistDetail?, Error>?>(repeating: nil, count: sourceIDs.count)
            for await (index, outcome) in group {
                ordered[index] = outcome
            }
            return ordered
        }
        try Task.checkCancellation()

        var succeeded = false
        var firstError: Error?
        var mergedAlbums: [Album] = []
        var seenAlbums = Set<String>()
        var primaryDetail: Reply.ArtistDetail?
        var fallbackCover: String?

        for (index, outcome) in fetched.enumerated() {
            switch outcome {
            case .success(let detail):
                succeeded = true
                if index == 0 { primaryDetail = detail }
                if fallbackCover == nil { fallbackCover = detail?.coverArt }
                for album in detail?.album ?? [] where seenAlbums.insert(album.id).inserted {
                    mergedAlbums.append(album)
                }
            case .failure(let error):
                if firstError == nil { firstError = error }
            case nil:
                break
            }
        }
        if !succeeded, let firstError {
            throw firstError
        }

        let isSynthetic = ArtistDirectory.isSyntheticID(canonical.id)
        let resolvedName = isSynthetic ? canonical.name : (primaryDetail?.name ?? canonical.name)
        let resolvedCover = (isSynthetic ? nil : primaryDetail?.coverArt)
            ?? canonical.coverArt ?? fallbackCover ?? mergedAlbums.first?.coverArt
        let resolvedMBID = isSynthetic ? canonical.musicBrainzId : (primaryDetail?.musicBrainzId ?? canonical.musicBrainzId)
        let resolvedCount = mergedAlbums.isEmpty
            ? (isSynthetic ? canonical.albumCount : (primaryDetail?.albumCount ?? canonical.albumCount))
            : mergedAlbums.count
        let resolvedArtist = Artist(
            id: canonical.id,
            name: resolvedName,
            coverArt: resolvedCover,
            albumCount: resolvedCount,
            musicBrainzId: resolvedMBID
        )
        return ArtistPageContent(artist: resolvedArtist, albums: mergedAlbums)
    }

    func featuredAlbums(for artist: Artist, beside existing: [Album], directory: ArtistDirectory = .empty) async -> [Album] {
        let result = try? await request("search3", [
            "query": artist.name, "artistCount": "0", "albumCount": "0", "songCount": "120"
        ], timeout: 6)
        var seen = Set(existing.map(\.id))
        let sourceIDs = Set(directory.sourceIDs(for: artist))
        let name = ReleaseCatalog.normalizedName(artist.name)
        let ids = (result?.searchResult3?.song ?? []).compactMap { track -> String? in
            guard let id = track.albumId else { return nil }
            let directMatch = track.artistId.map(sourceIDs.contains) == true
                || track.artists?.contains { sourceIDs.contains($0.id) } == true
                || (track.artistId == nil && track.artist.map(ReleaseCatalog.normalizedName) == name)
            let creditMatch = !directMatch && !directory.isEmpty
                && track.creditedArtists(using: directory).contains {
                    $0.artistID == artist.id || ReleaseCatalog.normalizedName($0.name) == name
                }
            guard directMatch || creditMatch, seen.insert(id).inserted else { return nil }
            return id
        }
        return await withTaskGroup(of: Album?.self, returning: [Album].self) { group in
            for id in ids.prefix(12) {
                group.addTask { try? await AlbumDetailCache.shared.detail(on: self, id: id)?.record }
            }
            var albums: [Album] = []
            for await result in group {
                if let result, result.section(for: artist, directory: directory) == .featured { albums.append(result) }
            }
            return albums
        }
    }

    func topSongs(for artist: Artist, timeout: TimeInterval = 2.5) async -> [Track] {
        var params = ["artist": artist.name, "count": "5"]
        if !ArtistDirectory.isSyntheticID(artist.id) { params["id"] = artist.id }
        let ranked = try? await request("getTopSongs", params, timeout: timeout).topSongs?.song
        guard !Task.isCancelled else { return [] }
        var seen = Set<String>()
        return Array((ranked ?? []).filter { $0.isVideo != true && seen.insert($0.id).inserted }.prefix(5))
    }

    func catalogTracks(from albums: [Album]) async throws -> [Track] {
        var tracks: [Track] = []
        var seen = Set<String>()
        for offset in stride(from: 0, to: albums.count, by: 4) {
            let batch = Array(albums[offset..<min(offset + 4, albums.count)])
            let group = try await concurrentTryMap(batch) { album -> [Track] in
                guard let detail = try await AlbumDetailCache.shared.detail(on: self, id: album.id) else {
                    throw MusicError(message: "The server didn’t return one of the artist’s albums.")
                }
                return detail.song ?? []
            }.flatMap { $0 }
            tracks.append(contentsOf: group.filter { $0.isVideo != true && seen.insert($0.id).inserted })
        }
        return tracks
    }

    private func fetchCoverData(_ id: String, size: Int?) async -> Data? {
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

    func coverData(_ id: String, size: Int?) async -> Data? {
        let key = historyKey + "|" + id + "|" + (size.map(String.init) ?? "original")
        return await CoverCache.shared.data(for: key) { await fetchCoverData(id, size: size) }
    }

    func artworkCGImage(_ id: String, size: Int) async -> CGImage? {
        let key = historyKey + "|" + id + "|" + String(size)
        return await CoverCache.shared.cgImage(for: key, maxPixels: size) { await fetchCoverData(id, size: size) }
    }

    private func artworkMemoryKey(_ id: String, size: Int) -> String {
        historyKey + "|" + id + "|" + String(size)
    }

    @MainActor func cachedArtwork(_ id: String, size: Int) -> NSImage? {
        ArtworkMemoryCache.shared.image(for: artworkMemoryKey(id, size: size))
    }

    @MainActor func artwork(_ id: String, size: Int) async -> NSImage? {
        let key = artworkMemoryKey(id, size: size)
        if let cached = ArtworkMemoryCache.shared.image(for: key) { return cached }
        guard let cgImage = await artworkCGImage(id, size: size) else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        ArtworkMemoryCache.shared.store(image, for: key, cost: cgImage.width * cgImage.height * 4)
        return image
    }
}

enum SavedServer {
    private static var bundleID: String { Bundle.main.bundleIdentifier ?? "local.teacup.dev" }

    private static var legacyBundleID: String? {
        if bundleID == "local.teacup.dev" { return "local.soundshelf.dev" }
        if bundleID == "local.teacup.player" { return "local.soundshelf.player" }
        return nil
    }

    static func migrateDefaultsIfNeeded(settings: Settings = .standard) {
        guard let legacyID = legacyBundleID else { return }
        settings.migrateLegacyDefaults(from: legacyID)
    }

    private static func identity(_ account: String, service: String? = nil) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service ?? (bundleID + ".server"),
            kSecAttrAccount as String: account
        ]
    }

    static func read() throws -> Server? {
        try read(Server.self, account: "selected-server")
    }

    static func additional() throws -> [Server] {
        try read([Server].self, account: "other-servers") ?? []
    }

    private static func read<Value: Codable>(_ type: Value.Type, account: String) throws -> Value? {
        if let current = try readFromService(type, account: account, service: nil) { return current }
        let settings = Settings.standard
        guard !settings.keychainMigrated(account: account),
              let legacyID = legacyBundleID else { return nil }
        if let migrated = try? readFromService(type, account: account, service: legacyID + ".server") {
            try? write(migrated, account: account)
            settings.setKeychainMigrated(account: account)
            return migrated
        }
        return nil
    }

    private static func readFromService<Value: Decodable>(_ type: Value.Type, account: String, service: String?) throws -> Value? {
        var query = identity(account, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else {
            throw MusicError(message: "Teacup couldn’t read the saved server from Keychain.")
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
            query[kSecAttrLabel as String] = "Teacup Music Servers"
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
            Settings.standard.setKeychainMigrated(account: "selected-server")
            let status = SecItemDelete(identity("selected-server") as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
        }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw MusicError(message: "Teacup couldn’t access Keychain (\(status)).")
        }
    }
}
