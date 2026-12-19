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
