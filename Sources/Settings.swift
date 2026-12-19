import Foundation

enum ExpandedPlayerPanel: String, CaseIterable, Sendable {
    case controls, lyrics, queue, equalizer
}

/// Single typed owner for all UserDefaults-backed preferences, caches, and migration flags.
struct Settings {
    enum Key {
        static let autoplayEnabled = "autoplay-enabled"
        static let replayGainEnabled = "mac-replay-gain"
        static let reportsPlays = "report-plays"
        static let macTransition = "mac-transition"
        static let equalizerEnabled = "equalizer-enabled"
        static let equalizerBands = "equalizer-bands"
        static let crossfadeSeconds = "mac-crossfade"
        static let selectedOutput = "selected-dlna-output"
        static let selectedOutputAddress = "selected-dlna-description"
        static let knownOutputAddresses = "known-dlna-output-addresses"
        static let localLibrary = "local-library"
        static let playbackCheckpoint = "playback-checkpoint"
        static let migratedDefaults = "teacup-migrated-defaults"
        static let expandedPlayerVolume = "expanded-player-volume"
        static let expandedPlayerDetails = "expanded-player-details"
        static let expandedPlayerFavorite = "expanded-player-favorite"
        static let expandedPlayerLyrics = "expanded-player-lyrics"
        static let expandedPlayerQueue = "expanded-player-queue"
        static let expandedPlayerOutput = "expanded-player-output"
        static let expandedPlayerArtwork = "expanded-player-artwork"
        static let expandedPlayerPanel = "expanded-player-panel"

        static func releaseCache(serverKey: String) -> String { "new-release-albums:\(serverKey)" }
        static func keychainMigrated(account: String) -> String { "teacup-migrated-keychain:\(account)" }
    }

    static var standard: Settings { Settings(defaults: .standard) }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var autoplayEnabled: Bool {
        get { defaults.object(forKey: Key.autoplayEnabled) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Key.autoplayEnabled) }
    }

    var replayGainEnabled: Bool {
        get { defaults.bool(forKey: Key.replayGainEnabled) }
        nonmutating set { defaults.set(newValue, forKey: Key.replayGainEnabled) }
    }

    var reportsPlays: Bool {
        get { defaults.object(forKey: Key.reportsPlays) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Key.reportsPlays) }
    }

    var macTransition: Library.MacTransition {
        get { Library.MacTransition(rawValue: defaults.string(forKey: Key.macTransition) ?? "") ?? .gapless }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Key.macTransition) }
    }

    var equalizerEnabled: Bool {
        get { defaults.bool(forKey: Key.equalizerEnabled) }
        nonmutating set { defaults.set(newValue, forKey: Key.equalizerEnabled) }
    }

    var equalizerGains: [Double] {
        get {
            let gains = defaults.array(forKey: Key.equalizerBands) as? [Double] ?? []
            return gains.count == EqualizerTap.frequencies.count
                ? gains : Array(repeating: 0, count: EqualizerTap.frequencies.count)
        }
        nonmutating set { defaults.set(newValue, forKey: Key.equalizerBands) }
    }

    var crossfadeSeconds: Double {
        get { defaults.object(forKey: Key.crossfadeSeconds) as? Double ?? 4 }
        nonmutating set { defaults.set(newValue, forKey: Key.crossfadeSeconds) }
    }

    var selectedOutputID: String? {
        get { defaults.string(forKey: Key.selectedOutput) }
        nonmutating set { defaults.set(newValue, forKey: Key.selectedOutput) }
    }

    var selectedOutputAddress: URL? {
        get { defaults.url(forKey: Key.selectedOutputAddress) }
        nonmutating set { defaults.set(newValue, forKey: Key.selectedOutputAddress) }
    }

    var knownOutputAddresses: [String: String] {
        get { defaults.dictionary(forKey: Key.knownOutputAddresses) as? [String: String] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: Key.knownOutputAddresses) }
    }

    var expandedPlayerPanel: ExpandedPlayerPanel {
        get { defaults.string(forKey: Key.expandedPlayerPanel).flatMap(ExpandedPlayerPanel.init(rawValue:)) ?? .lyrics }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Key.expandedPlayerPanel) }
    }

    var localLibrary: [Track] {
        get { decode([Track].self, forKey: Key.localLibrary) ?? [] }
        nonmutating set { encode(newValue, forKey: Key.localLibrary) }
    }

    var playbackCheckpoint: PlaybackCheckpoint? {
        get { decode(PlaybackCheckpoint.self, forKey: Key.playbackCheckpoint) }
        nonmutating set {
            if let newValue { encode(newValue, forKey: Key.playbackCheckpoint) }
            else { defaults.removeObject(forKey: Key.playbackCheckpoint) }
        }
    }

    func setPlaybackCheckpointData(_ data: Data) {
        defaults.set(data, forKey: Key.playbackCheckpoint)
    }

    func history(forServerKey key: String) -> [Track] {
        decode([Track].self, forKey: key) ?? []
    }

    func setHistory(_ tracks: [Track], forServerKey key: String) {
        encode(tracks, forKey: key)
    }

    func releaseSnapshot<T: Decodable>(_ type: T.Type, forServerKey serverKey: String) -> T? {
        decode(type, forKey: Key.releaseCache(serverKey: serverKey))
    }

    func setReleaseSnapshotData(_ data: Data, forServerKey serverKey: String) {
        defaults.set(data, forKey: Key.releaseCache(serverKey: serverKey))
    }

    func keychainMigrated(account: String) -> Bool {
        defaults.bool(forKey: Key.keychainMigrated(account: account))
    }

    func setKeychainMigrated(account: String) {
        defaults.set(true, forKey: Key.keychainMigrated(account: account))
    }

    func migrateLegacyDefaults(from legacySuiteID: String) {
        guard !defaults.bool(forKey: Key.migratedDefaults),
              let legacy = UserDefaults(suiteName: legacySuiteID)?.persistentDomain(forName: legacySuiteID) else { return }
        for (key, value) in legacy where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: Key.migratedDefaults)
    }

    private func decode<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func encode<T: Encodable>(_ value: T, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}
