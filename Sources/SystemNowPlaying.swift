import AppKit
import MediaPlayer
import Observation

/// Shows the current track in macOS Now Playing and routes media keys, Control Center and headphone
/// buttons to the player, for playback on the Mac and on a receiver alike.
@MainActor final class SystemNowPlaying {
    private let library: Library
    private var clock: Timer?
    private var active = true
    private var shown: (track: String, playing: Bool, length: Double, position: Double, at: ContinuousClock.Instant)?
    private var artwork: (track: String, image: MPMediaItemArtwork)?
    private var artworkTask: Task<Void, Never>?
    private var artworkTrack: String?

    init(library: Library) {
        self.library = library
        let commands = MPRemoteCommandCenter.shared()
        handle(commands.playCommand) { if !$0.playing { $0.toggle() } }
        handle(commands.pauseCommand) { if $0.playing { $0.toggle() } }
        handle(commands.togglePlayPauseCommand) { $0.toggle() }
        handle(commands.nextTrackCommand) { $0.next() }
        handle(commands.previousTrackCommand) { $0.previous() }
        commands.changePlaybackPositionCommand.addTarget { [weak library] event in
            guard let seconds = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return .commandFailed }
            Task { @MainActor in library?.seek(seconds) }
            return .success
        }
        // The playback clock moves without publishing, so a slow timer catches seeks.
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        observePlayback()
    }

    private func observePlayback() {
        guard active else { return }
        withObservationTracking {
            _ = (library.current?.id, library.playing, library.length, library.server?.historyKey)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observePlayback()
            }
        }
        refresh()
    }

    private func handle(_ command: MPRemoteCommand, _ action: @escaping @MainActor (Library) -> Void) {
        command.addTarget { [weak library] _ in
            Task { @MainActor in
                if let library { action(library) }
            }
            return .success
        }
    }

    nonisolated static func info(for track: Track, position: Double, length: Double, playing: Bool) -> [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, position),
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if let artist = track.artist { info[MPMediaItemPropertyArtist] = artist }
        if let album = track.album { info[MPMediaItemPropertyAlbumTitle] = album }
        if length > 0 { info[MPMediaItemPropertyPlaybackDuration] = length }
        return info
    }

    private func refresh() {
        let center = MPNowPlayingInfoCenter.default()
        guard let track = library.current else {
            if shown != nil {
                shown = nil
                artwork = nil
                artworkTrack = nil
                artworkTask?.cancel()
                center.nowPlayingInfo = nil
                center.playbackState = .stopped
            }
            return
        }
        let playing = library.playing, length = library.length, position = library.position
        if let shown, shown.track == track.id, shown.playing == playing, shown.length == length {
            // The system advances the clock itself; correct it only after a seek or a stall.
            let expected = shown.position + (playing ? Double(shown.at.duration(to: .now).components.seconds) : 0)
            if abs(position - expected) < 2 { return }
        }
        if artworkTrack != track.id { loadArtwork(for: track) }
        shown = (track.id, playing, length, position, .now)
        var info = Self.info(for: track, position: position, length: length, playing: playing)
        if let artwork, artwork.track == track.id { info[MPMediaItemPropertyArtwork] = artwork.image }
        center.nowPlayingInfo = info
        center.playbackState = playing ? .playing : .paused
    }

    private func loadArtwork(for track: Track) {
        artworkTask?.cancel()
        artwork = nil
        artworkTrack = track.id
        guard let cover = track.coverArt, let server = library.server else { return }
        artworkTask = Task { [weak self] in
            guard let cgImage = await server.artworkCGImage(cover, size: 600), !Task.isCancelled,
                  let self, library.current?.id == track.id else { return }
            artwork = (track.id, Self.mediaArtwork(cgImage))
            shown = nil
            refresh()
        }
    }

    // The system asks for the image off the main thread, so build NSImage from a Sendable CGImage on demand.
    private nonisolated static func mediaArtwork(_ cgImage: CGImage) -> MPMediaItemArtwork {
        let size = NSSize(width: cgImage.width, height: cgImage.height)
        return MPMediaItemArtwork(boundsSize: size) { _ in NSImage(cgImage: cgImage, size: size) }
    }
}
