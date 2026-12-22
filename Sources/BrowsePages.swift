import SwiftUI

private let browseBatchSize = 60

// MARK: - Search

@MainActor struct SearchPage: View {
    @Bindable var library: Library
    let active: Bool
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void

    private struct SearchRequest: Equatable {
        let query: String
        let submission: Int
    }

    @State private var phase: SearchPhase = .idle
    @FocusState private var searchFocused: Bool
    @State private var searchSubmission = 0
    @State private var immediateSearch = false

    private var searchQuery: String {
        library.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        PageScrollScaffold(
            library: library,
            needsServer: false,
            failure: phase.failureMessage,
            onRetry: submitSearch,
            connect: connect
        ) {
            SearchBar(placeholder: "Song, artist, or album", text: $library.searchText,
                      searching: library.server != nil && phase.isSearching && phase.failureMessage == nil,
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
                let results = phase.results
                if !matches.isEmpty {
                    Text("Local Files").font(.title3.bold())
                    TrackListView(library: library, items: matches, motionVisible: motionVisible,
                                  onAddToPlaylist: onAddToPlaylist)
                }
                if !results.artists.isEmpty {
                    Text("Artists").font(.title3.bold())
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 15, alignment: .topLeading)],
                              alignment: .leading, spacing: 12) {
                        ForEach(results.artists) { artist in
                            ArtworkRow(title: artist.name,
                                       subtitle: artist.albumCount.map { "\($0) \($0 == 1 ? "album" : "albums")" },
                                       cover: artist.coverArt, server: library.server, artSize: 45, pixels: 360, card: true) {
                                library.navigate(.artist(artist))
                            }
                        }
                    }
                }
                if !results.albums.isEmpty {
                    Text("Albums").font(.title3.bold())
                    AlbumGridView(library: library, items: results.albums)
                }
                if !results.songs.isEmpty {
                    Text("Server Tracks").font(.title3.bold())
                    TrackListView(library: library, items: results.songs, motionVisible: motionVisible,
                                  onAddToPlaylist: onAddToPlaylist)
                }
                if matches.isEmpty && phase.hasEmptyResults(for: searchQuery) {
                    EmptyState(title: "No matches", text: "Try another song, artist, or album.", icon: "magnifyingglass")
                }
            }
        }
        .task(id: SearchRequest(query: searchQuery, submission: searchSubmission)) {
            await runSearch(searchQuery)
        }
        .onChange(of: active) {
            if !active { searchFocused = false }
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
        guard !query.isEmpty, library.server != nil else {
            phase = query.isEmpty ? .idle : .loaded(query: query, results: SearchResults())
            return
        }
        let previous = phase.results
        do {
            if !submitNow { try await library.appClock.sleep(for: .milliseconds(250)) }
            try Task.checkCancellation()
            phase = .searching(query: query, previous: previous)
            let results = try await library.searchServer(query)
            try Task.checkCancellation()
            phase = .loaded(query: query, results: results)
        } catch {
            if !Task.isCancelled {
                phase = .failed(query: query, message: error.localizedDescription, previous: previous)
            }
        }
    }
}

// MARK: - Indexed Catalog Pages (Artists, Albums, Songs)

@MainActor struct ArtistsCatalogPage: View {
    let library: Library
    let active: Bool
    let connect: () -> Void

    @State private var phase: LoadPhase<[Artist]>
    @State private var catalogVersion: Int
    @State private var refreshNonce = 0

    init(library: Library, active: Bool, connect: @escaping () -> Void) {
        self.library = library
        self.active = active
        self.connect = connect
        if library.hasLoadedArtistDirectory {
            _phase = State(initialValue: .loaded(library.artistDirectory.artists))
            _catalogVersion = State(initialValue: 1)
        } else {
            _phase = State(initialValue: .loading(cached: nil))
            _catalogVersion = State(initialValue: 0)
        }
    }

    var body: some View {
        if library.server == nil {
            PageScrollScaffold(library: library, needsServer: true, failure: nil, onRetry: nil, connect: connect) {
                EmptyView()
            }
        } else {
            AlphabeticalBrowser(
                title: Library.Page.artists.rawValue,
                items: phase.value ?? [],
                contentVersion: catalogVersion,
                name: \.name,
                detail: { _ in "" },
                active: active,
                loading: phase.isBusy,
                failure: phase.failureMessage,
                retry: { refreshNonce += 1 }
            ) { section, _, _ in
                ForEach(section) { artist in
                    ArtworkRow(title: artist.name,
                               subtitle: artist.albumCount.map { "\($0) \($0 == 1 ? "album" : "albums")" },
                               cover: artist.coverArt, server: library.server) {
                        library.navigate(.artist(artist))
                    }
                }
            }
            .task(id: refreshNonce) {
                guard library.server != nil else { return }
                let existing = phase.value
                phase = .loading(cached: existing)
                do {
                    let directory = try await library.loadArtistDirectory(refresh: true)
                    try Task.checkCancellation()
                    if directory.artists != existing || catalogVersion == 0 {
                        catalogVersion += 1
                    }
                    phase = .loaded(directory.artists)
                } catch {
                    if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: existing) }
                }
            }
        }
    }
}

@MainActor struct AlbumsCatalogPage: View {
    let library: Library
    let active: Bool
    let connect: () -> Void

    @State private var phase: LoadPhase<[Album]>
    @State private var catalogVersion: Int
    @State private var refreshNonce = 0

    init(library: Library, active: Bool, connect: @escaping () -> Void) {
        self.library = library
        self.active = active
        self.connect = connect
        if library.server != nil, let cached = library.cachedAlbums {
            _phase = State(initialValue: .loaded(cached))
            _catalogVersion = State(initialValue: 1)
        } else {
            _phase = State(initialValue: .loading(cached: nil))
            _catalogVersion = State(initialValue: 0)
        }
    }

    var body: some View {
        if library.server == nil {
            PageScrollScaffold(library: library, needsServer: true, failure: nil, onRetry: nil, connect: connect) {
                EmptyView()
            }
        } else {
            AlphabeticalBrowser(
                title: Library.Page.albums.rawValue,
                items: phase.value ?? [],
                contentVersion: catalogVersion,
                name: \.name,
                detail: { $0.artist ?? "" },
                active: active,
                loading: phase.isBusy,
                failure: phase.failureMessage,
                retry: { refreshNonce += 1 }
            ) { section, _, _ in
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
                            ArtistCreditList(library: library, credits: album.creditedArtists(using: library.artistDirectory))
                                .font(.caption)
                        }
                        Image(systemName: "chevron.right").font(.caption)
                            .foregroundStyle(mutedText)
                            .frame(width: 18, height: 28)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .modifier(SubtleRow(cornerRadius: Radius.card))
                    .modifier(PrefetchAlbumOnHover(server: library.server, albumID: album.id))
                    .onTapGesture { library.navigate(.album(album)) }
                    .contextMenu { AlbumContextMenu(library: library, album: album) }
                }
            }
            .task(id: refreshNonce) {
                guard let server = library.server else { return }
                let existing = phase.value
                phase = .loading(cached: existing)
                do {
                    let loaded = try await CatalogPageLoader.load(
                        clock: library.appClock,
                        onPage: { batch in
                            phase = .loading(cached: batch)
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
                    phase = .loaded(loaded)
                } catch {
                    if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
                }
            }
        }
    }
}

@MainActor struct SongsCatalogPage: View {
    let library: Library
    let active: Bool
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void

    @State private var phase: LoadPhase<[Track]>
    @State private var catalogVersion: Int
    @State private var refreshNonce = 0

    init(
        library: Library,
        active: Bool,
        motionVisible: Bool,
        connect: @escaping () -> Void,
        onAddToPlaylist: @escaping (Track) -> Void
    ) {
        self.library = library
        self.active = active
        self.motionVisible = motionVisible
        self.connect = connect
        self.onAddToPlaylist = onAddToPlaylist
        if library.server != nil, let cached = library.cachedSongs {
            _phase = State(initialValue: .loaded(cached))
            _catalogVersion = State(initialValue: 1)
        } else {
            _phase = State(initialValue: .loading(cached: nil))
            _catalogVersion = State(initialValue: 0)
        }
    }

    var body: some View {
        if library.server == nil {
            PageScrollScaffold(library: library, needsServer: true, failure: nil, onRetry: nil, connect: connect) {
                EmptyView()
            }
        } else {
            AlphabeticalBrowser(
                title: Library.Page.songs.rawValue,
                items: phase.value ?? [],
                contentVersion: catalogVersion,
                name: \.title,
                detail: { [$0.artist, $0.album].compactMap { $0 }.joined(separator: " ") },
                active: active,
                loading: phase.isBusy,
                failure: phase.failureMessage,
                retry: { refreshNonce += 1 }
            ) { section, ordered, start in
                TrackListView(library: library, items: section, motionVisible: motionVisible,
                              allTracks: ordered, sectionOffset: start, onAddToPlaylist: onAddToPlaylist)
            }
            .task(id: refreshNonce) {
                guard let server = library.server else { return }
                let existing = phase.value
                phase = .loading(cached: existing)
                do {
                    let loaded = try await CatalogPageLoader.load(
                        clock: library.appClock,
                        onPage: { batch in
                            phase = .loading(cached: batch)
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
                    phase = .loaded(loaded)
                } catch {
                    if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
                }
            }
        }
    }
}

// MARK: - Genre, Decade, Directory

@MainActor struct GenreDetailPage: View {
    let library: Library
    let genre: LibraryGenre
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void

    private enum Tab: Hashable { case albums, songs }
    private struct TabLoadKey: Equatable { let tab: Tab; let refreshNonce: Int }

    @State private var tab: Tab = .albums
    @State private var albumsPhase: LoadPhase<PaginatedPage<Album>> = .loading(cached: nil)
    @State private var songsPhase: LoadPhase<PaginatedPage<Track>> = .loading(cached: nil)
    @State private var refreshNonce = 0

    private var activeFailure: String? {
        tab == .songs ? songsPhase.failureMessage : albumsPhase.failureMessage
    }

    var body: some View {
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: activeFailure,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            Picker("Browse Genre", selection: $tab) {
                Text("Albums").tag(Tab.albums)
                Text("Songs").tag(Tab.songs)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 220, alignment: .leading)

            switch tab {
            case .albums:
                let page = albumsPhase.value ?? PaginatedPage()
                if page.items.isEmpty && !albumsPhase.isBusy && albumsPhase.failureMessage == nil {
                    EmptyState(title: "No albums in this genre", icon: "square.stack")
                }
                AlbumGridView(library: library, items: page.items)
                LoadMoreRow(hasMore: page.hasMore, isBusy: albumsPhase.isBusy, isLoadingMore: page.isLoadingMore) {
                    Task { await loadAlbums(append: true) }
                }
                if albumsPhase.isInitialLoading { DelayedProgressView("Loading…") }
            case .songs:
                let page = songsPhase.value ?? PaginatedPage()
                if page.items.isEmpty && !songsPhase.isBusy && songsPhase.failureMessage == nil {
                    EmptyState(title: "No songs in this genre", icon: "music.note")
                }
                TrackListView(library: library, items: page.items, motionVisible: motionVisible,
                              onAddToPlaylist: onAddToPlaylist)
                LoadMoreRow(hasMore: page.hasMore, isBusy: songsPhase.isBusy, isLoadingMore: page.isLoadingMore) {
                    Task { await loadSongs(append: true) }
                }
                if songsPhase.isInitialLoading { DelayedProgressView("Loading…") }
            }
        }
        .task(id: TabLoadKey(tab: tab, refreshNonce: refreshNonce)) {
            let force = refreshNonce > 0
            switch tab {
            case .albums:
                if !force && albumsPhase.hasLoaded { return }
                await loadAlbums(append: false)
            case .songs:
                if !force && songsPhase.hasLoaded { return }
                await loadSongs(append: false)
            }
        }
    }

    private func loadAlbums(append: Bool) async {
        guard let server = library.server else { return }
        var page = append ? (albumsPhase.value ?? PaginatedPage()) : PaginatedPage()
        if append && (albumsPhase.isBusy || page.isLoadingMore) { return }
        if append {
            page.isLoadingMore = true
            albumsPhase = .loaded(page)
        } else {
            albumsPhase = .loading(cached: nil)
        }
        do {
            let reply = try await server.request("getAlbumList2", [
                "genre": genre.value, "type": "byGenre",
                "offset": String(page.offset), "size": String(browseBatchSize)
            ])
            try Task.checkCancellation()
            page.isLoadingMore = false
            page.append(reply.albumList2?.album ?? [], batchSize: browseBatchSize)
            albumsPhase = .loaded(page)
        } catch {
            page.isLoadingMore = false
            if !Task.isCancelled { albumsPhase = .failed(error.localizedDescription, cached: append ? page : nil) }
        }
    }

    private func loadSongs(append: Bool) async {
        guard let server = library.server else { return }
        var page = append ? (songsPhase.value ?? PaginatedPage()) : PaginatedPage()
        if append && (songsPhase.isBusy || page.isLoadingMore) { return }
        if append {
            page.isLoadingMore = true
            songsPhase = .loaded(page)
        } else {
            songsPhase = .loading(cached: nil)
        }
        do {
            let reply = try await server.request("getSongsByGenre", [
                "genre": genre.value, "offset": String(page.offset), "count": String(browseBatchSize)
            ])
            try Task.checkCancellation()
            page.isLoadingMore = false
            page.append(reply.songsByGenre?.song ?? [], batchSize: browseBatchSize)
            songsPhase = .loaded(page)
        } catch {
            page.isLoadingMore = false
            if !Task.isCancelled { songsPhase = .failed(error.localizedDescription, cached: append ? page : nil) }
        }
    }
}

@MainActor struct DecadeDetailPage: View {
    let library: Library
    let year: Int
    let connect: () -> Void

    @State private var phase: LoadPhase<PaginatedPage<Album>> = .loading(cached: nil)
    @State private var refreshNonce = 0

    var body: some View {
        let page = phase.value ?? PaginatedPage()
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            if page.items.isEmpty && !phase.isBusy && phase.failureMessage == nil {
                EmptyState(title: "No albums in this decade", icon: "calendar")
            }
            AlbumGridView(library: library, items: page.items)
            LoadMoreRow(hasMore: page.hasMore, isBusy: phase.isBusy, isLoadingMore: page.isLoadingMore) {
                Task { await load(append: true) }
            }
            if phase.isInitialLoading { DelayedProgressView("Loading…") }
        }
        .task(id: refreshNonce) {
            await load(append: false)
        }
    }

    private func load(append: Bool) async {
        guard let server = library.server else { return }
        var page = append ? (phase.value ?? PaginatedPage()) : PaginatedPage()
        if append && (phase.isBusy || page.isLoadingMore) { return }
        if append {
            page.isLoadingMore = true
            phase = .loaded(page)
        } else {
            phase = .loading(cached: nil)
        }
        do {
            let reply = try await server.request("getAlbumList2", [
                "type": "byYear", "fromYear": String(year + 9), "toYear": String(year),
                "size": String(browseBatchSize), "offset": String(page.offset)
            ])
            try Task.checkCancellation()
            page.isLoadingMore = false
            page.append(reply.albumList2?.album ?? [], batchSize: browseBatchSize)
            phase = .loaded(page)
        } catch {
            page.isLoadingMore = false
            if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: append ? page : nil) }
        }
    }
}

@MainActor struct DirectoryPage: View {
    let library: Library
    let directoryID: String
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void

    struct DirectoryContents {
        let folders: [Track]
        let songs: [Track]
    }

    @State private var phase: LoadPhase<DirectoryContents> = .loading(cached: nil)
    @State private var refreshNonce = 0

    var body: some View {
        let contents = phase.value ?? DirectoryContents(folders: [], songs: [])
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            CollectionLinksView(items: contents.folders, title: \.title) {
                library.navigate(.directory(id: $0.id, title: $0.title))
            }
            if contents.folders.isEmpty && contents.songs.isEmpty && !phase.isBusy && phase.failureMessage == nil {
                EmptyState(title: "This folder is empty", icon: "folder")
            }
            if !contents.songs.isEmpty {
                Button("Queue Songs") { library.enqueue(contents.songs) }
                TrackListView(library: library, items: contents.songs, motionVisible: motionVisible,
                              onAddToPlaylist: onAddToPlaylist)
            }
            if phase.isInitialLoading { DelayedProgressView("Loading…") }
        }
        .task(id: refreshNonce) {
            guard let server = library.server else { return }
            phase = .loading(cached: phase.value)
            do {
                let entries = try await server.request("getMusicDirectory", ["id": directoryID]).directory?.child ?? []
                try Task.checkCancellation()
                phase = .loaded(DirectoryContents(
                    folders: entries.filter { $0.isDir == true },
                    songs: entries.filter { $0.isDir != true && $0.isVideo != true }
                ))
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
            }
        }
    }
}

// MARK: - Collection Lists, History, Local Files, Settings

@MainActor struct DecadesPage: View {
    let library: Library
    let connect: () -> Void
    @State private var phase: LoadPhase<[Int]>
    @State private var refreshNonce = 0

    init(library: Library, connect: @escaping () -> Void) {
        self.library = library
        self.connect = connect
        if library.server != nil, let cached = library.cachedDecades {
            _phase = State(initialValue: .loaded(cached))
        } else {
            _phase = State(initialValue: .loading(cached: nil))
        }
    }

    var body: some View {
        let decades = phase.value ?? []
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            if decades.isEmpty && !phase.isBusy && phase.failureMessage == nil {
                EmptyState(title: "No albums with a year", icon: "calendar")
            }
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(decades, id: \.self) { year in
                    ChevronRow(title: "\(year)s") { library.navigate(.decade(year)) }
                }
            }
            if phase.isInitialLoading { DelayedProgressView("Loading…") }
        }
        .task(id: refreshNonce) {
            guard let server = library.server else { return }
            if refreshNonce == 0, let existing = phase.value, !existing.isEmpty { return }
            phase = .loading(cached: phase.value)
            do {
                let thisYear = Calendar.current.component(.year, from: Date())
                let all = Array(stride(from: thisYear - thisYear % 10, through: 1900, by: -10))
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
                let loaded = all.filter { checked[$0] != false }
                library.cacheDecades(loaded)
                phase = .loaded(loaded)
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
            }
        }
    }
}

@MainActor struct FoldersPage: View {
    let library: Library
    let connect: () -> Void
    @State private var phase: LoadPhase<[Artist]>
    @State private var refreshNonce = 0

    init(library: Library, connect: @escaping () -> Void) {
        self.library = library
        self.connect = connect
        if library.server != nil, let cached = library.cachedDirectories {
            _phase = State(initialValue: .loaded(cached))
        } else {
            _phase = State(initialValue: .loading(cached: nil))
        }
    }

    var body: some View {
        let directories = phase.value ?? []
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            if directories.isEmpty && !phase.isBusy && phase.failureMessage == nil {
                EmptyState(title: "No folders", icon: "folder")
            }
            CollectionLinksView(items: directories, title: \.name) {
                library.navigate(.directory(id: $0.id, title: $0.name))
            }
            if phase.isInitialLoading { DelayedProgressView("Loading…") }
        }
        .task(id: refreshNonce) {
            guard let server = library.server else { return }
            phase = .loading(cached: phase.value)
            do {
                let loaded = try await server.request("getIndexes").indexes?.index?.flatMap(\.artist) ?? []
                try Task.checkCancellation()
                library.cacheDirectories(loaded)
                phase = .loaded(loaded)
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
            }
        }
    }
}

@MainActor struct GenresPage: View {
    let library: Library
    let connect: () -> Void
    @State private var phase: LoadPhase<[LibraryGenre]>
    @State private var refreshNonce = 0

    init(library: Library, connect: @escaping () -> Void) {
        self.library = library
        self.connect = connect
        if library.server != nil, let cached = library.cachedGenres {
            _phase = State(initialValue: .loaded(cached))
        } else {
            _phase = State(initialValue: .loading(cached: nil))
        }
    }

    var body: some View {
        let genres = phase.value ?? []
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            if genres.isEmpty && !phase.isBusy && phase.failureMessage == nil {
                EmptyState(title: "No genres", icon: "guitars")
            }
            CollectionLinksView(items: genres, title: \.value) { library.navigate(.genre($0)) }
            if phase.isInitialLoading { DelayedProgressView("Loading…") }
        }
        .task(id: refreshNonce) {
            guard let server = library.server else { return }
            phase = .loading(cached: phase.value)
            do {
                let loaded = try await server.request("getGenres").genres?.genre ?? []
                try Task.checkCancellation()
                library.cacheGenres(loaded)
                phase = .loaded(loaded)
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
            }
        }
    }
}

@MainActor struct PlaylistsPage: View {
    let library: Library
    let connect: () -> Void
    let buildPlaylist: () -> Void
    @State private var phase: LoadPhase<[MusicPlaylist]>
    @State private var refreshNonce = 0

    init(library: Library, connect: @escaping () -> Void, buildPlaylist: @escaping () -> Void) {
        self.library = library
        self.connect = connect
        self.buildPlaylist = buildPlaylist
        if library.server != nil, let cached = library.cachedPlaylists {
            _phase = State(initialValue: .loaded(cached))
        } else {
            _phase = State(initialValue: .loading(cached: nil))
        }
    }

    var body: some View {
        let playlists = phase.value ?? []
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            Button(action: buildPlaylist) { Label("Build Playlist…", systemImage: "plus") }
                .buttonStyle(SubtleButton(prominent: true, framed: true))
            if playlists.isEmpty && !phase.isBusy && phase.failureMessage == nil {
                EmptyState(title: "No playlists", text: "Save a queue to create one.", icon: "music.note.list")
            }
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(playlists) { playlist in
                    ChevronRow(title: playlist.name) { library.navigate(.playlist(playlist)) }
                        .contextMenu { PlaylistContextMenu(library: library, playlist: playlist) }
                }
            }
            if phase.isInitialLoading { DelayedProgressView("Loading…") }
        }
        .task(id: [library.playlistRevision, refreshNonce]) {
            guard let server = library.server else { return }
            phase = .loading(cached: phase.value)
            do {
                let loaded = try await server.request("getPlaylists").playlists?.playlist ?? []
                try Task.checkCancellation()
                library.cachePlaylists(loaded)
                phase = .loaded(loaded)
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
            }
        }
    }
}

@MainActor struct FavoritesPage: View {
    let library: Library
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void
    @State private var phase: LoadPhase<[Track]>
    @State private var refreshNonce = 0

    init(
        library: Library,
        motionVisible: Bool,
        connect: @escaping () -> Void,
        onAddToPlaylist: @escaping (Track) -> Void
    ) {
        self.library = library
        self.motionVisible = motionVisible
        self.connect = connect
        self.onAddToPlaylist = onAddToPlaylist
        if library.server != nil, let cached = library.cachedFavorites {
            _phase = State(initialValue: .loaded(cached))
        } else {
            _phase = State(initialValue: .loading(cached: nil))
        }
    }

    var body: some View {
        let favorites = (phase.value ?? []).filter { library.favoriteOverrides[$0.id] != false }
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            if favorites.isEmpty && !phase.isBusy && phase.failureMessage == nil {
                EmptyState(title: "No favorite songs", icon: "heart")
            }
            TrackListView(library: library, items: favorites, motionVisible: motionVisible,
                          isFavoritesPage: true, onAddToPlaylist: onAddToPlaylist)
            if phase.isInitialLoading { DelayedProgressView("Loading…") }
        }
        .task(id: [library.favoriteRevision, refreshNonce]) {
            guard let server = library.server else { return }
            phase = .loading(cached: phase.value)
            do {
                let loaded = try await server.request("getStarred2").starred2?.song ?? []
                try Task.checkCancellation()
                library.cacheFavorites(loaded)
                phase = .loaded(loaded)
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
            }
        }
    }
}

@MainActor struct BrowseHubPage: View {
    let library: Library
    let connect: () -> Void

    var body: some View {
        PageScrollScaffold(library: library, needsServer: false, failure: nil, onRetry: nil, connect: connect) {
            CollectionLinksView(items: [Library.Page.genres, .decades, .folders, .files], title: \.rawValue) {
                library.navigate(.page($0))
            }
        }
    }
}

@MainActor struct HistoryPage: View {
    let library: Library
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void

    var body: some View {
        PageScrollScaffold(library: library, needsServer: true, failure: nil, onRetry: nil, connect: connect) {
            if library.history.isEmpty {
                EmptyState(title: "No listening history", text: "Songs you play in Teacup will appear here.",
                           icon: "clock.arrow.circlepath")
            }
            TrackListView(library: library, items: library.history, motionVisible: motionVisible,
                          onAddToPlaylist: onAddToPlaylist)
        }
    }
}

@MainActor struct LocalFilesPage: View {
    let library: Library
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void

    var body: some View {
        PageScrollScaffold(library: library, needsServer: false, failure: nil, onRetry: nil, connect: connect) {
            if library.files.isEmpty {
                EmptyState(title: "Your local library is empty",
                           text: "Add audio files from this Mac to start listening.", icon: "folder")
            } else {
                TrackListView(library: library, items: library.files, motionVisible: motionVisible,
                              onAddToPlaylist: onAddToPlaylist)
            }
        }
    }
}

@MainActor struct SettingsPage: View {
    @Bindable var library: Library
    let connect: () -> Void
    @State private var failure: String?

    var body: some View {
        PageScrollScaffold(library: library, needsServer: false, failure: failure, onRetry: nil, connect: connect) {
            VStack(alignment: .leading, spacing: 34) {
                section("Server") { serverSection }
                section("Playback") {
                    setting("Between Songs", detail: "Applies to this Mac and AirPlay; Crossfade plays as Gapless over AirPlay.") {
                        Picker("Between Songs", selection: $library.macTransition) {
                            ForEach(Library.MacTransition.allCases) { mode in Text(mode.rawValue).tag(mode) }
                        }
                        .fixedSize()
                    }
                    if library.macTransition == .crossfade {
                        setting("Crossfade", detail: "\(Int(library.crossfadeSeconds)) seconds") {
                            Slider(value: $library.crossfadeSeconds, in: 1...10, step: 1) { Text("Crossfade Seconds") }
                                .frame(width: 180)
                        }
                    }
                    setting("ReplayGain", detail: "Evens out loudness using your tracks’ tags, on this Mac and AirPlay.") {
                        Toggle("ReplayGain", isOn: $library.replayGainEnabled)
                    }
                }
                section("Equalizer") { EqualizerPanel(library: library) }
                section("Listening History") {
                    setting("Report Plays to the Music Server",
                            detail: "Updates play counts, and Last.fm or ListenBrainz if your server forwards to them.") {
                        Toggle("Report Plays to the Music Server", isOn: $library.reportsPlays)
                    }
                }
            }
            .frame(maxWidth: 620, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title)
            content()
        }
    }

    /// A named setting with one line of explanation and its control on the trailing edge.
    private func setting(_ title: String, detail: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(mutedText).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            control()
                .labelsHidden()
                .toggleStyle(.switch).controlSize(.small)
                .accessibilityHint(detail)
        }
    }

    private var serverSection: some View {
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
}
