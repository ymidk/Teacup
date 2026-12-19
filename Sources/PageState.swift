import Foundation

/// Mutually exclusive async page load states, replacing coordinated `busy` / `hasLoaded` / `failure` flags.
enum LoadPhase<Value> {
    case loading(cached: Value?)
    case loaded(Value)
    case failed(String, cached: Value?)

    var value: Value? {
        switch self {
        case .loading(let cached), .failed(_, let cached): cached
        case .loaded(let value): value
        }
    }

    var isInitialLoading: Bool {
        if case .loading(nil) = self { true } else { false }
    }

    var isBusy: Bool {
        if case .loading = self { true } else { false }
    }

    var failureMessage: String? {
        if case .failed(let message, _) = self { message } else { nil }
    }

    var hasLoaded: Bool {
        if case .loaded = self { true } else { false }
    }

    /// Mutates the current value in place while preserving the active phase (`.loading`, `.loaded`, or `.failed`).
    /// Returns `false` when no value is loaded or cached yet.
    @discardableResult
    mutating func updateValue(_ transform: (inout Value) -> Void) -> Bool {
        switch self {
        case .loading(var cached?):
            transform(&cached)
            self = .loading(cached: cached)
            return true
        case .loading(nil):
            return false
        case .loaded(var value):
            transform(&value)
            self = .loaded(value)
            return true
        case .failed(let message, var cached?):
            transform(&cached)
            self = .failed(message, cached: cached)
            return true
        case .failed(_, nil):
            return false
        }
    }
}

/// Home page sections refreshed independently by background tasks.
struct HomePageData {
    var recentAlbums: [Album]
    var newestAlbums: [Album]
    var playlists: [MusicPlaylist]
    var playlistFailed: Bool
    var loadedHistorySignature: [String]
    var loadedPlaylistRevision: Int
}

extension LoadPhase where Value == HomePageData {
    mutating func applyRecentAlbums(_ albums: [Album], signature: [String]) {
        updateValue {
            $0.recentAlbums = albums
            $0.loadedHistorySignature = signature
        }
    }

    mutating func applyPlaylists(_ playlists: [MusicPlaylist], revision: Int) {
        updateValue {
            $0.playlists = playlists
            $0.loadedPlaylistRevision = revision
            $0.playlistFailed = false
        }
    }

    mutating func applyPlaylistFailure(_ failed: Bool) {
        updateValue { $0.playlistFailed = failed }
    }

    /// Merges a periodic "Recently Added" refresh into the latest Home state without overwriting
    /// concurrent history/playlist updates or interrupting an in-flight `.loading` retry.
    /// Returns `true` when `newestAlbums` actually changed.
    @discardableResult
    mutating func applyNewestAlbumsRefresh(_ latest: [Album]) -> Bool {
        guard !isBusy, var current = value else { return false }
        let changed = latest != current.newestAlbums
        if changed { current.newestAlbums = latest }
        self = .loaded(current)
        return changed
    }

    /// Records a periodic "Recently Added" failure only when no retry load is active and no newest albums exist.
    mutating func applyNewestAlbumsFailure(_ message: String) {
        guard !isBusy, let current = value, current.newestAlbums.isEmpty else { return }
        self = .failed(message, cached: current)
    }

    /// Applies an initial/retry Home load while preserving any newer history or playlist updates
    /// that completed concurrently while `loadHomeInitial` was suspended.
    mutating func applyInitialLoad(
        recentAlbums: [Album],
        newestAlbums: [Album],
        newestError: String?,
        playlists: [MusicPlaylist],
        playlistsFailed: Bool,
        startedHistorySignature: [String],
        currentHistorySignature: [String],
        startedPlaylistRevision: Int,
        existingBeforeLoad: HomePageData?
    ) {
        let current = value
        let newest = !newestAlbums.isEmpty || (existingBeforeLoad?.newestAlbums.isEmpty ?? true)
            ? newestAlbums
            : (existingBeforeLoad?.newestAlbums ?? [])

        let useCurrentRecent: Bool
        if let current,
           current.loadedHistorySignature != (existingBeforeLoad?.loadedHistorySignature ?? []),
           current.loadedHistorySignature == currentHistorySignature
        {
            useCurrentRecent = true
        } else {
            useCurrentRecent = false
        }

        let useCurrentPlaylists = current.map { $0.loadedPlaylistRevision > startedPlaylistRevision } ?? false

        let merged = HomePageData(
            recentAlbums: useCurrentRecent ? (current?.recentAlbums ?? recentAlbums) : recentAlbums,
            newestAlbums: newest,
            playlists: useCurrentPlaylists ? (current?.playlists ?? playlists) : playlists,
            playlistFailed: useCurrentPlaylists ? (current?.playlistFailed ?? playlistsFailed) : playlistsFailed,
            loadedHistorySignature: useCurrentRecent ? (current?.loadedHistorySignature ?? startedHistorySignature) : startedHistorySignature,
            loadedPlaylistRevision: useCurrentPlaylists ? (current?.loadedPlaylistRevision ?? startedPlaylistRevision) : startedPlaylistRevision
        )
        if newest.isEmpty, let newestError {
            self = .failed(newestError, cached: merged)
        } else {
            self = .loaded(merged)
        }
    }
}

/// Paginated list state encapsulating items, server offset, continuation availability, and page-append status.
struct PaginatedPage<Item: Identifiable> {
    var items: [Item] = []
    var offset = 0
    var hasMore = false
    var isLoadingMore = false

    mutating func append(_ rows: [Item], batchSize: Int) {
        let known = Set(items.map(\.id))
        items.append(contentsOf: rows.filter { !known.contains($0.id) })
        offset += rows.count
        hasMore = rows.count == batchSize
    }

    mutating func reset() {
        items = []
        offset = 0
        hasMore = false
        isLoadingMore = false
    }
}

/// Search results payload for server-backed queries.
struct SearchResults {
    var artists: [Artist] = []
    var albums: [Album] = []
    var songs: [Track] = []

    var isEmpty: Bool { artists.isEmpty && albums.isEmpty && songs.isEmpty }
}

/// Mutually exclusive search lifecycle states, replacing `searchInFlight` / `resultsQuery` / `failure` flags.
enum SearchPhase {
    case idle
    case searching(query: String, previous: SearchResults?)
    case loaded(query: String, results: SearchResults)
    case failed(query: String, message: String, previous: SearchResults?)

    var results: SearchResults {
        switch self {
        case .idle: SearchResults()
        case .searching(_, let previous), .failed(_, _, let previous): previous ?? SearchResults()
        case .loaded(_, let results): results
        }
    }

    var isSearching: Bool {
        if case .searching = self { true } else { false }
    }

    var failureMessage: String? {
        if case .failed(_, let message, _) = self { message } else { nil }
    }

    func hasEmptyResults(for query: String) -> Bool {
        if case .loaded(let settledQuery, let results) = self {
            return settledQuery == query && results.isEmpty
        }
        return false
    }
}

/// Mutually exclusive lifecycle states for deferred artist secondary sections (featured albums, similar artists, releases).
enum ArtistSecondaryPhase: Equatable {
    case pending
    case loading
    case loaded

    var isLoading: Bool { self == .loading }
    var isLoaded: Bool { self == .loaded }
}
