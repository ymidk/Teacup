import AppKit
import SwiftUI

/// Shared page chrome and reusable library presentation helpers used across route-specific pages.
@MainActor enum LibraryCollectionActions {
    static func dispatch(_ rawSongs: [Track]?, to library: Library, shuffle: Bool, queueOnly: Bool) {
        guard let songs = rawSongs?.filter({ $0.isVideo != true }), !songs.isEmpty else { return }
        if queueOnly { library.enqueue(songs) }
        else if shuffle { library.shuffle(songs) }
        else { library.play(songs) }
    }

    static func playAlbum(_ album: Album, in library: Library, shuffle: Bool, queueOnly: Bool = false) async {
        guard let server = library.server else { return }
        let songs = try? await AlbumDetailCache.shared.detail(on: server, id: album.id)?.song
        dispatch(songs, to: library, shuffle: shuffle, queueOnly: queueOnly)
    }

    static func playPlaylist(_ playlist: MusicPlaylist, in library: Library, shuffle: Bool, queueOnly: Bool = false) async {
        guard let server = library.server else { return }
        let songs = try? await server.request("getPlaylist", ["id": playlist.id]).playlist?.entry
        dispatch(songs, to: library, shuffle: shuffle, queueOnly: queueOnly)
    }
}

@MainActor struct PageScrollScaffold<Content: View>: View {
    let library: Library
    let needsServer: Bool
    let failure: String?
    let onRetry: (() -> Void)?
    let connect: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                if let failure {
                    FailureBanner(message: failure, tinted: true, retry: onRetry)
                }
                if needsServer && library.server == nil {
                    if library.restoring {
                        ServerConnectionButton(library: library, connect: connect)
                    } else {
                        EmptyState(title: "Connect your library",
                                   text: "Browse your music from a Navidrome or Subsonic server.", icon: "externaldrive")
                        ServerConnectionButton(library: library, connect: connect)
                    }
                } else {
                    content()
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
}

@MainActor struct DetailBackdropView: View {
    let server: Server?
    let coverID: String?
    let loadHiRes: Bool
    @State private var detailArtwork: NSImage?

    private var resolvedArtwork: NSImage? {
        if let detailArtwork { return detailArtwork }
        guard let server, let coverID else { return nil }
        return server.cachedArtwork(coverID, size: 1000) ?? server.cachedArtwork(coverID, size: 360)
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            ZStack(alignment: .topTrailing) {
                LinearGradient(colors: [canvas, chrome], startPoint: .leading, endPoint: .trailing)
                if let artwork = resolvedArtwork {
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
        .task(id: coverID) {
            guard let server, let cover = coverID else { return }
            if let hiRes = server.cachedArtwork(cover, size: 1000) {
                detailArtwork = hiRes
                return
            }
            if let preview = await server.artwork(cover, size: 360), !Task.isCancelled {
                detailArtwork = preview
            }
        }
        .task(id: loadHiRes ? coverID : nil) {
            guard loadHiRes, let server, let cover = coverID,
                  let artwork = await server.artwork(cover, size: 1000), !Task.isCancelled else { return }
            detailArtwork = artwork
        }
    }
}

@MainActor struct DetailHeaderView<Body: View>: View {
    let title: String
    var spacing: CGFloat = 9
    var shadow = false
    @ViewBuilder let content: () -> Body

    var body: some View {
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
}

@MainActor struct CollectionActionsView<MenuContent: View>: View {
    let playLabel: String
    let shuffleLabel: String
    let menuLabel: String
    let playDisabled: Bool
    var menuDisabled = false
    var disabled = false
    var large = true
    let onPlay: () -> Void
    let onShuffle: () -> Void
    @ViewBuilder let menu: () -> MenuContent

    var body: some View {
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
}

@MainActor struct ServerConnectionButton: View {
    let library: Library
    let connect: () -> Void

    var body: some View {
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
}

@MainActor struct DisconnectedLibraryCard: View {
    let library: Library
    let connect: () -> Void
    let addFiles: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 21) {
            TeacupMark()
                .fill(selection)
                .frame(width: 92, height: 92)
                .frame(width: 164, height: 164)
                .background(LinearGradient(colors: [chrome, surface], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: Radius.control))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 9) {
                Text("Your music library")
                    .foregroundStyle(textColor)
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                Text("Play from your server or add audio files from this Mac.")
                    .font(.callout).foregroundStyle(mutedText).lineLimit(3)
                HStack(spacing: 8) {
                    ServerConnectionButton(library: library, connect: connect)
                    Button("Add Files", action: addFiles).buttonStyle(SubtleButton(framed: true))
                }
                .padding(.top, 5)
            }
            Spacer(minLength: 0)
        }
        .padding(19)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Radius.card).fill(.regularMaterial)
                .overlay { RoundedRectangle(cornerRadius: Radius.card).fill(canvas.opacity(0.28)) }
        }
    }
}

@MainActor struct SeeAllButton: View {
    let library: Library
    let destination: Library.Route

    var body: some View {
        Button("See All") { library.navigate(destination) }
            .buttonStyle(SubtleButton())
            .accessibilityLabel("See all \(destination.title)")
    }
}

@MainActor struct CollectionLinksView<Item: Identifiable>: View {
    let items: [Item]
    let title: KeyPath<Item, String>
    let open: (Item) -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 5) {
            ForEach(items) { item in
                ChevronRow(title: item[keyPath: title]) { open(item) }
            }
        }
    }
}

@MainActor struct CoverGridView<Item: Identifiable, Tile: View>: View {
    let items: [Item]
    @ViewBuilder let tile: (Item) -> Tile

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 19, alignment: .topLeading)],
                  alignment: .leading, spacing: 20) {
            ForEach(items, content: tile)
        }
    }
}

@MainActor struct AlbumContextMenu: View {
    let library: Library
    let album: Album

    var body: some View {
        Button("Play Album") { Task { await LibraryCollectionActions.playAlbum(album, in: library, shuffle: false) } }
            .disabled(!library.canRequestPlayback)
        Button("Shuffle Album") { Task { await LibraryCollectionActions.playAlbum(album, in: library, shuffle: true) } }
            .disabled(!library.canRequestPlayback)
        Button("Add to Queue") { Task { await LibraryCollectionActions.playAlbum(album, in: library, shuffle: false, queueOnly: true) } }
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
}

@MainActor struct PlaylistContextMenu: View {
    let library: Library
    let playlist: MusicPlaylist

    var body: some View {
        Button("Play Playlist") { Task { await LibraryCollectionActions.playPlaylist(playlist, in: library, shuffle: false) } }
            .disabled(!library.canRequestPlayback)
        Button("Shuffle Playlist") { Task { await LibraryCollectionActions.playPlaylist(playlist, in: library, shuffle: true) } }
            .disabled(!library.canRequestPlayback)
        Button("Add to Queue") { Task { await LibraryCollectionActions.playPlaylist(playlist, in: library, shuffle: false, queueOnly: true) } }
    }
}

@MainActor struct AlbumGridView: View {
    let library: Library
    let items: [Album]

    var body: some View {
        CoverGridView(items: items) { album in
            VStack(alignment: .leading, spacing: 6) {
                MediaCard(title: album.name, cover: album.coverArt, server: library.server,
                          canPlay: library.canRequestPlayback,
                          onOpen: { library.navigate(.album(album)) },
                          onPlay: { Task { await LibraryCollectionActions.playAlbum(album, in: library, shuffle: false) } })
                    .modifier(PrefetchAlbumOnHover(server: library.server, albumID: album.id))
                    .contextMenu { AlbumContextMenu(library: library, album: album) }
                ArtistCreditList(library: library, credits: album.creditedArtists(using: library.artistDirectory))
                    .font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@MainActor struct ReleaseGridView: View {
    let library: Library
    let items: [HomeRelease]

    var body: some View {
        CoverGridView(items: items) { item in
            VStack(alignment: .leading, spacing: 6) {
                if let album = item.album {
                    MediaCard(title: item.title, cover: album.coverArt, server: library.server, release: item,
                              canPlay: library.canRequestPlayback,
                              onOpen: { library.navigate(.album(album)) },
                              onPlay: { Task { await LibraryCollectionActions.playAlbum(album, in: library, shuffle: false) } })
                        .modifier(PrefetchAlbumOnHover(server: library.server, albumID: album.id))
                        .contextMenu { AlbumContextMenu(library: library, album: album) }
                    ArtistCreditList(library: library, credits: album.creditedArtists(using: library.artistDirectory))
                        .font(.caption)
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
}

@MainActor struct NewReleasesSection: View {
    let library: Library
    let preview: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if preview {
                    Text("New Releases").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                }
                Spacer()
                if preview && !library.homeReleases.isEmpty {
                    SeeAllButton(library: library, destination: .newReleases)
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
            ReleaseGridView(library: library,
                            items: preview ? Array(library.homeReleases.prefix(12)) : library.homeReleases)
            if library.homeReleasesIncomplete {
                Text("Some releases couldn’t load. Try refreshing.").font(.callout).foregroundStyle(mutedText)
            } else if library.homeReleases.isEmpty {
                Text(library.checkingHomeReleases ? "Checking artists in your library…" : "No new releases found in the past year.")
                    .font(.callout).foregroundStyle(mutedText)
            }
        }
    }
}

@MainActor struct TrackListView: View {
    let library: Library
    let items: [Track]
    let motionVisible: Bool
    var numbered = false
    var showsArtwork = false
    var showsArtist: Bool? = nil
    var isAlbumPage = false
    var isFavoritesPage = false
    var allTracks: [Track]? = nil
    var sectionOffset = 0
    let onAddToPlaylist: (Track) -> Void

    var body: some View {
        LazyVStack(spacing: 1) {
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
                    .modifier(SubtleRow(fill: current ? selection.opacity(0.12) : (index.isMultiple(of: 2) ? .white.opacity(0.035) : .clear), cornerRadius: Radius.card))
                    .onTapGesture {
                        if library.canRequestPlayback { play() }
                    }
                    .contextMenu {
                        Button("Play Next") { library.addNext(track) }
                        Button("Add to Queue") { library.enqueue([track]) }
                        if track.isLocal {
                            Divider()
                            Button("Remove from Library") { library.removeLocal(track) }
                        } else {
                            Button("Add to Playlist…") { onAddToPlaylist(track) }
                                .disabled(library.server == nil)
                            Button("Start Song Radio") { library.startRadio(track) }
                                .disabled(!library.canRequestPlayback)
                            let favorite = library.favoriteOverrides[track.id] ?? (track.starred != nil || isFavoritesPage)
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
}

@MainActor struct LoadMoreRow: View {
    let hasMore: Bool
    let isBusy: Bool
    let isLoadingMore: Bool
    let onLoadMore: () -> Void

    var body: some View {
        if hasMore {
            HStack(spacing: 10) {
                Button("Load More", action: onLoadMore)
                    .buttonStyle(SubtleButton(framed: true))
                    .disabled(isBusy || isLoadingMore)
                if isLoadingMore {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading more")
                }
            }
        }
    }
}
