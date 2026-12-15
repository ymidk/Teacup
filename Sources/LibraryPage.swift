import AppKit
import SwiftUI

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
    @State private var artistSecondaryLoaded = false
    @State private var loadingArtistExtras = false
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
    @State private var homeLoadedHistorySignature: [String] = []
    @State private var homeLoadedPlaylistRevision = -1
    @State private var genres: [LibraryGenre] = []
    @State private var decades: [Int] = []
    @State private var directories: [Artist] = []
    @State private var folderEntries: [Track] = []
    @State private var artists: [Artist] = []
    @State private var songs: [Track] = []
    @State private var catalogVersion = 0
    @State private var offset = 0
    @State private var more = false
    @State private var genreSongOffset = 0
    @State private var genreMoreSongs = false
    @State private var hasLoadedGenreAlbums = false
    @State private var hasLoadedGenreSongs = false
    @State private var busy = false
    @State private var loadingMore = false
    @State private var hasLoadedPage = false
    @State private var refreshNonce = 0
    @State private var failure: String?
    @FocusState private var searchFocused: Bool
    @State private var searchSubmission = 0
    @State private var immediateSearch = false
    @State private var searchInFlight = false
    @State private var resultsQuery: String?
    private let batch = 60

    init(
        library: Library,
        route: Library.Route,
        active: Bool,
        motionVisible: Bool,
        connect: @escaping () -> Void,
        addFiles: @escaping () -> Void,
        buildPlaylist: @escaping () -> Void
    ) {
        self.library = library
        self.route = route
        self.active = active
        self.motionVisible = motionVisible
        self.connect = connect
        self.addFiles = addFiles
        self.buildPlaylist = buildPlaylist

        guard let server = library.server else { return }
        switch route {
        case .page(.home):
            if let cached = library.cachedHome {
                _recentAlbums = State(initialValue: cached.recentAlbums)
                _albums = State(initialValue: cached.newestAlbums)
                _playlists = State(initialValue: cached.playlists)
                _homePlaylistError = State(initialValue: cached.playlistsFailed)
                _homeLoadedHistorySignature = State(initialValue: cached.historySignature)
                _homeLoadedPlaylistRevision = State(initialValue: cached.playlistRevision)
                _hasLoadedPage = State(initialValue: true)
            }
        case .page(.artists):
            if library.hasLoadedArtistDirectory {
                _artists = State(initialValue: library.artistDirectory.artists)
                _catalogVersion = State(initialValue: 1)
                _hasLoadedPage = State(initialValue: true)
            }
        case .page(.albums):
            if let cached = library.cachedAlbums {
                _albums = State(initialValue: cached)
                _catalogVersion = State(initialValue: 1)
                _hasLoadedPage = State(initialValue: true)
            }
        case .page(.songs):
            if let cached = library.cachedSongs {
                _songs = State(initialValue: cached)
                _catalogVersion = State(initialValue: 1)
                _hasLoadedPage = State(initialValue: true)
            }
        case .page(.playlists):
            if let cached = library.cachedPlaylists {
                _playlists = State(initialValue: cached)
                _hasLoadedPage = State(initialValue: true)
            }
        case .page(.genres):
            if let cached = library.cachedGenres {
                _genres = State(initialValue: cached)
                _hasLoadedPage = State(initialValue: true)
            }
        case .page(.decades):
            if let cached = library.cachedDecades {
                _decades = State(initialValue: cached)
                _hasLoadedPage = State(initialValue: true)
            }
        case .page(.folders):
            if let cached = library.cachedDirectories {
                _directories = State(initialValue: cached)
                _hasLoadedPage = State(initialValue: true)
            }
        case .page(.favorites):
            if let cached = library.cachedFavorites {
                _songs = State(initialValue: cached)
                _hasLoadedPage = State(initialValue: true)
            }
        case .album(let album):
            if let detail = AlbumDetailCache.shared.cachedDetail(on: server, id: album.id) {
                let tracks = detail.song ?? []
                _songs = State(initialValue: tracks)
                _detailCoverID = State(initialValue: detail.record?.coverArt ?? tracks.first?.coverArt)
                var seen = Set<String>()
                _detailArtists = State(initialValue: (detail.record?.artists ?? []).filter { !$0.id.isEmpty && seen.insert($0.id).inserted })
                if let id = detail.record?.artistId ?? album.artistId,
                   let name = detail.record?.artist ?? album.artist, !id.isEmpty {
                    _detailArtist = State(initialValue: Artist(id: id, name: name, coverArt: nil, albumCount: nil, musicBrainzId: nil))
                }
                _hasLoadedPage = State(initialValue: true)
            }
        case .artist(let artist):
            if let cached = library.cachedArtistPage(for: artist) {
                _detailArtist = State(initialValue: cached.artist)
                _albums = State(initialValue: cached.albums)
                _topArtistSongs = State(initialValue: cached.topSongs)
                _featuredArtistAlbums = State(initialValue: cached.featuredAlbums)
                _mostPlayedArtistSongs = State(initialValue: cached.mostPlayedSongs)
                _similarArtists = State(initialValue: cached.similarArtists)
                _similarFromGenres = State(initialValue: cached.similarFromGenres)
                _releaseCatalog = State(initialValue: cached.releaseCatalog)
                _artistCatalogLoaded = State(initialValue: true)
                _artistSecondaryLoaded = State(initialValue: cached.secondaryLoaded)
                _hasLoadedPage = State(initialValue: true)
            }
        default:
            break
        }
    }

    private var searchQuery: String {
        library.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct SearchRequest: Equatable {
        let query: String
        let submission: Int
    }

    private struct PageLoadKey: Equatable {
        let subKey: Int
        let refreshNonce: Int
    }

    private struct ArtistSecondaryKey: Equatable {
        let loaded: Bool
        let albumIDs: [String]
        let refreshNonce: Int
    }

    private var loadingPage: Bool {
        if route == .page(.home) { return !hasLoadedPage && library.server != nil }
        if case .genre = route {
            let tabLoaded = genreShowsSongs ? hasLoadedGenreSongs : hasLoadedGenreAlbums
            return !tabLoaded && library.server != nil
        }
        return (!hasLoadedPage && library.server != nil && route.needsServer) || (busy && !hasLoadedPage)
    }

    private var currentMore: Bool {
        if case .genre = route, genreShowsSongs { return genreMoreSongs }
        return more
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
            if let hiRes = server.cachedArtwork(cover, size: 1000) {
                detailArtwork = hiRes
                return
            }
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
        .task(id: artistSecondaryTaskKey) {
            guard artistCatalogLoaded, !artistSecondaryLoaded else { return }
            await loadArtistSecondarySections()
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
                            ArtworkRow(title: artist.name,
                                       subtitle: artist.albumCount.map { "\($0) \($0 == 1 ? "album" : "albums")" },
                                       cover: artist.coverArt, server: library.server) {
                                library.navigate(.artist(artist))
                            }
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
        .task(id: route == .page(.home) ? refreshNonce : -1) {
            guard route == .page(.home), library.server != nil else { return }
            if hasLoadedPage && refreshNonce == 0 { return }
            await loadHomeCoordinated()
        }
        .task(id: route == .page(.home) && hasLoadedPage ? Array(library.history.prefix(48).map(\.id)) : []) {
            guard route == .page(.home), hasLoadedPage, let server = library.server else { return }
            let signature = Array(library.history.prefix(48).map(\.id))
            guard signature != homeLoadedHistorySignature else { return }
            let loaded = await server.recentlyPlayedAlbums(from: library.history)
            if !Task.isCancelled {
                recentAlbums = loaded
                homeLoadedHistorySignature = signature
                library.updateCachedHome(recentAlbums: loaded, historySignature: signature)
            }
        }
        .task(id: route == .page(.home) && hasLoadedPage ? [library.playlistRevision, homePlaylistRetry] : []) {
            guard route == .page(.home), hasLoadedPage, let server = library.server else { return }
            if library.playlistRevision == homeLoadedPlaylistRevision && homePlaylistRetry == 0 && !homePlaylistError {
                return
            }
            homePlaylistError = false
            do {
                let available = try await server.request("getPlaylists").playlists?.playlist ?? []
                if !Task.isCancelled {
                    playlists = available
                    homeLoadedPlaylistRevision = library.playlistRevision
                    library.cachePlaylists(available)
                    library.updateCachedHome(playlists: available, playlistsFailed: false, playlistRevision: library.playlistRevision)
                }
            } catch {
                if !Task.isCancelled {
                    homePlaylistError = true
                    library.updateCachedHome(playlistsFailed: true)
                }
            }
        }
        .task(id: artistAction) {
            if let artistAction { await performArtistAction(artistAction) }
        }
        .task(id: route == .page(.home) && hasLoadedPage && active ? windowActive : nil) {
            guard route == .page(.home), hasLoadedPage, active, library.server != nil else { return }
            repeat {
                do { try await library.appClock.sleep(for: .seconds(60)) }
                catch { return }
                guard !Task.isCancelled, windowActive else { return }
                await refreshRecentlyAdded()
            } while !Task.isCancelled
        }
        .task(id: pageLoadKey) {
            guard route != .page(.search), route != .page(.home) else { return }
            await loadPage(more: false, forceRefresh: refreshNonce > 0)
        }
        .onChange(of: active) {
            if !active { searchFocused = false }
        }
    }

    private var artistSecondaryTaskKey: ArtistSecondaryKey? {
        guard case .artist = route, artistCatalogLoaded else { return nil }
        return ArtistSecondaryKey(loaded: artistSecondaryLoaded, albumIDs: albums.map(\.id), refreshNonce: refreshNonce)
    }

    private var pageLoadKey: PageLoadKey {
        let subKey: Int
        switch route {
        case .genre: subKey = genreShowsSongs ? 1 : 0
        case .playlist, .page(.playlists): subKey = library.playlistRevision
        case .page(.favorites): subKey = library.favoriteRevision
        default: subKey = 0
        }
        return PageLoadKey(subKey: subKey, refreshNonce: refreshNonce)
    }

    private func indexed<Item: Identifiable & Sendable, Rows: View>(
        _ items: [Item], name: KeyPath<Item, String>, detail: @escaping (Item) -> String = { _ in "" },
        @ViewBuilder rows: @escaping ([Item], [Item], Int) -> Rows
    ) -> some View {
        AlphabeticalBrowser(title: route.title, items: items, contentVersion: catalogVersion,
                            name: name, detail: detail, active: active,
                            loading: busy || (!hasLoadedPage && library.server != nil),
                            failure: failure, retry: { refresh() }, rows: rows)
    }

    private var standardPageScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                if let failure {
                    FailureBanner(message: failure, tinted: true,
                                  retry: route == .page(.settings) ? nil : { refresh() })
                }
                if route.needsServer && library.server == nil {
                    if library.restoring {
                        serverConnectionButton
                    } else {
                        EmptyState(title: "Connect your library",
                                   text: "Browse your music from a Navidrome or Subsonic server.", icon: "externaldrive")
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
                if library.restoring {
                    serverConnectionButton
                } else {
                    disconnectedLibrary
                }
            } else if !hasLoadedPage {
                DelayedProgressView("Loading library…")
            } else {
                if albums.isEmpty && recentAlbums.isEmpty && failure == nil {
                    EmptyState(title: "No albums yet", icon: "square.stack")
                    Button("Browse Albums") { library.navigate(.page(.albums)) }.buttonStyle(SubtleButton(framed: true))
                }
                if !recentAlbums.isEmpty {
                    SectionHeader("Recently Played") {
                        seeAll(.page(.history))
                        let remoteSeeds = library.history.prefix(6).filter { $0.localURL == nil }
                        if !remoteSeeds.isEmpty {
                            Button {
                                if let seed = remoteSeeds.randomElement() { library.startRadio(seed) }
                            } label: { Label("Discovery Mix", systemImage: "sparkles").font(.callout) }
                            .buttonStyle(SubtleButton(framed: true))
                            .disabled(!library.canRequestPlayback)
                        }
                    }
                    albumGrid(recentAlbums)
                }
                if !albums.isEmpty {
                    SectionHeader("Recently Added") { seeAll(.page(.albums)) }
                    albumGrid(albums)
                }
                newReleases(preview: true)
                SectionHeader("Playlists") {
                    seeAll(.page(.playlists))
                    Button(action: buildPlaylist) { Label("Build Playlist…", systemImage: "plus").font(.callout) }
                        .buttonStyle(SubtleButton(framed: true))
                }
                if homePlaylistError {
                    Button("Retry Playlists") { homePlaylistRetry += 1 }.buttonStyle(SubtleButton())
                }
                collectionLinks(Array(playlists.prefix(6)), title: \.name) {
                    library.navigate(.playlist($0))
                }
            }
            if !library.files.isEmpty && (library.server == nil && !library.restoring || hasLoadedPage) {
                SectionHeader("Local Files") { seeAll(.page(.files)) }
                tracks(Array(library.files.prefix(5)))
            }
        case .newReleases:
            newReleases(preview: false)
        case .page(.search):
            SearchBar(placeholder: "Song, artist, or album", text: $library.searchText,
                      searching: library.server != nil && searchInFlight && failure == nil,
                      focus: $searchFocused, onSubmit: submitSearch, onClear: { searchFocused = true })
                .defaultFocus($searchFocused, true)
                .task(id: active ? library.searchFocusRequest : nil) {
                    guard active else { return }
                    do { try await library.appClock.sleep(for: .milliseconds(45)) }
                    catch { return }
                    searchFocused = true
                }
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
                if resultsQuery == searchQuery && !searchInFlight && matches.isEmpty && songs.isEmpty && artists.isEmpty && albums.isEmpty && failure == nil {
                    EmptyState(title: "No matches", text: "Try another song, artist, or album.", icon: "magnifyingglass")
                }
            }
        case .page(.artists), .page(.albums), .page(.songs):
            EmptyView()
        case .page(.decades):
            if decades.isEmpty && !loadingPage && failure == nil { EmptyState(title: "No albums with a year", icon: "calendar") }
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(decades, id: \.self) { year in
                    ChevronRow(title: "\(year)s") { library.navigate(.decade(year)) }
                }
            }
        case .decade:
            if albums.isEmpty && !loadingPage && failure == nil { EmptyState(title: "No albums in this decade", icon: "calendar") }
            albumGrid(albums)
            loadMore
        case .page(.browse):
            collectionLinks([Library.Page.genres, .decades, .folders, .files], title: \.rawValue) {
                library.navigate(.page($0))
            }
        case .page(.folders):
            if directories.isEmpty && !loadingPage && failure == nil { EmptyState(title: "No folders", icon: "folder") }
            collectionLinks(directories, title: \.name) {
                library.navigate(.directory(id: $0.id, title: $0.name))
            }
        case .directory:
            collectionLinks(folderEntries, title: \.title) {
                library.navigate(.directory(id: $0.id, title: $0.title))
            }
            if folderEntries.isEmpty && songs.isEmpty && !loadingPage && failure == nil { EmptyState(title: "This folder is empty", icon: "folder") }
            if !songs.isEmpty {
                Button("Queue Songs") { library.enqueue(songs) }
                tracks(songs)
            }
        case .page(.genres):
            if genres.isEmpty && !loadingPage && failure == nil { EmptyState(title: "No genres", icon: "guitars") }
            collectionLinks(genres, title: \.value) { library.navigate(.genre($0)) }
        case .genre:
            Picker("Browse Genre", selection: $genreShowsSongs) {
                Text("Albums").tag(false)
                Text("Songs").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 220, alignment: .leading)
            if genreShowsSongs {
                if songs.isEmpty && !loadingPage && failure == nil { EmptyState(title: "No songs in this genre", icon: "music.note") }
                tracks(songs)
            } else {
                if albums.isEmpty && !loadingPage && failure == nil { EmptyState(title: "No albums in this genre", icon: "square.stack") }
                albumGrid(albums)
            }
            loadMore
        case .page(.playlists):
            Button(action: buildPlaylist) { Label("Build Playlist…", systemImage: "plus") }
                .buttonStyle(SubtleButton(prominent: true, framed: true))
            if playlists.isEmpty && !loadingPage && failure == nil { EmptyState(title: "No playlists", text: "Save a queue to create one.", icon: "music.note.list") }
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(playlists) { playlist in
                    ChevronRow(title: playlist.name) { library.navigate(.playlist(playlist)) }
                        .contextMenu { playlistContextMenu(playlist) }
                }
            }
        case .playlist(let playlist):
            Text(playlist.name).font(.system(size: 34, weight: .bold, design: .rounded)).accessibilityAddTraits(.isHeader)
            collectionActions(playLabel: "Play Playlist", shuffleLabel: "Shuffle", menuLabel: "Playlist Actions",
                              playDisabled: !library.canRequestPlayback, disabled: songs.isEmpty,
                              onPlay: { library.play(songs) }, onShuffle: { library.shuffle(songs) }) {
                Button("Queue Songs") { library.enqueue(songs) }
            }
            if songs.isEmpty && !loadingPage && failure == nil { EmptyState(title: "This playlist is empty", icon: "music.note.list") }
            tracks(songs, numbered: true, showsArtist: true)
        case .page(.favorites):
            let favorites = songs.filter { library.favoriteOverrides[$0.id] != false }
            if favorites.isEmpty && !loadingPage && failure == nil { EmptyState(title: "No favorite songs", icon: "heart") }
            tracks(favorites)
        case .page(.history):
            if library.history.isEmpty { EmptyState(title: "No listening history", text: "Songs you play in Teacup will appear here.", icon: "clock.arrow.circlepath") }
            tracks(library.history)
        case .page(.files):
            if library.files.isEmpty {
                EmptyState(title: "Your local library is empty", text: "Add audio files from this Mac to start listening.", icon: "folder")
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
                DelayedProgressView("Loading tracks…")
            } else if songs.isEmpty && failure == nil {
                EmptyState(title: "No tracks in this album", icon: "music.note")
            }
            tracks(songs, numbered: true)
        case .artist(let reference):
            let artist = detailArtist ?? reference
            let actionsDisabled = albums.isEmpty || artistAction != nil || !library.canRequestPlayback
            detailHeader(title: artist.name, spacing: 10, shadow: true) {
                if let count = artist.albumCount {
                    Text("\(count) \(count == 1 ? "album" : "albums")").font(.callout).foregroundStyle(mutedText)
                }
                HStack(spacing: 10) {
                    collectionActions(playLabel: "Play Artist", shuffleLabel: "Shuffle Artist", menuLabel: "Artist Actions",
                                      playDisabled: actionsDisabled, menuDisabled: actionsDisabled, large: false,
                                      onPlay: { artistAction = .play }, onShuffle: { artistAction = .shuffle }) {
                        Button("Start Artist Radio") { artistAction = .radio }
                    }
                    if artistAction != nil {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading artist catalog")
                    }
                }
            }
            if hasLoadedPage {
                artistSongSection("Top Songs", songs: topArtistSongs)
                artistDiscography(artist)
                artistNewReleases
                artistSongSection("Most Played", songs: mostPlayedArtistSongs)
                artistSimilarSection
            } else if loadingPage {
                DelayedProgressView("Loading…")
            }
        }
        if loadingPage && route != .page(.search) {
            switch route {
            case .album, .artist, .newReleases, .page(.home): EmptyView()
            default: DelayedProgressView("Loading…")
            }
        }
    }

    @ViewBuilder private func artistSongSection(_ title: String, songs: [Track]) -> some View {
        if !songs.isEmpty {
            SectionHeader(title)
            tracks(songs, numbered: true, showsArtwork: true)
        }
    }

    @ViewBuilder private func artistDiscography(_ artist: Artist) -> some View {
        let sections = Dictionary(grouping: albums + featuredArtistAlbums) {
            $0.section(for: artist, directory: library.artistDirectory)
        }
        ForEach(Album.ArtistSection.allCases) { section in
            if let entries = sections[section], !entries.isEmpty {
                SectionHeader(section.rawValue) {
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
        if albums.isEmpty && featuredArtistAlbums.isEmpty && !loadingPage && artistSecondaryLoaded && failure == nil {
            EmptyState(title: "No releases in your library", icon: "square.stack")
        }
    }

    @ViewBuilder private var artistSimilarSection: some View {
        if !similarArtists.isEmpty {
            SectionHeader("Similar Artists")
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

    private func loadArtistSecondarySections() async {
        guard case .artist(let artist) = route, let server = library.server else { return }
        let serverKey = server.historyKey
        let directory = library.artistDirectory
        let resolvedArtist = detailArtist ?? artist
        let currentAlbums = albums
        let owned = currentAlbums.filter { $0.section(for: resolvedArtist, directory: directory) != .featured }

        loadingArtistExtras = true
        checkingArtistReleases = true
        defer {
            loadingArtistExtras = false
            checkingArtistReleases = false
        }

        async let featuredTask = server.featuredAlbums(for: resolvedArtist, beside: currentAlbums, directory: directory)
        async let catalogTask = (try? await server.catalogTracks(from: owned)) ?? []
        async let artistInfoTask: Reply.ArtistInfo? = {
            guard !ArtistDirectory.isSyntheticID(resolvedArtist.id) else { return nil }
            return try? await server.request("getArtistInfo2",
                                             ["id": resolvedArtist.id, "count": "12", "includeNotPresent": "false"],
                                             timeout: 5).artistInfo2
        }()

        let artistInfo = await artistInfoTask
        guard !Task.isCancelled else { return }

        let knownID = resolvedArtist.musicBrainzId ?? artist.musicBrainzId
        let mbid = knownID.flatMap(UUID.init(uuidString:)) == nil ? artistInfo?.musicBrainzId : knownID
        async let releasesTask = try? await ReleaseCatalog.shared.recentReleases(artist: resolvedArtist.name, id: mbid)

        var seen: Set<String> = [resolvedArtist.id]
        let related = (artistInfo?.similarArtist ?? []).filter { !$0.id.isEmpty && $0.id != "-1" && seen.insert($0.id).inserted }

        let catalog = await catalogTask
        let featured = await featuredTask
        guard !Task.isCancelled else { return }

        let mostPlayed = Array(catalog.filter { ($0.playCount ?? 0) > 0 }.sorted {
            ($0.playCount ?? 0) == ($1.playCount ?? 0)
                ? $0.title.localizedStandardCompare($1.title) == .orderedAscending
                : ($0.playCount ?? 0) > ($1.playCount ?? 0)
        }.prefix(5))

        mostPlayedArtistSongs = mostPlayed
        featuredArtistAlbums = featured

        if !related.isEmpty {
            similarArtists = related
            similarFromGenres = false
            await fillMissingArtistCovers(related, server: server, forGenreMatches: false)
        } else {
            await loadSimilarArtistsFromGenres(artist: resolvedArtist, owned: owned, catalog: catalog, server: server)
        }

        if let result = await releasesTask, !Task.isCancelled {
            releaseCatalog = result
        }
        guard !Task.isCancelled else { return }
        artistSecondaryLoaded = true
        persistArtistSnapshot(for: artist.id, serverKey: serverKey, secondaryLoaded: true)
    }

    private func loadSimilarArtistsFromGenres(artist: Artist, owned: [Album], catalog: [Track], server: Server) async {
        var genres = owned.compactMap(\.genre).filter { !$0.isEmpty }
        if genres.isEmpty {
            genres = catalog.compactMap(\.genre).filter { !$0.isEmpty }
        }
        let counts = Dictionary(grouping: genres, by: { $0 }).mapValues(\.count)
        guard !Task.isCancelled, let genre = counts.max(by: { $0.value < $1.value })?.key else { return }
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
        guard !Task.isCancelled, !references.isEmpty else { return }
        similarFromGenres = true
        similarArtists = references
        await fillMissingArtistCovers(references, server: server, forGenreMatches: true)
    }

    private func persistArtistSnapshot(for artistID: String, serverKey: String, secondaryLoaded: Bool) {
        guard case .artist(let reference) = route else { return }
        let snapshot = Library.ArtistPageSnapshot(
            artist: detailArtist ?? reference,
            albums: albums,
            topSongs: topArtistSongs,
            featuredAlbums: featuredArtistAlbums,
            mostPlayedSongs: mostPlayedArtistSongs,
            similarArtists: similarArtists,
            similarFromGenres: similarFromGenres,
            releaseCatalog: releaseCatalog,
            secondaryLoaded: secondaryLoaded,
            loadedAt: library.appClock.now
        )
        library.storeArtistPageSnapshot(snapshot, for: artistID, serverKey: serverKey)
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
                    SymbolButton(symbol: "arrow.clockwise", label: "Refresh New Releases",
                                 font: .body, width: 26, height: 24) {
                        Task { await library.loadHomeReleases(refresh: true) }
                    }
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
        let owned: [Album]
        if case .artist(let artist) = route {
            let resolved = detailArtist ?? artist
            saved = HomeRelease.saved(for: resolved, in: library.homeReleases)
            owned = albums.filter { $0.section(for: resolved, directory: library.artistDirectory) == .album }
        } else {
            saved = []; owned = []
        }
        let catalog: [ArtistRelease]
        if case .releases(let items) = releaseCatalog { catalog = items }
        else { catalog = saved.compactMap(\.catalog) }
        let visible = HomeRelease.refreshed(catalog, saved: saved, albums: owned)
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
                    MediaCard(title: item.title, cover: album.coverArt, server: library.server, release: item,
                              onOpen: { library.navigate(.album(album)) })
                        .modifier(PrefetchAlbumOnHover(server: library.server, albumID: album.id))
                    albumCreditLinks(album).font(.caption)
                } else if let release = item.catalog {
                    MediaCard(title: item.title, cover: nil, server: library.server, release: item, externalURL: release.url)
                    let releaseCredits = (release.credits ?? []).map {
                        CreditedArtist(name: $0.name ?? $0.artist.name, catalogID: $0.artist.id)
                    }
                    ArtistCreditList(library: library, credits: releaseCredits)
                        .font(.caption)
                }
                if let date = item.date.label { Text(date).font(.caption).foregroundStyle(mutedText).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var resolvedBackdropArtwork: NSImage? {
        if let detailArtwork { return detailArtwork }
        guard let server = library.server, let cover = backdropCoverID else { return nil }
        return server.cachedArtwork(cover, size: 1000) ?? server.cachedArtwork(cover, size: 360)
    }

    private var detailBackdrop: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            ZStack(alignment: .topTrailing) {
                LinearGradient(colors: [canvas, chrome],
                               startPoint: .leading, endPoint: .trailing)
                if let artwork = resolvedBackdropArtwork {
                    let side = max(height, width * 0.83)
                    Image(nsImage: artwork)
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
        let artists = !detailArtists.isEmpty ? detailArtists : album.artists
        let display = detailArtist?.name ?? album.artist
        let id = detailArtist?.id ?? album.artistId
        let credits = ArtistCredits.resolve(artists: artists, display: display, artistId: id,
                                            directory: library.artistDirectory)
        return Group {
            if credits.isEmpty {
                Text("Unknown artist").foregroundStyle(mutedText)
            } else {
                ArtistCreditList(library: library, credits: credits)
            }
        }
        .font(.title3)
    }

    private func albumCreditLinks(_ album: Album) -> some View {
        ArtistCreditList(library: library, credits: album.creditedArtists(using: library.artistDirectory))
    }

    private func detailHeader<Body: View>(title: String, spacing: CGFloat = 9, shadow: Bool = false,
                                          @ViewBuilder content: () -> Body) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            Text(title)
                .font(.system(size: 42, weight: .bold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
                .lineLimit(3)
            content()
        }
        .foregroundStyle(textColor)
        .shadow(color: shadow ? .black.opacity(0.62) : .clear, radius: shadow ? 5 : 0, y: shadow ? 1 : 0)
        .frame(maxWidth: 550, minHeight: 262, alignment: .bottomLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func collectionActions<MenuContent: View>(
        playLabel: String, shuffleLabel: String, menuLabel: String,
        playDisabled: Bool, menuDisabled: Bool = false, disabled: Bool = false, large: Bool = true,
        onPlay: @escaping () -> Void, onShuffle: @escaping () -> Void,
        @ViewBuilder menu: @escaping () -> MenuContent
    ) -> some View {
        HStack(spacing: 10) {
            Button(action: onPlay) { Label(playLabel, systemImage: "play.fill") }
                .buttonStyle(SubtleButton(prominent: true, framed: true))
                .disabled(playDisabled)
            Button(action: onShuffle) { Label(shuffleLabel, systemImage: "shuffle") }
                .buttonStyle(SubtleButton(framed: true))
                .disabled(playDisabled)
            IconMenu(label: menuLabel, content: menu)
                .disabled(menuDisabled)
        }
        .controlSize(large ? .large : .regular)
        .disabled(disabled)
    }

    private func albumTitle(_ album: Album) -> some View {
        detailHeader(title: album.name) {
            albumCredits(album)
            let facts = [album.year.map { String($0) },
                         songs.isEmpty ? nil : "\(songs.count) \(songs.count == 1 ? "song" : "songs")"].compactMap { $0 }
            if !facts.isEmpty {
                Text(facts.joined(separator: " · ")).font(.callout).foregroundStyle(mutedText)
            }
            collectionActions(playLabel: "Play Album", shuffleLabel: "Shuffle", menuLabel: "Album Actions",
                              playDisabled: !library.canRequestPlayback, disabled: songs.isEmpty,
                              onPlay: { library.play(songs) }, onShuffle: { library.shuffle(songs) }) {
                Button("Queue Songs") { library.enqueue(songs) }
                Button("Start Album Radio") {
                    if let seed = songs.randomElement() { library.startRadio(seed) }
                }
                .disabled(!library.canRequestPlayback)
            }
            .padding(.top, 6)
        }
    }

    private func seeAll(_ destination: Library.Route) -> some View {
        Button("See All") { library.navigate(destination) }
            .buttonStyle(SubtleButton())
            .accessibilityLabel("See all \(destination.title)")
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
                ChevronRow(title: item[keyPath: title]) { open(item) }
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

    private func albumGrid(_ items: [Album]) -> some View {
        coverGrid(items) { album in
            VStack(alignment: .leading, spacing: 6) {
                MediaCard(title: album.name, cover: album.coverArt, server: library.server,
                          canPlay: library.canRequestPlayback,
                          onOpen: { library.navigate(.album(album)) },
                          onPlay: { Task { await playAlbum(album, shuffle: false) } })
                    .modifier(PrefetchAlbumOnHover(server: library.server, albumID: album.id))
                    .contextMenu { albumContextMenu(album) }
                albumCreditLinks(album).font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func dispatchCollection(_ rawSongs: [Track]?, shuffle: Bool, queueOnly: Bool) {
        guard let songs = rawSongs?.filter({ $0.isVideo != true }), !songs.isEmpty else { return }
        if queueOnly { library.enqueue(songs) }
        else if shuffle { library.shuffle(songs) }
        else { library.play(songs) }
    }

    private func playAlbum(_ album: Album, shuffle: Bool, queueOnly: Bool = false) async {
        guard let server = library.server else { return }
        let songs = try? await AlbumDetailCache.shared.detail(on: server, id: album.id)?.song
        dispatchCollection(songs, shuffle: shuffle, queueOnly: queueOnly)
    }

    private func playPlaylist(_ playlist: MusicPlaylist, shuffle: Bool, queueOnly: Bool = false) async {
        guard let server = library.server else { return }
        let songs = try? await server.request("getPlaylist", ["id": playlist.id]).playlist?.entry
        dispatchCollection(songs, shuffle: shuffle, queueOnly: queueOnly)
    }

    @ViewBuilder private func collectionMenuItems(_ kind: String, perform: @escaping (Bool, Bool) -> Void) -> some View {
        Button("Play \(kind)") { perform(false, false) }.disabled(!library.canRequestPlayback)
        Button("Shuffle \(kind)") { perform(true, false) }.disabled(!library.canRequestPlayback)
        Button("Add to Queue") { perform(false, true) }
    }

    @ViewBuilder private func albumContextMenu(_ album: Album) -> some View {
        collectionMenuItems("Album") { shuffle, queueOnly in
            Task { await playAlbum(album, shuffle: shuffle, queueOnly: queueOnly) }
        }
        let credits = album.creditedArtists(using: library.artistDirectory)
        if credits.count == 1, let only = credits.first {
            Divider()
            Button("Go to Artist") {
                Task { await library.openArtist(only.name, id: only.artistID, catalogID: only.catalogID) }
            }
        } else if credits.count > 1 {
            Divider()
            Menu("Go to Artist") {
                ForEach(credits) { credit in
                    Button(credit.name) {
                        Task { await library.openArtist(credit.name, id: credit.artistID, catalogID: credit.catalogID) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func playlistContextMenu(_ playlist: MusicPlaylist) -> some View {
        collectionMenuItems("Playlist") { shuffle, queueOnly in
            Task { await playPlaylist(playlist, shuffle: shuffle, queueOnly: queueOnly) }
        }
    }

    private var artistList: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 15, alignment: .topLeading)], alignment: .leading, spacing: 12) {
            ForEach(artists) { artist in
                ArtworkRow(title: artist.name,
                           subtitle: artist.albumCount.map { "\($0) \($0 == 1 ? "album" : "albums")" },
                           cover: artist.coverArt, server: library.server, artSize: 45, pixels: 360, card: true) {
                    library.navigate(.artist(artist))
                }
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
                            let trackCredits = track.creditedArtists(using: library.artistDirectory)
                            if !trackCredits.isEmpty {
                                ArtistCreditList(library: library, credits: trackCredits).font(.caption)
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
                        let trackCredits = track.creditedArtists(using: library.artistDirectory)
                        if track.albumId != nil || !trackCredits.isEmpty {
                            Divider()
                            if let stubAlbum = Album(stubFrom: track) {
                                Button("Go to Album") {
                                    library.navigate(.album(stubAlbum))
                                }
                            }
                            if trackCredits.count == 1, let only = trackCredits.first {
                                Button("Go to Artist") {
                                    Task { await library.openArtist(only.name, id: only.artistID, catalogID: only.catalogID) }
                                }
                            } else if trackCredits.count > 1 {
                                Menu("Go to Artist") {
                                    ForEach(trackCredits) { credit in
                                        Button(credit.name) {
                                            Task { await library.openArtist(credit.name, id: credit.artistID, catalogID: credit.catalogID) }
                                        }
                                    }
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
        if currentMore {
            HStack(spacing: 10) {
                Button("Load More") { Task { await loadPage(more: true) } }
                    .buttonStyle(SubtleButton(framed: true))
                    .disabled(busy || loadingMore)
                if loadingMore {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading more")
                }
            }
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
            searchInFlight = false
            artists = []
            albums = []
            songs = []
            resultsQuery = query
            return
        }
        do {
            if !submitNow { try await library.appClock.sleep(for: .milliseconds(250)) }
            try Task.checkCancellation()
            searchInFlight = true
            defer { searchInFlight = false }
            let reply = try await server.request("search3", [
                "query": query, "artistCount": "12", "albumCount": "12", "songCount": "60"
            ])
            try Task.checkCancellation()
            let rawArtists = reply.searchResult3?.artist ?? []
            artists = library.artistDirectory.resolvedSearchArtists(rawArtists, matching: query)
            albums = reply.searchResult3?.album ?? []
            songs = reply.searchResult3?.song ?? []
            resultsQuery = query
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func refresh() {
        switch route {
        case .page(.search): submitSearch()
        default:
            if case .artist = route {
                artistCatalogLoaded = false
                artistSecondaryLoaded = false
            }
            refreshNonce += 1
        }
    }

    private func loadHomeCoordinated() async {
        guard library.server != nil else { return }
        busy = true
        defer { busy = false }
        let historySignature = Array(library.history.prefix(48).map(\.id))
        let playlistRev = library.playlistRevision
        let snapshot = await library.loadHomeInitial()
        guard !Task.isCancelled else { return }
        recentAlbums = snapshot.recentAlbums
        if !snapshot.newestAlbums.isEmpty || albums.isEmpty {
            albums = snapshot.newestAlbums
        }
        playlists = snapshot.playlists
        homePlaylistError = snapshot.playlistsFailed
        homeLoadedHistorySignature = historySignature
        homeLoadedPlaylistRevision = playlistRev
        failure = albums.isEmpty ? snapshot.newestError : nil
        hasLoadedPage = true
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
            if latest != albums {
                albums = latest
                library.updateCachedHome(newestAlbums: latest)
            }
            if failure != nil { failure = nil }
        } catch {
            if !Task.isCancelled, albums.isEmpty { failure = error.localizedDescription }
        }
    }

    private func appendPage<Item: Identifiable>(
        _ rows: [Item],
        to target: inout [Item],
        offset: inout Int,
        more: inout Bool
    ) {
        let known = Set(target.map(\.id))
        target.append(contentsOf: rows.filter { !known.contains($0.id) })
        offset += rows.count
        more = rows.count == batch
    }

    private func loadPage(more append: Bool, forceRefresh: Bool = false) async {
        if append && (busy || loadingMore) { return }
        guard let server = library.server else { return }

        if !append && !forceRefresh {
            switch route {
            case .artist:
                if artistCatalogLoaded { return }
            case .album:
                if hasLoadedPage { return }
            case .page(.decades):
                if !decades.isEmpty { return }
            case .genre:
                if genreShowsSongs ? hasLoadedGenreSongs : hasLoadedGenreAlbums { return }
            default:
                break
            }
        }

        failure = nil
        if !append {
            switch route {
            case .genre:
                if forceRefresh {
                    if genreShowsSongs {
                        genreSongOffset = 0
                        genreMoreSongs = false
                        songs = []
                    } else {
                        offset = 0
                        more = false
                        albums = []
                    }
                }
            case .decade:
                offset = 0
                more = false
                albums = []
            default:
                offset = 0
                more = false
            }
        }

        if append { loadingMore = true } else { busy = true }
        defer {
            if append { loadingMore = false } else { busy = false }
            if !Task.isCancelled { hasLoadedPage = true }
        }
        do {
            switch route {
            case .page(.albums):
                let loaded = try await CatalogPageLoader.load(
                    clock: library.appClock,
                    onPage: { batch in
                        albums = batch
                        catalogVersion += 1
                    },
                    fetchPage: { position, count in
                        let reply = try await server.request("getAlbumList2", [
                            "type": "alphabeticalByName", "size": String(count), "offset": String(position)
                        ])
                        return reply.albumList2?.album ?? []
                    }
                )
                try Task.checkCancellation()
                library.cacheAlbums(loaded)
            case .page(.artists):
                let directory = try await library.loadArtistDirectory(refresh: true)
                try Task.checkCancellation()
                if directory.artists != artists || catalogVersion == 0 {
                    artists = directory.artists
                    catalogVersion += 1
                }
            case .page(.songs):
                let loaded = try await CatalogPageLoader.load(
                    clock: library.appClock,
                    onPage: { batch in
                        songs = batch
                        catalogVersion += 1
                    },
                    fetchPage: { position, count in
                        let reply = try await server.request("search3", [
                            "query": "", "artistCount": "0", "albumCount": "0",
                            "songCount": String(count), "songOffset": String(position)
                        ])
                        return reply.searchResult3?.song ?? []
                    }
                )
                try Task.checkCancellation()
                library.cacheSongs(loaded)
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
                let serverKey = server.historyKey
                let initial = try await library.loadArtistInitial(for: artist)
                try Task.checkCancellation()
                detailArtist = initial.artist
                albums = initial.albums
                topArtistSongs = initial.topSongs
                if forceRefresh {
                    featuredArtistAlbums = []
                    mostPlayedArtistSongs = []
                    similarArtists = []
                    releaseCatalog = nil
                    artistSecondaryLoaded = false
                }
                artistCatalogLoaded = true
                persistArtistSnapshot(for: artist.id, serverKey: serverKey, secondaryLoaded: artistSecondaryLoaded)
            case .page(.playlists):
                let loaded = try await server.request("getPlaylists").playlists?.playlist ?? []
                try Task.checkCancellation()
                playlists = loaded
                library.cachePlaylists(loaded)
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
                library.cacheDecades(decades)
            case .decade(let year):
                let reply = try await server.request("getAlbumList2", [
                    "type": "byYear", "fromYear": String(year + 9), "toYear": String(year),
                    "size": String(batch), "offset": String(offset)
                ])
                try Task.checkCancellation()
                appendPage(reply.albumList2?.album ?? [], to: &albums, offset: &offset, more: &more)
            case .page(.folders):
                let loaded = try await server.request("getIndexes").indexes?.index?.flatMap(\.artist) ?? []
                try Task.checkCancellation()
                directories = loaded
                library.cacheDirectories(loaded)
            case .directory(let id, _):
                let entries = try await server.request("getMusicDirectory", ["id": id]).directory?.child ?? []
                try Task.checkCancellation()
                folderEntries = entries.filter { $0.isDir == true }
                songs = entries.filter { $0.isDir != true && $0.isVideo != true }
            case .page(.genres):
                let loaded = try await server.request("getGenres").genres?.genre ?? []
                try Task.checkCancellation()
                genres = loaded
                library.cacheGenres(loaded)
            case .genre(let genre):
                if genreShowsSongs {
                    let reply = try await server.request("getSongsByGenre", [
                        "genre": genre.value, "offset": String(genreSongOffset), "count": String(batch)
                    ])
                    try Task.checkCancellation()
                    appendPage(reply.songsByGenre?.song ?? [], to: &songs, offset: &genreSongOffset, more: &genreMoreSongs)
                    hasLoadedGenreSongs = true
                } else {
                    let reply = try await server.request("getAlbumList2", [
                        "genre": genre.value, "type": "byGenre", "offset": String(offset), "size": String(batch)
                    ])
                    try Task.checkCancellation()
                    appendPage(reply.albumList2?.album ?? [], to: &albums, offset: &offset, more: &more)
                    hasLoadedGenreAlbums = true
                }
            case .page(.favorites):
                let loaded = try await server.request("getStarred2").starred2?.song ?? []
                try Task.checkCancellation()
                songs = loaded
                library.cacheFavorites(loaded)
            case .page(.home), .page(.files), .page(.settings), .page(.history), .page(.browse), .newReleases: break
            }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
