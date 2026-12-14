import AppKit
import AVFoundation
import AVKit
import CoreAudio
import CryptoKit
import Darwin
import ImageIO
import OSLog
import Security
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class PlaybackPosition: ObservableObject {
    @Published var seconds = 0.0
    private var indicatorClock = PlayingIndicatorClock()
    private var indicatorAdvancing = false
    var liveIndicator: (@MainActor () -> (position: Double, advancing: Bool)?)?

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

@MainActor final class Library: ObservableObject {
    enum MacTransition: String, CaseIterable, Identifiable {
        case standard = "Standard", gapless = "Gapless", crossfade = "Crossfade"
        var id: Self { self }
    }

    typealias RepeatMode = PlaybackQueue.RepeatMode

    enum Page: String, CaseIterable, Identifiable {
        case home = "Home", search = "Search", artists = "Artists", albums = "Albums"
        case songs = "Songs", files = "Local Files", settings = "Settings"
        case genres = "Genres", playlists = "Playlists", favorites = "Favorites", history = "History"
        case decades = "Decades", folders = "Folders", browse = "Browse"
        var id: Self { self }
        var icon: String {
            switch self {
            case .home: "house"
            case .search: "magnifyingglass"
            case .artists: "person.2"
            case .albums: "square.stack"
            case .songs: "music.note"
            case .genres: "guitars"
            case .playlists: "music.note.list"
            case .favorites: "heart"
            case .history: "clock.arrow.circlepath"
            case .decades: "calendar"
            case .folders: "folder.fill"
            case .browse: "square.grid.2x2"
            case .files: "folder"
            case .settings: "gearshape"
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
            case .page(let page): .page(page)
            case .album(let album): .album(album.id)
            case .artist(let artist): .artist(artist.id)
            case .playlist(let playlist): .playlist(playlist.id)
            case .genre(let genre): .genre(genre.id)
            case .decade(let year): .decade(year)
            case .directory(let id, _): .directory(id)
            case .newReleases: .newReleases
            }
        }

        var title: String {
            switch self {
            case .page(let page): page.rawValue
            case .album(let album): album.name
            case .artist(let artist): artist.name
            case .playlist(let playlist): playlist.name
            case .genre(let genre): genre.value
            case .decade(let year): "\(year)s"
            case .directory(_, let title): title
            case .newReleases: "New Releases"
            }
        }

        var needsServer: Bool {
            switch self {
            case .page(.home), .page(.search), .page(.files), .page(.settings), .page(.browse): false
            default: true
            }
        }
    }

    @Published private(set) var route = Route.page(.home)
    @Published private(set) var recentRoutes: [Route] = [.page(.home)]
    @Published private(set) var backStack: [Route] = []
    @Published private(set) var forwardStack: [Route] = []
    @Published private(set) var profile: Server?
    @Published private(set) var otherServers: [Server] = []
    @Published private(set) var restoring = false
    @Published private(set) var readingSavedPassword = false
    var connectionStatus: String { readingSavedPassword ? "Reading saved password…" : "Connecting…" }
    @Published private(set) var revision = 0
    @Published private(set) var playlistRevision = 0
    @Published private(set) var history: [Track] = []
    @Published private(set) var homeReleases: [HomeRelease] = []
    @Published private(set) var checkingHomeReleases = false
    @Published private(set) var homeReleasesIncomplete = false
    @Published private(set) var homeReleaseProgress: (checked: Int, total: Int)?
    private var homeReleaseScan: UUID?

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

    @Published private(set) var favoriteOverrides: [String: Bool] = [:]
    @Published private(set) var favoriteRevision = 0
    @Published private(set) var ratingOverrides: [String: Int] = [:]
    private var songMutations = Set<String>()
    @Published var files: [Track] = []
    @Published var searchText = ""
    @Published private(set) var searchFocusRequest = 0
    @Published var notice: String?
    @Published var dropoutCapture: Result<URL, Error>?
    @Published var capturingDropout = false
    var pendingDropoutReports: Set<PlaybackDiagnostics.Trigger> = []
    var canMarkDropout: Bool { renderer != nil && current != nil && !capturingDropout }
    @Published var server: Server?
    @Published private(set) var serverName: String?
    @Published private(set) var playbackQueue = PlaybackQueue()
    var queue: [PlaybackQueue.Entry] { playbackQueue.entries }
    private var index: Int? { playbackQueue.currentIndex }
    @Published var playing = false { didSet { updateCastWakeLock() } }
    // Position changes frequently during playback. Only displays of the playback clock subscribe.
    let playbackPosition = PlaybackPosition()
    var position: Double {
        get { playbackPosition.seconds }
        set {
            guard newValue != playbackPosition.seconds else { return }
            playbackPosition.seconds = newValue
            if current != nil { savePlaybackCheckpoint(force: false) }
            if listenTracker.advance(to: newValue, length: length, playing: playing) { reportPlay(submission: true) }
        }
    }
    @Published var length = 0.0
    @Published var volume = 0.8 { didSet { updateMacVolume() } }
    @Published var replayGainEnabled = UserDefaults.standard.bool(forKey: "mac-replay-gain") {
        didSet {
            UserDefaults.standard.set(replayGainEnabled, forKey: "mac-replay-gain")
            updateMacVolume()
        }
    }
    @Published var reportsPlays: Bool = UserDefaults.standard.object(forKey: "report-plays") as? Bool ?? true {
        didSet { UserDefaults.standard.set(reportsPlays, forKey: "report-plays") }
    }
    @Published var showQueue = false
    @Published var autoplayEnabled: Bool = UserDefaults.standard.object(forKey: "autoplay-enabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoplayEnabled, forKey: "autoplay-enabled")
            if autoplayEnabled {
                prepareAutoplay()
            } else {
                resetAutoplay()
            }
            prepareNextCast()
            prepareMacUpcoming()
        }
    }
    @Published var repeatMode: RepeatMode = .off {
        didSet {
            prepareAutoplay()
            prepareNextCast()
            prepareMacUpcoming()
            savePlaybackCheckpoint()
        }
    }
    @Published var macTransition = MacTransition(rawValue: UserDefaults.standard.string(forKey: "mac-transition") ?? "") ?? .gapless {
        didSet {
            UserDefaults.standard.set(macTransition.rawValue, forKey: "mac-transition")
            clearMacUpcoming()
            prepareMacUpcoming()
        }
    }
    @Published var equalizerEnabled = UserDefaults.standard.bool(forKey: "equalizer-enabled") {
        didSet {
            UserDefaults.standard.set(equalizerEnabled, forKey: "equalizer-enabled")
            applyEqualizer()
        }
    }
    @Published var equalizerGains: [Double] = {
        let gains = UserDefaults.standard.array(forKey: "equalizer-bands") as? [Double] ?? []
        return gains.count == EqualizerTap.frequencies.count ? gains : Array(repeating: 0, count: EqualizerTap.frequencies.count)
    }()
    private var equalizerRevision = 0
    @Published var crossfadeSeconds = UserDefaults.standard.object(forKey: "mac-crossfade") as? Double ?? 4 {
        didSet { UserDefaults.standard.set(crossfadeSeconds, forKey: "mac-crossfade") }
    }
    @Published private(set) var shuffleEnabled = false
    @Published private(set) var autoplayTracks: [RelatedTrack] = []
    @Published private(set) var autoplayLoading = false
    private var autoplaySeed: Track?
    private var autoplayTask: Task<Void, Never>?
    var waitingForAutoplay = false

    static let selectedOutputKey = "selected-dlna-output"
    static let selectedOutputAddressKey = "selected-dlna-description"
    var preferredOutput = UserDefaults.standard.string(forKey: Library.selectedOutputKey)
    @Published var restoringOutput = false
    @Published var renderer: DLNARenderer? { didSet { updateCastWakeLock() } }
    @Published var verifiedOutputs: [DLNARenderer] = []
    static let knownOutputKey = "known-dlna-output-addresses"
    var outputVerifiedAt: [String: ContinuousClock.Instant] = [:]

    var outputs: [DLNARenderer] {
        let now = appClock.now
        return verifiedOutputs.filter { device in
            outputVerifiedAt[device.rememberedID].map { $0.duration(to: now) < .seconds(8) } ?? false
        }
    }
    @Published var scanningOutputs = false
    var lastOutputScan: ContinuousClock.Instant?
    @Published var outputError: String?
    @Published var outputBusy = false
    @Published var outputCommandQuiet = false
    var expectedTransportState: (playing: Bool, until: ContinuousClock.Instant)?
    var expectedSeekPosition: (target: Double, until: ContinuousClock.Instant)?
    var deferringPlaybackRequests = false
    var pendingPlaybackRequest: PlaybackRequest?

    enum PlaybackRequest {
        case catalog([Track], index: Int, openQueue: Bool)
        case current(UUID, pause: Bool)
        case next(skipping: Int)
        case history(Track)
        case queued(UUID)
        case autoplay(PlaybackQueue.Entry)
    }
    @Published var preparingCast = false { didSet { updateCastWakeLock() } }
    let appClock: any AppClock
    let dlna: DLNAPlaybackSession
    @Published var receiverVolume: Double?
    var receiverVolumeRange: DLNAVolumeRange?
    var confirmedReceiverVolume: Int?
    var pendingReceiverVolume: Int?
    var receiverVolumeSettlingUntil: ContinuousClock.Instant?
    var volumeMonitor: Task<Void, Never>?
    var volumeWriter: Task<Void, Never>?
    var player = AVQueuePlayer()
    private struct MacUpcoming {
        let entry: PlaybackQueue.Entry
        let item: AVPlayerItem
        let overlap: AVQueuePlayer?
    }
    private var macUpcoming: MacUpcoming?
    private var macCurrentItem: AVPlayerItem?
    var macSeekToken = 0
    var macSeeking = false
    @Published private var macStreamDetails: AudioStreamDetails?
    private var fadeBeginning: Double?
    private var fadeDuration = 0.0
    private var currentItemObserver: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    var sleepObservers: [NSObjectProtocol] = []
    var sleepPause: (entry: UUID, began: ContinuousClock.Instant)?
    var sleepResume: Task<Void, Never>?
    /// After a longer sleep the music stays paused, as local playback does.
    var sleepResumeLimit = Duration.seconds(300)
    private var itemObserver: NSKeyValueObservation?
    @Published private var audioLevels: (request: WaveformRequest, trace: AudioLevelTrace, complete: Bool)?
    private var waveformCache: [WaveformRequest: AudioLevelTrace] = [:]
    private var waveformCacheOrder: [WaveformRequest] = []
    private let persistenceQueue = DispatchQueue(label: "local.teacup.persistence", qos: .utility)
    private var playbackObserver: NSKeyValueObservation?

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

    func prepareAudioLevels(for request: WaveformRequest) async {
        guard waveformRequest == request, let track = current,
              audioLevels?.request != request || audioLevels?.complete != true else { return }
        if let cached = waveformCache[request] {
            publishAudioLevels(cached, for: request, complete: true)
            return
        }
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
                  let url = request.raw
                      ? server?.url("stream", ["id": track.id, "format": "raw"])
                      : playableURL(for: track) else { return }
            if let bitRate = track.bitRate,
               Double(bitRate) * 125 * duration > Double(AudioLevelTrace.maximumBytes) { return }
            let initial = await AudioLevelTrace.sampleStream(url, publishPreview: usedBufferedOpening ? nil : publish)
            if let initial { trace = initial }
            else {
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
            if waveformCacheOrder.count > 64 {
                let evicted = waveformCacheOrder.removeFirst()
                waveformCache[evicted] = nil
            }
        }
        waveformCache[request] = trace
    }

    private func publishAudioLevels(_ trace: AudioLevelTrace, for request: WaveformRequest, complete: Bool = false) {
        guard !Task.isCancelled, waveformRequest == request,
              complete || audioLevels?.request != request || audioLevels?.complete != true else { return }
        audioLevels = (request, trace, complete)
    }
    private let checkpointDefaults: UserDefaults?
    private var pendingCheckpoint: PlaybackCheckpoint?
    private var restoringCheckpoint = false
    private var lastCheckpointWrite: ContinuousClock.Instant?
    private var attemptedRestore = false
    var recordedCurrentTrack = false
    var listenTracker = ListenTracker()
    var current: Track? { playbackQueue.current?.track }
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
            let rate = current.duration.flatMap { AudioStreamDetails.kbps(Double(relay.byteCount) * 8 / $0) }
            return AudioStreamDetails(format: sourceDetails?.format, kilobitsPerSecond: rate)
        }
        return macCurrentItem == nil ? nil : macStreamDetails
    }

    var firstUpcoming: Int { playbackQueue.firstUpcoming }

    var autoplayPreview: ArraySlice<RelatedTrack> {
        guard repeatMode == .off else { return [] }
        return autoplayTracks.prefix(max(0, 10 - (queue.count - firstUpcoming)))
    }
    var macAudioPlayer: AVPlayer { player }
    var canStartPlayback: Bool { (!outputBusy || preparingCast) && !restoringOutput }
    var canSelectOutput: Bool { !outputBusy || preparingCast }
    var canRequestPlayback: Bool { canStartPlayback || deferringPlaybackRequests }
    private var pendingSkipCount: Int {
        if case let .next(skipping) = pendingPlaybackRequest { return skipping + 1 }
        return 0
    }
    var canAdvance: Bool {
        canRequestPlayback && nextPlaybackEntry(automatic: false, skipping: pendingSkipCount) != nil
    }

    init(checkpointDefaults: UserDefaults? = nil, clock: any AppClock = ContinuousClock()) {
        self.appClock = clock
        self.dlna = DLNAPlaybackSession(clock: clock)
        self.checkpointDefaults = checkpointDefaults
        pendingCheckpoint = checkpointDefaults?.data(forKey: PlaybackCheckpoint.key)
            .flatMap { try? JSONDecoder().decode(PlaybackCheckpoint.self, from: $0) }
        restoringOutput = preferredOutput != nil
        if let data = UserDefaults.standard.data(forKey: "local-library"),
           let tracks = try? JSONDecoder().decode([Track].self, from: data) { files = tracks }
        updateMacVolume()
        playbackPosition.liveIndicator = { [weak self] in
            guard let self, self.renderer == nil, let item = self.macCurrentItem,
                  self.player.currentItem === item else { return nil }
            if self.macSeeking { return (self.position, false) }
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
        playbackQueue = snapshot.queue
        length = current?.duration ?? 0
        let restoredPosition = PlaybackDiagnostics.validPosition(snapshot.position) ?? 0
        position = current == nil ? 0 : (length > 0 ? min(length, restoredPosition) : restoredPosition)
        repeatMode = snapshot.repeatMode
        shuffleEnabled = snapshot.shuffle
    }

    func savePlaybackCheckpoint(force: Bool = true) {
        guard let checkpointDefaults, !restoringCheckpoint,
              pendingCheckpoint == nil || !queue.isEmpty else { return }
        let now = appClock.now
        if !force, let lastCheckpointWrite, lastCheckpointWrite.duration(to: now) < .seconds(5) { return }
        let containsServerTracks = queue.contains { $0.track.localURL == nil }
        guard !containsServerTracks || server != nil else { return }
        let snapshot = PlaybackCheckpoint(queue: playbackQueue, serverID: containsServerTracks ? server?.historyKey : nil,
            position: PlaybackDiagnostics.validPosition(position) ?? 0, repeatMode: repeatMode, shuffle: shuffleEnabled)
        pendingCheckpoint = nil
        lastCheckpointWrite = now
        if force {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            checkpointDefaults.set(data, forKey: PlaybackCheckpoint.key)
        } else {
            let defaultsBox = UncheckedSendableBox(checkpointDefaults)
            persistenceQueue.async {
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                defaultsBox.value.set(data, forKey: PlaybackCheckpoint.key)
            }
        }
    }

    private func attachMacObservers() {
        currentItemObserver = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.adoptGaplessItem() }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.06, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.renderer == nil, !self.outputBusy, self.macCurrentItem != nil else { return }
                self.adoptGaplessItem()
                guard !self.macSeeking else { return }
                let time = self.player.currentTime().seconds
                if time.isFinite { self.position = max(0, time) }
                self.applyCrossfade(at: time)
                if let duration = self.player.currentItem?.duration.seconds,
                   duration.isFinite, duration > 0, duration != self.length {
                    self.length = duration
                }
            }
        }
        playbackObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.renderer == nil, !self.outputBusy else { return }
                let status = self.player.timeControlStatus
                if self.playing != (status != .paused) { self.playing = status != .paused }
                if status == .playing { self.recordListening() }
            }
        }
    }

    func importFiles(_ urls: [URL]) async {
        var additions: [Track] = []
        var known = Set(files.map(\.id))
        for url in urls {
            let url = url.standardizedFileURL
            guard known.insert(url.absoluteString).inserted else { continue }
            if let track = await Self.loadLocalTrack(from: url) {
                additions.append(track)
            }
        }
        let existing = Set(files.map(\.id))
        files.append(contentsOf: additions.filter { !existing.contains($0.id) })
        saveFiles()
        if urls.count > 0 && additions.isEmpty { notice = "No new playable audio files were added." }
        navigate(.page(.files))
    }

    func removeLocal(_ track: Track) {
        files.removeAll { $0.id == track.id }
        saveFiles()
    }

    private func saveFiles() {
        if let data = try? JSONEncoder().encode(files) { UserDefaults.standard.set(data, forKey: "local-library") }
    }

    // Keep AVFoundation asset loading nonisolated so non-Sendable AVAssetTrack/AVMetadataItem
    // values on macOS 15 SDK never cross into MainActor.
    nonisolated private static func loadLocalTrack(from url: URL) async -> Track? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { return nil }
        let metadata = (try? await asset.load(.commonMetadata)) ?? []
        var tags: [AVMetadataKey: String] = [:]
        for item in metadata {
            if let key = item.commonKey, let value = try? await item.load(.stringValue) {
                tags[key] = value
            }
        }
        let duration = (try? await asset.load(.duration))?.seconds
        return Track(
            id: url.absoluteString, title: tags[.commonKeyTitle] ?? url.deletingPathExtension().lastPathComponent,
            artist: tags[.commonKeyArtist], album: tags[.commonKeyAlbumName],
            duration: duration.flatMap { $0.isFinite ? $0 : nil }
        )
    }

    nonisolated private static func makeEqualizerMix(
        for asset: UncheckedSendableBox<AVAsset>, gains: [Double]
    ) async -> UncheckedSendableBox<AVMutableAudioMix>? {
        guard let tracks = try? await asset.value.loadTracks(withMediaType: .audio), !tracks.isEmpty else { return nil }
        let inputs = tracks.compactMap { track -> AVAudioMixInputParameters? in
            guard let tap = EqualizerTap(gains).makeTap() else { return nil }
            let input = AVMutableAudioMixInputParameters(track: track)
            input.audioTapProcessor = tap
            return input
        }
        guard !inputs.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = inputs
        return UncheckedSendableBox(mix)
    }

    nonisolated private static func loadAudioStreamInfo(
        for asset: UncheckedSendableBox<AVAsset>
    ) async -> (codec: String?, kbps: Int?)? {
        guard let audio = try? await asset.value.loadTracks(withMediaType: .audio).first else { return nil }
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
        backStack.append(route)
        forwardStack = []
        show(next)
    }

    private func show(_ next: Route) {
        recentRoutes.removeAll { $0.key == next.key }
        recentRoutes.append(next)
        if recentRoutes.count > 8 { recentRoutes.removeFirst() }
        route = next
    }

    func focusSearch() {
        searchFocusRequest += 1
        navigate(.page(.search))
    }

    func openArtist(_ name: String, id: String? = nil, catalogID: UUID? = nil) async {
        let origin = server
        let from = route
        if let id, !id.isEmpty, origin != nil {
            let artist = Artist(id: id, name: name, coverArt: nil, albumCount: nil, musicBrainzId: catalogID?.uuidString)
            if case .artist(let current) = route, current.id == artist.id { return }
            navigate(.artist(artist))
            return
        }

        if let origin {
            let results = try? await origin.request("search3", [
                "query": name, "artistCount": "50", "albumCount": "0", "songCount": "0"
            ], timeout: 5).searchResult3?.artist
            guard !Task.isCancelled, server?.historyKey == origin.historyKey, route == from else { return }
            let matchingID = catalogID.flatMap { id in
                results?.first { $0.musicBrainzId.flatMap(UUID.init(uuidString:)) == id }
            }
            let target = ReleaseCatalog.normalizedName(name)
            let exact = results?.filter { ReleaseCatalog.normalizedName($0.name) == target } ?? []
            let artists = exact.filter { artist in
                guard let catalogID, let linked = artist.musicBrainzId.flatMap(UUID.init(uuidString:)) else { return true }
                return linked == catalogID
            }
            if let artist = matchingID ?? (artists.count == 1 ? artists.first : nil) {
                if case .artist(let current) = route, current.id == artist.id { return }
                navigate(.artist(artist))
                return
            }
        }
        if let catalogID {
            let url = URL(string: "https://musicbrainz.org/artist/" + catalogID.uuidString.lowercased())!
            NSWorkspace.shared.open(url)
        } else {
            searchText = name
            focusSearch()
        }
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(route)
        show(previous)
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(route)
        show(next)
    }

    func restore() async {
        guard !attemptedRestore else { return }
        attemptedRestore = true
        restoring = true
        readingSavedPassword = true
        do {
            let saved = try await Task.detached { try SavedServer.read() }.value
            if server == nil { profile = saved }
        } catch {
            if server == nil { notice = error.localizedDescription }
        }
        readingSavedPassword = false
        restoring = false
        if !Task.isCancelled { await reconnectSavedServer() }
    }

    func reconnectSavedServer() async {
        guard let profile, server == nil, !restoring else { return }
        restoring = true
        notice = nil
        defer { restoring = false }
        do {
            let ping = try await profile.pingForReconnect(clock: appClock)
            try Task.checkCancellation()
            apply(profile, name: ping.type)
        } catch is CancellationError {
            return
        } catch {
            notice = "Couldn’t reconnect to the saved server. \(error.localizedDescription)"
        }
    }

    func connect(_ candidate: Server, remember: Bool) async throws {
        guard !restoring else { throw MusicError(message: "Wait for the current server connection to finish.") }
        restoring = true
        defer { restoring = false }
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
        } catch {
            notice = "Couldn’t load the other saved servers. \(error.localizedDescription)"
        }
    }

    func switchServer(_ selected: Server) async {
        guard !restoring, !outputBusy else { return }
        restoring = true
        defer { restoring = false }
        do {
            let ping = try await selected.pingForReconnect(clock: appClock)
            try Task.checkCancellation()
            guard !outputBusy else { throw MusicError(message: "Wait for the current playback change to finish.") }
            try await Task.detached { try SavedServer.save(selected) }.value
            profile = selected
            apply(selected, name: ping.type)
            navigate(.page(.home))
        } catch {
            notice = "Couldn’t switch music servers. \(error.localizedDescription)"
        }
    }

    func forget(_ selected: Server) async throws {
        guard !restoring else { throw MusicError(message: "Wait for the current server connection to finish.") }
        restoring = true
        defer { restoring = false }
        try await Task.detached { try SavedServer.forget(selected) }.value
        if profile?.historyKey == selected.historyKey { profile = nil }
        otherServers.removeAll { $0.historyKey == selected.historyKey }
    }

    func disconnect() {
        guard server != nil, !outputBusy else { return }
        server = nil
        serverName = nil
        clearHomeReleases()
        history = []
        favoriteOverrides = [:]
        ratingOverrides = [:]
        clearRemotePlayback()
        resetNavigation()
        revision += 1
    }

    private func apply(_ candidate: Server, name: String?) {
        if server != nil {
            clearRemotePlayback()
            resetNavigation()
        }
        serverName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if serverName?.isEmpty == true { serverName = nil }
        server = candidate
        clearHomeReleases()
        history = UserDefaults.standard.data(forKey: candidate.historyKey)
            .flatMap { try? JSONDecoder().decode([Track].self, from: $0) } ?? []
        favoriteOverrides = [:]
        ratingOverrides = [:]
        notice = nil
        restorePlaybackCheckpoint()
        revision += 1
    }

    private func clearHomeReleases() {
        homeReleaseScan = nil
        homeReleases = []
        checkingHomeReleases = false
        homeReleasesIncomplete = false
        homeReleaseProgress = nil
    }

    func loadHomeReleases(refresh: Bool = false, defaults: UserDefaults = .standard,
                          lookup: @escaping ReleaseLookup = { artists, server, albums in
        try await ReleaseCatalog.shared.recentReleases(for: artists, on: server, ownedAlbums: albums)
    }) async {
        guard let server, !checkingHomeReleases else { return }
        let scan = UUID()
        homeReleaseScan = scan
        checkingHomeReleases = true
        homeReleasesIncomplete = false
        homeReleaseProgress = nil
        defer {
            if homeReleaseScan == scan {
                if Task.isCancelled { homeReleasesIncomplete = true }
                checkingHomeReleases = false
                homeReleaseProgress = nil
            }
        }

        let cacheKey = "new-release-albums:" + server.historyKey
        let cached = defaults.data(forKey: cacheKey)
            .flatMap { try? JSONDecoder().decode(ReleaseSnapshot.self, from: $0) }
        let savedReleases = cached?.releases.filter { $0.date.isRecent() } ?? []
        if homeReleases.isEmpty {
            homeReleases = HomeRelease.merge(albums: [], catalog: savedReleases)
        }

        async let owned = try? server.newLibraryReleases()
        async let index = try? server.request("getArtists")
        let local = await owned
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        if let local {
            let visibleCatalog = homeReleases.compactMap(\.catalog)
            homeReleases = HomeRelease.merge(albums: local, catalog: visibleCatalog)
        }
        guard let reply = await index else {
            if homeReleaseScan == scan && !Task.isCancelled { homeReleasesIncomplete = true }
            return
        }
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        let artists = (reply.artists?.index?.flatMap(\.artist) ?? []).filter {
            let name = ReleaseCatalog.normalizedName($0.name)
            return !name.isEmpty && name != "various artists" && name != "[unknown]"
        }
        func key(_ artist: Artist) -> String { "\(artist.id)|\(artist.musicBrainzId ?? artist.name)" }
        let artistKeys = Set(artists.map(key)).sorted()
        let sameArtists = cached?.artists == artistKeys
        let former = sameArtists ? savedReleases : []
        let progress = sameArtists ? cached?.progress : nil
        if cached != nil && !sameArtists {
            let visibleAlbums = local ?? homeReleases.compactMap(\.album).filter { $0.releaseDate.isRecent() }
            homeReleases = HomeRelease.merge(albums: visibleAlbums, catalog: [])
        }
        if !refresh, let cached, sameArtists, progress == nil, Date.now.timeIntervalSince(cached.savedAt) < 21600 {
            homeReleasesIncomplete = local == nil
            return
        }

        let priority = Set(history.prefix(30).compactMap(\.artist).map(ReleaseCatalog.normalizedName))
            .union((local ?? []).compactMap(\.artist).map(ReleaseCatalog.normalizedName))
        let ordered = artists
            .map { ($0, priority.contains(ReleaseCatalog.normalizedName($0.name))) }
            .sorted {
                if $0.1 != $1.1 { return $0.1 }
                return $0.0.name.localizedStandardCompare($1.0.name) == .orderedAscending
            }
            .map(\.0)

        let scanStarted = Date.now
        let albums = local ?? homeReleases.compactMap(\.album).filter { $0.releaseDate.isRecent() }
        var remaining = (progress?.remaining ?? Set(artistKeys)).intersection(artistKeys)
        var planned = remaining
        let outstanding = ordered.filter { planned.remove(key($0)) != nil }
        let batchSize = 40
        let batches = stride(from: 0, to: outstanding.count, by: batchSize).map {
            Array(outstanding[$0..<min($0 + batchSize, outstanding.count)])
        }
        var releases = progress?.matches.filter { $0.date.isRecent() } ?? []
        homeReleaseProgress = (artistKeys.count - remaining.count, artistKeys.count)

        func saveProgress() async {
            var seen = Set<UUID>()
            releases = releases.filter { seen.insert($0.id).inserted }
            let visible = (remaining.isEmpty ? releases : releases + former)
            homeReleases = HomeRelease.merge(albums: albums, catalog: visible)
            seen.removeAll()
            let snapshot = ReleaseSnapshot(artists: artistKeys, savedAt: .now,
                releases: visible.filter { seen.insert($0.id).inserted },
                progress: remaining.isEmpty ? nil : .init(remaining: remaining, matches: releases))
            let defaultsBox = UncheckedSendableBox(defaults)
            await withCheckedContinuation { continuation in
                persistenceQueue.async {
                    if let data = try? JSONEncoder().encode(snapshot) { defaultsBox.value.set(data, forKey: cacheKey) }
                    continuation.resume()
                }
            }
        }

        func collect(_ batches: [[Artist]]) async -> [[Artist]] {
            var failed: [[Artist]] = []
            await withTaskGroup(of: ([Artist], [ArtistRelease]?).self) { group in
                var pending = batches.makeIterator()
                func submit(_ batch: [Artist]) {
                    group.addTask {
                        let entries = try? await lookup(batch, server, albums)
                        return (batch, entries)
                    }
                }
                for _ in 0..<2 { if let batch = pending.next() { submit(batch) } }
                for await (batch, entries) in group {
                    guard homeReleaseScan == scan, !Task.isCancelled else {
                        group.cancelAll()
                        return
                    }
                    if let entries {
                        releases += entries
                        remaining.subtract(batch.map(key))
                        homeReleaseProgress = (artistKeys.count - remaining.count, artistKeys.count)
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
            // Retry only the unfinished part, in smaller queries.
            let retryBatches = failed.flatMap { batch -> [[Artist]] in
                let middle = max(1, batch.count / 2)
                return [Array(batch.prefix(middle)), Array(batch.dropFirst(middle))].filter { !$0.isEmpty }
            }
            _ = await collect(retryBatches)
        }
        guard homeReleaseScan == scan, !Task.isCancelled else { return }
        homeReleasesIncomplete = !remaining.isEmpty || local == nil
        let coveredArtists = artistKeys.count - remaining.count
        let seconds = Date.now.timeIntervalSince(scanStarted)
        Logger(subsystem: "local.teacup.player", category: "releases").notice(
            "Release scan covered \(coveredArtists, privacy: .public)/\(artistKeys.count, privacy: .public) artists in \(seconds, privacy: .public) seconds"
        )
    }

    private func resetNavigation() {
        backStack = []
        forwardStack = []
        recentRoutes = [.page(.home)]
        route = .page(.home)
    }

    var savableQueue: [Track] {
        let active = queue.dropFirst(index ?? 0).map(\.track)
        return server != nil && active.allSatisfy { $0.localURL == nil } ? active : []
    }

    func saveQueue(_ tracks: [Track], as name: String) async {
        guard let server else { return }
        do {
            try await createPlaylist(tracks, as: name, on: server)
            notice = "Saved “\(name)” to Playlists."
        } catch {
            notice = "Couldn’t save the playlist. \(error.localizedDescription)"
        }
    }

    func createPlaylist(_ tracks: [Track], as name: String, on server: Server) async throws {
        guard self.server?.historyKey == server.historyKey else {
            throw MusicError(message: "Reconnect to the playlist’s music server.")
        }
        try await server.savePlaylist(name, tracks: tracks)
        if self.server?.historyKey == server.historyKey { playlistRevision += 1 }
    }

    func addToPlaylist(_ track: Track, playlist: MusicPlaylist) async throws {
        guard let server, track.localURL == nil else {
            throw MusicError(message: "Connect to the song’s music server to add it to a playlist.")
        }
        _ = try await server.request("updatePlaylist", form: [
            URLQueryItem(name: "playlistId", value: playlist.id),
            URLQueryItem(name: "songIdToAdd", value: track.id)
        ])
        if self.server?.historyKey == server.historyKey { playlistRevision += 1 }
    }

    func setFavorite(_ track: Track, to value: Bool) async {
        let previous = favoriteOverrides[track.id]
        await annotate(track, endpoint: value ? "star" : "unstar", parameters: ["id": track.id], optimistic: {
            favoriteOverrides[track.id] = value
        }, update: {
            favoriteRevision += 1
        }, revert: {
            favoriteOverrides[track.id] = previous
        })
    }

    func setRating(_ track: Track, to value: Int) async {
        let previous = ratingOverrides[track.id]
        await annotate(track, endpoint: "setRating", parameters: ["id": track.id, "rating": String(value)], optimistic: {
            ratingOverrides[track.id] = value
        }, update: {}, revert: {
            ratingOverrides[track.id] = previous
        })
    }

    private func annotate(_ track: Track, endpoint: String, parameters: [String: String],
                          optimistic: @MainActor () -> Void,
                          update: @MainActor () -> Void,
                          revert: @MainActor () -> Void) async {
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

    func recordListening() {
        guard !recordedCurrentTrack, let track = current, track.localURL == nil, let server else { return }
        recordedCurrentTrack = true
        history.removeAll { $0.id == track.id }
        history.insert(track, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: server.historyKey)
        }
        reportPlay(submission: false)
    }

    private func reportPlay(submission: Bool) {
        guard reportsPlays, let track = current, track.localURL == nil, let server else { return }
        Task.detached(priority: .utility) { await server.scrobble(track.id, submission: submission) }
    }

    private func clearRemotePlayback() {
        guard queue.contains(where: { $0.track.localURL == nil }) else { return }
        clearSleepPause()
        resetAutoplay()
        clearNextCast()
        stopRelay()
        if let renderer {
            outputBusy = true
            Task {
                _ = try? await renderer.call("Stop")
                outputBusy = false
            }
        }
        clearMacUpcoming()
        macSeekToken += 1
        macSeeking = false
        player.pause()
        playing = false
        player.removeAllItems()
        macCurrentItem = nil
        playbackQueue = PlaybackQueue()
        recordedCurrentTrack = false
        listenTracker = ListenTracker()
        position = 0
        playbackPosition.syncIndicator(to: 0, advancing: false, easing: false)
        length = 0
        savePlaybackCheckpoint()
    }

    func play(_ tracks: [Track], at index: Int = 0) {
        requestPlayback(.catalog(tracks, index: index, openQueue: false))
    }

    func enqueue(_ tracks: [Track], next: Bool = false) {
        guard !tracks.isEmpty else { return }
        let shouldStart = waitingForAutoplay
        resetAutoplay()
        let additions = shuffleEnabled && !next ? tracks.shuffled() : tracks
        playbackQueue.insert(additions.map { PlaybackQueue.Entry(track: $0) }, next: next)
        savePlaybackCheckpoint()
        showQueue = true
        if shouldStart { advanceQueue(automatic: false) }
        else {
            prepareAutoplay()
            prepareNextCast()
            prepareMacUpcoming()
        }
    }

    func addNext(_ track: Track) {
        enqueue([track], next: true)
    }

    func changeUpcoming(_ id: UUID, by offset: Int?) {
        guard playbackQueue.changeUpcoming(id, by: offset) else { return }
        savePlaybackCheckpoint()
        resetAutoplay()
        prepareAutoplay()
        prepareNextCast()
        prepareMacUpcoming()
    }

    func moveUpcoming(_ id: UUID, before targetID: UUID) {
        guard playbackQueue.moveUpcoming(id, before: targetID) else { return }
        savePlaybackCheckpoint()
        resetAutoplay()
        prepareAutoplay()
        prepareNextCast()
        prepareMacUpcoming()
    }

    func clearUpcomingQueue() {
        guard playbackQueue.clearUpcoming() else { return }
        savePlaybackCheckpoint()
        resetAutoplay()
        prepareAutoplay()
        prepareNextCast()
        prepareMacUpcoming()
    }

    func toggleAutoplay() {
        autoplayEnabled.toggle()
    }

    func cycleRepeat() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    func toggleShuffle() {
        shuffleEnabled.toggle()
        if shuffleEnabled { playbackQueue.shuffleUpcoming() }
        savePlaybackCheckpoint()
        guard shuffleEnabled else { return }
        resetAutoplay()
        prepareAutoplay()
        prepareNextCast()
        prepareMacUpcoming()
    }

    func startRadio(_ seed: Track) {
        guard seed.localURL == nil, server != nil else { return }
        requestPlayback(.catalog([seed], index: 0, openQueue: true))
    }

    func requestPlayback(_ choice: PlaybackRequest) {
        if deferringPlaybackRequests {
            pendingPlaybackRequest = choice
            return
        }
        guard canStartPlayback else { return }
        switch choice {
        case .catalog(let tracks, let index, let openQueue):
            guard tracks.indices.contains(index), let url = playableURL(for: tracks[index]) else { return }
            resetAutoplay()
            playbackQueue.replace(with: tracks, startingAt: index, shuffle: shuffleEnabled)
            start(queue[index], url: url)
            if openQueue { showQueue = true }
        case .current(let id, let pause):
            guard playbackQueue.currentID == id, (playing || preparingCast) != pause else { return }
            toggle()
        case .next(let offset):
            advanceQueue(automatic: false, skipping: offset)
        case .history(let track):
            replayFromHistory(track)
        case .queued(let id):
            guard let target = playbackQueue.index(of: id) else { return }
            if id != playbackQueue.currentID { start(queue[target]) }
            else if !playing && !preparingCast { toggle() }
        case .autoplay(let entry):
            if let offset = autoplayTracks.firstIndex(where: { $0.entry.id == entry.id }) {
                playAutoplayTrack(at: offset)
            } else if playbackQueue.index(of: entry.id) != nil {
                requestPlayback(.queued(entry.id))
            } else {
                replayFromHistory(entry.track)
            }
        }
    }

    private func replayFromHistory(_ track: Track) {
        guard canStartPlayback, let url = playableURL(for: track) else { return }
        resetAutoplay()
        let entry = PlaybackQueue.Entry(track: track)
        playbackQueue.insert([entry], next: true)
        start(entry, url: url)
    }

    private func start(_ entry: PlaybackQueue.Entry) {
        guard canStartPlayback, let url = playableURL(for: entry.track) else { return }
        start(entry, url: url)
    }

    func playableURL(for track: Track) -> URL? {
        if let file = track.localURL {
            guard files.contains(where: { $0.id == track.id }),
                  FileManager.default.isReadableFile(atPath: file.path) else {
                notice = "This audio file is no longer available."
                return nil
            }
            return file
        }
        return server?.url("stream", ["id": track.id])
    }

    private func start(_ entry: PlaybackQueue.Entry, url: URL) {
        guard playbackQueue.select(entry.id) else { return }
        clearSleepPause()
        recordedCurrentTrack = false
        listenTracker = ListenTracker()
        waitingForAutoplay = false
        length = entry.track.duration ?? 0
        position = 0
        playbackPosition.syncIndicator(to: 0, advancing: false, easing: false)
        savePlaybackCheckpoint()
        if let renderer {
            cast(entry.track, origin: url, to: renderer)
        } else {
            startMac(url, at: 0)
        }
        prepareAutoplay()
    }

    func setEqualizerBand(_ index: Int, gain: Double) {
        guard equalizerGains.indices.contains(index), gain.isFinite else { return }
        equalizerGains[index] = min(12, max(-12, gain))
    }

    func selectEqualizerPreset(_ preset: EqualizerPreset) {
        equalizerGains = preset.gains
        if equalizerEnabled { applyEqualizer() }
        else { equalizerEnabled = true }
    }

    func applyEqualizer() {
        UserDefaults.standard.set(equalizerGains, forKey: "equalizer-bands")
        equalizerRevision += 1
        if let macCurrentItem { configureEqualizer(for: macCurrentItem) }
        if let pending = macUpcoming { configureEqualizer(for: pending.item) }
    }

    private func configureEqualizer(for item: AVPlayerItem) {
        let gains = equalizerGains
        let revision = equalizerRevision
        guard equalizerEnabled, gains.contains(where: { $0 != 0 }) else {
            item.audioMix = nil
            return
        }
        let assetBox = UncheckedSendableBox(item.asset)
        Task { @MainActor in
            guard let mix = await Self.makeEqualizerMix(for: assetBox, gains: gains),
                  equalizerRevision == revision else { return }
            item.audioMix = mix.value
        }
    }

    private func macGain(_ track: Track?) -> Float {
        let gain = replayGainEnabled ? track?.replayGain?.multiplier ?? 1 : 1
        return Float(min(1, max(0, volume * gain)))
    }

    private func updateMacVolume() {
        if let fadeBeginning, let overlap = macUpcoming?.overlap, let upcoming = macUpcoming {
            let progress = min(1, max(0, (position - fadeBeginning) / fadeDuration))
            player.volume = macGain(current) * Float(cos(progress * .pi / 2))
            overlap.volume = macGain(upcoming.entry.track)
                * Float(sin(progress * .pi / 2))
        } else {
            player.volume = macGain(current)
        }
    }

    func clearMacUpcoming() {
        if let pending = macUpcoming {
            if let overlap = pending.overlap {
                overlap.pause()
                overlap.removeAllItems()
            } else if player.currentItem !== pending.item {
                player.remove(pending.item)
            }
        }
        macUpcoming = nil
        fadeBeginning = nil
        player.actionAtItemEnd = .pause
        updateMacVolume()
    }

    private func prepareMacUpcoming() {
        guard renderer == nil, let macCurrentItem, player.currentItem === macCurrentItem,
              macTransition != .standard else { return }
        let next = nextPlaybackEntry(automatic: true)
        let crossfade = macTransition == .crossfade && !player.isExternalPlaybackActive
        if let next, let pending = macUpcoming, pending.entry.id == next.id,
           (pending.overlap != nil) == crossfade { return }
        clearMacUpcoming()
        guard let next, let url = playableURL(for: next.track) else { return }
        let item = AVPlayerItem(url: url)
        configureEqualizer(for: item)
        if crossfade {
            let overlap = AVQueuePlayer(items: [item])
            overlap.actionAtItemEnd = .pause
            overlap.allowsExternalPlayback = false
            overlap.volume = 0
            macUpcoming = MacUpcoming(entry: next, item: item, overlap: overlap)
        } else if player.canInsert(item, after: player.currentItem) {
            player.insert(item, after: player.currentItem)
            player.actionAtItemEnd = .advance
            macUpcoming = MacUpcoming(entry: next, item: item, overlap: nil)
        }
    }

    private func applyCrossfade(at time: Double) {
        guard current != nil, let pending = macUpcoming, let overlap = pending.overlap, time.isFinite else { return }
        if player.isExternalPlaybackActive {
            prepareMacUpcoming()
            return
        }
        guard player.timeControlStatus == .playing else { return }
        if fadeBeginning == nil {
            let remaining = length - time
            let fade = min(max(1, crossfadeSeconds), max(1, length / 2))
            guard length > 0, remaining <= fade, remaining > 0.25, pending.item.status == .readyToPlay else { return }
            fadeBeginning = time
            fadeDuration = remaining
            overlap.play()
        }
        if overlap.timeControlStatus == .playing { updateMacVolume() }
    }

    private func adoptGaplessItem() {
        guard renderer == nil, let pending = macUpcoming, pending.overlap == nil, player.currentItem === pending.item else { return }
        adoptMacItem(pending)
    }

    private func adoptMacItem(_ pending: MacUpcoming) {
        macUpcoming = nil
        fadeBeginning = nil
        guard adoptUpcomingEntry(pending.entry) else {
            finishTrack()
            return
        }
        macCurrentItem = pending.item
        macSeekToken += 1
        macSeeking = false
        recordedCurrentTrack = false
        listenTracker = ListenTracker()
        length = current?.duration ?? 0
        let itemTime = pending.item.currentTime().seconds
        position = itemTime.isFinite ? max(0, itemTime) : 0
        savePlaybackCheckpoint()
        observeMacItem(pending.item)
        updateMacVolume()
        if player.timeControlStatus == .playing { recordListening() }
        prepareMacUpcoming()
        prepareAutoplay()
    }

    private func endMacTrack() {
        if let pending = macUpcoming {
            if pending.overlap == nil {
                if pending.item.status != .failed { return }
            } else if let overlap = pending.overlap, fadeBeginning != nil, overlap.timeControlStatus == .playing {
                if let timeObserver { player.removeTimeObserver(timeObserver) }
                player.pause()
                player.removeAllItems()
                player = overlap
                player.allowsExternalPlayback = true
                attachMacObservers()
                adoptMacItem(pending)
                return
            }
        }
        clearMacUpcoming()
        finishTrack()
    }

    func startMac(_ url: URL, at time: Double, autoplay: Bool = true) {
        clearMacUpcoming()
        macSeekToken += 1
        macSeeking = false
        notice = nil
        updateMacVolume()
        let item = AVPlayerItem(url: url)
        configureEqualizer(for: item)
        macCurrentItem = item
        observeMacItem(item)
        player.removeAllItems()
        player.insert(item, after: nil)
        if time > 0 {
            let token = macSeekToken
            macSeeking = true
            let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
            player.seek(to: CMTime(seconds: time, preferredTimescale: 600),
                        toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.macSeekToken == token else { return }
                    self.macSeeking = false
                    let current = self.player.currentTime().seconds
                    if current.isFinite { self.position = max(0, current) }
                }
            }
        }
        if autoplay { player.play() }
        else { player.pause() }
        prepareMacUpcoming()
    }

    private func observeMacItem(_ item: AVPlayerItem) {
        macStreamDetails = nil
        itemObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            guard status == .readyToPlay || status == .failed else { return }
            Task { @MainActor in
                guard let self, self.macCurrentItem === observed, self.renderer == nil else { return }
                if status == .failed {
                    guard self.player.currentItem === observed else { return }
                    self.player.pause()
                    self.playing = false
                    self.notice = "Couldn’t play this track. Check the file format or server connection."
                } else if let info = await Self.loadAudioStreamInfo(for: UncheckedSendableBox(observed.asset)) {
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

    func shuffle(_ tracks: [Track]) {
        play(tracks.shuffled())
    }

    func toggle() {
        clearSleepPause()
        if preparingCast { cancelCast(); return }
        guard canStartPlayback else { return }
        guard let current else {
            advanceQueue(automatic: false)
            return
        }
        if waitingForAutoplay { resetAutoplay() }
        if let renderer {
            // A receiver that lost its audio connection while paused would start the track over.
            let restartAt = dlna.interruptedPosition ?? (dlna.relay?.needsRestartAfterPause == true ? position : nil)
            if playing {
                playing = false
                playbackPosition.syncIndicator(to: position, advancing: false, easing: false)
                dlna.relay?.setPaused(true)
                expectedTransportState = (false, appClock.now.advanced(by: .seconds(3)))
                sendOutput("Pause", quiet: true, update: {
                    self.expectedTransportState = (false, self.appClock.now.advanced(by: .seconds(3)))
                }, revert: {
                    self.expectedTransportState = nil
                    self.playing = true
                    self.playbackPosition.syncIndicator(to: self.position, advancing: true, easing: false)
                    self.dlna.relay?.setPaused(false)
                })
            } else if let restartAt, let url = playableURL(for: current) {
                cast(current, origin: url, to: renderer, at: restartAt)
            } else if dlna.relay != nil {
                playing = true
                playbackPosition.syncIndicator(to: position, advancing: false, easing: false)
                dlna.relay?.setPaused(false)
                expectedTransportState = (true, appClock.now.advanced(by: .seconds(3)))
                sendOutput("Play", fields: [("Speed", "1")], quiet: true, update: {
                    self.expectedTransportState = (true, self.appClock.now.advanced(by: .seconds(3)))
                    self.playbackPosition.syncIndicator(to: self.position, advancing: true, easing: false)
                }, revert: {
                    self.expectedTransportState = nil
                    self.playing = false
                    self.playbackPosition.syncIndicator(to: self.position, advancing: false, easing: false)
                    self.dlna.relay?.setPaused(true)
                })
            }
            else if let url = playableURL(for: current) { cast(current, origin: url, to: renderer, at: position) }
        } else if playing {
            playing = false
            player.pause()
            macUpcoming?.overlap?.pause()
        } else if macCurrentItem == nil || macCurrentItem?.status == .failed {
            if let url = playableURL(for: current) {
                startMac(url, at: position)
                prepareAutoplay()
            }
        } else {
            playing = true
            player.play()
            if fadeBeginning != nil { macUpcoming?.overlap?.play() }
        }
    }

    func previous() {
        guard let index else { return }
        if position > 3 || index == 0 { seek(0) } else { start(queue[index - 1]) }
    }

    func next() {
        guard canAdvance else { return }
        requestPlayback(.next(skipping: pendingSkipCount))
    }

    func nextPlaybackEntry(automatic: Bool, skipping offset: Int = 0) -> PlaybackQueue.Entry? {
        playbackQueue.next(repeatMode: repeatMode, automatic: automatic, skipping: offset,
                           autoplay: autoplayTracks.map(\.entry))
    }

    private func advanceQueue(automatic: Bool, skipping offset: Int = 0) {
        guard (!automatic || !outputBusy), canStartPlayback,
              let next = nextPlaybackEntry(automatic: automatic, skipping: offset) else { return }
        if playbackQueue.index(of: next.id) != nil { start(next) }
        else if let offset = autoplayTracks.firstIndex(where: { $0.entry.id == next.id }) {
            playAutoplayTrack(at: offset)
        }
    }

    func adoptUpcomingEntry(_ entry: PlaybackQueue.Entry) -> Bool {
        guard nextPlaybackEntry(automatic: true)?.id == entry.id else { return false }
        if let offset = autoplayTracks.firstIndex(where: { $0.entry.id == entry.id }) {
            autoplayTracks.remove(at: offset)
            playbackQueue.insert([entry], next: true)
        }
        return playbackQueue.select(entry.id)
    }

    func adjustVolume(by amount: Double) {
        if renderer != nil {
            if let receiverVolume { changeReceiverVolume(receiverVolume + amount) }
        } else {
            volume = min(1, max(0, volume + amount))
        }
    }

    func finishTrack() {
        guard playbackQueue.currentID != nil else { return }
        clearSleepPause()
        if canStartPlayback, nextPlaybackEntry(automatic: true) != nil {
            advanceQueue(automatic: true)
            return
        }
        player.pause()
        stopRelay()
        position = 0
        playbackPosition.syncIndicator(to: 0, advancing: false, easing: false)
        if renderer == nil { seek(0) }
        playing = false
        savePlaybackCheckpoint()
        guard let current, current.localURL == nil, server != nil else { return }
        waitingForAutoplay = true
        prepareAutoplay()
    }

    @discardableResult
    func playAutoplayTrack(at offset: Int = 0) -> Bool {
        guard canStartPlayback, repeatMode == .off, autoplayTracks.indices.contains(offset),
              let url = playableURL(for: autoplayTracks[offset].track) else { return false }
        let chosen = autoplayTracks.remove(at: offset).entry
        playbackQueue.insert([chosen], next: true)
        start(chosen, url: url)
        return true
    }

    private func autoplayHistory(startingWith track: Track) -> [Track] {
        let earlierQueue = queue.prefix(index ?? 0).reversed().map(\.track)
        var seen = Set<String>()
        return ([track] + history + earlierQueue).filter { seen.insert($0.id).inserted }
    }

    func prepareAutoplay() {
        guard autoplayEnabled, repeatMode == .off, let track = current, track.localURL == nil, let server else { return }
        let upcoming = queue.dropFirst(firstUpcoming).map(\.track)
        let earlier = queue.prefix(index ?? 0).reversed().map(\.track)
        let (tailSeed, context) = RecommendationRanking.queueSeeds(current: track, upcoming: upcoming, earlier: earlier)
        let recent = autoplayHistory(startingWith: track)
        let validPreview = RecommendationRanking.withoutRepeats(autoplayTracks, seed: tailSeed, recent: recent, queued: upcoming)
        if validPreview.count != autoplayTracks.count { autoplayTracks = validPreview }
        let seedChanged = autoplaySeed?.id != tailSeed.id && !upcoming.isEmpty
        if seedChanged {
            autoplayTask?.cancel()
            autoplayTask = nil
            autoplayLoading = false
            autoplayTracks = []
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
                autoplayLoading = false
                autoplayTask = nil
                guard let current, current.localURL == nil else { return }
                let queued = queue.dropFirst(firstUpcoming).map(\.track) + autoplayTracks.map(\.track)
                let fresh = RecommendationRanking.withoutRepeats(suggestions, seed: tailSeed,
                    recent: autoplayHistory(startingWith: current), queued: queued)
                autoplayTracks.append(contentsOf: fresh.prefix(max(0, 10 - queued.count)))
                prepareNextCast()
                prepareMacUpcoming()
                advanceWaitingAutoplay()
            } catch {
                guard !Task.isCancelled else { return }
                autoplayTask = nil
                autoplayLoading = false
                if waitingForAutoplay {
                    waitingForAutoplay = false
                    notice = "Autoplay couldn’t load related tracks. \(error.localizedDescription)"
                }
            }
        }
    }

    func advanceWaitingAutoplay() {
        guard waitingForAutoplay, !outputBusy, !autoplayLoading else { return }
        if !playAutoplayTrack() {
            waitingForAutoplay = false
            notice = "There are no more related tracks in your library."
        }
    }

    private func resetAutoplay() {
        autoplayTask?.cancel()
        autoplayTask = nil
        autoplayLoading = false
        autoplayTracks = []
        autoplaySeed = nil
        waitingForAutoplay = false
        if firstUpcoming >= queue.count && repeatMode != .all { clearNextCast() }
    }

    func seek(_ seconds: Double) {
        guard current != nil, length.isFinite, length > 0, seconds.isFinite, !outputBusy else { return }
        let target = min(max(0, seconds), length)
        if renderer != nil {
            guard dlna.relay != nil else {
                position = target
                savePlaybackCheckpoint()
                return
            }
            let priorPosition = position
            let priorInterrupted = dlna.interruptedPosition
            position = target
            playbackPosition.syncIndicator(to: target, advancing: false, easing: false)
            if dlna.interruptedPosition != nil { dlna.interruptedPosition = target }
            expectedSeekPosition = (target, appClock.now.advanced(by: .seconds(3)))
            sendOutput("Seek", fields: [("Unit", "REL_TIME"), ("Target", dlnaClock(target))], quiet: true, update: {
                self.expectedSeekPosition = (target, self.appClock.now.advanced(by: .seconds(3)))
                self.playbackPosition.syncIndicator(to: target, advancing: self.playing, easing: false)
                self.savePlaybackCheckpoint()
            }, revert: {
                self.expectedSeekPosition = nil
                self.position = priorPosition
                self.playbackPosition.syncIndicator(to: priorPosition, advancing: self.playing, easing: false)
                self.dlna.interruptedPosition = priorInterrupted
            })
        } else {
            let midCrossfade = fadeBeginning != nil
            if midCrossfade { clearMacUpcoming() }
            position = target
            if macCurrentItem != nil {
                macSeekToken += 1
                let token = macSeekToken
                macSeeking = true
                let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
                player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                            toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.macSeekToken == token else { return }
                        self.macSeeking = false
                        let current = self.player.currentTime().seconds
                        if current.isFinite { self.position = max(0, current) }
                    }
                }
            }
            savePlaybackCheckpoint(force: true)
            if midCrossfade { prepareMacUpcoming() }
        }
    }
}

func clock(_ time: Double?) -> String {
    guard let time, time.isFinite, time >= 0 else { return "–:––" }
    let seconds = Int(min(time, 86_400_000))
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}
