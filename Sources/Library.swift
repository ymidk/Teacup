import AppKit
@preconcurrency import AVFoundation
import Observation
import OSLog
import SwiftUI

@MainActor @Observable final class Library {
    enum MacTransition: String, CaseIterable, Identifiable {
        case standard = "Standard", gapless = "Gapless", crossfade = "Crossfade"
        var id: Self { self }
    }

    enum Page: String, CaseIterable, Identifiable {
        case home = "Home", search = "Search", artists = "Artists", albums = "Albums"
        case songs = "Songs", files = "Local Files", settings = "Settings"
        case genres = "Genres", playlists = "Playlists", favorites = "Favorites", history = "History"
        case decades = "Decades", folders = "Folders", browse = "Browse"
        var id: Self { self }
        var icon: String {
            switch self {
            case .home: "house"; case .search: "magnifyingglass"; case .artists: "person.2"
            case .albums: "square.stack"; case .songs: "music.note"; case .genres: "guitars"
            case .playlists: "music.note.list"; case .favorites: "heart"; case .history: "clock.arrow.circlepath"
            case .decades: "calendar"; case .folders: "folder.fill"; case .browse: "square.grid.2x2"
            case .files: "folder"; case .settings: "gearshape"
            }
        }
    }

    enum Route: Hashable {
        case page(Page), album(Album), artist(Artist), playlist(MusicPlaylist), genre(LibraryGenre)
        case decade(Int), directory(id: String, title: String), newReleases

        enum Key: Hashable {
            case page(Page), album(String), artist(String), playlist(String), genre(String), decade(Int), directory(String), newReleases
        }

        var key: Key {
            switch self {
            case .page(let p): .page(p); case .album(let a): .album(a.id); case .artist(let a): .artist(a.id)
            case .playlist(let p): .playlist(p.id); case .genre(let g): .genre(g.id)
            case .decade(let y): .decade(y); case .directory(let id, _): .directory(id); case .newReleases: .newReleases
            }
        }

        var title: String {
            switch self {
            case .page(let p): p.rawValue; case .album(let a): a.name; case .artist(let a): a.name
            case .playlist(let p): p.name; case .genre(let g): g.value
            case .decade(let y): "\(y)s"; case .directory(_, let t): t; case .newReleases: "New Releases"
            }
        }

        var needsServer: Bool {
            switch self { case .page(.home), .page(.search), .page(.files), .page(.settings), .page(.browse): false; default: true }
        }
    }

    // Focused @Observable domain stores so SwiftUI views subscribe only to the exact properties they read.
    @ObservationIgnored let navigation = NavigationStore()
    @ObservationIgnored let session = ServerSessionStore()
    @ObservationIgnored let output = OutputStore()
    @ObservationIgnored let preferences: PlaybackPreferencesStore
    @ObservationIgnored let playbackUI = PlaybackSnapshotStore()
    @ObservationIgnored let playbackPosition = PlaybackPosition()

    var route: Route { get { navigation.route } set { navigation.route = newValue } }
    var recentRoutes: [Route] { get { navigation.recentRoutes } set { navigation.recentRoutes = newValue } }
    var backStack: [Route] { get { navigation.backStack } set { navigation.backStack = newValue } }
    var forwardStack: [Route] { get { navigation.forwardStack } set { navigation.forwardStack = newValue } }
    var profile: Server? { get { session.profile } set { session.profile = newValue } }
    var otherServers: [Server] { get { session.otherServers } set { session.otherServers = newValue } }
    var connectionPhase: ServerConnectionPhase { session.connectionPhase }
    var restoring: Bool { session.connectionPhase.isRestoring }
    var readingSavedPassword: Bool { session.connectionPhase.isReadingSavedPassword }
    var connectionStatus: String { session.connectionPhase.statusText }
    var revision: Int { get { session.revision } set { session.revision = newValue } }
    var playlistRevision: Int { get { session.playlistRevision } set { session.playlistRevision = newValue } }
    var history: [Track] { get { session.history } set { session.history = newValue } }
    var homeReleases: [HomeRelease] { get { session.homeReleases } set { session.homeReleases = newValue } }
    var homeReleaseScanPhase: HomeReleaseScanPhase { session.homeReleaseScanPhase }
    var checkingHomeReleases: Bool { session.homeReleaseScanPhase.isScanning }
    var homeReleasesIncomplete: Bool { session.homeReleaseScanPhase.isIncomplete }
    var homeReleaseProgress: (checked: Int, total: Int)? { session.homeReleaseScanPhase.progress }
    @ObservationIgnored private var homeReleaseScan: UUID?
    var artistDirectory: ArtistDirectory { get { session.artistDirectory } set { session.artistDirectory = newValue } }
    @ObservationIgnored private var artistDirectoryServerKey: String?
    @ObservationIgnored private var artistDirectoryTask: (serverKey: String, task: Task<ArtistDirectory, Error>)?
    var hasLoadedArtistDirectory: Bool { server != nil && artistDirectoryServerKey == server?.historyKey }

    struct HomeSnapshot: Sendable {
        let recentAlbums: [Album]
        let newestAlbums: [Album]
        let playlists: [MusicPlaylist]
        let playlistsFailed: Bool
        let newestError: String?
        let historySignature: [String]
        let playlistRevision: Int
    }

    struct ArtistInitialContent: Sendable {
        let artist: Artist
        let albums: [Album]
        let topSongs: [Track]
    }

    struct ArtistPageSnapshot: Sendable {
        var artist: Artist
        var albums: [Album]
        var topSongs: [Track]
        var featuredAlbums: [Album]
        var mostPlayedSongs: [Track]
        var similarArtists: [Artist]
        var similarFromGenres: Bool
        var releaseCatalog: ReleaseCatalog.Result?
        var secondaryLoaded: Bool
        var loadedAt: ContinuousClock.Instant
    }

    private static let artistCacheTTL: Duration = .seconds(90)
    private static let artistCacheCapacity = 24
    @ObservationIgnored private var artistPageCache: [String: ArtistPageSnapshot] = [:]
    @ObservationIgnored private(set) var cachedHome: HomeSnapshot?
    @ObservationIgnored private(set) var cachedAlbums: [Album]?
    @ObservationIgnored private(set) var cachedSongs: [Track]?
    @ObservationIgnored private(set) var cachedPlaylists: [MusicPlaylist]?
    @ObservationIgnored private(set) var cachedGenres: [LibraryGenre]?
    @ObservationIgnored private(set) var cachedDecades: [Int]?
    @ObservationIgnored private(set) var cachedDirectories: [Artist]?
    @ObservationIgnored private(set) var cachedFavorites: [Track]?

    private struct ReleaseSnapshot: Codable, Sendable {
        struct Progress: Codable, Sendable {
            let remaining: Set<String>
            let matches: [ArtistRelease]
        }
        let artists: [String]
        let savedAt: Date
        let releases: [ArtistRelease]
        let progress: Progress?
    }

    typealias ReleaseLookup = @Sendable ([Artist], Server, [Album]) async throws -> [ArtistRelease]

    var favoriteOverrides: [String: Bool] { get { session.favoriteOverrides } set { session.favoriteOverrides = newValue } }
    var favoriteRevision: Int { get { session.favoriteRevision } set { session.favoriteRevision = newValue } }
    var ratingOverrides: [String: Int] { get { session.ratingOverrides } set { session.ratingOverrides = newValue } }
    @ObservationIgnored private var songMutations = Set<String>()
    var files: [Track] { get { session.files } set { session.files = newValue } }
    var searchText: String { get { navigation.searchText } set { navigation.searchText = newValue } }
    var searchFocusRequest: Int { get { navigation.searchFocusRequest } set { navigation.searchFocusRequest = newValue } }
    var textInputActive: Bool { get { navigation.textInputActive } set { navigation.textInputActive = newValue } }
    var modalSheetActive: Bool { get { navigation.modalSheetActive } set { navigation.modalSheetActive = newValue } }
    var playbackShortcutsSuspended: Bool { navigation.playbackShortcutsSuspended }
    var notice: String? { get { navigation.notice } set { navigation.notice = newValue } }
    var dropoutCapture: Result<URL, Error>? { get { output.dropoutCapture } set { output.dropoutCapture = newValue } }
    var capturingDropout: Bool { get { output.capturingDropout } set { output.capturingDropout = newValue } }
    @ObservationIgnored var pendingDropoutReports: Set<PlaybackDiagnostics.Trigger> = []
    var canMarkDropout: Bool { renderer != nil && current != nil && !capturingDropout }
    var server: Server? { get { session.server } set { session.server = newValue } }
    var serverName: String? { get { session.serverName } set { session.serverName = newValue } }

    // Single playback state-machine source of truth; UI reads flow through `playbackUI` and `playbackPosition`.
    @ObservationIgnored var playback = PlaybackState()
    @ObservationIgnored var timers: [PlaybackTimerID: Task<Void, Never>] = [:]

    var playbackQueue: PlaybackQueue { playbackUI.queue }
    var queue: [PlaybackQueue.Entry] { playbackUI.queue.entries }
    var current: Track? { playbackUI.queue.current?.track }
    var firstUpcoming: Int { playbackUI.queue.firstUpcoming }
    var playing: Bool { playbackUI.isPlaying }
    var isPausable: Bool { playbackUI.isPausable }
    var preparingCast: Bool { playbackUI.isPreparingCast }
    var outputBusy: Bool { playbackUI.isOutputBusy }
    var outputCommandQuiet: Bool { playbackUI.isOutputCommandQuiet }
    var deferringPlaybackRequests: Bool { playback.isDeferringPlaybackRequests }
    var pendingPlaybackRequest: PlaybackRequest? { playback.pendingPlaybackRequest }
    var expectedTransportState: (playing: Bool, until: ContinuousClock.Instant)? { playback.expectedTransportState }
    var expectedSeekPosition: (target: Double, until: ContinuousClock.Instant)? { playback.expectedSeekPosition }
    var sleepPause: (entry: UUID, began: ContinuousClock.Instant)? { playback.sleepPause }
    var position: Double { playbackPosition.seconds }
    var length: Double { playbackUI.length }
    var shuffleEnabled: Bool { playbackUI.shuffleEnabled }
    var autoplayTracks: [RelatedTrack] { playbackUI.autoplayTracks }
    var listenTracker: ListenTracker { if case .active(let s) = playback.phase { s.listenTracker } else { ListenTracker() } }
    var repeatMode: PlaybackQueue.RepeatMode { get { playbackUI.repeatMode } set { dispatch(.setRepeatMode(newValue)) } }
    var autoplayEnabled: Bool {
        get { playbackUI.autoplayEnabled }
        set { settings.autoplayEnabled = newValue; dispatch(.setAutoplayEnabled(newValue)) }
    }
    var sleepResumeLimit: Duration { get { playback.sleepResumeLimit } set { playback.sleepResumeLimit = newValue } }
    var autoplayPreview: ArraySlice<RelatedTrack> {
        repeatMode == .off ? autoplayTracks.prefix(max(0, 10 - (queue.count - firstUpcoming))) : []
    }
    var canStartPlayback: Bool { playbackUI.canStartPlayback }
    var canSelectOutput: Bool { playbackUI.canSelectOutput }
    var canRequestPlayback: Bool { playbackUI.canRequestPlayback }
    var canAdvance: Bool { playbackUI.canAdvance }

    @ObservationIgnored let settings: Settings
    var volume: Double {
        get { preferences.volume }
        set { preferences.volume = newValue; updateMacVolume() }
    }
    var replayGainEnabled: Bool {
        get { preferences.replayGainEnabled }
        set { preferences.replayGainEnabled = newValue; settings.replayGainEnabled = newValue; updateMacVolume() }
    }
    var reportsPlays: Bool {
        get { preferences.reportsPlays }
        set { preferences.reportsPlays = newValue; settings.reportsPlays = newValue }
    }
    var showQueue: Bool { get { navigation.showQueue } set { navigation.showQueue = newValue } }
    var macTransition: MacTransition {
        get { preferences.macTransition }
        set {
            preferences.macTransition = newValue
            settings.macTransition = newValue
            clearMacUpcoming(); prepareMacUpcoming(playback.nextEntry(automatic: true))
        }
    }
    var equalizerEnabled: Bool {
        get { preferences.equalizerEnabled }
        set { preferences.equalizerEnabled = newValue; settings.equalizerEnabled = newValue; applyEqualizer() }
    }
    var equalizerGains: [Double] {
        get { preferences.equalizerGains }
        set { preferences.equalizerGains = newValue }
    }
    @ObservationIgnored private var equalizerRevision = 0
    var crossfadeSeconds: Double {
        get { preferences.crossfadeSeconds }
        set { preferences.crossfadeSeconds = newValue; settings.crossfadeSeconds = newValue }
    }
    var autoplayLoading: Bool {
        get { playbackUI.autoplayLoading }
        set { playbackUI.autoplayLoading = newValue }
    }
    @ObservationIgnored private var autoplaySeed: Track?
    @ObservationIgnored private var autoplayTask: Task<Void, Never>?

    @ObservationIgnored var preferredOutput: String?
    var restoringOutput: Bool {
        get { output.restoringOutput }
        set {
            output.restoringOutput = newValue
            playbackUI.sync(from: playback, restoringOutput: newValue)
        }
    }
    var renderer: DLNARenderer? { get { output.renderer } set { output.renderer = newValue } }
    var verifiedOutputs: [DLNARenderer] { get { output.verifiedOutputs } set { output.verifiedOutputs = newValue } }
    @ObservationIgnored var outputVerifiedAt: [String: ContinuousClock.Instant] = [:]
    var outputs: [DLNARenderer] {
        let now = appClock.now
        return verifiedOutputs.filter { outputVerifiedAt[$0.rememberedID].map { $0.duration(to: now) < .seconds(60) } ?? false }
    }
    var scanningOutputs: Bool { get { output.scanningOutputs } set { output.scanningOutputs = newValue } }
    @ObservationIgnored var lastOutputScan: ContinuousClock.Instant?
    var outputError: String? { get { output.outputError } set { output.outputError = newValue } }
    @ObservationIgnored let appClock: any AppClock
    @ObservationIgnored let dlna: DLNAPlaybackSession
    var receiverVolume: Double? { get { output.receiverVolume } set { output.receiverVolume = newValue } }
    @ObservationIgnored var receiverVolumeRange: DLNAVolumeRange?
    @ObservationIgnored var confirmedReceiverVolume: Int?
    @ObservationIgnored var pendingReceiverVolume: Int?
    @ObservationIgnored var receiverVolumeSettlingUntil: ContinuousClock.Instant?
    @ObservationIgnored var volumeMonitor: Task<Void, Never>?
    @ObservationIgnored var volumeWriter: Task<Void, Never>?
    @ObservationIgnored var sleepObservers: [NSObjectProtocol] = []
    @ObservationIgnored var sleepResumeTask: Task<Void, Never>?
    @ObservationIgnored var previousRendererForStop: DLNARenderer?
    @ObservationIgnored var lastObservedTransferFault = Date.distantPast

    #if TEACUP_TEST
    static let defaultAudioOutputEnabled = false
    #else
    static let defaultAudioOutputEnabled = true
    #endif

    @ObservationIgnored let audioOutputEnabled: Bool
    @ObservationIgnored var player: AVQueuePlayer
    var macAudioPlayer: AVPlayer { player }
    private struct MacUpcoming {
        let entry: PlaybackQueue.Entry
        let item: AVPlayerItem
        let overlap: AVQueuePlayer?
    }
    @ObservationIgnored private var macActiveToken: PlaybackToken?
    @ObservationIgnored private var macUpcoming: MacUpcoming?
    @ObservationIgnored private var macCurrentItem: AVPlayerItem?
    private var macStreamDetails: AudioStreamDetails? {
        get { output.macStreamDetails }
        set { output.macStreamDetails = newValue }
    }
    @ObservationIgnored private var fadeBeginning: Double?
    @ObservationIgnored private var fadeDuration = 0.0
    @ObservationIgnored private var currentItemObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var itemObserver: NSKeyValueObservation?
    @ObservationIgnored private var playbackObserver: NSKeyValueObservation?
    @ObservationIgnored private var rateObserver: NSKeyValueObservation?
    private var audioLevels: (request: WaveformRequest, trace: AudioLevelTrace, complete: Bool)? {
        get { output.audioLevels }
        set { output.audioLevels = newValue }
    }
    @ObservationIgnored private var waveformCache: [WaveformRequest: AudioLevelTrace] = [:]
    @ObservationIgnored private var waveformCacheOrder: [WaveformRequest] = []
    @ObservationIgnored private let persistsCheckpoint: Bool
    @ObservationIgnored private var checkpointWriteGeneration: UInt64 = 0
    @ObservationIgnored private var pendingCheckpoint: PlaybackCheckpoint?
    @ObservationIgnored private var restoringCheckpoint = false
    @ObservationIgnored private var lastCheckpointWrite: ContinuousClock.Instant?
    @ObservationIgnored private var attemptedRestore = false

    struct WaveformRequest: Hashable {
        let trackID: String
        let serverID: String?
        let raw: Bool
    }

    var waveformRequest: WaveformRequest? {
        guard let current, renderer == nil ? macCurrentItem != nil : dlna.relay != nil else { return nil }
        if current.localURL != nil { return WaveformRequest(trackID: current.id, serverID: nil, raw: false) }
        guard let server else { return nil }
        return WaveformRequest(trackID: current.id, serverID: server.historyKey, raw: renderer != nil)
    }

    var currentAudioLevels: AudioLevelTrace? {
        guard let audioLevels, waveformRequest == audioLevels.request else { return nil }
        return audioLevels.trace
    }

    var sourceDetails: AudioStreamDetails? {
        guard let current else { return nil }
        return AudioStreamDetails(
            format: current.suffix?.uppercased() ?? current.contentType?.replacingOccurrences(of: "audio/", with: "").uppercased(),
            kilobitsPerSecond: current.bitRate.flatMap { $0 > 0 ? $0 : nil }
        )
    }

    var streamDetails: AudioStreamDetails? {
        if renderer != nil {
            guard let relay = dlna.relay, let current else { return nil }
            let rate = current.duration.flatMap { AudioStreamDetails.kbps(Double(relay.sourceByteCount) * 8 / $0) }
            return AudioStreamDetails(format: sourceDetails?.format, kilobitsPerSecond: rate)
        }
        return macCurrentItem == nil ? nil : macStreamDetails
    }

    init(settings: Settings = .standard, persistsCheckpoint: Bool = false, clock: any AppClock = ContinuousClock(),
         audioOutputEnabled: Bool = Library.defaultAudioOutputEnabled) {
        self.settings = settings
        self.preferences = PlaybackPreferencesStore(settings: settings)
        self.persistsCheckpoint = persistsCheckpoint
        self.appClock = clock
        self.audioOutputEnabled = audioOutputEnabled
        self.player = Self.makeMacPlayer(audioOutputEnabled: audioOutputEnabled)
        self.dlna = DLNAPlaybackSession(clock: clock)
        self.preferredOutput = settings.selectedOutputID
        self.playback.autoplayEnabled = settings.autoplayEnabled
        pendingCheckpoint = persistsCheckpoint ? settings.playbackCheckpoint : nil
        output.restoringOutput = preferredOutput != nil
        session.files = settings.localLibrary
        playbackUI.sync(from: playback, restoringOutput: output.restoringOutput)
        updateMacVolume()
        playbackPosition.liveIndicator = { [weak self] in
            guard let self, self.renderer == nil, let item = self.macCurrentItem,
                  self.player.currentItem === item else { return nil }
            if self.playback.isLocalSeeking { return (self.position, false) }
            let time = self.player.currentTime().seconds
            guard time.isFinite else { return (self.position, false) }
            return (max(0, time), self.player.timeControlStatus == .playing)
        }
        attachMacObservers()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] event in
            guard let item = event.object as? AVPlayerItem else { return }
            let finished = ObjectIdentifier(item)
            MainActor.assumeIsolated {
                guard let self, self.renderer == nil, !self.outputBusy, let current = self.macCurrentItem,
                      ObjectIdentifier(current) == finished else { return }
                self.endMacTrack()
            }
        }
        observeSystemSleep()
        restorePlaybackCheckpoint()
    }

    // MARK: - Playback State Machine Dispatch & Effect Execution

    func dispatch(_ event: PlaybackEvent) {
        let env = PlaybackEnvironment(
            canPlay: { [weak self] in self?.playableURL(for: $0) != nil },
            hasServer: server != nil, restoringOutput: restoringOutput
        )
        let effects = reduce(&playback, event, now: appClock.now, env: env)
        playbackUI.sync(from: playback, restoringOutput: restoringOutput)
        if playbackPosition.seconds != playback.position { playbackPosition.seconds = playback.position }
        if dlna.relay != nil { dlna.interruptedPosition = playback.interruptedPosition }
        for effect in effects { perform(effect) }
    }

    private func perform(_ effect: PlaybackEffect) {
        switch effect {
        case .startOutput(let token, let entry, let resumeAt, let autoplay, let seekToken):
            if playback.capabilities.relay { startDLNAOutput(token: token, entry: entry, resumeAt: resumeAt) }
            else if let url = playableURL(for: entry.track) { startMacOutput(url, token: token, at: resumeAt, autoplay: autoplay, seekToken: seekToken) }
        case .cancelStart: _ = dlna.cancelStart()
        case .stopOutput: stopMacOutput(); stopRelay()
        case .awaitOutputStop(let token, let stopPrevious):
            let previous = previousRendererForStop; previousRendererForStop = nil
            Task { [weak self] in
                guard let self else { return }
                await self.dlna.whenIdle()
                if stopPrevious, let previous { _ = try? await previous.call(.stop) }
                self.dispatch(.outputStopCompleted(token: token))
            }
        case .sendOutputCommand(let token, let cmdToken, let action): sendDLNACommand(token: token, commandToken: cmdToken, action: action)
        case .pauseLocal: player.pause(); macUpcoming?.overlap?.pause()
        case .resumeLocal:
            guard renderer == nil, !playback.capabilities.relay else { return }
            enforceMacAudioMute(on: player)
            player.play()
            if fadeBeginning != nil, let overlap = macUpcoming?.overlap {
                enforceMacAudioMute(on: overlap)
                overlap.play()
            }
        case .seekLocal(let token, let seekToken, let target):
            guard renderer == nil, !playback.capabilities.relay else { return }
            seekMacOutput(token: token, seekToken: seekToken, target: target)
        case .bindLocalToken(let token):
            guard renderer == nil, !playback.capabilities.relay else { return }
            macActiveToken = token
        case .pollOutput(let token): pollDLNAOutput(token: token)
        case .checkTransferFault(let token): checkDLNATransferFault(token: token)
        case .syncNextIfNeeded: if let device = renderer, dlna.hasQueueUpdate { Task { await updateReceiverQueue(device) } }
        case .prepareNext(let entry): if playback.capabilities.relay { prepareNextCast(entry) } else { prepareMacUpcoming(entry) }
        case .clearNext: clearMacUpcoming(); dlna.clearUpcoming()
        case .syncNextOnOutput(let token, let cmdToken):
            guard let device = renderer else { return }
            Task { [weak self] in
                guard let self else { return }
                await self.dlna.updateQueue(on: device)
                self.dispatch(.commandSucceeded(token: token, commandToken: cmdToken))
            }
        case .adoptRelayHandoff(let entryID):
            if let armed = dlna.armed, armed.entry.id == entryID, dlna.adopt(armed.upcoming) {
                lastObservedTransferFault = .distantPast
            }
        case .setRelayPaused(let paused): dlna.relay?.setPaused(paused)
        case .noteRelayProgress: dlna.relay?.noteReceiverProgress()
        case .prewakeReceiver: if let device = renderer { dlna.scheduleWake(device) }
        case .resetWake: dlna.resetWake()
        case .scheduleTimer(let id, let delay):
            timers[id]?.cancel()
            timers[id] = Task { [weak self, appClock] in
                do { try await appClock.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.timers[id] = nil
                self.dispatch(.timerFired(id))
            }
        case .cancelTimer(let id): timers[id]?.cancel(); timers[id] = nil
        case .scheduleSleepResume(let token): scheduleSleepResume(token: token)
        case .cancelSleepResume: sleepResumeTask?.cancel(); sleepResumeTask = nil
        case .updateWakeLock(let held): dlna.wakeLock.update(casting: held)
        case .syncIndicator(let pos, let at, let advancing, let easing): playbackPosition.syncIndicator(to: pos, at: at, advancing: advancing, easing: easing)
        case .saveCheckpoint(let force): savePlaybackCheckpoint(force: force)
        case .recordListening(let track): recordListening(track)
        case .scrobbleListen(let track): reportPlay(track, submission: true)
        case .recordSampleDiagnostic(let sample, let expected, let onArmed):
            PlaybackDiagnostics.shared.record(.receiverSample, stream: onArmed ? dlna.armed?.relay.traceID : dlna.relay?.traceID,
                                              sample: sample, expected: expected)
        case .recordPollFailedDiagnostic: PlaybackDiagnostics.shared.record(.receiverPollFailed, stream: dlna.relay?.traceID)
        case .captureDropout(let trigger): captureDropout(trigger)
        case .setNotice(let message): notice = message
        case .clearNoticeIfMatching(let message): if notice == message { notice = nil }
        case .openQueue: showQueue = true
        case .prepareAutoplay: prepareAutoplay()
        case .resetAutoplay: resetAutoplayTask()
        }
    }

    func cancelAllPlaybackTimers() {
        for (_, task) in timers { task.cancel() }
        timers.removeAll()
    }

    // MARK: - Playback Controls (thin event dispatchers)

    func play(_ tracks: [Track], at index: Int = 0) { dispatch(.request(.catalog(tracks, index: index, openQueue: false))) }
    func shuffle(_ tracks: [Track]) { play(tracks.shuffled()) }
    func enqueue(_ tracks: [Track], next: Bool = false) {
        let ordered = shuffleEnabled && !next ? tracks.shuffled() : tracks
        dispatch(.enqueue(ordered, next: next))
    }
    func addNext(_ track: Track) { enqueue([track], next: true) }
    func changeUpcoming(_ id: UUID, by offset: Int?) { dispatch(.changeUpcoming(id, by: offset)) }
    func moveUpcoming(_ id: UUID, before targetID: UUID) { dispatch(.moveUpcoming(id, before: targetID)) }
    func clearUpcomingQueue() { dispatch(.clearUpcoming) }
    func toggleAutoplay() { autoplayEnabled.toggle() }
    func cycleRepeat() { dispatch(.cycleRepeat) }
    func toggleShuffle() { dispatch(.toggleShuffle) }
    func startRadio(_ seed: Track) {
        guard seed.localURL == nil, server != nil else { return }
        dispatch(.request(.catalog([seed], index: 0, openQueue: true)))
    }
    func requestPlayback(_ choice: PlaybackRequest) { dispatch(.request(choice)) }
    func toggle() { dispatch(.toggle(relayNeedsRestart: dlna.relay?.needsRestartAfterPause == true)) }
    func previous() { dispatch(.previous) }
    func next() { dispatch(.next) }
    func seek(_ seconds: Double) { dispatch(.seek(seconds)) }

    func adjustVolume(by amount: Double) {
        if playback.capabilities.volume {
            if let receiverVolume { changeReceiverVolume(receiverVolume + amount) }
        } else if renderer == nil {
            volume = min(1, max(0, volume + amount))
        }
    }

    func playableURL(for track: Track) -> URL? {
        if let file = track.localURL {
            guard files.contains(where: { $0.id == track.id }),
                  FileManager.default.isReadableFile(atPath: file.path) else { return nil }
            return file
        }
        return server?.url("stream", ["id": track.id])
    }

    private func clearRemotePlayback() {
        previousRendererForStop = renderer
        dispatch(.clearRemotePlayback)
    }

    private func restorePlaybackCheckpoint() {
        guard playbackQueue.entries.isEmpty, var snapshot = pendingCheckpoint,
              snapshot.serverID == server?.historyKey else { return }
        pendingCheckpoint = nil
        restoringCheckpoint = true
        defer { restoringCheckpoint = false }
        let imported = Set(files.map(\.id))
        let includesServerTracks = snapshot.serverID != nil
        snapshot.queue.removeUnavailable { track in
            if let local = track.localURL {
                return imported.contains(track.id) && FileManager.default.isReadableFile(atPath: local.path)
            }
            return includesServerTracks
        }
        dispatch(.restoreCheckpoint(snapshot))
    }

    func savePlaybackCheckpoint(force: Bool = true) {
        guard persistsCheckpoint, !restoringCheckpoint,
              pendingCheckpoint == nil || !queue.isEmpty else { return }
        let now = appClock.now
        if !force, let lastCheckpointWrite, lastCheckpointWrite.duration(to: now) < .seconds(5) { return }
        let containsServerTracks = queue.contains { $0.track.localURL == nil }
        guard !containsServerTracks || server != nil else { return }
        let snapshot = PlaybackCheckpoint(queue: playbackQueue, serverID: containsServerTracks ? server?.historyKey : nil,
            position: PlaybackDiagnostics.validPosition(position) ?? 0, repeatMode: repeatMode, shuffle: shuffleEnabled)
        pendingCheckpoint = nil
        lastCheckpointWrite = now
        checkpointWriteGeneration &+= 1
        let generation = checkpointWriteGeneration
        if force {
            settings.playbackCheckpoint = snapshot
        } else {
            Task { [weak self] in
                guard let data = await Task.detached(priority: .utility, operation: {
                    try? JSONEncoder().encode(snapshot)
                }).value, let self, self.checkpointWriteGeneration == generation else { return }
                self.settings.setPlaybackCheckpointData(data)
            }
        }
    }

    private func recordListening(_ track: Track) {
        guard track.localURL == nil, let server else { return }
        history.removeAll { $0.id == track.id }
        history.insert(track, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
        settings.setHistory(history, forServerKey: server.historyKey)
        reportPlay(track, submission: false)
    }

    private func reportPlay(_ track: Track, submission: Bool) {
        guard reportsPlays, track.localURL == nil, let server else { return }
        Task.detached(priority: .utility) { await server.scrobble(track.id, submission: submission) }
    }

    // MARK: - Thin Mac (AVQueuePlayer) Adapter

    private func attachMacObservers() {
        currentItemObserver = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.adoptGaplessItem() }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.06, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.renderer == nil, let token = self.macActiveToken,
                      self.macCurrentItem != nil else { return }
                self.adoptGaplessItem()
                let time = self.player.currentTime().seconds
                let duration = self.player.currentItem?.duration.seconds
                self.dispatch(.localTimeObserved(token: token, position: time, duration: duration))
                self.applyCrossfade(at: time)
            }
        }
        playbackObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.renderer == nil, let token = self.macActiveToken else { return }
                let status = self.player.timeControlStatus
                self.dispatch(.localTimeControlChanged(token: token, isPlaying: status != .paused,
                                                       isActivelyPlaying: status == .playing))
            }
        }
        rateObserver = player.observe(\.rate, options: [.new]) { [weak self] observed, _ in
            guard observed.rate != 0 else { return }
            Task { @MainActor in
                guard let self, self.player === observed,
                      self.renderer != nil || self.macCurrentItem == nil,
                      observed.rate != 0 else { return }
                observed.pause()
            }
        }
    }

    func stopMacOutput() {
        player.currentItem?.cancelPendingSeeks()
        player.pause()
        clearMacUpcoming()
        itemObserver = nil
        player.removeAllItems()
        player.replaceCurrentItem(with: nil)
        player.pause()
        macCurrentItem = nil
        macActiveToken = nil
    }

    private func performMacSeek(to target: Double, token: PlaybackToken, seekToken: PlaybackToken) {
        let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.dispatch(.localSeekCompleted(token: token, seekToken: seekToken, position: self.player.currentTime().seconds))
            }
        }
    }

    private static func makeMacPlayer(items: [AVPlayerItem] = [], audioOutputEnabled: Bool) -> AVQueuePlayer {
        let player = items.isEmpty ? AVQueuePlayer() : AVQueuePlayer(items: items)
        if !audioOutputEnabled {
            player.isMuted = true
            player.volume = 0
        }
        return player
    }

    private func enforceMacAudioMute(on target: AVPlayer) {
        guard !audioOutputEnabled else { return }
        target.isMuted = true
        target.volume = 0
    }

    private func startMacOutput(_ url: URL, token: PlaybackToken, at time: Double, autoplay: Bool, seekToken: PlaybackToken?) {
        guard renderer == nil, !playback.capabilities.relay else { return }
        clearMacUpcoming(); macActiveToken = token; updateMacVolume()
        let item = AVPlayerItem(url: url)
        configureEqualizer(for: item); macCurrentItem = item; observeMacItem(item, token: token)
        player.removeAllItems(); player.insert(item, after: nil)
        if time > 0, let seekToken { performMacSeek(to: time, token: token, seekToken: seekToken) }
        enforceMacAudioMute(on: player)
        if autoplay { player.play() } else { player.pause() }
    }

    private func seekMacOutput(token: PlaybackToken, seekToken: PlaybackToken, target: Double) {
        let midCrossfade = fadeBeginning != nil
        if midCrossfade { clearMacUpcoming() }
        if macCurrentItem != nil { performMacSeek(to: target, token: token, seekToken: seekToken) }
        else { dispatch(.localSeekCompleted(token: token, seekToken: seekToken, position: target)) }
        if midCrossfade { prepareMacUpcoming(playback.nextEntry(automatic: true)) }
    }

    private func macGain(_ track: Track?) -> Float {
        guard audioOutputEnabled else { return 0 }
        let gain = replayGainEnabled ? track?.replayGain?.multiplier ?? 1 : 1
        return Float(min(1, max(0, volume * gain)))
    }

    private func updateMacVolume() {
        guard audioOutputEnabled else {
            enforceMacAudioMute(on: player)
            if let overlap = macUpcoming?.overlap { enforceMacAudioMute(on: overlap) }
            return
        }
        if let fadeBeginning, let overlap = macUpcoming?.overlap, let upcoming = macUpcoming {
            let progress = min(1, max(0, (position - fadeBeginning) / fadeDuration))
            player.volume = macGain(current) * Float(cos(progress * .pi / 2))
            overlap.volume = macGain(upcoming.entry.track) * Float(sin(progress * .pi / 2))
        } else {
            player.volume = macGain(current)
        }
    }

    func clearMacUpcoming() {
        if let pending = macUpcoming {
            if let overlap = pending.overlap { overlap.pause(); overlap.removeAllItems() }
            else if player.currentItem !== pending.item { player.remove(pending.item) }
        }
        macUpcoming = nil; fadeBeginning = nil; player.actionAtItemEnd = .pause; updateMacVolume()
    }

    private func prepareMacUpcoming(_ next: PlaybackQueue.Entry?) {
        guard renderer == nil, let macCurrentItem, player.currentItem === macCurrentItem, macTransition != .standard else { return }
        let crossfade = macTransition == .crossfade && !player.isExternalPlaybackActive
        if let next, let pending = macUpcoming, pending.entry.id == next.id, (pending.overlap != nil) == crossfade { return }
        clearMacUpcoming()
        guard let next, let url = playableURL(for: next.track) else { return }
        let item = AVPlayerItem(url: url)
        configureEqualizer(for: item)
        if crossfade {
            let overlap = Self.makeMacPlayer(items: [item], audioOutputEnabled: audioOutputEnabled)
            overlap.actionAtItemEnd = .pause; overlap.allowsExternalPlayback = false; overlap.volume = 0
            macUpcoming = MacUpcoming(entry: next, item: item, overlap: overlap)
        } else if player.canInsert(item, after: player.currentItem) {
            player.insert(item, after: player.currentItem); player.actionAtItemEnd = .advance
            macUpcoming = MacUpcoming(entry: next, item: item, overlap: nil)
        }
    }

    private func applyCrossfade(at time: Double) {
        guard current != nil, let pending = macUpcoming, let overlap = pending.overlap, time.isFinite else { return }
        if player.isExternalPlaybackActive { prepareMacUpcoming(playback.nextEntry(automatic: true)); return }
        guard player.timeControlStatus == .playing else { return }
        if fadeBeginning == nil {
            let remaining = length - time
            let fade = min(max(1, crossfadeSeconds), max(1, length / 2))
            guard length > 0, remaining <= fade, remaining > 0.25, pending.item.status == .readyToPlay else { return }
            fadeBeginning = time; fadeDuration = remaining
            enforceMacAudioMute(on: overlap)
            overlap.play()
        }
        if overlap.timeControlStatus == .playing { updateMacVolume() }
    }

    private func adoptGaplessItem() {
        guard renderer == nil, let pending = macUpcoming, pending.overlap == nil,
              player.currentItem === pending.item else { return }
        adoptMacItem(pending)
    }

    private func adoptMacItem(_ pending: MacUpcoming) {
        guard let token = macActiveToken else { return }
        macUpcoming = nil; fadeBeginning = nil
        macCurrentItem = pending.item
        let itemTime = pending.item.currentTime().seconds
        dispatch(.localTrackAdopted(token: token, entry: pending.entry, position: itemTime,
                                    isPlaying: player.timeControlStatus == .playing))
        if let newToken = macActiveToken { observeMacItem(pending.item, token: newToken) }
        updateMacVolume()
    }

    private func endMacTrack() {
        if let pending = macUpcoming {
            if pending.overlap == nil {
                if pending.item.status != .failed { return }
            } else if let overlap = pending.overlap, fadeBeginning != nil, overlap.timeControlStatus == .playing {
                if let timeObserver { player.removeTimeObserver(timeObserver) }
                player.pause(); player.removeAllItems()
                player = overlap; player.allowsExternalPlayback = true
                enforceMacAudioMute(on: player)
                attachMacObservers()
                adoptMacItem(pending)
                return
            }
        }
        clearMacUpcoming()
        if let token = macActiveToken { dispatch(.trackEnded(token: token)) }
    }

    private func observeMacItem(_ item: AVPlayerItem, token: PlaybackToken) {
        macStreamDetails = nil
        itemObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            guard status == .readyToPlay || status == .failed else { return }
            Task { @MainActor in
                guard let self, self.macCurrentItem === observed, self.renderer == nil else { return }
                if status == .failed {
                    guard self.player.currentItem === observed else { return }
                    self.dispatch(.localItemFailed(token: token))
                } else if let info = await Self.loadAudioStreamInfo(for: observed.asset) {
                    guard self.macCurrentItem === observed, self.renderer == nil else { return }
                    let local = self.current?.localURL
                    let format = local == nil ? info.codec : self.sourceDetails?.format ?? info.codec
                    var rate = info.kbps
                    if rate == nil, let local, let duration = self.current?.duration,
                       let bytes = try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        rate = AudioStreamDetails.kbps(Double(bytes) * 8 / duration)
                    }
                    self.macStreamDetails = AudioStreamDetails(format: format, kilobitsPerSecond: rate)
                }
            }
        }
    }

    // MARK: - Equalizer & Waveform

    func setEqualizerBand(_ index: Int, gain: Double) {
        guard equalizerGains.indices.contains(index), gain.isFinite else { return }
        equalizerGains[index] = min(12, max(-12, gain))
    }

    func selectEqualizerPreset(_ preset: EqualizerPreset) {
        equalizerGains = preset.gains
        if equalizerEnabled { applyEqualizer() } else { equalizerEnabled = true }
    }

    func applyEqualizer() {
        settings.equalizerGains = equalizerGains
        equalizerRevision += 1
        if let macCurrentItem { configureEqualizer(for: macCurrentItem) }
        if let pending = macUpcoming { configureEqualizer(for: pending.item) }
    }

    private func configureEqualizer(for item: AVPlayerItem) {
        let gains = equalizerGains, revision = equalizerRevision
        guard equalizerEnabled, gains.contains(where: { $0 != 0 }) else { item.audioMix = nil; return }
        Task { @MainActor in
            guard let mix = await Self.makeEqualizerMix(for: item.asset, gains: gains),
                  equalizerRevision == revision,
                  item === macCurrentItem || item === macUpcoming?.item else { return }
            item.audioMix = mix
        }
    }

    func prepareAudioLevels(for request: WaveformRequest) async {
        guard waveformRequest == request, let track = current,
              audioLevels?.request != request || audioLevels?.complete != true else { return }
        if let cached = waveformCache[request] { publishAudioLevels(cached, for: request, complete: true); return }
        let publish: @Sendable (AudioLevelTrace) async -> Void = { [weak self] trace in
            await self?.publishAudioLevels(trace, for: request)
        }
        var usedBufferedOpening = false
        if let relay = dlna.relay {
            let buffered = await relay.waveform(publishPreview: publish)
            if let trace = buffered.trace {
                if buffered.complete { cacheAudioLevels(trace, for: request) }
                publishAudioLevels(trace, for: request, complete: buffered.complete)
                if buffered.complete { return }
                usedBufferedOpening = true
            }
        }
        guard !Task.isCancelled, waveformRequest == request else { return }
        let trace: AudioLevelTrace?
        if let url = track.localURL {
            trace = await AudioLevelTrace.sample(url)
        } else {
            guard let duration = track.duration, duration > 0, duration <= AudioLevelTrace.maximumDuration,
                  let url = request.raw ? server?.url("stream", ["id": track.id, "format": "raw"]) : playableURL(for: track) else { return }
            if let bitRate = track.bitRate, Double(bitRate) * 125 * duration > Double(AudioLevelTrace.maximumBytes) { return }
            if let initial = await AudioLevelTrace.sampleStream(url, publishPreview: usedBufferedOpening ? nil : publish) {
                trace = initial
            } else {
                do { try await appClock.sleep(for: .seconds(3)) } catch { return }
                guard waveformRequest == request else { return }
                trace = await AudioLevelTrace.sampleStream(url)
            }
        }
        if let trace {
            cacheAudioLevels(trace, for: request)
            publishAudioLevels(trace, for: request, complete: true)
        }
    }

    private func cacheAudioLevels(_ trace: AudioLevelTrace, for request: WaveformRequest) {
        if waveformCache[request] == nil {
            waveformCacheOrder.append(request)
            if waveformCacheOrder.count > 64 { waveformCache[waveformCacheOrder.removeFirst()] = nil }
        }
        waveformCache[request] = trace
    }

    private func publishAudioLevels(_ trace: AudioLevelTrace, for request: WaveformRequest, complete: Bool = false) {
        guard !Task.isCancelled, waveformRequest == request,
              complete || audioLevels?.request != request || audioLevels?.complete != true else { return }
        audioLevels = (request, trace, complete)
    }

    // MARK: - Autoplay Fetcher

    private func autoplayHistory(startingWith track: Track) -> [Track] {
        let earlierQueue = queue.prefix(playbackQueue.currentIndex ?? 0).reversed().map(\.track)
        var seen = Set<String>()
        return ([track] + history + earlierQueue).filter { seen.insert($0.id).inserted }
    }

    func prepareAutoplay() {
        guard autoplayEnabled, repeatMode == .off, let track = current, track.localURL == nil, let server else { return }
        let upcoming = queue.dropFirst(firstUpcoming).map(\.track)
        let earlier = queue.prefix(playbackQueue.currentIndex ?? 0).reversed().map(\.track)
        let (tailSeed, context) = RecommendationRanking.queueSeeds(current: track, upcoming: upcoming, earlier: earlier)
        let recent = autoplayHistory(startingWith: track)
        let validPreview = RecommendationRanking.withoutRepeats(autoplayTracks, seed: tailSeed, recent: recent, queued: upcoming)
        if validPreview.count != autoplayTracks.count { dispatch(.autoplayPruned(validPreview)) }
        if autoplaySeed?.id != tailSeed.id && !upcoming.isEmpty {
            autoplayTask?.cancel(); autoplayTask = nil; autoplayLoading = false
            dispatch(.autoplayPruned([]))
        }
        guard autoplayTask == nil, upcoming.count + autoplayTracks.count < 5 else { return }
        autoplaySeed = tailSeed
        let excluded = upcoming + autoplayTracks.map(\.track)
        let limit = 10 - excluded.count
        autoplayLoading = true
        autoplayTask = Task {
            do {
                let suggestions = try await server.relatedTracks(to: tailSeed, context: context,
                                                                 recentlyPlayed: recent, excluding: excluded, limit: limit)
                guard !Task.isCancelled else { return }
                autoplayLoading = false; autoplayTask = nil
                guard let current, current.localURL == nil else { return }
                let queued = queue.dropFirst(firstUpcoming).map(\.track) + autoplayTracks.map(\.track)
                let fresh = RecommendationRanking.withoutRepeats(suggestions, seed: tailSeed,
                    recent: autoplayHistory(startingWith: current), queued: queued)
                dispatch(.autoplayLoaded(Array(fresh.prefix(max(0, 10 - queued.count)))))
            } catch {
                guard !Task.isCancelled else { return }
                autoplayTask = nil; autoplayLoading = false
                dispatch(.autoplayFailed(message: "Autoplay couldn’t load related tracks. \(error.localizedDescription)"))
            }
        }
    }

    private func resetAutoplayTask() {
        autoplayTask?.cancel(); autoplayTask = nil
        autoplayLoading = false; autoplaySeed = nil
    }

    // MARK: - Local Files, Navigation, Server & Library Data

    func importFiles(_ urls: [URL]) async {
        var additions: [Track] = []
        var known = Set(files.map(\.id))
        for url in urls {
            let url = url.standardizedFileURL
            guard known.insert(url.absoluteString).inserted else { continue }
            if let track = await Self.loadLocalTrack(from: url) { additions.append(track) }
        }
        let existing = Set(files.map(\.id))
        files.append(contentsOf: additions.filter { !existing.contains($0.id) })
        saveFiles()
        if !urls.isEmpty && additions.isEmpty { notice = "No new playable audio files were added." }
        navigate(.page(.files))
    }

    func removeLocal(_ track: Track) {
        files.removeAll { $0.id == track.id }
        saveFiles()
    }

    private func saveFiles() {
        settings.localLibrary = files
    }

    nonisolated private static func loadLocalTrack(from url: URL) async -> Track? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { return nil }
        let metadata = (try? await asset.load(.commonMetadata)) ?? []
        var tags: [AVMetadataKey: String] = [:]
        for item in metadata {
            if let key = item.commonKey, let value = try? await item.load(.stringValue) { tags[key] = value }
        }
        let duration = (try? await asset.load(.duration))?.seconds
        return Track(
            id: url.absoluteString, title: tags[.commonKeyTitle] ?? url.deletingPathExtension().lastPathComponent,
            artist: tags[.commonKeyArtist], album: tags[.commonKeyAlbumName],
            duration: duration.flatMap { $0.isFinite ? $0 : nil }
        )
    }

    private static func makeEqualizerMix(for asset: AVAsset, gains: [Double]) async -> AVMutableAudioMix? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { return nil }
        let inputs = tracks.compactMap { track -> AVAudioMixInputParameters? in
            guard let tap = EqualizerTap(gains).makeTap() else { return nil }
            let input = AVMutableAudioMixInputParameters(track: track)
            input.audioTapProcessor = tap
            return input
        }
        guard !inputs.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = inputs
        return mix
    }

    private static func loadAudioStreamInfo(for asset: AVAsset) async -> (codec: String?, kbps: Int?)? {
        guard let audio = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let descriptions = try? await audio.load(.formatDescriptions)
        let estimatedRate = try? await audio.load(.estimatedDataRate)
        let codec = descriptions?.first.flatMap { AudioStreamDetails.codec(CMFormatDescriptionGetMediaSubType($0)) }
        let rate = estimatedRate.flatMap { AudioStreamDetails.kbps(Double($0)) }
        return (codec, rate)
    }

    var section: Page {
        for candidate in [route] + backStack.reversed() {
            if case .page(let page) = candidate { return page }
        }
        return .home
    }

    func navigate(_ next: Route) {
        guard next.key != route.key else { return }
        backStack.append(route); forwardStack = []
        show(next)
    }

    private func show(_ next: Route) {
        navigation.show(next)
    }

    func focusSearch() { searchFocusRequest += 1; navigate(.page(.search)) }

    func openArtist(_ name: String, id: String? = nil, catalogID: UUID? = nil) async {
        let origin = server, from = route
        if let id, !id.isEmpty, origin != nil {
            let artist = artistDirectory.artist(id: id)
                ?? Artist(id: id, name: name, coverArt: nil, albumCount: nil, musicBrainzId: catalogID?.uuidString)
            if case .artist(let current) = route, current.id == artist.id { return }
            navigate(.artist(artist)); return
        }
        if let origin {
            if let known = artistDirectory.artist(named: name) {
                let linked = known.musicBrainzId.flatMap(UUID.init(uuidString:))
                if catalogID == nil || linked == nil || linked == catalogID {
                    if case .artist(let current) = route, current.id == known.id { return }
                    navigate(.artist(known)); return
                }
            }
            let results = try? await origin.request("search3", [
                "query": name, "artistCount": "50", "albumCount": "0", "songCount": "0"
            ], timeout: 5).searchResult3?.artist
            guard !Task.isCancelled, server?.historyKey == origin.historyKey, route == from else { return }
            let matchingID = catalogID.flatMap { id in results?.first { $0.musicBrainzId.flatMap(UUID.init(uuidString:)) == id } }
            let target = ReleaseCatalog.normalizedName(name)
            let exact = results?.filter { ReleaseCatalog.normalizedName($0.name) == target } ?? []
            let artists = exact.filter { artist in
                guard let catalogID, let linked = artist.musicBrainzId.flatMap(UUID.init(uuidString:)) else { return true }
                return linked == catalogID
            }
            if let artist = matchingID ?? (artists.count == 1 ? artists.first : nil) {
                if case .artist(let current) = route, current.id == artist.id { return }
                navigate(.artist(artist)); return
            }
        }
        if let catalogID {
            NSWorkspace.shared.open(URL(string: "https://musicbrainz.org/artist/" + catalogID.uuidString.lowercased())!)
        } else {
            searchText = name; focusSearch()
        }
    }

    @discardableResult
    func loadArtistDirectory(refresh: Bool = false) async throws -> ArtistDirectory {
        guard let server else { return .empty }
        let key = server.historyKey
        if !refresh, artistDirectoryServerKey == key {
            return artistDirectory
        }
        if !refresh, let pending = artistDirectoryTask, pending.serverKey == key {
            return try await pending.task.value
        }
        let task = Task<ArtistDirectory, Error> {
            let reply = try await server.request("getArtists")
            let raw = reply.artists?.index?.flatMap(\.artist) ?? []
            return ArtistDirectory(rawArtists: raw)
        }
        artistDirectoryTask = (key, task)
        do {
            let directory = try await task.value
            if artistDirectoryTask?.serverKey == key { artistDirectoryTask = nil }
            if self.server?.historyKey == key {
                artistDirectory = directory
                artistDirectoryServerKey = key
            }
            return directory
        } catch {
            if artistDirectoryTask?.serverKey == key { artistDirectoryTask = nil }
            throw error
        }
    }

    func updateArtistDirectory(with rawArtists: [Artist], for origin: Server) {
        guard server?.historyKey == origin.historyKey else { return }
        artistDirectory = ArtistDirectory(rawArtists: rawArtists)
        artistDirectoryServerKey = origin.historyKey
    }

    func loadArtistPage(for artist: Artist) async throws -> Server.ArtistPageContent {
        guard let server else { return Server.ArtistPageContent(artist: artist, albums: []) }
        if artistDirectoryServerKey != server.historyKey {
            _ = try? await loadArtistDirectory()
        }
        try Task.checkCancellation()
        return try await server.artistPage(for: artist, directory: artistDirectory)
    }

    /// Loads an artist's discography and top songs concurrently so both render together without layout shift.
    func loadArtistInitial(for artist: Artist, topSongsTimeout: TimeInterval = 2.5) async throws -> ArtistInitialContent {
        guard let server else { return ArtistInitialContent(artist: artist, albums: [], topSongs: []) }
        let originKey = server.historyKey
        if artistDirectoryServerKey != originKey {
            _ = try? await loadArtistDirectory()
        }
        try Task.checkCancellation()
        let directory = artistDirectory
        let canonical = directory.artist(id: artist.id) ?? artist
        async let pageTask = server.artistPage(for: canonical, directory: directory)
        async let topSongsTask = server.topSongs(for: canonical, timeout: topSongsTimeout)
        let page = try await pageTask
        let topSongs = await topSongsTask
        try Task.checkCancellation()
        return ArtistInitialContent(artist: page.artist, albums: page.albums, topSongs: topSongs)
    }

    /// Loads Home's primary sections concurrently so Recently Played, Recently Added, and Playlists appear together.
    func loadHomeInitial() async -> HomeSnapshot {
        guard let server else {
            return HomeSnapshot(recentAlbums: [], newestAlbums: [], playlists: [], playlistsFailed: false,
                                newestError: nil, historySignature: [], playlistRevision: playlistRevision)
        }
        let historySnapshot = history
        let historySignature = Array(historySnapshot.prefix(48).map(\.id))
        let currentPlaylistRevision = playlistRevision
        async let recentTask = server.recentlyPlayedAlbums(from: historySnapshot)
        async let newestTask: Result<[Album], Error> = {
            do {
                let reply = try await server.request("getAlbumList2", ["type": "newest", "size": "9"], timeout: 5)
                return .success(reply.albumList2?.album ?? [])
            } catch {
                return .failure(error)
            }
        }()
        async let playlistsTask: Result<[MusicPlaylist], Error> = {
            do {
                return .success(try await server.request("getPlaylists").playlists?.playlist ?? [])
            } catch {
                return .failure(error)
            }
        }()
        let recent = await recentTask
        let newestResult = await newestTask
        let playlistsResult = await playlistsTask
        let newestAlbums: [Album]
        let newestError: String?
        switch newestResult {
        case .success(let items):
            newestAlbums = items
            newestError = nil
        case .failure(let error):
            newestAlbums = []
            newestError = (error is CancellationError) ? nil : error.localizedDescription
        }
        let playlists: [MusicPlaylist]
        let playlistsFailed: Bool
        switch playlistsResult {
        case .success(let items):
            playlists = items
            playlistsFailed = false
        case .failure:
            playlists = []
            playlistsFailed = !Task.isCancelled
        }
        let snapshot = HomeSnapshot(
            recentAlbums: recent,
            newestAlbums: newestAlbums,
            playlists: playlists,
            playlistsFailed: playlistsFailed,
            newestError: newestError,
            historySignature: historySignature,
            playlistRevision: currentPlaylistRevision
        )
        if !Task.isCancelled, self.server?.historyKey == server.historyKey {
            cachedHome = snapshot
            if !playlistsFailed { cachedPlaylists = playlists }
        }
        return snapshot
    }

    func cachedArtistPage(for artist: Artist) -> ArtistPageSnapshot? {
        guard let server else { return nil }
        let key = server.historyKey + "|" + artist.id
        guard let entry = artistPageCache[key],
              entry.loadedAt.duration(to: appClock.now) < Self.artistCacheTTL else { return nil }
        return entry
    }

    func storeArtistPageSnapshot(_ snapshot: ArtistPageSnapshot, for artistID: String, serverKey: String? = nil) {
        let activeKey = serverKey ?? server?.historyKey
        guard let activeKey, server?.historyKey == activeKey else { return }
        let key = activeKey + "|" + artistID
        if artistPageCache[key] == nil, artistPageCache.count >= Self.artistCacheCapacity,
           let oldest = artistPageCache.min(by: { $0.value.loadedAt < $1.value.loadedAt })?.key {
            artistPageCache[oldest] = nil
        }
        artistPageCache[key] = snapshot
    }

    func updateCachedHome(recentAlbums: [Album]? = nil, newestAlbums: [Album]? = nil,
                          playlists: [MusicPlaylist]? = nil, playlistsFailed: Bool? = nil,
                          historySignature: [String]? = nil, playlistRevision: Int? = nil) {
        guard server != nil else { return }
        let current = cachedHome ?? HomeSnapshot(recentAlbums: [], newestAlbums: [], playlists: [], playlistsFailed: false,
                                                 newestError: nil, historySignature: [], playlistRevision: -1)
        cachedHome = HomeSnapshot(
            recentAlbums: recentAlbums ?? current.recentAlbums,
            newestAlbums: newestAlbums ?? current.newestAlbums,
            playlists: playlists ?? current.playlists,
            playlistsFailed: playlistsFailed ?? current.playlistsFailed,
            newestError: current.newestError,
            historySignature: historySignature ?? current.historySignature,
            playlistRevision: playlistRevision ?? current.playlistRevision
        )
    }

    func cacheAlbums(_ items: [Album]) { if server != nil { cachedAlbums = items } }
    func cacheSongs(_ items: [Track]) { if server != nil { cachedSongs = items } }
    func cachePlaylists(_ items: [MusicPlaylist]) { if server != nil { cachedPlaylists = items } }
    func cacheGenres(_ items: [LibraryGenre]) { if server != nil { cachedGenres = items } }
    func cacheDecades(_ items: [Int]) { if server != nil { cachedDecades = items } }
    func cacheDirectories(_ items: [Artist]) { if server != nil { cachedDirectories = items } }
    func cacheFavorites(_ items: [Track]) { if server != nil { cachedFavorites = items } }

    private func clearPageCaches() {
        artistPageCache.removeAll()
        cachedHome = nil
        cachedAlbums = nil
        cachedSongs = nil
        cachedPlaylists = nil
        cachedGenres = nil
        cachedDecades = nil
        cachedDirectories = nil
        cachedFavorites = nil
    }

    func goBack() { guard let previous = backStack.popLast() else { return }; forwardStack.append(route); show(previous) }
    func goForward() { guard let next = forwardStack.popLast() else { return }; backStack.append(route); show(next) }

    func restore() async {
        guard !attemptedRestore else { return }
        attemptedRestore = true; session.connectionPhase = .readingSavedPassword
        defer { session.connectionPhase = .idle }
        do {
            let saved = try await Task.detached { try SavedServer.read() }.value
            if server == nil { profile = saved }
        } catch {
            if server == nil { notice = error.localizedDescription }
        }
        session.connectionPhase = .connecting
        guard !Task.isCancelled, let profile, server == nil else { return }
        await reconnectProfile(profile)
    }

    func reconnectSavedServer() async {
        guard let profile, server == nil, !restoring else { return }
        session.connectionPhase = .connecting; notice = nil
        defer { session.connectionPhase = .idle }
        await reconnectProfile(profile)
    }

    private func reconnectProfile(_ profile: Server) async {
        notice = nil
        do {
            let ping = try await profile.pingForReconnect(clock: appClock)
            try Task.checkCancellation()
            apply(profile, name: ping.type)
        } catch is CancellationError { return }
        catch { notice = "Couldn’t reconnect to the saved server. \(error.localizedDescription)" }
    }

    func connect(_ candidate: Server, remember: Bool) async throws {
        guard !restoring else { throw MusicError(message: "Wait for the current server connection to finish.") }
        session.connectionPhase = .connecting; defer { session.connectionPhase = .idle }
        let ping = try await candidate.request("ping")
        try Task.checkCancellation()
        guard !outputBusy else { throw MusicError(message: "Wait for the current playback change to finish.") }
        if remember {
            try await Task.detached { try SavedServer.save(candidate) }.value
            profile = candidate
        }
        apply(candidate, name: ping.type)
        navigate(.page(.home))
    }

    func loadOtherServers() async {
        do {
            let servers = try await Task.detached { try SavedServer.additional() }.value
            otherServers = servers.filter { $0.historyKey != profile?.historyKey }
        } catch { notice = "Couldn’t load the other saved servers. \(error.localizedDescription)" }
    }

    func switchServer(_ selected: Server) async {
        guard !restoring, !outputBusy else { return }
        session.connectionPhase = .connecting; defer { session.connectionPhase = .idle }
        do {
            let ping = try await selected.pingForReconnect(clock: appClock)
            try Task.checkCancellation()
            guard !outputBusy else { throw MusicError(message: "Wait for the current playback change to finish.") }
            try await Task.detached { try SavedServer.save(selected) }.value
            profile = selected
            apply(selected, name: ping.type)
            navigate(.page(.home))
        } catch { notice = "Couldn’t switch music servers. \(error.localizedDescription)" }
    }

    func forget(_ selected: Server) async throws {
        guard !restoring else { throw MusicError(message: "Wait for the current server connection to finish.") }
        session.connectionPhase = .connecting; defer { session.connectionPhase = .idle }
        try await Task.detached { try SavedServer.forget(selected) }.value
        if profile?.historyKey == selected.historyKey { profile = nil }
        otherServers.removeAll { $0.historyKey == selected.historyKey }
    }

    func disconnect() {
        guard server != nil, !outputBusy else { return }
        server = nil; serverName = nil; clearHomeReleases(); clearArtistDirectory(); clearPageCaches()
        history = []; favoriteOverrides = [:]; ratingOverrides = [:]
        clearRemotePlayback(); resetNavigation(); revision += 1
    }

    private func apply(_ candidate: Server, name: String?) {
        if server != nil { clearRemotePlayback(); resetNavigation() }
        serverName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if serverName?.isEmpty == true { serverName = nil }
        server = candidate; clearHomeReleases(); clearArtistDirectory(); clearPageCaches()
        history = settings.history(forServerKey: candidate.historyKey)
        favoriteOverrides = [:]; ratingOverrides = [:]; notice = nil
        restorePlaybackCheckpoint(); revision += 1
    }

    private func clearArtistDirectory() {
        artistDirectoryTask?.task.cancel()
        artistDirectoryTask = nil
        artistDirectoryServerKey = nil
        artistDirectory = .empty
    }

    private func clearHomeReleases() {
        homeReleaseScan = nil; homeReleases = []
        session.homeReleaseScanPhase = .idle()
    }

    func loadHomeReleases(refresh: Bool = false, settings overrideSettings: Settings? = nil,
                          lookup: @escaping ReleaseLookup = { artists, server, albums in
        try await ReleaseCatalog.shared.recentReleases(for: artists, on: server, ownedAlbums: albums)
    }) async {
        guard let server, !checkingHomeReleases else { return }
        let store = overrideSettings ?? self.settings
        let scan = UUID()
        homeReleaseScan = scan
        session.homeReleaseScanPhase = .scanning(checked: 0, total: 0)
        defer {
            if homeReleaseScan == scan {
                if Task.isCancelled {
                    session.homeReleaseScanPhase = .idle(incomplete: true)
                } else if session.homeReleaseScanPhase.isScanning {
                    session.homeReleaseScanPhase = .idle(incomplete: false)
                }
            }
        }

        let cached = store.releaseSnapshot(ReleaseSnapshot.self, forServerKey: server.historyKey)
        let savedReleases = cached?.releases.filter { $0.date.isRecent() } ?? []
        if homeReleases.isEmpty { homeReleases = HomeRelease.merge(albums: [], catalog: savedReleases) }

        async let owned = try? server.newLibraryReleases()
        async let index = try? server.request("getArtists")
        let local = await owned
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        if let local { homeReleases = HomeRelease.merge(albums: local, catalog: homeReleases.compactMap(\.catalog)) }
        guard let reply = await index else {
            if homeReleaseScan == scan && !Task.isCancelled { session.homeReleaseScanPhase = .idle(incomplete: true) }
            return
        }
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        let rawArtists = reply.artists?.index?.flatMap(\.artist) ?? []
        updateArtistDirectory(with: rawArtists, for: server)
        let artists = rawArtists.filter {
            let name = ReleaseCatalog.normalizedName($0.name)
            return !name.isEmpty && name != "various artists" && name != "[unknown]"
        }
        func key(_ artist: Artist) -> String { "\(artist.id)|\(artist.musicBrainzId ?? artist.name)" }
        let artistKeys = Set(artists.map(key)).sorted()
        let sameArtists = cached?.artists == artistKeys
        let former = sameArtists ? savedReleases : []
        let progress = sameArtists ? cached?.progress : nil
        if cached != nil && !sameArtists {
            homeReleases = HomeRelease.merge(albums: local ?? homeReleases.compactMap(\.album).filter { $0.releaseDate.isRecent() }, catalog: [])
        }
        if !refresh, let cached, sameArtists, progress == nil, Date.now.timeIntervalSince(cached.savedAt) < 21600 {
            session.homeReleaseScanPhase = .idle(incomplete: local == nil); return
        }

        let priority = Set(history.prefix(30).compactMap(\.artist).map(ReleaseCatalog.normalizedName))
            .union((local ?? []).compactMap(\.artist).map(ReleaseCatalog.normalizedName))
        let ordered = artists
            .map { ($0, priority.contains(ReleaseCatalog.normalizedName($0.name))) }
            .sorted { $0.1 != $1.1 ? $0.1 : $0.0.name.localizedStandardCompare($1.0.name) == .orderedAscending }
            .map(\.0)

        let scanStarted = Date.now
        let albums = local ?? homeReleases.compactMap(\.album).filter { $0.releaseDate.isRecent() }
        var remaining = (progress?.remaining ?? Set(artistKeys)).intersection(artistKeys)
        var planned = remaining
        let outstanding = ordered.filter { planned.remove(key($0)) != nil }
        let batches = stride(from: 0, to: outstanding.count, by: 40).map { Array(outstanding[$0..<min($0 + 40, outstanding.count)]) }
        var releases = progress?.matches.filter { $0.date.isRecent() } ?? []
        session.homeReleaseScanPhase = .scanning(checked: artistKeys.count - remaining.count, total: artistKeys.count)

        func saveProgress() async {
            var seen = Set<UUID>()
            releases = releases.filter { seen.insert($0.id).inserted }
            let visible = remaining.isEmpty ? releases : releases + former
            homeReleases = HomeRelease.merge(albums: albums, catalog: visible)
            seen.removeAll()
            let snapshot = ReleaseSnapshot(artists: artistKeys, savedAt: .now,
                releases: visible.filter { seen.insert($0.id).inserted },
                progress: remaining.isEmpty ? nil : .init(remaining: remaining, matches: releases))
            if let data = await Task.detached(priority: .utility, operation: {
                try? JSONEncoder().encode(snapshot)
            }).value {
                store.setReleaseSnapshotData(data, forServerKey: server.historyKey)
            }
        }

        func collect(_ batches: [[Artist]]) async -> [[Artist]] {
            var failed: [[Artist]] = []
            await withTaskGroup(of: ([Artist], [ArtistRelease]?).self) { group in
                var pending = batches.makeIterator()
                func submit(_ batch: [Artist]) {
                    group.addTask { (batch, try? await lookup(batch, server, albums)) }
                }
                for _ in 0..<2 { if let batch = pending.next() { submit(batch) } }
                for await (batch, entries) in group {
                    guard homeReleaseScan == scan, !Task.isCancelled else { group.cancelAll(); return }
                    if let entries {
                        releases += entries
                        remaining.subtract(batch.map(key))
                        session.homeReleaseScanPhase = .scanning(checked: artistKeys.count - remaining.count, total: artistKeys.count)
                        await saveProgress()
                    } else {
                        failed.append(batch)
                    }
                    if let next = pending.next() { submit(next) }
                }
            }
            return failed
        }

        await saveProgress()
        let failed = await collect(batches)
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        if !failed.isEmpty, failed.count < batches.count {
            let retryBatches = failed.flatMap { batch -> [[Artist]] in
                let mid = max(1, batch.count / 2)
                return [Array(batch.prefix(mid)), Array(batch.dropFirst(mid))].filter { !$0.isEmpty }
            }
            _ = await collect(retryBatches)
        }
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        session.homeReleaseScanPhase = .idle(incomplete: !remaining.isEmpty || local == nil)
        let covered = artistKeys.count - remaining.count
        let seconds = Date.now.timeIntervalSince(scanStarted)
        Logger(subsystem: "local.teacup.player", category: "releases").notice(
            "Release scan covered \(covered, privacy: .public)/\(artistKeys.count, privacy: .public) artists in \(seconds, privacy: .public) seconds"
        )
    }

    private func resetNavigation() {
        navigation.reset()
    }

    var savableQueue: [Track] {
        let active = queue.dropFirst(playbackQueue.currentIndex ?? 0).map(\.track)
        return server != nil && active.allSatisfy { $0.localURL == nil } ? active : []
    }

    func saveQueue(_ tracks: [Track], as name: String) async {
        guard let server else { return }
        do {
            try await createPlaylist(tracks, as: name, on: server)
            notice = "Saved “\(name)” to Playlists."
        } catch { notice = "Couldn’t save the playlist. \(error.localizedDescription)" }
    }

    func createPlaylist(_ tracks: [Track], as name: String, on server: Server) async throws {
        guard self.server?.historyKey == server.historyKey else {
            throw MusicError(message: "Reconnect to the playlist’s music server.")
        }
        try await server.savePlaylist(name, tracks: tracks)
        if self.server?.historyKey == server.historyKey {
            cachedPlaylists = nil
            playlistRevision += 1
        }
    }

    func addToPlaylist(_ track: Track, playlist: MusicPlaylist) async throws {
        guard let server, track.localURL == nil else {
            throw MusicError(message: "Connect to the song’s music server to add it to a playlist.")
        }
        _ = try await server.request("updatePlaylist", form: [
            URLQueryItem(name: "playlistId", value: playlist.id),
            URLQueryItem(name: "songIdToAdd", value: track.id)
        ])
        if self.server?.historyKey == server.historyKey {
            cachedPlaylists = nil
            playlistRevision += 1
        }
    }

    func setFavorite(_ track: Track, to value: Bool) async {
        let previous = favoriteOverrides[track.id]
        await annotate(track, endpoint: value ? "star" : "unstar", parameters: ["id": track.id],
                       optimistic: { favoriteOverrides[track.id] = value },
                       update: {
                           cachedFavorites = nil
                           favoriteRevision += 1
                       },
                       revert: { favoriteOverrides[track.id] = previous })
    }

    func setRating(_ track: Track, to value: Int) async {
        let previous = ratingOverrides[track.id]
        await annotate(track, endpoint: "setRating", parameters: ["id": track.id, "rating": String(value)],
                       optimistic: { ratingOverrides[track.id] = value },
                       update: {},
                       revert: { ratingOverrides[track.id] = previous })
    }

    private func annotate(_ track: Track, endpoint: String, parameters: [String: String],
                          optimistic: @MainActor () -> Void, update: @MainActor () -> Void, revert: @MainActor () -> Void) async {
        guard let server, track.localURL == nil else { return }
        let key = server.historyKey + track.id
        guard songMutations.insert(key).inserted else { return }
        defer { songMutations.remove(key) }
        optimistic()
        do {
            _ = try await server.request(endpoint, parameters)
            if self.server?.historyKey == server.historyKey { update() }
        } catch {
            if self.server?.historyKey == server.historyKey { revert() }
            notice = "Couldn’t update the song. \(error.localizedDescription)"
        }
    }

    var activeMacPlayers: [AVPlayer] {
        [player] + (macUpcoming?.overlap.map { [$0] } ?? [])
    }
}

func clock(_ time: Double?) -> String {
    guard let time, time.isFinite, time >= 0 else { return "–:––" }
    let seconds = Int(min(time, 86_400_000))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}
