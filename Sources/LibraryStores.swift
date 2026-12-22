import Foundation
import Observation

/// Fine-grained observable playback clock. Views that display the playhead subscribe only to `seconds`,
/// while animated level indicators read `indicatorSample(at:)` without triggering SwiftUI invalidations.
@MainActor @Observable final class PlaybackPosition {
    var seconds = 0.0
    @ObservationIgnored private var indicatorClock = PlayingIndicatorClock()
    @ObservationIgnored private var indicatorAdvancing = false
    @ObservationIgnored var liveIndicator: (@MainActor () -> (position: Double, advancing: Bool)?)?

    func syncIndicator(to position: Double, at instant: ContinuousClock.Instant = .now,
                       advancing: Bool, easing: Bool) {
        indicatorAdvancing = advancing
        indicatorClock.sync(to: position, at: instant, easing: easing, advancing: advancing)
    }

    func indicatorSample(at now: ContinuousClock.Instant = .now) -> (position: Double, advancing: Bool) {
        if let live = liveIndicator?() { return live }
        return (indicatorClock.position(at: now), indicatorAdvancing)
    }
}

/// Mutually exclusive server connection lifecycle states, eliminating coordinated boolean flags.
enum ServerConnectionPhase: Equatable, Sendable {
    case idle
    case readingSavedPassword
    case connecting

    var isRestoring: Bool { self != .idle }
    var isReadingSavedPassword: Bool { self == .readingSavedPassword }
    var statusText: String {
        switch self {
        case .readingSavedPassword: "Reading saved password…"
        case .idle, .connecting: "Connecting…"
        }
    }
}

/// Mutually exclusive Home New Releases scan states.
enum HomeReleaseScanPhase: Equatable, Sendable {
    case idle(incomplete: Bool = false)
    case scanning(checked: Int, total: Int)

    var isScanning: Bool {
        if case .scanning = self { true } else { false }
    }

    var isIncomplete: Bool {
        if case .idle(let incomplete) = self { incomplete } else { false }
    }

    var progress: (checked: Int, total: Int)? {
        if case .scanning(let checked, let total) = self, total > 0 { (checked, total) } else { nil }
    }
}

/// Fine-grained observable navigation, search, focus, and chrome state.
@MainActor @Observable final class NavigationStore {
    var route = Library.Route.page(.home)
    var recentRoutes: [Library.Route] = [.page(.home)]
    var backStack: [Library.Route] = []
    var forwardStack: [Library.Route] = []
    var searchText = ""
    var searchFocusRequest = 0
    var showQueue = false
    var textInputActive = false
    var modalSheetActive = false
    var commandMenuOpen = false
    var playerOpen = false
    var notice: String?

    var playbackShortcutsSuspended: Bool { textInputActive || modalSheetActive || commandMenuOpen }

    func show(_ next: Library.Route) {
        recentRoutes.removeAll { $0.key == next.key }
        recentRoutes.append(next)
        if recentRoutes.count > 8 { recentRoutes.removeFirst() }
        route = next
        commandMenuOpen = false
    }

    func reset() {
        backStack = []
        forwardStack = []
        recentRoutes = [.page(.home)]
        route = .page(.home)
    }
}

/// Fine-grained observable server session, catalog revisions, history, and release scan state.
@MainActor @Observable final class ServerSessionStore {
    var profile: Server?
    var otherServers: [Server] = []
    var server: Server?
    var serverName: String?
    var connectionPhase: ServerConnectionPhase = .idle
    var revision = 0
    var playlistRevision = 0
    var history: [Track] = []
    var homeReleases: [HomeRelease] = []
    var homeReleaseScanPhase: HomeReleaseScanPhase = .idle()
    var artistDirectory = ArtistDirectory.empty
    var favoriteOverrides: [String: Bool] = [:]
    var favoriteRevision = 0
    var ratingOverrides: [String: Int] = [:]
    var files: [Track] = []
}

/// Fine-grained observable audio output discovery, casting status, volume, and stream details.
@MainActor @Observable final class OutputStore {
    var restoringOutput = false
    var renderer: DLNARenderer?
    var verifiedOutputs: [DLNARenderer] = []
    var scanningOutputs = false
    var outputError: String?
    var receiverVolume: Double?
    var dropoutCapture: Result<URL, Error>?
    var capturingDropout = false
    var macStreamDetails: AudioStreamDetails?
    var audioLevels: (request: Library.WaveformRequest, trace: AudioLevelTrace, complete: Bool)?
}

/// Fine-grained observable playback preferences backed by `Settings`.
@MainActor @Observable final class PlaybackPreferencesStore {
    var volume = 0.8
    var replayGainEnabled: Bool
    var reportsPlays: Bool
    var macTransition: Library.MacTransition
    var equalizerEnabled: Bool
    var equalizerGains: [Double]
    var crossfadeSeconds: Double

    init(settings: Settings) {
        self.replayGainEnabled = settings.replayGainEnabled
        self.reportsPlays = settings.reportsPlays
        self.macTransition = settings.macTransition
        self.equalizerEnabled = settings.equalizerEnabled
        self.equalizerGains = settings.equalizerGains
        self.crossfadeSeconds = settings.crossfadeSeconds
    }
}

/// Fine-grained observable projection of `PlaybackState`.
/// Each field is updated only when its value changes, so high-frequency `position` ticks never invalidate
/// views observing unrelated playback fields (such as play/pause state, queue entries, or repeat mode).
@MainActor @Observable final class PlaybackSnapshotStore {
    var queue = PlaybackQueue()
    var isPlaying = false
    var isPreparingCast = false
    var isPausable = false
    var isOutputBusy = false
    var isOutputCommandQuiet = false
    var length = 0.0
    var repeatMode: PlaybackQueue.RepeatMode = .off
    var shuffleEnabled = false
    var autoplayEnabled = true
    var autoplayTracks: [RelatedTrack] = []
    var autoplayLoading = false
    var capabilities: OutputCapabilities = .mac
    var canStartPlayback = true
    var canSelectOutput = true
    var canRequestPlayback = true
    var canAdvance = false

    func sync(from state: PlaybackState, restoringOutput: Bool) {
        let queueChanged = queue.currentID != state.queue.currentID
            || queue.entries.count != state.queue.entries.count
            || zip(queue.entries, state.queue.entries).contains { $0.id != $1.id }
        if queueChanged { queue = state.queue }
        if isPlaying != state.isPlaying { isPlaying = state.isPlaying }
        if isPreparingCast != state.isPreparingCast { isPreparingCast = state.isPreparingCast }
        if isPausable != state.isPausable { isPausable = state.isPausable }
        if isOutputBusy != state.isOutputBusy { isOutputBusy = state.isOutputBusy }
        if isOutputCommandQuiet != state.isOutputCommandQuiet { isOutputCommandQuiet = state.isOutputCommandQuiet }
        if length != state.length { length = state.length }
        if repeatMode != state.repeatMode { repeatMode = state.repeatMode }
        if shuffleEnabled != state.shuffleEnabled { shuffleEnabled = state.shuffleEnabled }
        if autoplayEnabled != state.autoplayEnabled { autoplayEnabled = state.autoplayEnabled }
        let autoplayChanged = autoplayTracks.count != state.autoplayTracks.count
            || zip(autoplayTracks, state.autoplayTracks).contains { $0.entry.id != $1.entry.id }
        if autoplayChanged { autoplayTracks = state.autoplayTracks }
        if capabilities != state.capabilities { capabilities = state.capabilities }
        let nextCanStart = state.canStartPlayback(restoringOutput: restoringOutput)
        if canStartPlayback != nextCanStart { canStartPlayback = nextCanStart }
        if canSelectOutput != state.canSelectOutput { canSelectOutput = state.canSelectOutput }
        let nextCanRequest = state.canRequestPlayback(restoringOutput: restoringOutput)
        if canRequestPlayback != nextCanRequest { canRequestPlayback = nextCanRequest }
        let nextCanAdvance = state.canAdvance(restoringOutput: restoringOutput)
        if canAdvance != nextCanAdvance { canAdvance = nextCanAdvance }
    }
}
