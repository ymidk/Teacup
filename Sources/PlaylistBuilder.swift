import SwiftUI
import UniformTypeIdentifiers

struct SpotifyPlaylistExport: Decodable {
    struct Playlist: Decodable {
        struct Item: Decodable {
            let track: Song?
        }

        let name: String
        let items: [Item]
        var songs: [Song] { items.compactMap(\.track) }
    }

    struct Song: Decodable, Hashable, Sendable {
        let trackName: String
        let artistName: String
        let albumName: String?

        func match(in tracks: [Track]) -> Track? {
            let matches = tracks.filter {
                $0.localURL == nil && $0.isVideo != true &&
                    Self.key($0.title) == Self.key(trackName) &&
                    Self.key($0.artist ?? "") == Self.key(artistName)
            }
            if let albumName, !albumName.isEmpty {
                let sameAlbum = matches.filter { Self.key($0.album ?? "") == Self.key(albumName) }
                if let best = sameAlbum.max(by: { ($0.bitRate ?? 0) < ($1.bitRate ?? 0) }) { return best }
            }
            return matches.count == 1 ? matches.first : nil
        }

        private static func key(_ value: String) -> String {
            value.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: .current)
                .replacingOccurrences(of: "&", with: " and ")
                .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        }
    }

    let playlists: [Playlist]

    static func read(_ url: URL) throws -> [Playlist] {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...25_000_000).contains(size) else {
            throw MusicError(message: "Choose a Spotify Playlist JSON file under 25 MB.")
        }
        let data = try Data(contentsOf: url)
        guard let export = try? JSONDecoder().decode(Self.self, from: data) else {
            throw MusicError(message: "Choose a Playlist JSON file from Spotify’s account data export.")
        }
        let playlists = export.playlists.filter { !$0.songs.isEmpty }
        guard !playlists.isEmpty else {
            throw MusicError(message: "That file contains no music playlists.")
        }
        return playlists
    }
}

struct PlaylistDraft {
    var songs: [Track]
    var unmatched: [SpotifyPlaylistExport.Song] = []
}

extension Server {
    func matchPlaylist(_ songs: [SpotifyPlaylistExport.Song]) async throws -> PlaylistDraft {
        var matches: [SpotifyPlaylistExport.Song: Track] = [:]
        var searched = Set<SpotifyPlaylistExport.Song>()
        let unique = songs.filter { searched.insert($0).inserted }
        for start in stride(from: 0, to: unique.count, by: 6) {
            try Task.checkCancellation()
            try await withThrowingTaskGroup(of: (SpotifyPlaylistExport.Song, Track?).self) { group in
                for song in unique[start..<min(start + 6, unique.count)] {
                    group.addTask {
                        let response = try await request("search3", [
                            "query": song.trackName, "artistCount": "0", "albumCount": "0", "songCount": "60"
                        ], timeout: 8)
                        return (song, song.match(in: response.searchResult3?.song ?? []))
                    }
                }
                for try await (song, track) in group { matches[song] = track }
            }
        }
        return PlaylistDraft(songs: songs.compactMap { matches[$0] },
                             unmatched: songs.filter { matches[$0] == nil })
    }

    func generatePlaylist(from seeds: [Track], history: [Track]) async throws -> PlaylistDraft {
        var artists = Set<String>()
        let distinct = seeds.filter { $0.localURL == nil &&
            artists.insert(($0.artist ?? $0.id).lowercased()).inserted }
        let selected = Array(distinct.prefix(3))
        guard !selected.isEmpty else {
            throw MusicError(message: "Pick a song, listen to music, or mark a favorite to seed the mix.")
        }
        let seedIDs = Set(selected.map(\.id))
        let recent = Array(history.reversed())
        let groups = try await withThrowingTaskGroup(of: (Int, [Track]).self, returning: [[Track]].self) { group in
            for (index, seed) in selected.enumerated() {
                group.addTask {
                    let tracks = try await relatedTracks(to: seed, recentlyPlayed: recent,
                                                         excluding: selected, limit: 24).map(\.track)
                    return (index, tracks)
                }
            }
            var ordered = Array(repeating: [Track](), count: selected.count)
            for try await (index, tracks) in group { ordered[index] = tracks }
            return ordered
        }
        var tracks = selected
        var seen = seedIDs
        for position in 0..<(groups.map(\.count).max() ?? 0) {
            for group in groups where group.indices.contains(position) {
                let candidate = group[position]
                if seen.insert(candidate.id).inserted { tracks.append(candidate) }
                if tracks.count == 25 { return PlaylistDraft(songs: tracks) }
            }
        }
        guard tracks.count > selected.count else {
            throw MusicError(message: "The server didn’t find related songs for these seeds.")
        }
        return PlaylistDraft(songs: tracks)
    }
}

@MainActor struct PlaylistBuilder: View {
    @ObservedObject var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var source: Source = .recent
    @State private var spotify: [SpotifyPlaylistExport.Playlist] = []
    @State private var selectedPlaylist = 0
    @State private var choosingFile = false
    @State private var name = ""
    @State private var draft: PlaylistDraft?
    @State private var draftServer: Server?
    @State private var busy = false
    @State private var saving = false
    @State private var failure: String?
    @State private var work: Task<Void, Never>?

    private enum Source: String, CaseIterable, Identifiable {
        case recent = "Recent Listening"
        case current = "Current Song"
        case favorites = "Favorites"
        case spotify = "Spotify Export"
        var id: Self { self }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Playlist Source", selection: $source) {
                ForEach(Source.allCases) { Text($0.rawValue).tag($0) }
            }
            .disabled(busy || saving)
            .onChange(of: source) { resetPreview() }
            if source == .spotify {
                HStack {
                    Button("Choose Spotify Playlist JSON…") { choosingFile = true }
                    Spacer()
                    if !spotify.isEmpty {
                        Picker("Playlist", selection: $selectedPlaylist) {
                            ForEach(spotify.indices, id: \.self) { Text(spotify[$0].name).tag($0) }
                        }
                        .onChange(of: selectedPlaylist) { resetPreview() }
                    }
                }
                .disabled(busy || saving)
            }
            HStack {
                Button(source == .spotify ? "Match to Library" : "Generate Mix") { prepare() }
                    .disabled(busy || saving || (source == .spotify && spotify.isEmpty))
                if busy { ProgressView().controlSize(.small) }
            }
            if let failure { Label(failure, systemImage: "exclamationmark.circle").font(.callout) }
            if let draft {
                preview(draft)
            } else {
                Text(source == .spotify
                     ? "Choose a Playlist JSON file from Spotify’s account data export."
                     : "Find related songs in your library and review the mix before saving.")
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
            }
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Save Playlist") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || saving || draft?.songs.isEmpty != false ||
                              name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .buttonStyle(SubtleButton(framed: true))
        .padding(22)
        .frame(width: 550, height: 530)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json]) { result in
            do {
                spotify = try SpotifyPlaylistExport.read(result.get())
                selectedPlaylist = 0
                resetPreview()
            } catch let error as CocoaError where error.code == .userCancelled {
                return
            } catch {
                spotify = []
                selectedPlaylist = 0
                resetPreview()
                failure = error.localizedDescription
            }
        }
        .interactiveDismissDisabled(saving)
        .onDisappear { work?.cancel() }
    }

    private func preview(_ draft: PlaylistDraft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Playlist Name", text: $name)
                .disabled(saving)
            Text("\(draft.songs.count) songs\(draft.unmatched.isEmpty ? "" : " · \(draft.unmatched.count) unmatched")")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(draft.songs.enumerated()), id: \.offset) { _, track in
                        HStack {
                            Text(track.title)
                            Spacer()
                            if let artist = track.artist { Text(artist).foregroundStyle(.secondary) }
                        }
                        .lineLimit(1)
                    }
                    if !draft.unmatched.isEmpty {
                        DisclosureGroup("Unmatched Songs") {
                            ForEach(Array(draft.unmatched.enumerated()), id: \.offset) { _, song in
                                Text("\(song.trackName) · \(song.artistName)")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .font(.callout)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func resetPreview() {
        draft = nil
        draftServer = nil
        name = ""
        failure = nil
    }

    private func prepare() {
        guard let server = library.server else { return }
        resetPreview()
        busy = true
        work = Task {
            defer { busy = false }
            do {
                let result: PlaylistDraft
                let suggestedName: String
                switch source {
                case .recent:
                    result = try await server.generatePlaylist(from: library.history, history: library.history)
                    suggestedName = "Recent Listening Mix"
                case .current:
                    let current = [library.current].compactMap { $0 }
                    result = try await server.generatePlaylist(from: current, history: library.history)
                    suggestedName = current.first.map { "\($0.title) Mix" } ?? "Song Mix"
                case .favorites:
                    let favorites = try await server.request("getStarred2").starred2?.song ?? []
                    result = try await server.generatePlaylist(from: favorites, history: library.history)
                    suggestedName = "Favorites Mix"
                case .spotify:
                    guard spotify.indices.contains(selectedPlaylist) else { return }
                    let playlist = spotify[selectedPlaylist]
                    result = try await server.matchPlaylist(playlist.songs)
                    suggestedName = playlist.name
                }
                try Task.checkCancellation()
                draft = result
                draftServer = server
                name = suggestedName
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private func save() {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let draft, !draft.songs.isEmpty, !title.isEmpty, let server = draftServer else { return }
        saving = true
        failure = nil
        work = Task {
            defer { saving = false }
            do {
                try await library.createPlaylist(draft.songs, as: title, on: server)
                dismiss()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
