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

@MainActor struct Shelf: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var windowActive
    @ObservedObject var library: Library
    @State private var importing = false
    @State private var connectionMode: ServerConnectionMode?
    @State private var choosingOutput = false
    @State private var showingServer = false
    @State private var macOutput = MacOutput.current()
    @State private var airPlayActive = false
    @State private var railHovered = false

    private let railWidth: CGFloat = 56
    private let expandedRailWidth: CGFloat = 168
    private let railInset: CGFloat = 12
    /// The window has no title bar, so the rail starts below the close, minimise and zoom buttons.
    private let windowButtonClearance: CGFloat = 38

    private var selectedOutput: MacOutput {
        if let renderer = library.renderer { return MacOutput(name: renderer.name, symbol: "hifispeaker") }
        if airPlayActive && macOutput.symbol != "airplay.audio" { return MacOutput(name: "AirPlay", symbol: "airplay.audio") }
        return macOutput
    }
    @State private var showingNowPlaying = false
    @State private var showingPlaylistBuilder = false
    @State private var namingPlaylist = false
    @State private var playlistName = ""
    @State private var playlistDraft: [Track] = []
    @State private var movingPlayhead = false
    @State private var playhead = 0.0
    @FocusState private var queueFocus: QueueFocus?

    private var libraryMotionVisible: Bool {
        windowActive && !showingNowPlaying && connectionMode == nil && !showingPlaylistBuilder
    }

    private var waveformAnalysisRequest: Library.WaveformRequest? {
        library.playing && !reduceMotion ? library.waveformRequest : nil
    }

    private enum QueueRow: Hashable {
        case history(String), queued(UUID), autoplay(UUID)
    }

    private struct QueueFocus: Hashable {
        let row: QueueRow
        let expanded: Bool
    }


    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(library.recentRoutes, id: \.key) { route in
                    let active = route.key == library.route.key
                    LibraryPage(library: library, route: route, active: active,
                                motionVisible: active && libraryMotionVisible,
                                connect: { connectionMode = .existing }, addFiles: { importing = true },
                                buildPlaylist: { showingPlaylistBuilder = true })
                        .id(library.revision)
                        .opacity(active ? 1 : 0)
                        .zIndex(active ? 1 : 0)
                        .allowsHitTesting(active)
                        .disabled(!active)
                        .accessibilityElement(children: active ? .contain : .ignore)
                        .accessibilityHidden(!active)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.19), value: library.route.key)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) { header }
            .padding(.leading, railWidth + railInset * 2)
            .clipped()
        }
        .overlay(alignment: .bottomTrailing) {
            if let notice = library.notice {
                let shape = RoundedRectangle(cornerRadius: 14)
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(notice)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { library.notice = nil } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Dismiss notice")
                    .help("Dismiss")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 420, alignment: .leading)
                .frostedSurface(in: shape, shade: chrome.opacity(0.68))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
                .padding(.trailing, library.showQueue ? queueWidth + 28 : 18)
                .padding(.bottom, playerClearance + 10)
                .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            // Stay clear of the rail in a narrow window, and stay centred in the window in a wide one.
            transport.padding(.bottom, 14).padding(.horizontal, railWidth + railInset * 2)
        }
        // Above the player so the rail's Settings button and its hover labels are never covered.
        .overlay(alignment: .leading) {
            sidebar
                .padding(.leading, railInset)
                .padding(.top, windowButtonClearance)
                .padding(.bottom, railInset)
        }
        .overlay(alignment: .trailing) {
            ZStack(alignment: .trailing) {
                if library.showQueue {
                    let shape = RoundedRectangle(cornerRadius: 22)
                    queuePanel(expanded: false) { library.showQueue = false }
                        .frostedSurface(in: shape, shade: chrome.opacity(0.55))
                        .shadow(color: .black.opacity(0.24), radius: 13, y: 5)
                        .padding(.trailing, 14)
                        .padding(.top, 12)
                        .padding(.bottom, playerClearance + 8)
                        .transition(reduceMotion ? .identity : .offset(x: 8, y: 0).combined(with: .opacity))
                }
            }
            .allowsHitTesting(library.showQueue)
            .accessibilityHidden(!library.showQueue)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.19), value: library.showQueue)
        }
        .allowsHitTesting(!showingNowPlaying && connectionMode == nil)
        .disabled(showingNowPlaying || connectionMode != nil)
        .accessibilityHidden(showingNowPlaying || connectionMode != nil)
        .foregroundStyle(textColor)
        .background(canvas)
        .preferredColorScheme(.dark)
        .tint(selection)
        .frame(minWidth: 900, minHeight: 590)
        .overlay {
            if let connectionMode {
                ConnectionSheet(library: library, mode: connectionMode) { self.connectionMode = nil }
            }
        }
        .sheet(isPresented: $showingPlaylistBuilder) {
            PlaylistBuilder(library: library).tint(selection).preferredColorScheme(.dark)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let audioURLs = urls.filter { $0.isFileURL }
            guard !audioURLs.isEmpty else { return false }
            Task { await library.importFiles(audioURLs) }
            return true
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await library.importFiles(urls) }
            case .failure: library.notice = "Couldn’t open the selected files."
            }
        }
        .overlay {
            if showingNowPlaying {
                ZStack {
                    Button(action: closePlayer) { Color.black.opacity(0.68) }
                        .buttonStyle(.plain)
                        .accessibilityHidden(true)
                    NowPlaying(library: library, selectedOutput: selectedOutput, close: closePlayer,
                               motionVisible: windowActive && !showingPlaylistBuilder,
                               outputPicker: { dismiss in outputPicker(close: dismiss) },
                               queue: { queuePanel(expanded: true, close: {}) },
                               newPlaylist: { track in
                                   playlistDraft = [track]
                                   playlistName = ""
                                   namingPlaylist = true
                               })
                        .padding(.horizontal, 32)
                        .padding(.top, windowButtonClearance)
                        .padding(.bottom, 22)
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showingNowPlaying)
        .controlTooltipLayer()
        // The window has no title bar: everything runs to the top edge and the header shares the row with the window buttons.
        .ignoresSafeArea(.container, edges: .top)
        .alert("New Playlist", isPresented: $namingPlaylist) {
            TextField("Playlist name", text: $playlistName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                let snapshot = playlistDraft
                Task { await library.saveQueue(snapshot, as: name) }
            }
            .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Save \(playlistDraft.count) \(playlistDraft.count == 1 ? "song" : "songs") to your music server.")
        }
        .alert("Dropout Report", isPresented: Binding(
            get: { library.dropoutCapture != nil },
            set: { if !$0 { library.dropoutCapture = nil } }
        )) {
            if case .success(let file) = library.dropoutCapture {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            }
            Button("Done", role: .cancel) {}
        } message: {
            if case .failure(let error) = library.dropoutCapture {
                Text("Couldn’t save the dropout report. \(error.localizedDescription)")
            } else {
                Text("Saved playback details. You can find the report in Finder.")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            library.savePlaybackCheckpoint()
        }
        .onChange(of: library.playbackQueue.currentID) { movingPlayhead = false }
        .task(id: waveformAnalysisRequest) {
            if let request = waveformAnalysisRequest {
                await library.prepareAudioLevels(for: request)
            }
        }
        .task { await library.restore() }
        .task { await library.restoreOutput() }
        .task(id: windowActive) {
            guard windowActive else { return }
            while !Task.isCancelled {
                let current = MacOutput.current()
                if macOutput != current { macOutput = current }
                do { try await library.appClock.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
        .onReceive(library.macAudioPlayer.publisher(for: \.isExternalPlaybackActive, options: [.initial, .new])) {
            airPlayActive = $0
        }
        .task(id: library.revision) { await library.loadHomeReleases() }
        .environment(\.appClock, library.appClock)
        .buttonStyle(SubtleButton())
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 25))
                .foregroundStyle(selection)
                .frame(width: 40)
                .accessibilityHidden(true)
                .padding(.bottom, 8)
            link(.home)
            link(.search).keyboardShortcut("f")
                .padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    link(.artists)
                    link(.albums)
                    link(.songs)
                    link(.playlists)
                    link(.favorites)
                    link(.browse)
                    if !library.files.isEmpty { link(.files) }
                }
            }
            .scrollIndicators(.automatic)
            link(.settings).keyboardShortcut(",")
            serverStatusButton
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .frame(width: railHovered ? expandedRailWidth : railWidth, alignment: .leading)
        .clipShape(.rect(cornerRadius: 19))
        .background {
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .fill(chrome)
                .overlay {
                    RoundedRectangle(cornerRadius: 19, style: .continuous)
                        .stroke(
                            LinearGradient(colors: [.white.opacity(0.12), .white.opacity(0.04)],
                                           startPoint: .top, endPoint: .bottom),
                            lineWidth: 0.75
                        )
                }
                .shadow(color: .black.opacity(0.35), radius: 13, y: 5)
        }
        .contentShape(.rect(cornerRadius: 19))
        .onHover { railHovered = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: railHovered)
    }

    /// The rail entry to light up. Pages without an entry of their own light up the one that leads to them.
    private var railEntry: Library.Page {
        switch library.section {
        case .genres, .decades, .folders: .browse
        case .history: .home
        case .files where library.files.isEmpty: .browse
        case let page: page
        }
    }

    private var serverStatusButton: some View {
        let connected = library.server != nil
        let name = library.serverName ?? library.server?.root.host ?? "Music Server"
        let status = connected ? "Connected" : library.restoring ? library.connectionStatus : "Disconnected"
        return Button {
            if connected { showingServer.toggle() }
            else { connectionMode = .existing }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(connected ? selection : Color.gray)
                    .frame(width: 7, height: 7)
                    .frame(width: 40, height: 25)
                Text(connected ? name : status)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .frame(width: 106, alignment: .leading)
                    .opacity(railHovered ? 1 : 0)
            }
            .frame(width: railHovered ? expandedRailWidth - 16 : 40, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(row: true))
        .accessibilityLabel("Music server")
        .accessibilityValue(connected ? "\(name), connected" : status)
        .help(connected ? "\(name) · Connected" : status)
        .popover(isPresented: $showingServer, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 8) {
                Text(name).font(.headline)
                Text(status).foregroundStyle(mutedText)
                if let address = library.server?.root.absoluteString {
                    Text(address).font(.callout).foregroundStyle(mutedText).textSelection(.enabled)
                }
                // The rows' own padding is pulled back out so their text lines up with the lines above.
                VStack(alignment: .leading, spacing: 8) {
                    serverAction("Add User") { connectionMode = .newUser }
                    serverAction("Add Server") { connectionMode = .newServer }
                    serverAction("Server Settings") { library.navigate(.page(.settings)) }
                }
                .padding(.horizontal, -10)
            }
            .padding(15)
            .frame(minWidth: 215, maxWidth: 300, alignment: .leading)
        }
    }

    private func serverAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            showingServer = false
            action()
        } label: {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .buttonStyle(SubtleButton(row: true))
    }

    private func link(_ page: Library.Page) -> some View {
        let selected = railEntry == page
        return Button {
            if page == .search { library.focusSearch() }
            else { library.navigate(.page(page)) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: page.icon)
                    .font(.system(size: 16, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? selection : textColor)
                    .frame(width: 40, height: 28)
                    .overlay(alignment: .leading) {
                        if selected {
                            Capsule()
                                .fill(selection)
                                .frame(width: 3, height: 15)
                                .padding(.leading, 2)
                        }
                    }
                Text(page.rawValue)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .fixedSize()
                    .opacity(railHovered ? 1 : 0)
            }
            .frame(width: railHovered ? expandedRailWidth - 16 : 40, alignment: .leading)
            .foregroundStyle(textColor)
            .background(selected ? selection.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(row: true))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selected)
        .accessibilityLabel(page.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(railHovered ? "" : page.rawValue)
    }

    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: 1) {
                chevron("chevron.left", label: "Back", action: library.goBack)
                    .disabled(library.backStack.isEmpty)
                    .keyboardShortcut("[")
                chevron("chevron.right", label: "Forward", action: library.goForward)
                    .disabled(library.forwardStack.isEmpty)
                    .keyboardShortcut("]")
                Text(library.route.title)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: library.route.title)
                    .font(.headline)
                    .lineLimit(1)
                    .padding(.leading, 4)
                    .padding(.trailing, 10)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 3)
            .frostedSurface(in: Capsule())

            Spacer()
            if library.route == .page(.files) {
                Button { importing = true } label: { Label("Add Files", systemImage: "plus") }
                    .keyboardShortcut("o")
            }
            Button { library.showQueue.toggle() } label: {
                Label("Queue", systemImage: "list.bullet.rectangle")
                    .foregroundStyle(textColor)
                    .padding(.horizontal, 13)
                    .frame(minHeight: 36)
                    .contentShape(Capsule())
            }
            .buttonStyle(SubtleButton(hoverColor: .white, highlight: AnyShape(Capsule())))
            .frostedSurface(in: Capsule())
            .keyboardShortcut("k")
            .accessibilityLabel("Show Queue")
            .modifier(ControlTooltip(label: "Show Queue", alignment: .bottomTrailing))
            .opacity(library.showQueue ? 0 : 1)
            .allowsHitTesting(!library.showQueue)
            .accessibilityHidden(library.showQueue)
        }
        .buttonStyle(SubtleButton())
        .padding(.horizontal, 24)
        .padding(.leading, railHovered ? expandedRailWidth - railWidth : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: railHovered)
        .frame(height: navigationHeight)
    }

    private func chevron(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 44, height: 36)
                .contentShape(Rectangle())
        }
        // Rounded to follow the ends of the pill these sit in.
        .buttonStyle(SubtleButton(highlight: AnyShape(Capsule().inset(by: 3))))
        .accessibilityLabel(label)
        .help(label)
    }

    private let queueWidth: CGFloat = 298

    private func queuePanel(expanded: Bool, close: @escaping () -> Void) -> some View {
        let queuedIDs = Set(library.queue.map { $0.track.id })
        let recent = Array(library.history.lazy.filter { !queuedIDs.contains($0.id) }.prefix(6))
        let rows = recent.reversed().map { QueueRow.history($0.id) }
            + library.queue.map { QueueRow.queued($0.id) }
            + library.autoplayPreview.map { QueueRow.autoplay($0.entry.id) }
        func revealCurrent(_ scroll: ScrollViewProxy, moveFocus: Bool = true) {
            let row = library.playbackQueue.currentID.map(QueueRow.queued) ?? rows.first
            if let row {
                scroll.scrollTo(row, anchor: .top)
                if moveFocus { queueFocus = QueueFocus(row: row, expanded: expanded) }
            }
        }

        let firstUpcoming = library.firstUpcoming
        let currentIndex = library.playbackQueue.currentIndex
        let hasUpcoming = firstUpcoming < library.queue.count
        let firstQueuedPlayedIndex = currentIndex.map { $0 > 0 ? 0 : nil } ?? nil
        let firstAutoplayID = library.autoplayPreview.first?.entry.id
        let firstUpcomingID = hasUpcoming ? library.queue[firstUpcoming].id : nil
        let firstHistoryID = recent.last?.id

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                if !expanded { QueueModeControls(library: library) }
                Spacer(minLength: 0)
                if hasUpcoming {
                    Button { library.clearUpcomingQueue() } label: {
                        Text("Clear").font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Clear Up Next")
                    .help("Clear Up Next")
                }
                if !library.savableQueue.isEmpty {
                    Button {
                        playlistDraft = library.savableQueue
                        playlistName = ""
                        namingPlaylist = true
                    } label: {
                        Image(systemName: "text.badge.plus").frame(width: 34, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Save Queue as Playlist")
                    .modifier(ControlTooltip(label: "Save Queue as Playlist", alignment: .bottomTrailing))
                }
                if !expanded && library.showQueue { closeQueueButton(close) }
            }
            .zIndex(1)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 11) {
                        ForEach(rows, id: \.self) { row in
                            let focus = QueueFocus(row: row, expanded: expanded)
                            switch row {
                            case .history(let id):
                                if id == firstHistoryID {
                                    queueSectionLabel("Played")
                                }
                                if let track = recent.first(where: { $0.id == id }) {
                                    queueTrackRow(track, focus: focus, played: true) { library.requestPlayback(.history(track)) }
                                }
                            case .queued(let id):
                                if let idx = library.playbackQueue.index(of: id) {
                                    if recent.isEmpty && idx == firstQueuedPlayedIndex {
                                        queueSectionLabel("Played")
                                    } else if idx == currentIndex {
                                        queueSectionLabel("Now Playing")
                                    } else if id == firstUpcomingID {
                                        queueSectionLabel("Up Next")
                                    }
                                    queueItem(at: idx, focus: focus)
                                }
                            case .autoplay(let id):
                                if id == firstAutoplayID {
                                    queueSectionLabel("Autoplay")
                                }
                                if let pick = library.autoplayPreview.first(where: { $0.entry.id == id }) {
                                    queueTrackRow(pick.track, focus: focus) {
                                        library.requestPlayback(.autoplay(pick.entry))
                                    }
                                }
                            }
                        }
                        if library.autoplayLoading && library.autoplayEnabled && library.repeatMode == .off {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Finding related songs…").font(.caption).foregroundStyle(mutedText)
                            }
                            .padding(.top, 4)
                        } else if library.queue.isEmpty && recent.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "music.note")
                                    .font(.title2)
                                Text("Queue is empty")
                                    .font(.callout)
                            }
                            .foregroundStyle(mutedText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 34)
                        }
                    }
                }
                .onAppear { if expanded || library.showQueue { revealCurrent(scroll) } }
                .onChange(of: library.playbackQueue.currentID) { _, _ in
                    if expanded || library.showQueue && !showingNowPlaying {
                        revealCurrent(scroll, moveFocus: queueFocus?.expanded == expanded)
                    }
                }
                .onChange(of: library.showQueue) { _, visible in
                    guard !expanded else { return }
                    if visible && !showingNowPlaying { revealCurrent(scroll) }
                    else if queueFocus?.expanded == false { queueFocus = nil }
                }
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { key in
                    let shortcuts: EventModifiers = [.command, .option, .control, .shift]
                    guard key.modifiers.isDisjoint(with: shortcuts), let focus = queueFocus, focus.expanded == expanded,
                          let index = rows.firstIndex(of: focus.row) else { return .ignored }
                    let destination = index + (key.key == .upArrow ? -1 : 1)
                    if rows.indices.contains(destination) {
                        let row = rows[destination]
                        scroll.scrollTo(row)
                        queueFocus = QueueFocus(row: row, expanded: expanded)
                    }
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard !expanded, library.showQueue else { return .ignored }
                    close()
                    return .handled
                }
            }
        }
        .padding(expanded ? 0 : 17)
        .frame(width: expanded ? nil : queueWidth)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func queueSectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(mutedText)
            .textCase(.uppercase)
            .padding(.top, 4)
    }

    private func queueItem(at row: Int, focus: QueueFocus) -> some View {
        let entry = library.queue[row]
        let current = entry.id == library.playbackQueue.currentID
        let upcoming = row >= library.firstUpcoming
        let track = entry.track
        return queueTrackRow(track, focus: focus, current: current, played: !current && !upcoming,
                             onRemove: upcoming ? { library.changeUpcoming(entry.id, by: nil) } : nil) {
            if current {
                library.requestPlayback(.current(entry.id, pause: library.playing || library.preparingCast))
            } else {
                library.requestPlayback(.queued(entry.id))
            }
        }
        .draggable(upcoming ? entry.id.uuidString : "")
        .dropDestination(for: String.self) { items, _ in
            guard upcoming, let raw = items.first, let draggedID = UUID(uuidString: raw) else { return false }
            library.moveUpcoming(draggedID, before: entry.id)
            return true
        }
        .contextMenu {
            if upcoming {
                Button("Move Up") { library.changeUpcoming(entry.id, by: -1) }
                    .disabled(row == library.firstUpcoming)
                Button("Move Down") { library.changeUpcoming(entry.id, by: 1) }
                    .disabled(row + 1 == library.queue.count)
                Divider()
                Button("Remove from Queue") { library.changeUpcoming(entry.id, by: nil) }
            }
        }
    }

    private func closeQueueButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark").frame(width: 34, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton())
        .accessibilityLabel("Close Queue")
        .modifier(ControlTooltip(label: "Close Queue", alignment: .bottomTrailing))
    }

    private func queueTrackRow(_ track: Track, focus: QueueFocus, current: Bool = false, played: Bool = false,
                               onRemove: (() -> Void)? = nil, play: @escaping () -> Void) -> some View {
        let action = current && library.playing ? "Pause" : "Play"
        let artSize: CGFloat = current ? 60 : 49
        return QueueRowHoverContainer(trackTitle: track.title, onRemove: onRemove) {
            Button(action: play) {
                RecordArt(id: track.coverArt, server: library.server, pixels: 120, zoomsOnHover: true)
                    .frame(width: artSize, height: artSize)
                    .overlay {
                        if current {
                            ZStack {
                                RoundedRectangle(cornerRadius: 9).fill(.black.opacity(0.59))
                                PlayingIndicator(playing: library.playing,
                                                 visible: focus.expanded
                                                    ? windowActive && !showingPlaylistBuilder
                                                    : library.showQueue && libraryMotionVisible,
                                                 clock: library.playbackPosition, trace: library.currentAudioLevels, tint: .white)
                                    .scaleEffect(1.12)
                            }
                            .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(SubtleButton())
            .accessibilityHidden(true)
            .disabled(!library.canRequestPlayback)
            VStack(alignment: .leading, spacing: 4) {
                Button(action: play) {
                    Text(track.title)
                        .font(current ? .headline : .callout.weight(.medium))
                        .underline(queueFocus == focus)
                        .foregroundStyle(current ? selection : textColor)
                        .lineLimit(current ? 2 : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TextLinkButton())
                .accessibilityLabel("\(action) \(track.title)")
                .accessibilityAddTraits(current ? .isSelected : [])
                .disabled(!library.canRequestPlayback)
                .focusable(library.canRequestPlayback)
                .focused($queueFocus, equals: focus)
                .focusEffectDisabled()
                .onKeyPress(.return) {
                    guard library.canRequestPlayback else { return .ignored }
                    play()
                    return .handled
                }
                if let artist = track.artist {
                    ArtistCredit(library: library, name: artist, id: track.artistId,
                                 color: mutedText)
                        .font(.caption)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .opacity(played ? 0.55 : 1)
        .modifier(SubtleRow(hoverColor: .white, cornerRadius: 12))
        .onTapGesture {
            if library.canRequestPlayback { play() }
        }
    }

    private func outputPicker(close: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Audio Output").font(.headline)
                Spacer()
                Button { Task { await library.scanOutputs() } } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 26, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubtleButton())
                .accessibilityLabel("Scan for DLNA Devices")
                .disabled(library.scanningOutputs)
            }
            outputRow(macOutput.name, systemImage: macOutput.symbol, destination: nil, close: close)
            if library.renderer == nil {
                HStack {
                    Text(airPlayActive ? "AirPlay (selected)" : "AirPlay")
                    Spacer()
                    // AVRoutePickerView draws its own button and highlight.
                    AirPlayPicker(player: library.macAudioPlayer)
                        .fixedSize()
                }
            }
            Divider()
            Text("DLNA Speakers & Receivers").font(.caption.weight(.semibold)).foregroundStyle(mutedText)
            let available = library.outputs
            if available.isEmpty {
                if library.scanningOutputs {
                    ProgressView("Looking for devices…").controlSize(.small)
                } else if let error = library.outputError {
                    Text(error).font(.callout).foregroundStyle(mutedText)
                } else {
                    Text("No DLNA receivers found.")
                        .font(.callout).foregroundStyle(mutedText)
                }
            }
            ForEach(available) { device in
                outputRow(device.name, systemImage: "hifispeaker", destination: device, close: close)
            }
            if library.renderer != nil && library.receiverVolume == nil {
                Text("Receiver volume unavailable.").font(.caption).foregroundStyle(mutedText)
            }
        }
        .padding(16)
        .frame(width: 290)
        .task { await library.scanOutputs(reuseRecent: true) }
    }

    private func outputRow(_ name: String, systemImage: String, destination: DLNARenderer?, close: @escaping () -> Void) -> some View {
        let selected = library.renderer?.id == destination?.id && (destination != nil || !airPlayActive)
        return Button {
            library.selectOutput(destination)
            close()
        } label: {
            HStack {
                Label(name, systemImage: systemImage)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(selection) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(row: true))
        // Pulls the row's own padding back out so its icon lines up with the headings; the highlight runs into the margin.
        .padding(.horizontal, -10)
        .disabled(!library.canSelectOutput)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func openPlayer(openingLyrics: Bool = false) {
        if openingLyrics {
            UserDefaults.standard.set("lyrics", forKey: "expanded-player-panel")
        }
        showingNowPlaying = true
    }

    private func closePlayer() {
        showingNowPlaying = false
    }

    private var transport: some View {
        let busyLabel: String? = library.preparingCast
            ? "Preparing audio…"
            : (library.restoringOutput ? "Connecting output…" : (library.outputBusy && !library.outputCommandQuiet ? "Sending to \(selectedOutput.name)…" : nil))
        return HStack(spacing: 16) {
            HStack(spacing: 10) {
                Button { openPlayer() } label: {
                    RecordArt(id: library.current?.coverArt, server: library.server, pixels: 120, zoomsOnHover: true)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(SubtleButton())
                .disabled(library.current == nil)
                .accessibilityLabel("Open Now Playing")
                .help("Open Now Playing")
                VStack(alignment: .leading, spacing: 3) {
                    Button { openPlayer() } label: {
                        Text(library.current?.title ?? "No track").fontWeight(.semibold).lineLimit(1)
                    }
                    .buttonStyle(TextLinkButton())
                    .disabled(library.current == nil)
                    .help(library.current?.title ?? "")
                    if let busyLabel {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text(busyLabel).font(.caption).foregroundStyle(mutedText).lineLimit(1)
                        }
                    } else if let track = library.current, let artist = track.artist {
                        ArtistCredit(library: library, name: artist, id: track.artistId).font(.caption)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minWidth: 178, maxWidth: 260, alignment: .leading)
            VStack(spacing: 5) {
                PlayerTransport(library: library, expanded: false)
                PlaybackPositionReader(clock: library.playbackPosition) { position in
                    HStack(spacing: 8) {
                        Text(clock(movingPlayhead ? playhead : position))
                            .frame(width: 44, alignment: .trailing)
                        AccentSlider(value: Binding(
                            get: { movingPlayhead ? playhead : position },
                            set: { value in
                                if movingPlayhead { playhead = value }
                                else { library.seek(value) }
                            }
                        ), range: 0...max(library.length, 1), label: "Playback Position", step: 1,
                           smoothing: library.playing ? (library.renderer == nil ? 0.20 : 0.88) : 0) { editing in
                            if editing { playhead = library.position }
                            else { library.seek(playhead) }
                            movingPlayhead = editing
                        }
                        .id(library.current?.id)
                        .disabled(library.length <= 0 || (library.outputBusy && !library.outputCommandQuiet))
                        Text(clock(library.length > 0 ? library.length : nil))
                            .frame(width: 44, alignment: .leading)
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(mutedText)
            }
            .frame(maxWidth: .infinity)
            HStack(spacing: 14) {
                Button { openPlayer(openingLyrics: true) } label: {
                    Image(systemName: "quote.bubble")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SubtleButton())
                .accessibilityLabel("Lyrics")
                .help("Lyrics")
                .disabled(library.current == nil)
                HStack(spacing: 8) {
                    PlayerVolume(library: library).frame(width: 62)
                    Button {
                        choosingOutput.toggle()
                    } label: {
                        Image(systemName: selectedOutput.symbol)
                            .font(.system(size: 15, weight: .medium))
                            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: selectedOutput.symbol)
                            .frame(width: 36, height: 36)
                            .foregroundStyle(library.renderer == nil ? textColor : selection)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: library.renderer != nil)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtleButton())
                    .accessibilityLabel("Audio Output: \(selectedOutput.name)")
                    .help(library.restoringOutput ? "Restoring audio output…" : selectedOutput.name)
                    .popover(isPresented: $choosingOutput, arrowEdge: .top) { outputPicker { choosingOutput = false } }
                }
                .frame(width: 106)
            }
            .frame(width: 178, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .frame(minWidth: 650, maxWidth: 820)
        .padding(.horizontal, 20)
        .frostedSurface(in: RoundedRectangle(cornerRadius: 23), shade: chrome.opacity(0.22))
        .contentShape(RoundedRectangle(cornerRadius: 23))
    }
}

struct QueueRowHoverContainer<Content: View>: View {
    let trackTitle: String
    let onRemove: (() -> Void)?
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rowHovered = false
    @State private var removeHovered = false

    var body: some View {
        HStack(spacing: 11) {
            content()
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(removeHovered ? textColor : mutedText)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(removeHovered ? Color.white.opacity(0.18) : Color.white.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .scaleEffect(removeHovered && !reduceMotion ? 1.08 : 1)
                .opacity(rowHovered ? 1 : 0)
                .allowsHitTesting(rowHovered)
                .onHover { removeHovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: rowHovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: removeHovered)
                .accessibilityLabel("Remove \(trackTitle) from Queue")
                .help("Remove from Queue")
            }
        }
        .onHover { rowHovered = $0 }
    }
}

struct QueueOutsideClickRegion: NSViewRepresentable {
    let dismiss: () -> Void

    func makeNSView(context: Context) -> QueueOutsideClickView { QueueOutsideClickView() }

    func updateNSView(_ view: QueueOutsideClickView, context: Context) {
        view.dismiss = dismiss
    }

    static func dismantleNSView(_ view: QueueOutsideClickView, coordinator: ()) {
        view.stopMonitoring()
    }
}

final class QueueOutsideClickView: NSView {
    var dismiss: (() -> Void)?
    private var clickMonitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stopMonitoring()
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // Observe clicks without laying a hit target over the scrollable page.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, let window, window === event.window, let content = window.contentView,
                  content.bounds.contains(content.convert(event.locationInWindow, from: nil)),
                  !bounds.contains(convert(event.locationInWindow, from: nil)),
                  let dismiss else { return event }
            dismiss()
            return event
        }
    }

    func stopMonitoring() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
    }
}

struct JumpRailTrackingRegion: NSViewRepresentable {
    let rowHeight: CGFloat
    let rowCount: Int
    let active: Bool
    let onHover: (Int?) -> Void

    func makeNSView(context: Context) -> JumpRailTrackingView { JumpRailTrackingView() }

    func updateNSView(_ view: JumpRailTrackingView, context: Context) {
        view.rowHeight = rowHeight
        view.rowCount = rowCount
        view.onHover = onHover
        view.setActive(active)
    }

    static func dismantleNSView(_ view: JumpRailTrackingView, coordinator: ()) {
        view.stopMonitoring()
    }
}

final class JumpRailTrackingView: NSView {
    var rowHeight: CGFloat = 0
    var rowCount = 0
    var onHover: ((Int?) -> Void)?
    private var pointerArea: NSTrackingArea?
    private var moveMonitor: Any?
    private var isActive = false
    private var lastHover: Int?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            startMonitoringIfNeeded()
        } else {
            stopMonitoring()
            if lastHover != nil {
                lastHover = nil
                onHover?(nil)
            }
        }
    }

    func stopMonitoring() {
        if let moveMonitor {
            NSEvent.removeMonitor(moveMonitor)
            self.moveMonitor = nil
        }
    }

    private func startMonitoringIfNeeded() {
        guard isActive, moveMonitor == nil, let window else { return }
        window.acceptsMouseMovedEvents = true
        // Observe the window’s moves even when a SwiftUI button owns the hit region.
        moveMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            if let self, self.isActive, self.window === event.window { self.updateHover(with: event) }
            return event
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        stopMonitoring()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        startMonitoringIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerArea { removeTrackingArea(pointerArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerArea = area
    }

    override func mouseEntered(with event: NSEvent) { if isActive { updateHover(with: event) } }
    override func mouseExited(with event: NSEvent) {
        if lastHover != nil {
            lastHover = nil
            onHover?(nil)
        }
    }

    private func updateHover(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let next: Int?
        if rowHeight > 0, bounds.contains(point) {
            let index = Int((point.y - bounds.minY) / rowHeight)
            next = (0..<rowCount).contains(index) ? index : nil
        } else {
            next = nil
        }
        if lastHover != next {
            lastHover = next
            onHover?(next)
        }
    }

}

struct JumpRailLayout {
    let heights: [CGFloat]
    let fontSizes: [CGFloat]

    init(rowHeight: CGFloat, count: Int, hovered: Int?) {
        var heights = Array(repeating: rowHeight, count: count)
        let baseFontSize = min(11, rowHeight * 0.91)
        let weights: [CGFloat] = (0..<count).map { index in
            guard let hovered else { return 1 }
            switch abs(index - hovered) {
            case 0: return 2.65
            case 1: return 2.05
            case 2: return 1.62
            case 3: return 1.28
            default: return 1
            }
        }
        if let hovered, heights.indices.contains(hovered) {
            let above = 0..<hovered
            let below = (hovered + 1)..<count
            let total = rowHeight * CGFloat(count)
            let focusHeight = rowHeight * weights[hovered]
            let half = focusHeight / 2
            let center = rowHeight * (CGFloat(hovered) + 0.5)
            // Keep the focused letter aligned with its resting position when there is room.
            let spaceAbove = min(max(center - half, rowHeight * 0.55 * CGFloat(above.count)),
                                 total - focusHeight - rowHeight * 0.55 * CGFloat(below.count))
            heights[hovered] = focusHeight
            for (indices, space) in [(above, spaceAbove), (below, total - focusHeight - spaceAbove)] {
                let weight = weights[indices].reduce(0, +)
                for index in indices { heights[index] = space * weights[index] / weight }
            }
        }
        self.heights = heights
        fontSizes = zip(weights, heights).map { weight, height in
            min(28, baseFontSize * weight, height * 0.96)
        }
    }
}

enum AlphabeticalIndex {
    struct Entry<Item: Identifiable & Sendable>: Sendable {
        let item: Item
        let letter: String
        let searchable: String
    }

    static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ#").map(String.init)
    static let alphabetSet = Set(alphabet)

    static func folded(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    static func build<Item: Identifiable & Sendable>(_ snapshot: [(Item, String, String)]) -> [Entry<Item>] {
        snapshot.sorted {
            $0.1.localizedStandardCompare($1.1) == .orderedAscending
        }.map { item, title, extra in
            let normalized = folded(title)
            let first = normalized.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1).uppercased()
            let letter = alphabetSet.contains(first) ? first : "#"
            return Entry(item: item, letter: letter, searchable: normalized + " " + folded(extra))
        }
    }
}

@MainActor struct AlphabeticalBrowser<Item: Identifiable & Sendable, Rows: View>: View {
    let title: String
    let items: [Item]
    let name: KeyPath<Item, String>
    let detail: (Item) -> String
    let active: Bool
    let loading: Bool
    let failure: String?
    let retry: () -> Void
    @ViewBuilder let rows: ([Item], [Item], Int) -> Rows

    private struct Section: Identifiable {
        let id: String
        let items: [Item]
        let offset: Int
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveringLetter: Int?
    @State private var query = ""
    @State private var index: [AlphabeticalIndex.Entry<Item>] = []
    @State private var sections: [Section] = []
    @Environment(\.appClock) private var clock
    @State private var ordered: [Item] = []
    @State private var letters = Set<String>()
    @State private var filterRevision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(mutedText)
                    .accessibilityHidden(true)
                TextField("Search \(title.lowercased())", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(SubtleButton())
                        .accessibilityLabel("Clear Search")
                }
            }
            .padding(10)
            .background(surface, in: RoundedRectangle(cornerRadius: 9))

            if let failure {
                HStack {
                    Label(failure, systemImage: "exclamationmark.circle")
                    Button("Retry", action: retry).buttonStyle(SubtleButton())
                }
            }
            if loading {
                ProgressView(items.isEmpty ? "Loading \(title.lowercased())…" : "Loading more \(title.lowercased())…")
                    .controlSize(.small)
            }
            if !sections.isEmpty {
                results
            } else if !loading && failure == nil {
                Text(query.isEmpty ? "No \(title.lowercased())" : "No matches")
                    .foregroundStyle(mutedText)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 29)
        .padding(.top, 27 + navigationHeight)
        .padding(.bottom, 12)
        .frame(maxWidth: 1200, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity)
        .task(id: items.count) {
            let snapshot = items.map { ($0, $0[keyPath: name], detail($0)) }
            let built = await Task.detached(priority: .userInitiated) {
                AlphabeticalIndex.build(snapshot)
            }.value
            guard !Task.isCancelled else { return }
            index = built
            filter()
        }
        .task(id: query) {
            if !query.isEmpty {
                do { try await clock.sleep(for: .milliseconds(120)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            filter()
        }
    }

    private var results: some View {
        ScrollViewReader { proxy in
            HStack(alignment: .top, spacing: 10) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(sections) { section in
                            LazyVStack(alignment: .leading, spacing: 5) {
                                Text(section.id)
                                    .font(.headline)
                                    .foregroundStyle(mutedText)
                                    .accessibilityAddTraits(.isHeader)
                                rows(section.items, ordered, section.offset)
                            }
                            .id(section.id)
                        }
                    }
                }
                .contentMargins(.bottom, playerClearance, for: .scrollContent)
                .onChange(of: filterRevision) {
                    if !query.isEmpty, let first = sections.first { proxy.scrollTo(first.id, anchor: .top) }
                }
                GeometryReader { geometry in
                    let height = min(17, geometry.size.height / CGFloat(AlphabeticalIndex.alphabet.count))
                    let effectiveHover = hoveringLetter.flatMap {
                        AlphabeticalIndex.alphabet.indices.contains($0) && letters.contains(AlphabeticalIndex.alphabet[$0]) ? $0 : nil
                    }
                    let layout = JumpRailLayout(rowHeight: height, count: AlphabeticalIndex.alphabet.count, hovered: effectiveHover)
                    VStack(spacing: 0) {
                        ForEach(AlphabeticalIndex.alphabet.indices, id: \.self) { index in
                            let letter = AlphabeticalIndex.alphabet[index]
                            let available = letters.contains(letter)
                            Button {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.30)) {
                                    proxy.scrollTo(letter, anchor: .top)
                                }
                            } label: {
                                Text(letter)
                                    .font(.system(size: layout.fontSizes[index], weight: .semibold, design: .monospaced))
                                    .foregroundStyle(letterColor(at: index, available: available))
                                    .frame(width: 40, height: layout.heights[index])
                                    .contentShape(Rectangle())
                            }
                            // Kept to the letter's own slot so it never spills onto the letters above and below.
                            .buttonStyle(SubtleButton(highlight: AnyShape(RoundedRectangle(cornerRadius: 7))))
                            .disabled(!available)
                            .accessibilityLabel(letter == "#" ? "Jump to numbers and symbols" : "Jump to \(letter)")
                        }
                    }
                    .background {
                        JumpRailTrackingRegion(rowHeight: height, rowCount: AlphabeticalIndex.alphabet.count, active: active) { target in
                            if hoveringLetter != target { hoveringLetter = target }
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { drag in
                                guard height > 0 else { return }
                                let idx = max(0, min(AlphabeticalIndex.alphabet.count - 1, Int(drag.location.y / height)))
                                if hoveringLetter != idx { hoveringLetter = idx }
                                let letter = AlphabeticalIndex.alphabet[idx]
                                if letters.contains(letter) {
                                    proxy.scrollTo(letter, anchor: .top)
                                }
                            }
                            .onEnded { _ in hoveringLetter = nil }
                    )
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: effectiveHover)
                }
                .frame(width: 40)
                .padding(.bottom, playerClearance)
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                    hoveringLetter = nil
                }
            }
        }
    }

    private func letterColor(at index: Int, available: Bool) -> Color {
        guard available else { return mutedText.opacity(0.5) }
        return hoveringLetter == index ? textColor : selection
    }

    private func filter() {
        let needle = AlphabeticalIndex.folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let found = index.filter { needle.isEmpty || $0.searchable.contains(needle) }
        let groups = Dictionary(grouping: found, by: \.letter)
        var offset = 0
        sections = AlphabeticalIndex.alphabet.compactMap { letter in
            guard let group = groups[letter] else { return nil }
            let entries = group.map(\.item)
            let section = Section(id: letter, items: entries, offset: offset)
            offset += entries.count
            return section
        }
        ordered = sections.flatMap(\.items)
        letters = Set(groups.keys)
        filterRevision += 1
    }
}

@MainActor struct AlbumCard: View {
    let album: Album
    let server: Server?
    let canPlay: Bool
    let onOpen: () -> Void
    let onPlay: () -> Void
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Button(action: onOpen) {
                    RecordArt(id: album.coverArt, server: server, zoomsOnHover: true)
                        .aspectRatio(1, contentMode: .fit)
                }
                .buttonStyle(.plain)
                .help(album.name)
                if hovered && canPlay {
                    Button(action: onPlay) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(selection, in: Circle())
                            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                    }
                    .buttonStyle(SubtleButton(highlight: AnyShape(Circle())))
                    .padding(8)
                    .accessibilityLabel("Play \(album.name)")
                    .help("Play \(album.name)")
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .onHover { hovered = $0 }
            Button(action: onOpen) {
                Text(album.name).font(.callout.weight(.semibold)).foregroundStyle(textColor).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(TextLinkButton())
            .help(album.name)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
