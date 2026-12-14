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

@MainActor struct LibraryPage: View {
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
    @State private var decades: [Int] = []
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
                                // The whole row opens the album; the chevron is only a marker.
                                Image(systemName: "chevron.right").font(.caption)
                                    .foregroundStyle(mutedText)
                                    .frame(width: 18, height: 28)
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
                    try? await library.appClock.sleep(for: .milliseconds(25))
                }
                guard !Task.isCancelled else { return }
                await refreshRecentlyAdded()
                guard windowActive else { return }
                do { try await library.appClock.sleep(for: .seconds(60)) }
                catch { return }
            } while !Task.isCancelled
        }
        .task(id: pageLoadKey) {
            guard route != .page(.search), route != .page(.home) else { return }
            while busy && !Task.isCancelled {
                try? await library.appClock.sleep(for: .milliseconds(25))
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
                collectionLinks(Array(playlists.prefix(6)), title: \.name) {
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
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(mutedText).accessibilityHidden(true)
                TextField("Song, artist, or album", text: $library.searchText)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .task(id: active ? library.searchFocusRequest : nil) {
                        guard active else { return }
                        do { try await library.appClock.sleep(for: .milliseconds(45)) }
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
            if decades.isEmpty && !loadingPage && failure == nil { empty("No albums with a year", text: nil, icon: "calendar") }
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(decades, id: \.self) { year in
                    Button { library.navigate(.decade(year)) } label: {
                        HStack {
                            Text(String(year) + "s")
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
            if albums.isEmpty && !loadingPage && failure == nil { empty("No albums in this decade", text: nil, icon: "calendar") }
            albumGrid(albums)
            loadMore
        case .page(.browse):
            collectionLinks([Library.Page.genres, .decades, .folders, .files], title: \.rawValue) {
                library.navigate(.page($0))
            }
        case .page(.folders):
            if directories.isEmpty && !loadingPage && failure == nil { empty("No folders", text: nil, icon: "folder") }
            collectionLinks(directories, title: \.name) {
                library.navigate(.directory(id: $0.id, title: $0.name))
            }
        case .directory:
            collectionLinks(folderEntries, title: \.title) {
                library.navigate(.directory(id: $0.id, title: $0.title))
            }
            if folderEntries.isEmpty && songs.isEmpty && !loadingPage && failure == nil { empty("This folder is empty", text: nil, icon: "folder") }
            if !songs.isEmpty {
                Button("Queue Songs") { library.enqueue(songs) }
                tracks(songs)
            }
        case .page(.genres):
            if genres.isEmpty && !loadingPage && failure == nil { empty("No genres", text: nil, icon: "guitars") }
            collectionLinks(genres, title: \.value) { library.navigate(.genre($0)) }
        case .genre:
            Picker("Browse Genre", selection: $genreShowsSongs) {
                Text("Albums").tag(false)
                Text("Songs").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 220, alignment: .leading)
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
            Button(action: buildPlaylist) { Label("Build Playlist…", systemImage: "plus") }
                .buttonStyle(SubtleButton(prominent: true, framed: true))
            if playlists.isEmpty && !loadingPage && failure == nil { empty("No playlists", text: "Save a queue to create one.", icon: "music.note.list") }
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(playlists) { playlist in
                    Button { library.navigate(.playlist(playlist)) } label: {
                        HStack {
                            Text(playlist.name)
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
            HStack(spacing: 10) {
                Button { library.play(songs) } label: { Label("Play Playlist", systemImage: "play.fill") }
                    .buttonStyle(SubtleButton(prominent: true, framed: true))
                    .disabled(!library.canRequestPlayback)
                Button { library.shuffle(songs) } label: { Label("Shuffle", systemImage: "shuffle") }
                    .buttonStyle(SubtleButton(framed: true))
                    .disabled(!library.canRequestPlayback)
                Menu {
                    Button("Queue Songs") { library.enqueue(songs) }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 36, height: 26).contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .modifier(ButtonFeedback())
                .accessibilityLabel("Playlist Actions")
                .help("Playlist Actions")
            }
            .controlSize(.large)
            .disabled(songs.isEmpty)
            if songs.isEmpty && !loadingPage && failure == nil { empty("This playlist is empty", text: nil, icon: "music.note.list") }
            tracks(songs, numbered: true, showsArtist: true)
        case .page(.favorites):
            let favorites = songs.filter { library.favoriteOverrides[$0.id] != false }
            if favorites.isEmpty && !loadingPage && failure == nil { empty("No favorite songs", text: nil, icon: "heart") }
            tracks(favorites)
        case .page(.history):
            if library.history.isEmpty { empty("No listening history", text: "Songs you play in Teacup will appear here.", icon: "clock.arrow.circlepath") }
            tracks(library.history)
        case .page(.files):
            if library.files.isEmpty {
                empty("Your local library is empty", text: "Add audio files from this Mac to start listening.", icon: "folder")
            } else { tracks(library.files) }
        case .page(.settings):
            VStack(alignment: .leading, spacing: 28) {
                settings
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Mac Track Transitions", selection: $library.macTransition) {
                        ForEach(Library.MacTransition.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    if library.macTransition == .crossfade {
                        Slider(value: $library.crossfadeSeconds, in: 1...10, step: 1) {
                            Text("Overlap: \(Int(library.crossfadeSeconds)) seconds")
                        }
                    }
                    EqualizerPanel(library: library)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle("ReplayGain for Mac Playback", isOn: $library.replayGainEnabled)
                        .help("Use track loudness tags for playback through this Mac, including AirPlay.")
                    Toggle("Report Plays to the Music Server", isOn: $library.reportsPlays)
                        .help("Updates play counts and recently played on your server. A server set up to forward plays, such as to Last.fm or ListenBrainz, passes these on.")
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
                        Image(systemName: "ellipsis.circle").frame(width: 36, height: 26).contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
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
                        // Underlines its title on hover, like the tiles for albums already in the library.
                        .buttonStyle(TextLinkButton())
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
            let facts = [album.year.map { String($0) },
                         songs.isEmpty ? nil : "\(songs.count) \(songs.count == 1 ? "song" : "songs")"].compactMap { $0 }
            if !facts.isEmpty {
                Text(facts.joined(separator: " · "))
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
                    Image(systemName: "ellipsis.circle").frame(width: 36, height: 26).contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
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
                                                     open: @escaping (Item) -> Void) -> some View {
        LazyVStack(alignment: .leading, spacing: 5) {
            ForEach(items) { item in
                Button { open(item) } label: {
                    HStack {
                        Text(item[keyPath: title])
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

    private func tracks(_ items: [Track], numbered: Bool = false, showsArtwork: Bool = false, showsArtist: Bool? = nil,
                        allTracks: [Track]? = nil, sectionOffset: Int = 0) -> some View {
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
                HoverReader { hovered in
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
                                    .opacity(hovered ? 1 : 0)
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
                        } else if showsArtist ?? !numbered {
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
                    .opacity(hovered ? 1 : 0)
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
                                        Label(rating == 1 ? "1 star" : "\(rating) stars", systemImage: "checkmark")
                                    } else { Text(rating == 1 ? "1 star" : "\(rating) stars") }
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
                    .buttonStyle(SubtleButton(prominent: true, framed: true))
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
        .buttonStyle(SubtleButton(framed: true))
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
                .buttonStyle(SubtleButton(prominent: true, framed: true))
        } else {
            Button("Connect Server", action: connect)
                .buttonStyle(SubtleButton(prominent: true, framed: true))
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
            if !submitNow { try await library.appClock.sleep(for: .milliseconds(250)) }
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

    private func readCatalog<Item: Identifiable & Sendable>(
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
            case .page(.decades):
                let thisYear = Calendar.current.component(.year, from: Date())
                let all = Array(stride(from: thisYear - thisYear % 10, through: 1900, by: -10))
                // One album per decade is enough to know whether the decade belongs in the list.
                let checked = await withTaskGroup(of: (Int, Bool?).self) { group in
                    for year in all {
                        group.addTask {
                            let reply = try? await server.request("getAlbumList2", [
                                "type": "byYear", "fromYear": String(year + 9), "toYear": String(year), "size": "1"
                            ], timeout: 6)
                            return (year, reply.map { $0.albumList2?.album?.isEmpty == false })
                        }
                    }
                    var results: [Int: Bool] = [:]
                    for await (year, hasAlbums) in group { if let hasAlbums { results[year] = hasAlbums } }
                    return results
                }
                try Task.checkCancellation()
                if checked.isEmpty { throw MusicError(message: "Couldn’t load the decades from the server.") }
                // A decade whose check failed stays listed rather than disappearing.
                decades = all.filter { checked[$0] != false }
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
            case .page(.home), .page(.files), .page(.settings), .page(.history), .page(.browse), .newReleases: break
            }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
