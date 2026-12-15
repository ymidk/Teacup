import AppKit
import AVFoundation
import AVKit
import ImageIO
import SwiftUI

struct MovingCover: View {
    let id: String?
    let server: Server?
    let playing: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appClock) private var clock
    @State private var frame: CGImage?

    var body: some View {
        ZStack {
            RecordArt(id: id, server: server)
            if let frame {
                Image(decorative: frame, scale: 1)
                    .resizable().scaledToFill().frame(width: size, height: size)
                    .clipped().clipShape(RoundedRectangle(cornerRadius: 9))
            }
        }
        .accessibilityHidden(true)
        .task(id: playing && !reduceMotion ? id.map { "\(server?.historyKey ?? "")|\($0)" } : nil) {
            frame = nil
            guard playing, !reduceMotion, let id, let server, let data = await server.coverData(id, size: nil) else { return }
            let frames: [(CGImage, Double)] = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
                let count = CGImageSourceGetCount(source)
                guard count > 1, count <= 180 else { return [] }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 350,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ]
                var decoded: [(CGImage, Double)] = []
                decoded.reserveCapacity(count)
                for index in 0..<count {
                    guard !Task.isCancelled,
                          let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { return [] }
                    let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
                    let delay = ["{GIF}", "{WebP}", "{PNG}"].lazy.compactMap { key -> Double? in
                        guard let values = props?[key] as? [String: Any] else { return nil }
                        return values["UnclampedDelayTime"] as? Double ?? values["DelayTime"] as? Double
                    }.first ?? 0.10
                    decoded.append((image, delay.isFinite ? min(5, max(0.05, delay)) : 0.10))
                }
                return decoded
            }.value
            guard !frames.isEmpty, !Task.isCancelled else { return }
            while !Task.isCancelled {
                for (image, delay) in frames {
                    guard !Task.isCancelled else { return }
                    frame = image
                    do { try await clock.sleep(for: .seconds(delay)) } catch { return }
                }
            }
        }
    }
}

struct AirPlayPicker: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.player = player
        view.setAccessibilityLabel("Choose an AirPlay Output")
        return view
    }
    func updateNSView(_ view: AVRoutePickerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

@MainActor struct EqualizerPanel: View {
    @ObservedObject var library: Library
    @State private var draggingBand: Int?
    private let travel = 116.0

    var body: some View {
        let selected = EqualizerPreset.allCases.first { $0.gains == library.equalizerGains }
        let usingDLNA = library.renderer != nil
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("Equalizer", isOn: $library.equalizerEnabled).toggleStyle(.switch).controlSize(.small)
                Spacer()
                Menu {
                    ForEach(EqualizerPreset.allCases) { preset in
                        Button { library.selectEqualizerPreset(preset) } label: {
                            if preset == selected { Label(preset.rawValue, systemImage: "checkmark") }
                            else { Text(preset.rawValue) }
                        }
                    }
                } label: { Text(selected?.rawValue ?? "Custom") }
                .menuStyle(.borderlessButton).modifier(ButtonFeedback()).fixedSize()
                .accessibilityLabel("Equalizer Preset").accessibilityValue(selected?.rawValue ?? "Custom")
            }
            .disabled(usingDLNA)
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 5) {
                    Text("dB").frame(height: 15)
                    VStack { Text("+12"); Spacer(); Text("0"); Spacer(); Text("−12") }.frame(height: travel)
                }
                .font(.caption.monospacedDigit()).foregroundStyle(mutedText).accessibilityHidden(true)
                ZStack(alignment: .top) {
                    Rectangle().fill(.white.opacity(0.11)).frame(height: 1)
                        .padding(.top, 20 + travel / 2).allowsHitTesting(false).accessibilityHidden(true)
                    HStack(spacing: 9) {
                        ForEach(EqualizerTap.frequencies.indices, id: \.self) { fader($0).frame(maxWidth: .infinity) }
                    }
                }
            }
            .disabled(usingDLNA).opacity(usingDLNA ? 0.45 : 1)
            Text(usingDLNA
                 ? "Equalizer is unavailable while playing on \(library.renderer?.name ?? "DLNA"). Switch output to This Mac or AirPlay to use it."
                 : "Applies to Mac playback and AirPlay. Double-click a band to reset to 0 dB.")
                .font(.caption).foregroundStyle(mutedText)
        }
        .frame(maxWidth: 450, alignment: .leading).padding(.top, 9)
    }

    private func fader(_ band: Int) -> some View {
        let frequency = Int(EqualizerTap.frequencies[band])
        let gain = Int(library.equalizerGains[band].rounded())
        let label = frequency < 1_000 ? "\(frequency) Hz" : String(format: "%g kHz", Double(frequency) / 1_000)
        return VStack(spacing: 5) {
            Text(gain > 0 ? "+\(gain)" : "\(gain)")
                .font(.caption.monospacedDigit()).frame(height: 15).accessibilityHidden(true)
            AccentSlider(value: Binding(
                get: { library.equalizerGains[band] },
                set: { library.setEqualizerBand(band, gain: $0.rounded()); if draggingBand != band { library.applyEqualizer() } }
            ), range: -12...12, label: "\(frequency) Hz, gain in decibels", step: 1, neutral: 0) { editing in
                draggingBand = editing ? band : nil
                if !editing { library.applyEqualizer() }
            }
            .frame(width: travel).rotationEffect(.degrees(-90)).frame(width: 30, height: travel)
            .disabled(!library.equalizerEnabled)
            .onTapGesture(count: 2) {
                guard library.equalizerEnabled else { return }
                library.setEqualizerBand(band, gain: 0); library.applyEqualizer()
            }
            Text(label).font(.caption).foregroundStyle(mutedText).accessibilityHidden(true)
        }
    }
}

@MainActor struct AccentSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let label: String
    var step = 0.01
    var smoothing = 0.0
    var neutral: Double?
    var onEditingChanged: (Bool) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @FocusState private var focused: Bool
    @State private var pointerFocused = false
    @State private var hovered = false
    @State private var dragging = false
    @State private var position = 0.0

    nonisolated static func visualState(
        enabled: Bool, hovered: Bool, dragging: Bool, focused: Bool, pointerFocused: Bool
    ) -> (halo: Bool, focusRing: Bool) {
        guard enabled else { return (false, false) }
        let keyboardFocused = focused && !pointerFocused
        return (halo: hovered || dragging || keyboardFocused, focusRing: keyboardFocused)
    }

    private func clamped(_ input: Double) -> Double { min(range.upperBound, max(range.lowerBound, input)) }

    var body: some View {
        GeometryReader { geometry in
            let inset = 6.0, width = max(1, geometry.size.width - inset * 2), span = range.upperBound - range.lowerBound
            let fraction = (clamped(position) - range.lowerBound) / span
            let base = neutral.map { (clamped($0) - range.lowerBound) / span } ?? 0
            let visuals = Self.visualState(enabled: enabled, hovered: hovered, dragging: dragging,
                                           focused: focused, pointerFocused: pointerFocused)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.15)).frame(width: width, height: 3).offset(x: inset)
                Capsule().fill(selection).frame(width: width * abs(fraction - base), height: 3)
                    .offset(x: inset + width * min(fraction, base))
                Circle().fill(selection.opacity(visuals.halo ? 0.25 : 0))
                    .overlay { if visuals.focusRing { Circle().stroke(selection, lineWidth: 2) } }
                    .frame(width: 18, height: 18).offset(x: inset + width * fraction - 9)
                Circle().fill(selection).frame(width: 10, height: 10).offset(x: inset + width * fraction - 5)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .opacity(enabled ? 1 : 0.40).contentShape(Rectangle())
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: visuals.halo)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { change in
                    guard enabled else { return }
                    if !dragging { pointerFocused = true; focused = true; dragging = true; onEditingChanged(true) }
                    let target = clamped(range.lowerBound + (change.location.x - inset) / width * span)
                    position = target; value = target
                }
                .onEnded { _ in
                    guard dragging else { return }
                    onEditingChanged(false); dragging = false
                })
        }
        .frame(height: 19).focusable().focused($focused).focusEffectDisabled()
        .onChange(of: focused) { _, isFocused in if !isFocused { pointerFocused = false } }
        .onKeyPress(.leftArrow) { adjust(-step) }.onKeyPress(.downArrow) { adjust(-step) }
        .onKeyPress(.rightArrow) { adjust(step) }.onKeyPress(.upArrow) { adjust(step) }
        .accessibilityRepresentation { Slider(value: $value, in: range, step: step).accessibilityLabel(label) }
        .onChange(of: value, initial: true) { previous, next in
            let interpolate = !dragging && !reduceMotion && smoothing > 0 && next > previous && next - previous <= 2
            withAnimation(interpolate ? .linear(duration: smoothing) : nil) { position = clamped(next) }
        }
    }

    private func adjust(_ amount: Double) -> KeyPress.Result {
        guard enabled else { return .ignored }
        pointerFocused = false
        value = clamped(value + amount)
        return .handled
    }
}

@MainActor struct PlayerVolume: View {
    @ObservedObject var library: Library

    var body: some View {
        if let device = library.renderer {
            if library.receiverVolume != nil {
                AccentSlider(value: Binding(get: { library.receiverVolume ?? 0 }, set: { library.changeReceiverVolume($0) }),
                             range: 0...1, label: "Volume for \(device.name)")
                    .help("Volume for \(device.name)")
            } else {
                Image(systemName: "exclamationmark.circle").foregroundStyle(mutedText)
                    .accessibilityLabel("Receiver volume not yet available")
                    .help("Volume control isn’t available for \(device.name)")
            }
        } else {
            AccentSlider(value: $library.volume, range: 0...1, label: "Volume")
        }
    }
}

@MainActor struct PlayerTransport: View {
    @ObservedObject var library: Library
    let expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pausable = library.playback.isPausable
        HStack(spacing: expanded ? 19 : 10) {
            control("backward.fill", "Previous Track", size: expanded ? 25 : 14, width: 44, action: library.previous)
                .disabled(library.current == nil || !library.canRequestPlayback)
            Button(action: library.toggle) {
                Image(systemName: pausable ? "pause.fill" : "play.fill")
                    .font(.system(size: expanded ? 37 : 23, weight: .semibold)).foregroundStyle(Color.white)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: pausable)
                    .frame(width: expanded ? 57 : 44, height: expanded ? 50 : 36).contentShape(Rectangle())
            }
            .accessibilityLabel(pausable ? "Pause" : "Play").help(pausable ? "Pause" : "Play")
            .disabled(library.queue.isEmpty || !library.canRequestPlayback)
            control("forward.fill", "Next Track", size: expanded ? 25 : 14, width: 44, action: library.next)
                .disabled(!library.canAdvance)
        }
        .buttonStyle(SubtleButton())
    }

    private func control(_ symbol: String, _ name: String, size: CGFloat, width: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .semibold)).foregroundStyle(textColor)
                .frame(width: width, height: expanded ? 50 : 36).contentShape(Rectangle())
        }
        .accessibilityLabel(name).help(name)
    }
}

@MainActor struct PlaybackScrubber: View {
    @ObservedObject var library: Library
    let expanded: Bool
    var details: String? = nil
    var detailsHelp = ""
    var showsDetails = false
    @State private var movingPlayhead = false
    @State private var playhead = 0.0

    var body: some View {
        let smoothing = library.playing ? (library.playback.capabilities.needsPolling ? 0.88 : 0.20) : 0
        PlaybackPositionReader(clock: library.playbackPosition) { position in
            if expanded {
                VStack(spacing: 4) {
                    slider(position: position, smoothing: smoothing)
                    HStack {
                        Text(clock(movingPlayhead ? playhead : position))
                        Spacer(minLength: 8)
                        if library.preparingCast {
                            Text("Preparing audio…")
                        } else if showsDetails, let details {
                            Text(library.streamDetails?.text == nil ? "Source \(details)" : details)
                                .font(.system(size: 10.5, weight: .medium)).padding(.horizontal, 8).padding(.vertical, 2)
                                .background(.white.opacity(0.08), in: Capsule()).lineLimit(1).help(detailsHelp)
                        }
                        Spacer(minLength: 8)
                        Text(clock(library.length > 0 ? library.length : nil))
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(mutedText)
                }
            } else {
                HStack(spacing: 8) {
                    Text(clock(movingPlayhead ? playhead : position)).frame(width: 44, alignment: .trailing)
                    slider(position: position, smoothing: smoothing)
                    Text(clock(library.length > 0 ? library.length : nil)).frame(width: 44, alignment: .leading)
                }
                .font(.caption.monospacedDigit()).foregroundStyle(mutedText)
            }
        }
        .onChange(of: library.playbackQueue.currentID) { movingPlayhead = false }
    }

    private func slider(position: Double, smoothing: Double) -> some View {
        AccentSlider(value: Binding(
            get: { movingPlayhead ? playhead : position },
            set: { if movingPlayhead { playhead = $0 } else { library.seek($0) } }
        ), range: 0...max(library.length, 1), label: "Playback Position", step: 1, smoothing: smoothing) { editing in
            if editing { playhead = library.position } else { library.seek(playhead) }
            movingPlayhead = editing
        }
        .id(library.current?.id)
        .disabled(library.length <= 0 || (library.outputBusy && !library.outputCommandQuiet))
    }
}

@MainActor struct QueueModeControls: View {
    @ObservedObject var library: Library

    var body: some View {
        let repeatOff = library.repeatMode == .off
        HStack(spacing: 4) {
            modeButton("shuffle", library.shuffleEnabled ? "Shuffle On" : "Shuffle Off", active: library.shuffleEnabled, action: library.toggleShuffle)
            modeButton(library.repeatMode == .one ? "repeat.1" : "repeat", library.repeatMode.rawValue, active: !repeatOff, action: library.cycleRepeat)
            modeButton("infinity", repeatOff ? (library.autoplayEnabled ? "Autoplay On" : "Autoplay Off") : "Autoplay paused by repeat",
                       active: repeatOff && library.autoplayEnabled, action: library.toggleAutoplay).disabled(!repeatOff)
        }
    }

    private func modeButton(_ symbol: String, _ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        SymbolButton(symbol: symbol, label: label, active: active, width: 34,
                     activeColor: textColor, inactiveColor: mutedText, isToggle: true, tooltip: .bottom, action: action)
    }
}

@MainActor struct NowPlaying<Outputs: View, Queue: View>: View {
    @ObservedObject var library: Library
    let selectedOutput: MacOutput
    let close: () -> Void
    let motionVisible: Bool
    @ViewBuilder let outputPicker: (@escaping () -> Void) -> Outputs
    @ViewBuilder let queue: () -> Queue
    let newPlaylist: (Track) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorContrast
    @AppStorage(Settings.Key.expandedPlayerVolume) private var showsVolume = true
    @AppStorage(Settings.Key.expandedPlayerDetails) private var showsDetails = true
    @AppStorage(Settings.Key.expandedPlayerFavorite) private var showsFavorite = true
    @AppStorage(Settings.Key.expandedPlayerLyrics) private var showsLyricsButton = true
    @AppStorage(Settings.Key.expandedPlayerQueue) private var showsQueueButton = true
    @AppStorage(Settings.Key.expandedPlayerOutput) private var showsOutput = true
    @AppStorage(Settings.Key.expandedPlayerArtwork) private var showsArtworkBackdrop = true
    @AppStorage(Settings.Key.expandedPlayerPanel) private var panelRaw = Panel.lyrics.rawValue
    private var panel: Panel { Panel(rawValue: panelRaw) ?? .lyrics }
    @State private var lyricsResult: LyricsCatalog.Result?
    @State private var loading = false
    @State private var lyricsError = false
    @State private var lyricsRetry = 0
    @State private var choosingOutput = false
    @State private var choosingPlaylist = false
    @State private var playlistFeedback: String?

    private enum Panel: String { case controls, lyrics, queue, equalizer }
    private struct LyricsRequest: Equatable { let songID: String?; let retry: Int }

    var body: some View {
        GeometryReader { geometry in
            if let song = library.current {
                let size = min(360, geometry.size.width * 0.38, max(180, geometry.size.height - 182))
                HStack(spacing: 32) {
                    VStack(alignment: .leading, spacing: 7) {
                        MovingCover(id: song.coverArt, server: library.server, playing: library.playing && motionVisible, size: size)
                            .frame(width: size, height: size).shadow(color: .black.opacity(0.38), radius: 18, y: 8)
                        Text(song.title).font(.system(size: 29, weight: .bold)).lineLimit(2).padding(.top, 9)
                        let songCredits = song.creditedArtists(using: library.artistDirectory)
                        if !songCredits.isEmpty {
                            ArtistCreditList(library: library, credits: songCredits, beforeOpening: close).font(.title3.weight(.medium))
                        }
                        if let album = song.album {
                            if let stubAlbum = Album(stubFrom: song) {
                                Button { close(); library.navigate(.album(stubAlbum)) } label: {
                                    Text(album).foregroundStyle(mutedText).lineLimit(1)
                                }.buttonStyle(TextLinkButton()).help("Open album \(album)")
                            } else {
                                Text(album).foregroundStyle(mutedText).lineLimit(1)
                            }
                        }
                    }
                    .frame(width: size, alignment: .leading)
                    VStack(spacing: 10) {
                        utilityBar(song).zIndex(1)
                        switch panel {
                        case .lyrics: lyricPane
                        case .queue: queue().verticalEdgeFade(14)
                        case .equalizer: EqualizerPanel(library: library).frame(maxHeight: .infinity)
                        case .controls: Spacer(minLength: 0)
                        }
                        let details = library.streamDetails?.text ?? library.sourceDetails?.text
                        PlaybackScrubber(library: library, expanded: true, details: details,
                                         detailsHelp: showsDetails && details != nil ? audioDetails(song) : "",
                                         showsDetails: showsDetails)
                        PlayerTransport(library: library, expanded: true)
                        if showsVolume {
                            HStack(spacing: 10) {
                                Image(systemName: "speaker.fill"); PlayerVolume(library: library); Image(systemName: "speaker.wave.3.fill")
                            }
                            .font(.caption).foregroundStyle(mutedText).frame(maxWidth: 245)
                        }
                        if panel == .controls { Spacer(minLength: 0) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(28)
                .background {
                    ZStack {
                        surface
                        if showsArtworkBackdrop {
                            RecordArt(id: song.coverArt, server: library.server, pixels: 120)
                                .scaleEffect(1.18).blur(radius: 52).opacity(0.28).drawingGroup()
                        }
                        LinearGradient(colors: [canvas.opacity(0.18), canvas.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    }.accessibilityHidden(true)
                }
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .stroke(LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .background { RoundedRectangle(cornerRadius: 26, style: .continuous).fill(surface).shadow(color: .black.opacity(0.28), radius: 28, y: 12) }
                .contentShape(RoundedRectangle(cornerRadius: 26)).onTapGesture {}
            }
        }
        .frame(maxWidth: 1120, maxHeight: 780).onExitCommand(perform: close)
        .onChange(of: library.current?.id) {
            playlistFeedback = nil
            lyricsRetry = 0
        }
        .task(id: LyricsRequest(songID: panel == .lyrics ? library.current?.id : nil, retry: lyricsRetry)) {
            lyricsError = false
            guard panel == .lyrics, let song = library.current else {
                lyricsResult = nil; loading = false; return
            }
            let forceRefresh = lyricsRetry > 0
            if !forceRefresh, let cached = LyricsCatalog.cachedResult(for: song, directory: library.artistDirectory) {
                lyricsResult = cached; loading = false; return
            }
            lyricsResult = nil; loading = true
            do {
                if library.server != nil && !library.hasLoadedArtistDirectory {
                    _ = try? await library.loadArtistDirectory()
                }
                let result = try await LyricsCatalog.lookup(song, directory: library.artistDirectory, forceRefresh: forceRefresh)
                try Task.checkCancellation(); lyricsResult = result
            } catch { if !Task.isCancelled { lyricsError = true } }
            if !Task.isCancelled { loading = false }
        }
    }

    private func utilityBar(_ song: Track) -> some View {
        let favorite = library.favoriteOverrides[song.id] ?? (song.starred != nil)
        let canSave = song.localURL == nil && library.server != nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 3) {
                if showsLyricsButton || panel == .lyrics {
                    icon("quote.bubble", panel == .lyrics ? "Hide Lyrics" : "Show Lyrics", active: panel == .lyrics) { toggle(.lyrics) }
                }
                if showsQueueButton || panel == .queue {
                    icon("list.bullet", panel == .queue ? "Hide Queue" : "Show Queue", active: panel == .queue) { toggle(.queue) }
                        .keyboardShortcut("k")
                }
                icon("slider.horizontal.3", panel == .equalizer ? "Hide Equalizer" : "Show Equalizer", active: panel == .equalizer) { toggle(.equalizer) }
                QueueModeControls(library: library)
                Spacer(minLength: 4)
                if showsFavorite && canSave {
                    icon(favorite ? "heart.fill" : "heart", favorite ? "Remove from Favorites" : "Add to Favorites", active: favorite) {
                        Task { await library.setFavorite(song, to: !favorite) }
                    }
                }
                if showsOutput {
                    icon(selectedOutput.symbol, "Audio Output: \(selectedOutput.name)") { choosingOutput.toggle() }
                        .popover(isPresented: $choosingOutput) { outputPicker { choosingOutput = false } }
                }
                IconMenu(label: "Player Options", width: 30, height: 32, font: .system(size: 15, weight: .medium), tooltip: true) {
                    Button("Add to Playlist…") { choosingPlaylist = true }.disabled(!canSave)
                    Button("New Playlist…") { newPlaylist(song) }.disabled(!canSave)
                    Button("Song Radio") { library.startRadio(song) }.disabled(!canSave || !library.canRequestPlayback)
                    Button(panel == .lyrics ? "Hide Lyrics" : "Show Lyrics") { toggle(.lyrics) }
                    if showsQueueButton || panel == .queue {
                        Button(panel == .queue ? "Hide Queue" : "Show Queue") { toggle(.queue) }
                    } else {
                        Button("Show Queue") { toggle(.queue) }.keyboardShortcut("k")
                    }
                    Menu("Show in Player") {
                        Toggle("Volume Slider", isOn: $showsVolume)
                        Toggle("Audio Quality Info", isOn: $showsDetails)
                        Toggle("Favorite Button", isOn: $showsFavorite)
                        Toggle("Lyrics Button", isOn: $showsLyricsButton)
                        Toggle("Queue Button", isOn: $showsQueueButton)
                        Toggle("Output Button", isOn: $showsOutput)
                        Toggle("Artwork Backdrop", isOn: $showsArtworkBackdrop)
                    }
                }
                .popover(isPresented: $choosingPlaylist) {
                    PlaylistChooser(library: library, song: song) { name in
                        playlistFeedback = "Added to \(name)"; choosingPlaylist = false
                    }.id(song.id)
                }
                icon("xmark", "Close Player", action: close).keyboardShortcut(.cancelAction)
            }
            if let playlistFeedback { Text(playlistFeedback).font(.caption).foregroundStyle(mutedText) }
            if let notice = library.notice {
                NoticeBanner(message: notice) { library.notice = nil }
            }
        }
    }

    private func icon(_ symbol: String, _ label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        SymbolButton(symbol: symbol, label: label, active: active, tooltip: .bottom, action: action)
    }

    private func toggle(_ selection: Panel) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            panelRaw = (panel == selection ? Panel.controls : selection).rawValue
        }
    }

    private func audioDetails(_ song: Track) -> String {
        var source = [library.sourceDetails?.text].compactMap { $0 }
        if let rate = song.samplingRate, rate > 0 { source.append("\(Double(rate) / 1000) kHz") }
        if let depth = song.bitDepth, depth > 0 { source.append("\(depth)-bit") }
        if let channels = song.channelCount, channels > 0 { source.append("\(channels) ch") }
        return "\(source.joined(separator: " · "))\nOutput: \(selectedOutput.name)"
    }

    private var lyricPane: some View {
        let resolvedLyrics = lyricsResult ?? (lyricsRetry == 0 ? library.current.flatMap {
            LyricsCatalog.cachedResult(for: $0, directory: library.artistDirectory)
        } : nil)
        return VStack(alignment: .leading, spacing: 8) {
            if case .lyrics(let lyrics) = resolvedLyrics {
                PlaybackPositionReader(clock: library.playbackPosition) { position in
                    let active = lyrics.activeLine(at: position)
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 15) {
                                ForEach(lyrics.lines.indices, id: \.self) { index in
                                    lyricLine(lyrics.lines[index], synced: lyrics.synced, index: index, active: active)
                                }
                            }.padding(.vertical, 16).padding(.trailing, 10)
                        }
                        .verticalEdgeFade(20)
                        .onChange(of: active, initial: true) { previous, index in
                            guard let index else { if !lyrics.lines.isEmpty { scroll.scrollTo(0, anchor: .top) }; return }
                            withAnimation(reduceMotion || previous == nil ? nil : .easeInOut(duration: 0.25)) {
                                scroll.scrollTo(index, anchor: UnitPoint(x: 0, y: 0.32))
                            }
                        }
                    }
                }
            } else if loading {
                DelayedProgressView("Loading lyrics…")
            } else if lyricsError {
                Text("Couldn’t reach the lyrics catalog.").foregroundStyle(mutedText)
                Button("Retry Lyrics") { lyricsRetry += 1 }.buttonStyle(SubtleButton())
            } else if case .instrumental = resolvedLyrics {
                Text("Instrumental track").foregroundStyle(mutedText)
            } else {
                Text("No matching lyrics found.").foregroundStyle(mutedText)
            }
            Link("Lyrics from LRCLIB", destination: URL(string: "https://lrclib.net")!)
                .buttonStyle(TextLinkButton()).font(.caption2).foregroundStyle(mutedText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func lyricLine(_ line: SongLyrics.Line, synced: Bool, index: Int, active: Int?) -> some View {
        let distance = index - (active ?? -1)
        let minimum = colorContrast == .increased ? 0.72 : 0.32
        let opacity = !synced || distance == 0 ? 1 : distance < 0 ? minimum : max(minimum, 0.84 - 0.10 * Double(distance))
        let label = Text(line.value.isEmpty ? "♪" : line.value)
            .font(.system(size: synced ? 27 : 23, weight: .bold)).multilineTextAlignment(.leading)
            .foregroundStyle(textColor.opacity(opacity)).frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle()).animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: opacity)
        if synced, let start = line.start {
            Button { library.seek(start / 1000) } label: { label }
                .buttonStyle(TextLinkButton()).accessibilityAddTraits(distance == 0 ? .isSelected : [])
        } else { label }
    }
}
