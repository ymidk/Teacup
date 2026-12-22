import AppKit
import SwiftUI

/// One thing the command menu can open, play or do.
struct CommandItem: Identifiable, Sendable {
    enum ID: Hashable, Sendable {
        case action(CommandAction), favorite(String, Bool), songRadio(String)
        case page(Library.Page), newReleases, output(URL?)
        case playlist(String), artist(String), album(String), song(String)
    }

    enum Target: Sendable {
        case action(CommandAction), favorite(Track, Bool), songRadio(Track)
        case page(Library.Page), newReleases, output(DLNARenderer?)
        case playlist(MusicPlaylist), artist(Artist), album(Album), song(Track)
    }

    let target: Target
    let title: String
    var subtitle: String? = nil
    var symbol = "music.note"
    var cover: String? = nil
    var shortcut: String? = nil
    private let foldedTitle: String
    private let words: String

    init(_ target: Target, title: String, subtitle: String? = nil, symbol: String, cover: String? = nil,
         shortcut: String? = nil, keywords: String = "") {
        self.target = target
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.cover = cover
        self.shortcut = shortcut
        foldedTitle = ReleaseCatalog.normalizedTitle(title)
        words = " " + ReleaseCatalog.normalizedTitle([title, subtitle ?? "", keywords].joined(separator: " "))
    }

    init(_ playlist: MusicPlaylist) {
        self.init(.playlist(playlist), title: playlist.name, symbol: "music.note.list")
    }

    init(_ artist: Artist) {
        self.init(.artist(artist), title: artist.name, symbol: "person.2", cover: artist.coverArt)
    }

    init(_ album: Album) {
        self.init(.album(album), title: album.name, subtitle: album.artist, symbol: "square.stack", cover: album.coverArt)
    }

    init(_ song: Track) {
        self.init(.song(song), title: song.title,
                  subtitle: [song.artist, song.album].compactMap { $0 }.joined(separator: " · "),
                  symbol: "music.note", cover: song.coverArt)
    }

    var id: ID {
        switch target {
        case .action(let action): .action(action)
        case .favorite(let song, let favorite): .favorite(song.id, favorite)
        case .songRadio(let song): .songRadio(song.id)
        case .page(let page): .page(page)
        case .newReleases: .newReleases
        case .output(let device): .output(device?.id)
        case .playlist(let playlist): .playlist(playlist.id)
        case .artist(let artist): .artist(artist.id)
        case .album(let album): .album(album.id)
        case .song(let song): .song(song.id)
        }
    }

    var isServerBound: Bool {
        switch target {
        case .favorite, .songRadio, .newReleases, .playlist, .artist, .album: true
        case .song(let song): song.isRemote
        case .action, .page, .output: false
        }
    }

    var kind: String {
        switch target {
        case .action, .favorite, .songRadio: "Action"
        case .page, .newReleases: "Go to"
        case .output: "Audio Output"
        case .playlist: "Playlist"
        case .artist: "Artist"
        case .album: "Album"
        case .song: "Song"
        }
    }

    /// Breaks ties between equally good matches.
    private var precedence: Int {
        switch target {
        case .page, .newReleases: 0
        case .action, .favorite, .songRadio: 1
        case .output: 2
        case .playlist: 3
        case .artist: 4
        case .album: 5
        case .song: 6
        }
    }

    /// How well this matches a folded query, where lower is better, or nil when it does not match.
    private func score(_ query: String, tokens: [String]) -> Int? {
        if foldedTitle == query { return 0 }
        if foldedTitle.hasPrefix(query) { return 1 }
        if foldedTitle.contains(" " + query) { return 2 }
        if tokens.allSatisfy({ words.contains(" " + $0) }) { return 3 }
        return foldedTitle.contains(query) ? 4 : nil
    }

    static func ranked(_ items: [CommandItem], for query: String, keepingUnmatched: Bool = false) -> [CommandItem] {
        let folded = ReleaseCatalog.normalizedTitle(query)
        guard !folded.isEmpty else { return items }
        let tokens = folded.split(separator: " ").map(String.init)
        return items.enumerated().compactMap { offset, item -> (item: CommandItem, order: (Int, Int, Int, Int))? in
            guard let score = item.score(folded, tokens: tokens) ?? (keepingUnmatched ? 5 : nil) else { return nil }
            return (item, (score, item.precedence, item.foldedTitle.count, offset))
        }
        .sorted { $0.order < $1.order }
        .map(\.item)
    }
}

enum CommandAction: Hashable, Sendable {
    case playPause, nextTrack, lyrics, queue
    case chooseOutput, addFiles, buildPlaylist, connectServer
}

/// What the command menu lists for a query and which row is selected.
///
/// Matches from this Mac come first and appear at once. The server's results are only ever added below them, and the
/// selection follows an item rather than a row, so a late reply never changes what Return will do.
struct CommandResults {
    static let localLimit = 8
    static let serverLimit = 12

    private(set) var revision = 0
    private(set) var query = ""
    private(set) var local: [CommandItem] = []
    private(set) var server: [CommandItem] = []
    private(set) var selection: CommandItem.ID?
    /// Listed before anything is typed.
    private var suggestions: [CommandItem] = []
    /// Matched only once something is typed.
    private var catalog: [CommandItem] = []

    var items: [CommandItem] { local + server }
    var selected: CommandItem? { items.first { $0.id == selection } }

    /// Drops server-bound catalog and results when the connected server changes while keeping the typed query and any surviving local selection.
    mutating func syncRevision(_ revision: Int, suggestions: [CommandItem]) {
        guard revision != self.revision else { return }
        let chosenLocalIndex = local.firstIndex { $0.id == selection }
        self.revision = revision
        self.suggestions = suggestions
        catalog.removeAll(where: \.isServerBound)
        server = []
        let pool = query.isEmpty ? self.suggestions : self.suggestions + catalog
        let surviving = selection.flatMap { id in pool.first { $0.id == id } }
        refresh(preserving: surviving, at: chosenLocalIndex)
        repairSelection()
    }

    mutating func setCatalog(_ catalog: [CommandItem]) {
        setCatalog(catalog, forRevision: revision)
    }

    mutating func setCatalog(_ catalog: [CommandItem], forRevision revision: Int) {
        guard revision == self.revision else { return }
        let chosen = selected
        let chosenLocalIndex = local.firstIndex { $0.id == selection }
        self.catalog = catalog
        refresh(preserving: chosen, at: chosenLocalIndex)
        repairSelection()
    }

    mutating func setSuggestions(_ suggestions: [CommandItem]) {
        let chosen = selected
        let chosenLocalIndex = local.firstIndex { $0.id == selection }
        self.suggestions = suggestions
        refresh(preserving: chosen, at: chosenLocalIndex)
        repairSelection()
    }

    mutating func search(_ text: String) {
        let next = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard next != query else { return }
        query = next
        // Results for the last keystroke stay up while they still match, so the list does not blink.
        server = next.isEmpty ? [] : CommandItem.ranked(server, for: next)
        refresh()
        selection = items.first?.id
    }

    mutating func receive(_ results: SearchResults, for text: String, revision: Int? = nil) {
        guard revision == nil || revision == self.revision else { return }
        guard !query.isEmpty, text == query else { return }
        let found = results.artists.map(CommandItem.init) + results.albums.map(CommandItem.init)
            + results.songs.map(CommandItem.init)
        var known = Set(local.map(\.id))
        var fresh = Array(
            CommandItem.ranked(found, for: query, keepingUnmatched: true)
                .filter { known.insert($0.id).inserted }
                .prefix(Self.serverLimit)
        )
        if let selected = server.first(where: { $0.id == selection }),
           !fresh.contains(where: { $0.id == selected.id }) {
            fresh = [selected] + fresh.prefix(max(0, Self.serverLimit - 1))
        }
        server = fresh
        repairSelection()
    }

    mutating func moveSelection(by offset: Int) {
        let items = items
        guard !items.isEmpty else { return }
        guard let current = items.firstIndex(where: { $0.id == selection }) else {
            selection = items.first?.id
            return
        }
        selection = items[min(items.count - 1, max(0, current + offset))].id
    }

    private mutating func refresh(preserving chosen: CommandItem? = nil, at chosenLocalIndex: Int? = nil) {
        let preserved = chosen.map { old in (suggestions + catalog).first { $0.id == old.id } ?? old }
        if query.isEmpty {
            local = suggestions
            if let preserved, let chosenLocalIndex, !local.contains(where: { $0.id == preserved.id }) {
                local.insert(preserved, at: min(chosenLocalIndex, local.count))
            }
        } else {
            var known = Set<CommandItem.ID>()
            let matches = CommandItem.ranked(suggestions + catalog, for: query).filter { known.insert($0.id).inserted }
            local = Array(matches.prefix(Self.localLimit))
            if let preserved, chosenLocalIndex != nil, !local.contains(where: { $0.id == preserved.id }) {
                local = Array(local.prefix(max(0, Self.localLimit - 1))) + [preserved]
            }
        }
        let shown = Set(local.map(\.id))
        server.removeAll { shown.contains($0.id) }
    }

    private mutating func repairSelection() {
        if selected == nil { selection = items.first?.id }
    }
}

extension Library {
    /// The pages with a ⌘-number, in sidebar order.
    static let numberedPages: [Page] = [.home, .artists, .albums, .songs, .playlists, .favorites, .browse]

    /// The server search behind both the Search page and the command menu.
    func searchServer(_ query: String, artists: Int = 12, albums: Int = 12, songs: Int = 60) async throws -> SearchResults {
        guard let server else { return SearchResults() }
        let startRevision = revision
        let reply = try await server.request("search3", [
            "query": query, "artistCount": String(artists), "albumCount": String(albums), "songCount": String(songs)
        ])
        try Task.checkCancellation()
        guard revision == startRevision else { return SearchResults() }
        return SearchResults(
            artists: artistDirectory.resolvedSearchArtists(reply.searchResult3?.artist ?? [], matching: query),
            albums: reply.searchResult3?.album ?? [],
            songs: reply.searchResult3?.song ?? []
        )
    }

    /// Some sheets belong to a page rather than the window's own state, so ask the window as well.
    private var sheetIsOpen: Bool { modalSheetActive || NSApp?.keyWindow?.sheetParent != nil }

    func toggleCommandMenu() {
        guard !sheetIsOpen else { return }
        navigation.commandMenuOpen.toggle()
    }

    /// Goes to a page from the keyboard, closing whatever covers it.
    func jump(to page: Page) {
        guard !sheetIsOpen else { return }
        navigation.playerOpen = false
        navigation.commandMenuOpen = false
        navigate(.page(page))
    }

    /// Actions and pages that make sense right now, listed before anything is typed.
    func commandSuggestions(playerOpen: Bool, macOutput: String) -> [CommandItem] {
        var items: [CommandItem] = []
        if let song = current {
            if canStartPlayback {
                items.append(CommandItem(.action(.playPause), title: playing ? "Pause" : "Play", subtitle: song.title,
                                         symbol: playing ? "pause.fill" : "play.fill", shortcut: "Space"))
            }
            if canAdvance {
                items.append(CommandItem(.action(.nextTrack), title: "Next Track", symbol: "forward.fill",
                                         shortcut: "⌘→", keywords: "skip"))
            }
            if song.isRemote && server != nil {
                let favorite = favoriteOverrides[song.id] ?? (song.starred != nil)
                items.append(CommandItem(.favorite(song, !favorite),
                                         title: favorite ? "Remove from Favorites" : "Add to Favorites",
                                         subtitle: song.title, symbol: favorite ? "heart.slash" : "heart",
                                         keywords: "love like star"))
                if canRequestPlayback {
                    items.append(CommandItem(.songRadio(song), title: "Song Radio", subtitle: song.title,
                                             symbol: "dot.radiowaves.left.and.right", keywords: "similar mix"))
                }
            }
            items.append(CommandItem(.action(.lyrics), title: "Show Lyrics", symbol: "quote.bubble"))
        }
        items.append(CommandItem(.action(.queue), title: showQueue && !playerOpen ? "Hide Queue" : "Show Queue",
                                 symbol: "list.bullet", shortcut: "⌥⌘U", keywords: "up next"))
        if !playerOpen {
            items.append(CommandItem(.action(.chooseOutput), title: "Choose Audio Output…", symbol: "hifispeaker",
                                     keywords: "speaker receiver airplay dlna cast"))
        }
        items += Page.allCases.filter { $0 != .files || !files.isEmpty }.map { page in
            let number = Self.numberedPages.firstIndex(of: page).map { "⌘\($0 + 1)" }
            return CommandItem(.page(page), title: page.rawValue, symbol: page.icon,
                               shortcut: page == .search ? "⌘F" : page == .settings ? "⌘," : number,
                               keywords: page == .settings ? "preferences equalizer server" : "")
        }
        if server != nil {
            items.append(CommandItem(.newReleases, title: "New Releases", symbol: "sparkles"))
            items.append(CommandItem(.action(.buildPlaylist), title: "Build Playlist…", symbol: "plus"))
        } else {
            items.append(CommandItem(.action(.connectServer), title: "Connect Server…", symbol: "network"))
        }
        items.append(CommandItem(.action(.addFiles), title: "Add Files…", symbol: "folder.badge.plus", shortcut: "⌘O"))
        if canSelectOutput {
            if renderer != nil {
                items.append(CommandItem(.output(nil), title: "Play on \(macOutput)", symbol: "laptopcomputer",
                                         keywords: "this mac output"))
            }
            items += verifiedOutputs.filter { $0 != renderer }.map {
                CommandItem(.output($0), title: "Play on \($0.name)", symbol: "hifispeaker", keywords: "output cast")
            }
        }
        return items
    }

    /// Everything already on this Mac that can be matched without asking the server.
    func commandCatalog() async -> [CommandItem] {
        let artists = artistDirectory.artists
        let albums = cachedAlbums ?? (cachedHome.map { $0.recentAlbums + $0.newestAlbums } ?? [])
        let playlists = cachedPlaylists ?? cachedHome?.playlists ?? []
        let songs = files + queue.map(\.track) + history + (cachedFavorites ?? [])
        // Folding thousands of names is too slow for the keystroke that opened the menu.
        return await Task.detached(priority: .userInitiated) {
            playlists.map(CommandItem.init) + artists.map(CommandItem.init) + albums.map(CommandItem.init)
                + songs.map(CommandItem.init)
        }.value
    }
}

@MainActor struct CommandPalette: View {
    let library: Library
    let playerOpen: Bool
    let macOutput: String
    let close: () -> Void
    let perform: (CommandItem.Target) -> Void

    struct SuggestionStamp: Equatable, Sendable {
        let id: CommandItem.ID
        let title: String
        let subtitle: String?
        let symbol: String
    }

    static func suggestionStamps(for items: [CommandItem]) -> [SuggestionStamp] {
        items.map { SuggestionStamp(id: $0.id, title: $0.title, subtitle: $0.subtitle, symbol: $0.symbol) }
    }

    struct SearchKey: Equatable, Sendable {
        let query: String
        let revision: Int
    }

    private enum ServerPhase { case idle, searching, failed }

    @State private var text = ""
    @State private var results = CommandResults()
    @State private var serverPhase = ServerPhase.idle
    @FocusState private var focused: Bool

    var body: some View {
        let currentSuggestions = suggestions
        let stamps = Self.suggestionStamps(for: currentSuggestions)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(mutedText).accessibilityHidden(true)
                TextField("Search or jump to…", text: $text)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit(performSelection)
                    .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                        move(by: press.key == .upArrow ? -1 : 1)
                        return .handled
                    }
                    .accessibilityLabel("Command Menu")
                if serverPhase == .searching {
                    ProgressView().controlSize(.small).accessibilityLabel("Searching your server")
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 52)
            Divider().opacity(0.6)
            list
            if serverPhase == .failed {
                Text("Couldn’t reach your server. Showing matches from this Mac.")
                    .font(.caption).foregroundStyle(mutedText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.vertical, 9)
            }
        }
        .frame(width: 580)
        .background(chrome, in: RoundedRectangle(cornerRadius: Radius.panel))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.panel)
                .stroke(.white.opacity(0.12), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: Radius.panel))
        .shadow(color: .black.opacity(0.4), radius: 28, y: 12)
        .onExitCommand(perform: close)
        .accessibilityAddTraits(.isModal)
        .onAppear {
            results.syncRevision(library.revision, suggestions: currentSuggestions)
            results.setSuggestions(currentSuggestions)
            focused = true
        }
        .onChange(of: library.revision) {
            serverPhase = .idle
            results.syncRevision(library.revision, suggestions: currentSuggestions)
        }
        .task(id: library.revision) {
            let revision = library.revision
            results.syncRevision(revision, suggestions: suggestions)
            await Self.loadCatalog(for: library) { results.setCatalog($0, forRevision: revision) }
        }
        .onChange(of: text) { results.search(text) }
        .onChange(of: stamps) {
            results.syncRevision(library.revision, suggestions: currentSuggestions)
            results.setSuggestions(currentSuggestions)
        }
        .task(id: SearchKey(query: results.query, revision: library.revision)) {
            await searchServer(results.query, revision: library.revision)
        }
    }

    private var suggestions: [CommandItem] {
        library.commandSuggestions(playerOpen: playerOpen, macOutput: macOutput)
    }

    @ViewBuilder private var list: some View {
        let items = results.items
        if items.isEmpty {
            Text(serverPhase == .searching ? "Searching your server…" : "No matches")
                .foregroundStyle(mutedText)
                .frame(maxWidth: .infinity)
                .frame(height: 88)
        } else {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(items) { item in row(item).id(item.id) }
                    }
                    .padding(8)
                }
                .scrollIndicators(.never)
                // Half a row shows at the bottom of a long list so it is clear there is more.
                .frame(height: min(CGFloat(items.count) * 44 + 14, 382))
                .onChange(of: results.selection) { _, selection in
                    if let selection { scroll.scrollTo(selection) }
                }
            }
        }
    }

    private func row(_ item: CommandItem) -> some View {
        let selected = item.id == results.selection
        return Button { choose(item) } label: {
            HStack(spacing: 12) {
                Group {
                    if item.cover != nil {
                        RecordArt(id: item.cover, server: library.server, pixels: 120)
                    } else {
                        Image(systemName: item.symbol).foregroundStyle(selected ? selection : mutedText)
                    }
                }
                .frame(width: 28, height: 28)
                Text(item.title).fontWeight(.medium).lineLimit(1).layoutPriority(1)
                if let subtitle = item.subtitle {
                    Text(subtitle).font(.callout).foregroundStyle(mutedText).lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(item.shortcut ?? item.kind).font(.caption).foregroundStyle(mutedText).fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(height: 42)
            .contentShape(Rectangle())
            .background(selected ? selection.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: Radius.card))
        }
        .buttonStyle(SubtleButton(row: true))
        // The text field keeps the keyboard; rows are chosen with the arrow keys.
        .focusable(false)
        .accessibilityLabel([item.title, item.subtitle, item.kind].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func move(by offset: Int) {
        results.moveSelection(by: offset)
        if let item = results.selected {
            AccessibilityNotification.Announcement("\(item.title), \(item.kind)").post()
        }
    }

    private func performSelection() {
        if let item = results.selected { choose(item) }
    }

    private func choose(_ item: CommandItem) {
        close()
        perform(item.target)
    }

    /// Updates only the local catalog; suggestions are owned by `onAppear` and `onChange`.
    @MainActor static func loadCatalog(for library: Library, apply: @MainActor ([CommandItem]) -> Void) async {
        let revision = library.revision
        let initial = await library.commandCatalog()
        guard !Task.isCancelled, library.revision == revision else { return }
        apply(initial)
        guard let server = library.server else { return }
        async let directory = try? library.loadArtistDirectory()
        if library.cachedPlaylists == nil,
           let playlists = try? await server.request("getPlaylists").playlists?.playlist,
           !Task.isCancelled, library.revision == revision, library.server?.historyKey == server.historyKey {
            library.cachePlaylists(playlists)
        }
        _ = await directory
        guard !Task.isCancelled, library.revision == revision else { return }
        let catalog = await library.commandCatalog()
        guard !Task.isCancelled, library.revision == revision else { return }
        apply(catalog)
    }

    private func searchServer(_ query: String, revision: Int) async {
        results.syncRevision(revision, suggestions: suggestions)
        guard !query.isEmpty, library.server != nil else { serverPhase = .idle; return }
        do {
            try await library.appClock.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, library.revision == revision else { return }
            serverPhase = .searching
            let found = try await library.searchServer(query, artists: 4, albums: 6, songs: 12)
            try Task.checkCancellation()
            guard library.revision == revision else { return }
            results.receive(found, for: query, revision: revision)
            serverPhase = .idle
        } catch {
            if !Task.isCancelled, library.revision == revision { serverPhase = .failed }
        }
    }
}
