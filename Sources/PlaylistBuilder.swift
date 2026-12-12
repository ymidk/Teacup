import SwiftUI
import UniformTypeIdentifiers

struct SpotifyPlaylistExport: Decodable, Sendable {
    struct Playlist: Decodable, Sendable {
        struct Item: Decodable, Sendable {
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
            let targetTitle = Self.key(trackName)
            let targetArtist = Self.key(artistName)
            let matches = tracks.filter {
                $0.localURL == nil && $0.isVideo != true &&
                    Self.key($0.title) == targetTitle &&
                    Self.key($0.artist ?? "") == targetArtist
            }
            if let albumName, !albumName.isEmpty {
                let targetAlbum = Self.key(albumName)
                let sameAlbum = matches.filter { Self.key($0.album ?? "") == targetAlbum }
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
        let playlists = export.playlists.filter { $0.items.contains { $0.track != nil } }
        guard !playlists.isEmpty else {
            throw MusicError(message: "That file contains no music playlists.")
        }
        return playlists
    }
}

struct PlaylistDraft: Sendable {
    var songs: [Track]
    var unmatched: [SpotifyPlaylistExport.Song] = []
}

extension Server {
    func matchPlaylist(_ songs: [SpotifyPlaylistExport.Song],
                       onProgress: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> PlaylistDraft {
        var matches: [SpotifyPlaylistExport.Song: Track] = [:]
        var searched = Set<SpotifyPlaylistExport.Song>()
        let unique = songs.filter { searched.insert($0).inserted }
        var completed = 0
        try await withThrowingTaskGroup(of: (SpotifyPlaylistExport.Song, Track?).self) { group in
            var iterator = unique.makeIterator()
            for _ in 0..<min(6, unique.count) {
                guard let song = iterator.next() else { break }
                group.addTask {
                    let response = try await request("search3", [
                        "query": song.trackName, "artistCount": "0", "albumCount": "0", "songCount": "60"
                    ], timeout: 8)
                    return (song, song.match(in: response.searchResult3?.song ?? []))
                }
            }
            while let (song, track) = try await group.next() {
                matches[song] = track
                completed += 1
                if let onProgress { await onProgress(completed, unique.count) }
                try Task.checkCancellation()
                if let nextSong = iterator.next() {
                    group.addTask {
                        let response = try await request("search3", [
                            "query": nextSong.trackName, "artistCount": "0", "albumCount": "0", "songCount": "60"
                        ], timeout: 8)
                        return (nextSong, nextSong.match(in: response.searchResult3?.song ?? []))
                    }
                }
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
    @State private var matchProgress: (done: Int, total: Int)?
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
                    .buttonStyle(SubtleButton(framed: true))
                    .disabled(busy || saving || library.server == nil || (source == .spotify && spotify.isEmpty))
                if busy {
                    ProgressView().controlSize(.small)
                    if let progress = matchProgress {
                        Text("Matched \(progress.done) of \(progress.total)…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if library.server == nil {
                Label("Connect to a music server to build playlists.", systemImage: "wifi.slash")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let failure { Label(failure, systemImage: "exclamationmark.circle").font(.callout) }
            if let draft {
                preview(draft)
            } else {
                Text(source == .spotify
                     ? "Choose or drop a Playlist JSON file from Spotify’s account data export."
                     : "Find related songs in your library and review the mix before saving.")
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
            }
            HStack {
                Button("Cancel") { dismiss() }
                    .buttonStyle(SubtleButton())
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Save Playlist") { save() }
                    .buttonStyle(SubtleButton(prominent: true, framed: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || saving || draft?.songs.isEmpty != false ||
                              name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .buttonStyle(SubtleButton(framed: true))
        .padding(22)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 460, idealHeight: 540)
        .foregroundStyle(textColor)
        .presentationBackground(canvas)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: { $0.pathExtension.lowercased() == "json" }) else { return false }
            source = .spotify
            loadSpotifyFile(url)
            return true
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json]) { result in
            switch result {
            case .failure(let error as CocoaError) where error.code == .userCancelled:
                return
            case .failure(let error):
                spotify = []
                selectedPlaylist = 0
                resetPreview()
                failure = error.localizedDescription
            case .success(let url):
                loadSpotifyFile(url)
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
                    ForEach(Array(draft.songs.enumerated()), id: \.offset) { idx, track in
                        HStack(spacing: 8) {
                            Text(track.title)
                            Spacer()
                            if let artist = track.artist { Text(artist).foregroundStyle(.secondary) }
                            Button {
                                guard self.draft?.songs.indices.contains(idx) == true else { return }
                                self.draft?.songs.remove(at: idx)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(SubtleButton())
                            .disabled(saving)
                            .accessibilityLabel("Remove \(track.title)")
                            .help("Remove from playlist")
                        }
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(idx.isMultiple(of: 2) ? Color.white.opacity(0.035) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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

    private func loadSpotifyFile(_ url: URL) {
        work?.cancel()
        busy = true
        resetPreview()
        work = Task {
            defer { busy = false }
            do {
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try SpotifyPlaylistExport.read(url)
                }.value
                try Task.checkCancellation()
                spotify = loaded
                selectedPlaylist = 0
            } catch {
                if !Task.isCancelled {
                    spotify = []
                    selectedPlaylist = 0
                    failure = error.localizedDescription
                }
            }
        }
    }

    private func resetPreview() {
        draft = nil
        draftServer = nil
        matchProgress = nil
        name = ""
        failure = nil
    }

    private func prepare() {
        guard let server = library.server else {
            failure = "Connect to a music server first."
            return
        }
        resetPreview()
        busy = true
        work = Task {
            defer {
                busy = false
                matchProgress = nil
            }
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
                    let songs = playlist.songs
                    matchProgress = (0, songs.count)
                    result = try await server.matchPlaylist(songs) { done, total in
                        await MainActor.run { matchProgress = (done, total) }
                    }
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
