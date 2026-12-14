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
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 9))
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
                    do { try await clock.sleep(for: .seconds(delay)) }
                    catch { return }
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
                Toggle("Equalizer", isOn: $library.equalizerEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Spacer()
                Menu {
                    ForEach(EqualizerPreset.allCases) { preset in
                        Button {
                            library.selectEqualizerPreset(preset)
                        } label: {
                            if preset == selected { Label(preset.rawValue, systemImage: "checkmark") }
                            else { Text(preset.rawValue) }
                        }
                    }
                } label: {
                    Text(selected?.rawValue ?? "Custom")
                }
                .menuStyle(.borderlessButton)
                .modifier(ButtonFeedback())
                .fixedSize()
                .accessibilityLabel("Equalizer Preset")
                .accessibilityValue(selected?.rawValue ?? "Custom")
            }
            .disabled(usingDLNA)
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 5) {
                    Text("dB").frame(height: 15)
                    VStack {
                        Text("+12")
                        Spacer()
                        Text("0")
                        Spacer()
                        Text("−12")
                    }
                    .frame(height: travel)
                }
                .font(.caption.monospacedDigit()).foregroundStyle(mutedText)
                .accessibilityHidden(true)
                ZStack(alignment: .top) {
                    Rectangle().fill(.white.opacity(0.11))
                        .frame(height: 1)
                        .padding(.top, 20 + travel / 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    HStack(spacing: 9) {
                        ForEach(EqualizerTap.frequencies.indices, id: \.self) { band in
                            fader(band)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .disabled(usingDLNA)
            .opacity(usingDLNA ? 0.45 : 1)
            Text(usingDLNA
                 ? "Equalizer is unavailable while playing on \(library.renderer?.name ?? "DLNA"). Switch output to This Mac or AirPlay to use it."
                 : "Applies to Mac playback and AirPlay. Double-click a band to reset to 0 dB.")
                .font(.caption).foregroundStyle(mutedText)
        }
        .frame(maxWidth: 450, alignment: .leading)
        .padding(.top, 9)
    }

    private func fader(_ band: Int) -> some View {
        let frequency = Int(EqualizerTap.frequencies[band])
        let gain = Int(library.equalizerGains[band].rounded())
        let label = frequency < 1_000 ? "\(frequency) Hz" : String(format: "%g kHz", Double(frequency) / 1_000)
        return VStack(spacing: 5) {
            Text(gain > 0 ? "+\(gain)" : "\(gain)")
                .font(.caption.monospacedDigit()).frame(height: 15)
                .accessibilityHidden(true)
            AccentSlider(value: Binding(
                get: { library.equalizerGains[band] },
                set: {
                    library.setEqualizerBand(band, gain: $0.rounded())
                    if draggingBand != band { library.applyEqualizer() }
                }
            ), range: -12...12, label: "\(frequency) Hz, gain in decibels", step: 1, neutral: 0) { editing in
                draggingBand = editing ? band : nil
                if !editing { library.applyEqualizer() }
            }
            .frame(width: travel)
            .rotationEffect(.degrees(-90))
            .frame(width: 30, height: travel)
            .disabled(!library.equalizerEnabled)
            .onTapGesture(count: 2) {
                guard library.equalizerEnabled else { return }
                library.setEqualizerBand(band, gain: 0)
                library.applyEqualizer()
            }
            Text(label).font(.caption).foregroundStyle(mutedText)
                .accessibilityHidden(true)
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
    @State private var hovered = false
    @State private var dragging = false
    @State private var position = 0.0

    private func clamped(_ input: Double) -> Double {
        min(range.upperBound, max(range.lowerBound, input))
    }

    var body: some View {
        GeometryReader { geometry in
            let inset = 6.0
            let width = max(1, geometry.size.width - inset * 2)
            let fraction = (clamped(position) - range.lowerBound) / (range.upperBound - range.lowerBound)
            let base = neutral.map { (clamped($0) - range.lowerBound) / (range.upperBound - range.lowerBound) } ?? 0
            let active = enabled && (hovered || focused || dragging)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.15))
                    .frame(width: width, height: 3)
                    .offset(x: inset)
                Capsule().fill(selection)
                    .frame(width: width * abs(fraction - base), height: 3)
                    .offset(x: inset + width * min(fraction, base))
                Circle().fill(selection.opacity(active ? 0.25 : 0))
                    .overlay {
                        if focused {
                            Circle().stroke(selection, lineWidth: 2)
                        }
                    }
                    .frame(width: 18, height: 18)
                    .offset(x: inset + width * fraction - 9)
                Circle().fill(selection)
                    .frame(width: 10, height: 10)
                    .offset(x: inset + width * fraction - 5)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .opacity(enabled ? 1 : 0.40)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: active)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { change in
                    guard enabled else { return }
                    if !dragging {
                        focused = true
                        dragging = true
                        onEditingChanged(true)
                    }
                    let target = clamped(range.lowerBound + (change.location.x - inset) / width *
                                         (range.upperBound - range.lowerBound))
                    position = target
                    value = target
                }
                .onEnded { _ in
                    guard dragging else { return }
                    onEditingChanged(false)
                    dragging = false
                })
        }
        .frame(height: 19)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { adjust(-step) }
        .onKeyPress(.downArrow) { adjust(-step) }
        .onKeyPress(.rightArrow) { adjust(step) }
        .onKeyPress(.upArrow) { adjust(step) }
        .accessibilityRepresentation {
            Slider(value: $value, in: range, step: step)
                .accessibilityLabel(label)
        }
        .onChange(of: value, initial: true) { previous, next in
            let interpolate = !dragging && !reduceMotion && smoothing > 0 && next > previous && next - previous <= 2
            withAnimation(interpolate ? .linear(duration: smoothing) : nil) {
                position = clamped(next)
            }
        }
    }

    private func adjust(_ amount: Double) -> KeyPress.Result {
        guard enabled else { return .ignored }
        value = clamped(value + amount)
        return .handled
    }
}

@MainActor struct PlayerVolume: View {
    @ObservedObject var library: Library

    var body: some View {
        if let device = library.renderer {
            if library.receiverVolume != nil {
                AccentSlider(value: Binding(
                    get: { library.receiverVolume ?? 0 },
                    set: { library.changeReceiverVolume($0) }
                ), range: 0...1, label: "Volume for \(device.name)")
                .help("Volume for \(device.name)")
            } else {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(mutedText)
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
        HStack(spacing: expanded ? 19 : 10) {
            control("backward.fill", "Previous Track", size: expanded ? 25 : 14, width: 44) {
                library.previous()
            }
            .disabled(library.current == nil || !library.canRequestPlayback)
            let pausable = library.playing || library.preparingCast
            Button(action: library.toggle) {
                Image(systemName: pausable ? "pause.fill" : "play.fill")
                    .font(.system(size: expanded ? 37 : 23, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: pausable)
                    .frame(width: expanded ? 57 : 44, height: expanded ? 50 : 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(pausable ? "Pause" : "Play")
            .help(pausable ? "Pause" : "Play")
            .disabled(library.queue.isEmpty || !library.canRequestPlayback)
            control("forward.fill", "Next Track", size: expanded ? 25 : 14, width: 44) {
                library.next()
            }
            .disabled(!library.canAdvance)
        }
        .buttonStyle(SubtleButton(hoverColor: .white))
    }

    private func control(_ symbol: String, _ name: String, size: CGFloat, width: CGFloat,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(textColor)
                .frame(width: width, height: expanded ? 50 : 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(name)
        .help(name)
    }
}

@MainActor struct QueueModeControls: View {
    @ObservedObject var library: Library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            modeButton("shuffle", library.shuffleEnabled ? "Shuffle On" : "Shuffle Off",
                       active: library.shuffleEnabled, action: library.toggleShuffle)
            modeButton(library.repeatMode == .one ? "repeat.1" : "repeat", library.repeatMode.rawValue,
                       active: library.repeatMode != .off, action: library.cycleRepeat)
            let repeatOff = library.repeatMode == .off
            let autoplayActive = repeatOff && library.autoplayEnabled
            modeButton("infinity",
                       repeatOff ? (library.autoplayEnabled ? "Autoplay On" : "Autoplay Off") : "Autoplay paused by repeat",
                       active: autoplayActive, action: library.toggleAutoplay)
                .disabled(!repeatOff)
        }
    }

    private func modeButton(_ symbol: String, _ label: String, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: symbol)
                .frame(width: 34, height: 32)
                .foregroundStyle(active ? textColor : mutedText)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: active)
                .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(hoverColor: .white))
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
        .modifier(ControlTooltip(label: label))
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
    @AppStorage("expanded-player-volume") private var showsVolume = true
    @AppStorage("expanded-player-details") private var showsDetails = true
    @AppStorage("expanded-player-favorite") private var showsFavorite = true
    @AppStorage("expanded-player-lyrics") private var showsLyricsButton = true
    @AppStorage("expanded-player-queue") private var showsQueueButton = true
    @AppStorage("expanded-player-output") private var showsOutput = true
    @AppStorage("expanded-player-artwork") private var showsArtworkBackdrop = true
    @AppStorage("expanded-player-panel") private var panelRaw = Panel.lyrics.rawValue
    private var panel: Panel { Panel(rawValue: panelRaw) ?? .lyrics }
    @State private var lyricsResult: LyricsCatalog.Result?
    @State private var loading = false
    @State private var lyricsError = false
    @State private var lyricsRetry = 0
    @State private var movingPlayhead = false
    @State private var playhead = 0.0
    @State private var choosingOutput = false
    @State private var choosingPlaylist = false
    @State private var playlistFeedback: String?

    private enum Panel: String { case controls, lyrics, queue, equalizer }
    private struct LyricsRequest: Equatable {
        let songID: String?
        let retry: Int
    }

    var body: some View {
        GeometryReader { geometry in
            if let song = library.current {
                let size = min(360, geometry.size.width * 0.38, max(180, geometry.size.height - 182))
                HStack(spacing: 32) {
                    VStack(alignment: .leading, spacing: 7) {
                        MovingCover(id: song.coverArt, server: library.server,
                                    playing: library.playing && motionVisible, size: size)
                            .frame(width: size, height: size)
                            .shadow(color: .black.opacity(0.38), radius: 18, y: 8)
                        Text(song.title).font(.system(size: 29, weight: .bold))
                            .lineLimit(2).padding(.top, 9)
                        if let artist = song.artist {
                            ArtistCredit(library: library, name: artist, id: song.artistId, beforeOpening: close)
                                .font(.title3.weight(.medium))
                        }
                        if let album = song.album {
                            if let stubAlbum = Album(stubFrom: song) {
                                Button {
                                    close()
                                    library.navigate(.album(stubAlbum))
                                } label: {
                                    Text(album).foregroundStyle(mutedText).lineLimit(1)
                                }
                                .buttonStyle(TextLinkButton())
                                .help("Open album \(album)")
                            } else {
                                Text(album).foregroundStyle(mutedText).lineLimit(1)
                            }
                        }
                    }
                    .frame(width: size, alignment: .leading)
                    VStack(spacing: 10) {
                        utilityBar(song).zIndex(1)
                        if panel == .lyrics {
                            lyricPane
                        } else if panel == .queue {
                            queue()
                                .verticalEdgeFade(14)
                        } else if panel == .equalizer {
                            EqualizerPanel(library: library)
                                .frame(maxHeight: .infinity)
                        } else {
                            Spacer(minLength: 0)
                        }
                        progress(song)
                        PlayerTransport(library: library, expanded: true)
                        if showsVolume {
                            HStack(spacing: 10) {
                                Image(systemName: "speaker.fill")
                                PlayerVolume(library: library)
                                Image(systemName: "speaker.wave.3.fill")
                            }
                            .font(.caption).foregroundStyle(mutedText)
                            .frame(maxWidth: 245)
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
                                .scaleEffect(1.18)
                                .blur(radius: 52)
                                .opacity(0.28)
                                .drawingGroup()
                        }
                        LinearGradient(colors: [canvas.opacity(0.18), canvas.opacity(0.85)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                    .accessibilityHidden(true)
                }
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .stroke(
                            LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.05)],
                                           startPoint: .top, endPoint: .bottom),
                            lineWidth: 0.75
                        )
                        .allowsHitTesting(false)
                }
                .background {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(surface)
                        .shadow(color: .black.opacity(0.28), radius: 28, y: 12)
                }
                .contentShape(RoundedRectangle(cornerRadius: 26))
                .onTapGesture {}
            }
        }
        .frame(maxWidth: 1120, maxHeight: 780)
        .onExitCommand(perform: close)
        .onChange(of: library.current?.id) {
            movingPlayhead = false
            playlistFeedback = nil
        }
        .task(id: LyricsRequest(songID: panel == .lyrics ? library.current?.id : nil, retry: lyricsRetry)) {
            lyricsResult = nil
            lyricsError = false
            loading = false
            guard panel == .lyrics, let song = library.current else { return }
            loading = true
            do {
                let result = try await LyricsCatalog.lookup(song)
                try Task.checkCancellation()
                lyricsResult = result
            } catch {
                if !Task.isCancelled { lyricsError = true }
            }
            if !Task.isCancelled { loading = false }
        }
    }

    private func utilityBar(_ song: Track) -> some View {
        let favorite = library.favoriteOverrides[song.id] ?? (song.starred != nil)
        let canSave = song.localURL == nil && library.server != nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 3) {
                if showsLyricsButton || panel == .lyrics {
                    icon("quote.bubble", panel == .lyrics ? "Hide Lyrics" : "Show Lyrics",
                         active: panel == .lyrics) { toggle(.lyrics) }
                }
                if showsQueueButton || panel == .queue {
                    icon("list.bullet", panel == .queue ? "Hide Queue" : "Show Queue",
                         active: panel == .queue) { toggle(.queue) }
                        .keyboardShortcut("k")
                }
                icon("slider.horizontal.3", panel == .equalizer ? "Hide Equalizer" : "Show Equalizer",
                     active: panel == .equalizer) { toggle(.equalizer) }
                QueueModeControls(library: library)
                Spacer(minLength: 4)
                if showsFavorite && canSave {
                    icon(favorite ? "heart.fill" : "heart",
                         favorite ? "Remove from Favorites" : "Add to Favorites", active: favorite) {
                        Task { await library.setFavorite(song, to: !favorite) }
                    }
                }
                if showsOutput {
                    icon(selectedOutput.symbol, "Audio Output: \(selectedOutput.name)") { choosingOutput.toggle() }
                        .popover(isPresented: $choosingOutput) { outputPicker { choosingOutput = false } }
                }
                Menu {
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
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 30, height: 32)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .modifier(ButtonFeedback())
                .fixedSize()
                .accessibilityLabel("Player Options")
                .modifier(ControlTooltip(label: "Player Options"))
                .popover(isPresented: $choosingPlaylist) {
                    PlaylistChooser(library: library, song: song) { name in
                        playlistFeedback = "Added to \(name)"
                        choosingPlaylist = false
                    }
                    .id(song.id)
                }
                icon("xmark", "Close Player", action: close).keyboardShortcut(.cancelAction)
            }
            if let playlistFeedback {
                Text(playlistFeedback).font(.caption).foregroundStyle(mutedText)
            }
            if let notice = library.notice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                    Text(notice).font(.caption).foregroundStyle(textColor)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    icon("xmark", "Dismiss Message") { library.notice = nil }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(surface.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func icon(_ symbol: String, _ label: String, active: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: symbol)
                .frame(width: 30, height: 32)
                .foregroundStyle(active ? selection : textColor)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: active)
                .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton())
        .accessibilityLabel(label)
        .modifier(ControlTooltip(label: label))
    }

    private func toggle(_ selection: Panel) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            panelRaw = (panel == selection ? Panel.controls : selection).rawValue
        }
    }

    private func progress(_ song: Track) -> some View {
        let details = library.streamDetails?.text ?? library.sourceDetails?.text
        let helpText = showsDetails && details != nil ? audioDetails(song) : ""
        return PlaybackPositionReader(clock: library.playbackPosition) { position in
            VStack(spacing: 4) {
                AccentSlider(value: Binding(
                    get: { movingPlayhead ? playhead : position },
                    set: { if movingPlayhead { playhead = $0 } else { library.seek($0) } }
                ), range: 0...max(library.length, 1), label: "Playback Position", step: 1,
                   smoothing: library.playing ? (library.renderer == nil ? 0.20 : 0.88) : 0) { editing in
                    if editing { playhead = library.position }
                    else { library.seek(playhead) }
                    movingPlayhead = editing
                }
                .id(song.id)
                .disabled(library.length <= 0 || (library.outputBusy && !library.outputCommandQuiet))
                HStack {
                    Text(clock(movingPlayhead ? playhead : position))
                    Spacer(minLength: 8)
                    if library.preparingCast {
                        Text("Preparing audio…")
                    } else if showsDetails, let details {
                        Text(library.streamDetails?.text == nil ? "Source \(details)" : details)
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.08), in: Capsule())
                            .lineLimit(1)
                            .help(helpText)
                    }
                    Spacer(minLength: 8)
                    Text(clock(library.length > 0 ? library.length : nil))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(mutedText)
            }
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
        VStack(alignment: .leading, spacing: 8) {
            if case .lyrics(let lyrics) = lyricsResult {
                PlaybackPositionReader(clock: library.playbackPosition) { position in
                    let active = lyrics.activeLine(at: position)
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 15) {
                                ForEach(lyrics.lines.indices, id: \.self) { index in
                                    lyricLine(lyrics.lines[index], synced: lyrics.synced, index: index, active: active)
                                }
                            }
                            .padding(.vertical, 16)
                            .padding(.trailing, 10)
                        }
                        .verticalEdgeFade(20)
                        .onChange(of: active, initial: true) { previous, index in
                            guard let index else {
                                if !lyrics.lines.isEmpty { scroll.scrollTo(0, anchor: .top) }
                                return
                            }
                            withAnimation(reduceMotion || previous == nil ? nil : .easeInOut(duration: 0.25)) {
                                scroll.scrollTo(index, anchor: UnitPoint(x: 0, y: 0.32))
                            }
                        }
                    }
                }
            } else if loading {
                ProgressView("Loading lyrics…").controlSize(.small)
            } else if lyricsError {
                Text("Couldn’t reach the lyrics catalog.").foregroundStyle(mutedText)
                Button("Retry Lyrics") { lyricsRetry += 1 }.buttonStyle(SubtleButton())
            } else if case .instrumental = lyricsResult {
                Text("Instrumental track").foregroundStyle(mutedText)
            } else {
                Text("No matching lyrics found.").foregroundStyle(mutedText)
            }
            Link("Lyrics from LRCLIB", destination: URL(string: "https://lrclib.net")!)
                .buttonStyle(TextLinkButton())
                .font(.caption2).foregroundStyle(mutedText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func lyricLine(_ line: SongLyrics.Line, synced: Bool, index: Int, active: Int?) -> some View {
        let distance = index - (active ?? -1)
        let minimum = colorContrast == .increased ? 0.72 : 0.32
        let opacity = !synced || distance == 0 ? 1 : distance < 0 ? minimum : max(minimum, 0.84 - 0.10 * Double(distance))
        let label = Text(line.value.isEmpty ? "♪" : line.value)
            .font(.system(size: synced ? 27 : 23, weight: .bold))
            .multilineTextAlignment(.leading)
            .foregroundStyle(textColor.opacity(opacity))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: opacity)
        if synced, let start = line.start {
            Button { library.seek(start / 1000) } label: { label }
                .buttonStyle(TextLinkButton())
                .accessibilityAddTraits(distance == 0 ? .isSelected : [])
        } else {
            label
        }
    }
}
