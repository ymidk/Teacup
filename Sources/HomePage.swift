import SwiftUI

@MainActor struct HomePage: View {
    @Environment(\.appearsActive) private var windowActive
    let library: Library
    let active: Bool
    let motionVisible: Bool
    let connect: () -> Void
    let addFiles: () -> Void
    let buildPlaylist: () -> Void
    let onAddToPlaylist: (Track) -> Void

    struct HomeData {
        var recentAlbums: [Album]
        var newestAlbums: [Album]
        var playlists: [MusicPlaylist]
        var playlistFailed: Bool
        var loadedHistorySignature: [String]
        var loadedPlaylistRevision: Int
    }

    @State private var phase: LoadPhase<HomeData>
    @State private var playlistRetry = 0
    @State private var refreshNonce = 0

    init(
        library: Library,
        active: Bool,
        motionVisible: Bool,
        connect: @escaping () -> Void,
        addFiles: @escaping () -> Void,
        buildPlaylist: @escaping () -> Void,
        onAddToPlaylist: @escaping (Track) -> Void
    ) {
        self.library = library
        self.active = active
        self.motionVisible = motionVisible
        self.connect = connect
        self.addFiles = addFiles
        self.buildPlaylist = buildPlaylist
        self.onAddToPlaylist = onAddToPlaylist
        if library.server != nil, let cached = library.cachedHome {
            let data = HomeData(
                recentAlbums: cached.recentAlbums,
                newestAlbums: cached.newestAlbums,
                playlists: cached.playlists,
                playlistFailed: cached.playlistsFailed,
                loadedHistorySignature: cached.historySignature,
                loadedPlaylistRevision: cached.playlistRevision
            )
            _phase = State(initialValue: .loaded(data))
        } else {
            _phase = State(initialValue: .loading(cached: nil))
        }
    }

    var body: some View {
        PageScrollScaffold(
            library: library,
            needsServer: false,
            failure: phase.failureMessage,
            onRetry: { refreshNonce += 1 },
            connect: connect
        ) {
            if library.server == nil {
                if library.restoring {
                    ServerConnectionButton(library: library, connect: connect)
                } else {
                    DisconnectedLibraryCard(library: library, connect: connect, addFiles: addFiles)
                }
            } else if let data = phase.value {
                if data.newestAlbums.isEmpty && data.recentAlbums.isEmpty && phase.failureMessage == nil {
                    EmptyState(title: "No albums yet", icon: "square.stack")
                    Button("Browse Albums") { library.navigate(.page(.albums)) }.buttonStyle(SubtleButton(framed: true))
                }
                if !data.recentAlbums.isEmpty {
                    SectionHeader("Recently Played") {
                        SeeAllButton(library: library, destination: .page(.history))
                        let remoteSeeds = library.history.prefix(6).filter { $0.isRemote }
                        if !remoteSeeds.isEmpty {
                            Button {
                                if let seed = remoteSeeds.randomElement() { library.startRadio(seed) }
                            } label: { Label("Discovery Mix", systemImage: "sparkles").font(.callout) }
                            .buttonStyle(SubtleButton(framed: true))
                            .disabled(!library.canRequestPlayback)
                        }
                    }
                    AlbumGridView(library: library, items: data.recentAlbums)
                }
                if !data.newestAlbums.isEmpty {
                    SectionHeader("Recently Added") { SeeAllButton(library: library, destination: .page(.albums)) }
                    AlbumGridView(library: library, items: data.newestAlbums)
                }
                NewReleasesSection(library: library, preview: true)
                SectionHeader("Playlists") {
                    SeeAllButton(library: library, destination: .page(.playlists))
                    Button(action: buildPlaylist) { Label("Build Playlist…", systemImage: "plus").font(.callout) }
                        .buttonStyle(SubtleButton(framed: true))
                }
                if data.playlistFailed {
                    Button("Retry Playlists") { playlistRetry += 1 }.buttonStyle(SubtleButton())
                }
                CollectionLinksView(items: Array(data.playlists.prefix(6)), title: \.name) {
                    library.navigate(.playlist($0))
                }
            } else {
                DelayedProgressView("Loading library…")
            }

            if !library.files.isEmpty && (library.server == nil && !library.restoring || phase.value != nil) {
                SectionHeader("Local Files") { SeeAllButton(library: library, destination: .page(.files)) }
                TrackListView(library: library, items: Array(library.files.prefix(5)),
                              motionVisible: motionVisible, onAddToPlaylist: onAddToPlaylist)
            }
        }
        .task(id: refreshNonce) {
            guard library.server != nil else { return }
            if phase.hasLoaded && refreshNonce == 0 { return }
            await loadInitial()
        }
        .task(id: phase.value != nil ? Array(library.history.prefix(48).map(\.id)) : []) {
            guard var data = phase.value, let server = library.server else { return }
            let signature = Array(library.history.prefix(48).map(\.id))
            guard signature != data.loadedHistorySignature else { return }
            let loaded = await server.recentlyPlayedAlbums(from: library.history)
            guard !Task.isCancelled else { return }
            data.recentAlbums = loaded
            data.loadedHistorySignature = signature
            phase = phase.failureMessage.map { .failed($0, cached: data) } ?? .loaded(data)
            library.updateCachedHome(recentAlbums: loaded, historySignature: signature)
        }
        .task(id: phase.value != nil ? [library.playlistRevision, playlistRetry] : []) {
            guard var data = phase.value, let server = library.server else { return }
            if library.playlistRevision == data.loadedPlaylistRevision && playlistRetry == 0 && !data.playlistFailed {
                return
            }
            data.playlistFailed = false
            phase = phase.failureMessage.map { .failed($0, cached: data) } ?? .loaded(data)
            do {
                let available = try await server.request("getPlaylists").playlists?.playlist ?? []
                guard !Task.isCancelled else { return }
                data.playlists = available
                data.loadedPlaylistRevision = library.playlistRevision
                data.playlistFailed = false
                phase = phase.failureMessage.map { .failed($0, cached: data) } ?? .loaded(data)
                library.cachePlaylists(available)
                library.updateCachedHome(playlists: available, playlistsFailed: false, playlistRevision: library.playlistRevision)
            } catch {
                guard !Task.isCancelled else { return }
                data.playlistFailed = true
                phase = phase.failureMessage.map { .failed($0, cached: data) } ?? .loaded(data)
                library.updateCachedHome(playlistsFailed: true)
            }
        }
        .task(id: phase.value != nil && active ? windowActive : nil) {
            guard phase.value != nil, active, library.server != nil else { return }
            repeat {
                do { try await library.appClock.sleep(for: .seconds(60)) }
                catch { return }
                guard !Task.isCancelled, windowActive else { return }
                await refreshRecentlyAdded()
            } while !Task.isCancelled
        }
    }

    private func loadInitial() async {
        guard library.server != nil else { return }
        let existing = phase.value
        phase = .loading(cached: existing)
        let historySignature = Array(library.history.prefix(48).map(\.id))
        let playlistRev = library.playlistRevision
        let snapshot = await library.loadHomeInitial()
        guard !Task.isCancelled else { return }
        let newest = !snapshot.newestAlbums.isEmpty || (existing?.newestAlbums.isEmpty ?? true)
            ? snapshot.newestAlbums
            : (existing?.newestAlbums ?? [])
        let data = HomeData(
            recentAlbums: snapshot.recentAlbums,
            newestAlbums: newest,
            playlists: snapshot.playlists,
            playlistFailed: snapshot.playlistsFailed,
            loadedHistorySignature: historySignature,
            loadedPlaylistRevision: playlistRev
        )
        if newest.isEmpty, let error = snapshot.newestError {
            phase = .failed(error, cached: data)
        } else {
            phase = .loaded(data)
        }
    }

    private func refreshRecentlyAdded() async {
        guard let server = library.server, !phase.isBusy, var data = phase.value else { return }
        do {
            let reply = try await server.request("getAlbumList2", ["type": "newest", "size": "9"], timeout: 5)
            try Task.checkCancellation()
            let latest = reply.albumList2?.album ?? []
            if latest != data.newestAlbums {
                data.newestAlbums = latest
                library.updateCachedHome(newestAlbums: latest)
            }
            phase = .loaded(data)
        } catch {
            if !Task.isCancelled, data.newestAlbums.isEmpty {
                phase = .failed(error.localizedDescription, cached: data)
            }
        }
    }
}

@MainActor struct NewReleasesPage: View {
    let library: Library
    let connect: () -> Void

    var body: some View {
        PageScrollScaffold(
            library: library,
            needsServer: true,
            failure: nil,
            onRetry: nil,
            connect: connect
        ) {
            NewReleasesSection(library: library, preview: false)
        }
    }
}
