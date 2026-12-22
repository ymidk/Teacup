import SwiftUI

@MainActor struct AlbumDetailPage: View {
    let library: Library
    let album: Album
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void

    struct AlbumContent {
        var songs: [Track]
        var coverID: String?
        var detailArtist: Artist?
        var detailArtists: [Artist]
    }

    @State private var phase: LoadPhase<AlbumContent>
    @State private var refreshNonce = 0

    init(
        library: Library,
        album: Album,
        motionVisible: Bool,
        connect: @escaping () -> Void,
        onAddToPlaylist: @escaping (Track) -> Void
    ) {
        self.library = library
        self.album = album
        self.motionVisible = motionVisible
        self.connect = connect
        self.onAddToPlaylist = onAddToPlaylist
        if let server = library.server, let detail = AlbumDetailCache.shared.cachedDetail(on: server, id: album.id) {
            _phase = State(initialValue: .loaded(Self.makeContent(from: detail, album: album)))
        } else {
            _phase = State(initialValue: .loading(cached: nil))
        }
    }

    private static func makeContent(from detail: Reply.AlbumDetail?, album: Album) -> AlbumContent {
        let tracks = detail?.song ?? []
        let coverID = detail?.record?.coverArt ?? tracks.first?.coverArt
        var seen = Set<String>()
        let detailArtists = (detail?.record?.artists ?? []).filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
        var detailArtist: Artist?
        if let id = detail?.record?.artistId ?? album.artistId,
           let name = detail?.record?.artist ?? album.artist, !id.isEmpty {
            detailArtist = Artist(id: id, name: name, coverArt: nil, albumCount: nil, musicBrainzId: nil)
        }
        return AlbumContent(songs: tracks, coverID: coverID, detailArtist: detailArtist, detailArtists: detailArtists)
    }

    private var backdropCoverID: String? { album.coverArt ?? phase.value?.coverID }

    var body: some View {
        let content = phase.value
        let songs = content?.songs ?? []
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            DetailHeaderView(title: album.name) {
                albumCredits(content)
                let facts = [album.year.map { String($0) },
                             songs.isEmpty ? nil : "\(songs.count) \(songs.count == 1 ? "song" : "songs")"].compactMap { $0 }
                if !facts.isEmpty {
                    Text(facts.joined(separator: " · ")).font(.callout).foregroundStyle(mutedText)
                }
                CollectionActionsView(playLabel: "Play Album", shuffleLabel: "Shuffle", menuLabel: "Album Actions",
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
            if phase.isInitialLoading && songs.isEmpty {
                DelayedProgressView("Loading tracks…")
            } else if songs.isEmpty && phase.failureMessage == nil && !phase.isBusy {
                EmptyState(title: "No tracks in this album", icon: "music.note")
            }
            TrackListView(library: library, items: songs, motionVisible: motionVisible,
                          numbered: true, isAlbumPage: true, onAddToPlaylist: onAddToPlaylist)
        }
        .background(alignment: .top) {
            DetailBackdropView(server: library.server, coverID: backdropCoverID, loadHiRes: phase.hasLoaded)
        }
        .task(id: refreshNonce) {
            guard let server = library.server else { return }
            if phase.hasLoaded && refreshNonce == 0 { return }
            phase = .loading(cached: phase.value)
            do {
                let detail = try await AlbumDetailCache.shared.detail(on: server, id: album.id)
                try Task.checkCancellation()
                phase = .loaded(Self.makeContent(from: detail, album: album))
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
            }
        }
    }

    private func albumCredits(_ content: AlbumContent?) -> some View {
        let artists = (content?.detailArtists.isEmpty == false) ? content?.detailArtists : album.artists
        let display = content?.detailArtist?.name ?? album.artist
        let id = content?.detailArtist?.id ?? album.artistId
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
}

@MainActor struct ArtistDetailPage: View {
    let library: Library
    let reference: Artist
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void

    private enum ArtistAction { case play, shuffle, queue, radio }

    struct ArtistContent {
        var artist: Artist
        var albums: [Album]
        var topSongs: [Track]
        var featuredAlbums: [Album] = []
        var mostPlayedSongs: [Track] = []
        var similarArtists: [Artist] = []
        var similarFromGenres = false
        var releaseCatalog: ReleaseCatalog.Result?
    }

    private struct SecondaryLoadKey: Equatable {
        let primaryLoaded: Bool
        let albumIDs: [String]
        let refreshNonce: Int
    }

    @State private var phase: LoadPhase<ArtistContent>
    @State private var secondaryPhase: ArtistSecondaryPhase
    @State private var artistAction: ArtistAction?
    @State private var refreshNonce = 0

    init(
        library: Library,
        artist: Artist,
        motionVisible: Bool,
        connect: @escaping () -> Void,
        onAddToPlaylist: @escaping (Track) -> Void
    ) {
        self.library = library
        self.reference = artist
        self.motionVisible = motionVisible
        self.connect = connect
        self.onAddToPlaylist = onAddToPlaylist
        if library.server != nil, let cached = library.cachedArtistPage(for: artist) {
            let content = ArtistContent(
                artist: cached.artist,
                albums: cached.albums,
                topSongs: cached.topSongs,
                featuredAlbums: cached.featuredAlbums,
                mostPlayedSongs: cached.mostPlayedSongs,
                similarArtists: cached.similarArtists,
                similarFromGenres: cached.similarFromGenres,
                releaseCatalog: cached.releaseCatalog
            )
            _phase = State(initialValue: .loaded(content))
            _secondaryPhase = State(initialValue: cached.secondaryLoaded ? .loaded : .pending)
        } else {
            _phase = State(initialValue: .loading(cached: nil))
            _secondaryPhase = State(initialValue: .pending)
        }
    }

    private var backdropCoverID: String? { reference.coverArt ?? phase.value?.artist.coverArt }

    private var secondaryKey: SecondaryLoadKey? {
        guard let content = phase.value, phase.hasLoaded else { return nil }
        return SecondaryLoadKey(primaryLoaded: true, albumIDs: content.albums.map(\.id), refreshNonce: refreshNonce)
    }

    var body: some View {
        let content = phase.value
        let artist = content?.artist ?? reference
        let albums = content?.albums ?? []
        let actionsDisabled = albums.isEmpty || artistAction != nil || !library.canRequestPlayback

        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: {
                secondaryPhase = .pending
                refreshNonce += 1
            },
            connect: connect
        ) {
            DetailHeaderView(title: artist.name, spacing: 10, shadow: true) {
                if let count = artist.albumCount {
                    Text("\(count) \(count == 1 ? "album" : "albums")").font(.callout).foregroundStyle(mutedText)
                }
                HStack(spacing: 10) {
                    CollectionActionsView(playLabel: "Play Artist", shuffleLabel: "Shuffle Artist", menuLabel: "Artist Actions",
                                          playDisabled: actionsDisabled, menuDisabled: actionsDisabled, large: false,
                                          onPlay: { artistAction = .play }, onShuffle: { artistAction = .shuffle }) {
                        Button("Start Artist Radio") { artistAction = .radio }
                    }
                    if artistAction != nil {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading artist catalog")
                    }
                }
            }
            if let content {
                artistSongSection("Top Songs", songs: content.topSongs)
                artistDiscography(artist: content.artist, content: content)
                artistNewReleases(artist: content.artist, content: content)
                artistSongSection("Most Played", songs: content.mostPlayedSongs)
                artistSimilarSection(content: content)
            } else if phase.isInitialLoading {
                DelayedProgressView("Loading…")
            }
        }
        .background(alignment: .top) {
            DetailBackdropView(server: library.server, coverID: backdropCoverID, loadHiRes: phase.hasLoaded)
        }
        .task(id: refreshNonce) {
            await loadPrimary(forceRefresh: refreshNonce > 0)
        }
        .task(id: secondaryKey) {
            guard secondaryKey != nil, !secondaryPhase.isLoaded else { return }
            await loadSecondarySections()
        }
        .task(id: artistAction) {
            if let artistAction { await performArtistAction(artistAction) }
        }
        .task(id: content?.similarArtists.compactMap(\.coverArt) ?? []) {
            guard let server = library.server, let similar = phase.value?.similarArtists else { return }
            let covers = Set(similar.compactMap(\.coverArt))
            await withTaskGroup(of: Void.self) { group in
                for cover in covers {
                    group.addTask { _ = await server.coverData(cover, size: 180) }
                }
            }
        }
    }

    @ViewBuilder private func artistSongSection(_ title: String, songs: [Track]) -> some View {
        if !songs.isEmpty {
            SectionHeader(title)
            TrackListView(library: library, items: songs, motionVisible: motionVisible,
                          numbered: true, showsArtwork: true, onAddToPlaylist: onAddToPlaylist)
        }
    }

    @ViewBuilder private func artistDiscography(artist: Artist, content: ArtistContent) -> some View {
        let sections = Dictionary(grouping: content.albums + content.featuredAlbums) {
            $0.section(for: artist, directory: library.artistDirectory)
        }
        ForEach(Album.ArtistSection.allCases) { section in
            if let entries = sections[section], !entries.isEmpty {
                SectionHeader(section.rawValue) {
                    if section == .album {
                        Button("Queue Songs") { artistAction = .queue }.disabled(artistAction != nil)
                    }
                }
                AlbumGridView(library: library, items: entries.sorted {
                    $0.releaseDate == $1.releaseDate
                        ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                        : $0.releaseDate > $1.releaseDate
                })
            }
        }
        if content.albums.isEmpty && content.featuredAlbums.isEmpty && !phase.isBusy && secondaryPhase.isLoaded && phase.failureMessage == nil {
            EmptyState(title: "No releases in your library", icon: "square.stack")
        }
    }

    @ViewBuilder private func artistNewReleases(artist: Artist, content: ArtistContent) -> some View {
        let saved = HomeRelease.saved(for: artist, in: library.homeReleases)
        let owned = content.albums.filter { $0.section(for: artist, directory: library.artistDirectory) == .album }
        let catalog: [ArtistRelease] = if case .releases(let items) = content.releaseCatalog { items } else { saved.compactMap(\.catalog) }
        let visible = HomeRelease.refreshed(catalog, saved: saved, albums: owned,
                                            additionalLibraryAlbums: content.featuredAlbums)
        if !visible.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("New Releases").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if secondaryPhase.isLoading {
                        ProgressView().controlSize(.small).accessibilityLabel("Refreshing new releases")
                    }
                }
                ReleaseGridView(library: library, items: visible)
            }
        }
    }

    @ViewBuilder private func artistSimilarSection(content: ArtistContent) -> some View {
        if !content.similarArtists.isEmpty {
            SectionHeader("Similar Artists")
            if content.similarFromGenres {
                Text("Based on shared genres").font(.caption).foregroundStyle(mutedText)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 16, alignment: .top)], spacing: 14) {
                ForEach(content.similarArtists) { artist in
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

    private func loadPrimary(forceRefresh: Bool) async {
        guard let server = library.server else { return }
        if !forceRefresh && phase.hasLoaded { return }
        let serverKey = server.historyKey
        let existing = phase.value
        phase = .loading(cached: existing)
        do {
            let initial = try await library.loadArtistInitial(for: reference)
            try Task.checkCancellation()
            var next = existing ?? ArtistContent(artist: initial.artist, albums: initial.albums, topSongs: initial.topSongs)
            next.artist = initial.artist
            next.albums = initial.albums
            next.topSongs = initial.topSongs
            if forceRefresh {
                next.featuredAlbums = []
                next.mostPlayedSongs = []
                next.similarArtists = []
                next.similarFromGenres = false
                next.releaseCatalog = nil
                secondaryPhase = .pending
            }
            phase = .loaded(next)
            persistSnapshot(next, serverKey: serverKey, secondaryLoaded: secondaryPhase.isLoaded)
        } catch {
            if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: existing) }
        }
    }

    private func loadSecondarySections() async {
        guard let server = library.server, var content = phase.value else { return }
        let serverKey = server.historyKey
        let directory = library.artistDirectory
        let resolvedArtist = content.artist
        let currentAlbums = content.albums
        let owned = currentAlbums.filter { $0.section(for: resolvedArtist, directory: directory) != .featured }

        secondaryPhase = .loading

        async let featuredTask = server.featuredAlbums(for: resolvedArtist, beside: currentAlbums, directory: directory)
        async let catalogTask = (try? await server.catalogTracks(from: owned)) ?? []
        async let artistInfoTask: Reply.ArtistInfo? = {
            guard !ArtistDirectory.isSyntheticID(resolvedArtist.id) else { return nil }
            return try? await server.request("getArtistInfo2",
                                             ["id": resolvedArtist.id, "count": "12", "includeNotPresent": "false"],
                                             timeout: 5).artistInfo2
        }()

        let artistInfo = await artistInfoTask
        guard !Task.isCancelled else { secondaryPhase = .pending; return }

        let knownID = resolvedArtist.musicBrainzId ?? reference.musicBrainzId
        let mbid = knownID.flatMap(UUID.init(uuidString:)) == nil ? artistInfo?.musicBrainzId : knownID
        async let releasesTask = try? await ReleaseCatalog.shared.recentReleases(artist: resolvedArtist.name, id: mbid)

        var seen: Set<String> = [resolvedArtist.id]
        let related = (artistInfo?.similarArtist ?? []).filter { !$0.id.isEmpty && $0.id != "-1" && seen.insert($0.id).inserted }

        let catalog = await catalogTask
        let featured = await featuredTask
        guard !Task.isCancelled else { secondaryPhase = .pending; return }

        content.mostPlayedSongs = Array(catalog.filter { ($0.playCount ?? 0) > 0 }.sorted {
            ($0.playCount ?? 0) == ($1.playCount ?? 0)
                ? $0.title.localizedStandardCompare($1.title) == .orderedAscending
                : ($0.playCount ?? 0) > ($1.playCount ?? 0)
        }.prefix(5))
        content.featuredAlbums = featured

        if !related.isEmpty {
            content.similarArtists = related
            content.similarFromGenres = false
            phase = .loaded(content)
            content.similarArtists = await fillMissingArtistCovers(related, server: server)
        } else if let genreMatches = await loadSimilarArtistsFromGenres(artist: resolvedArtist, owned: owned, catalog: catalog, server: server) {
            content.similarFromGenres = true
            content.similarArtists = genreMatches
            phase = .loaded(content)
            content.similarArtists = await fillMissingArtistCovers(genreMatches, server: server)
        }

        if let result = await releasesTask, !Task.isCancelled {
            content.releaseCatalog = result
        }
        guard !Task.isCancelled else { secondaryPhase = .pending; return }
        phase = .loaded(content)
        secondaryPhase = .loaded
        persistSnapshot(content, serverKey: serverKey, secondaryLoaded: true)
    }

    private func loadSimilarArtistsFromGenres(artist: Artist, owned: [Album], catalog: [Track], server: Server) async -> [Artist]? {
        var genres = owned.compactMap(\.genre).filter { !$0.isEmpty }
        if genres.isEmpty {
            genres = catalog.compactMap(\.genre).filter { !$0.isEmpty }
        }
        let counts = Dictionary(grouping: genres, by: { $0 }).mapValues(\.count)
        guard !Task.isCancelled, let genre = counts.max(by: { $0.value < $1.value })?.key else { return nil }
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
        guard !Task.isCancelled, !references.isEmpty else { return nil }
        return references
    }

    private func fillMissingArtistCovers(_ artists: [Artist], server: Server) async -> [Artist] {
        var updated = artists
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
                guard !Task.isCancelled, let artist,
                      let index = updated.firstIndex(where: { $0.id == artist.id }) else { continue }
                updated[index] = artist
                if var current = phase.value {
                    current.similarArtists = updated
                    phase = .loaded(current)
                }
            }
        }
        return updated
    }

    private func persistSnapshot(_ content: ArtistContent, serverKey: String, secondaryLoaded: Bool) {
        let snapshot = Library.ArtistPageSnapshot(
            artist: content.artist,
            albums: content.albums,
            topSongs: content.topSongs,
            featuredAlbums: content.featuredAlbums,
            mostPlayedSongs: content.mostPlayedSongs,
            similarArtists: content.similarArtists,
            similarFromGenres: content.similarFromGenres,
            releaseCatalog: content.releaseCatalog,
            secondaryLoaded: secondaryLoaded,
            loadedAt: library.appClock.now
        )
        library.storeArtistPageSnapshot(snapshot, for: reference.id, serverKey: serverKey)
    }

    private func performArtistAction(_ action: ArtistAction) async {
        defer { artistAction = nil }
        guard let server = library.server, let albums = phase.value?.albums else { return }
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
}

@MainActor struct PlaylistDetailPage: View {
    let library: Library
    let playlist: MusicPlaylist
    let motionVisible: Bool
    let connect: () -> Void
    let onAddToPlaylist: (Track) -> Void

    @State private var phase: LoadPhase<[Track]> = .loading(cached: nil)
    @State private var refreshNonce = 0

    var body: some View {
        let songs = phase.value ?? []
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            Text(playlist.name).font(.system(size: 34, weight: .bold, design: .rounded)).accessibilityAddTraits(.isHeader)
            CollectionActionsView(playLabel: "Play Playlist", shuffleLabel: "Shuffle", menuLabel: "Playlist Actions",
                                  playDisabled: !library.canRequestPlayback, disabled: songs.isEmpty,
                                  onPlay: { library.play(songs) }, onShuffle: { library.shuffle(songs) }) {
                Button("Queue Songs") { library.enqueue(songs) }
            }
            if phase.isInitialLoading {
                DelayedProgressView("Loading…")
            } else if songs.isEmpty && phase.failureMessage == nil {
                EmptyState(title: "This playlist is empty", icon: "music.note.list")
            }
            TrackListView(library: library, items: songs, motionVisible: motionVisible,
                          numbered: true, showsArtist: true, onAddToPlaylist: onAddToPlaylist)
        }
        .task(id: [library.playlistRevision, refreshNonce]) {
            guard let server = library.server else { return }
            phase = .loading(cached: phase.value)
            do {
                let loaded = try await server.request("getPlaylist", ["id": playlist.id]).playlist?.entry ?? []
                try Task.checkCancellation()
                phase = .loaded(loaded)
            } catch {
                if !Task.isCancelled { phase = .failed(error.localizedDescription, cached: phase.value) }
            }
        }
    }
}
