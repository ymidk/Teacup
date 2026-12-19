import SwiftUI

/// Thin route dispatcher delegating each route to its dedicated view with scoped state.
@MainActor struct LibraryPage: View {
    let library: Library
    let route: Library.Route
    let active: Bool
    let motionVisible: Bool
    let connect: () -> Void
    let addFiles: () -> Void
    let buildPlaylist: () -> Void
    @State private var playlistTargetTrack: Track?

    var body: some View {
        routeView
            .background(canvas)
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

    @ViewBuilder private var routeView: some View {
        switch route {
        case .page(.home):
            HomePage(library: library, active: active, motionVisible: motionVisible,
                     connect: connect, addFiles: addFiles, buildPlaylist: buildPlaylist,
                     onAddToPlaylist: { playlistTargetTrack = $0 })
        case .newReleases:
            NewReleasesPage(library: library, connect: connect)
        case .page(.search):
            SearchPage(library: library, active: active, motionVisible: motionVisible,
                       connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        case .page(.artists):
            ArtistsCatalogPage(library: library, active: active, connect: connect)
        case .page(.albums):
            AlbumsCatalogPage(library: library, active: active, connect: connect)
        case .page(.songs):
            SongsCatalogPage(library: library, active: active, motionVisible: motionVisible,
                             connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        case .page(.decades):
            DecadesPage(library: library, connect: connect)
        case .decade(let year):
            DecadeDetailPage(library: library, year: year, connect: connect)
        case .page(.browse):
            BrowseHubPage(library: library, connect: connect)
        case .page(.folders):
            FoldersPage(library: library, connect: connect)
        case .directory(let id, _):
            DirectoryPage(library: library, directoryID: id, motionVisible: motionVisible,
                          connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        case .page(.genres):
            GenresPage(library: library, connect: connect)
        case .genre(let genre):
            GenreDetailPage(library: library, genre: genre, motionVisible: motionVisible,
                            connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        case .page(.playlists):
            PlaylistsPage(library: library, connect: connect, buildPlaylist: buildPlaylist)
        case .playlist(let playlist):
            PlaylistDetailPage(library: library, playlist: playlist, motionVisible: motionVisible,
                               connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        case .page(.favorites):
            FavoritesPage(library: library, motionVisible: motionVisible,
                          connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        case .page(.history):
            HistoryPage(library: library, motionVisible: motionVisible,
                        connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        case .page(.files):
            LocalFilesPage(library: library, motionVisible: motionVisible,
                           connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        case .page(.settings):
            SettingsPage(library: library, connect: connect)
        case .album(let album):
            AlbumDetailPage(library: library, album: album, motionVisible: motionVisible,
                            connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        case .artist(let artist):
            ArtistDetailPage(library: library, artist: artist, motionVisible: motionVisible,
                             connect: connect, onAddToPlaylist: { playlistTargetTrack = $0 })
        }
    }
}
