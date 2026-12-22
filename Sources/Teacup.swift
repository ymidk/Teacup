import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class TextInputResponderObserver {
    private let onChange: (Bool) -> Void
    private var notificationTokens: [NSObjectProtocol] = []
    private var keyWindowObserver: NSKeyValueObservation?

    init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSText.didBeginEditingNotification,
            NSText.didEndEditingNotification
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            notificationTokens.append(token)
        }
        refresh()
    }

    func refresh() {
        guard let app = NSApp else {
            keyWindowObserver = nil
            onChange(false)
            return
        }
        let keyWindow = app.keyWindow
        keyWindowObserver = keyWindow?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.updateState() }
        }
        updateState()
    }

    private func updateState() {
        let editing = (NSApp?.keyWindow?.firstResponder is NSTextView)
        onChange(editing)
    }
}

struct TeacupCommands: Commands {
    let library: Library

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Files…") {
                library.navigate(.page(.files))
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.audio]
                panel.allowsMultipleSelection = true
                panel.canChooseDirectories = false
                if panel.runModal() == .OK, !panel.urls.isEmpty {
                    Task { await library.importFiles(panel.urls) }
                }
            }
            .keyboardShortcut("o")
            .disabled(library.modalSheetActive)
        }
        CommandMenu("Playback") {
            Button("Play/Pause", action: library.toggle)
                .keyboardShortcut(.space, modifiers: [])
                .disabled(library.playbackShortcutsSuspended || library.queue.isEmpty || !library.canStartPlayback)
            Button("Previous Track", action: library.previous)
                .keyboardShortcut(.leftArrow)
                .disabled(library.playbackShortcutsSuspended || library.current == nil || !library.canStartPlayback)
            Button("Next Track", action: library.next)
                .keyboardShortcut(.rightArrow)
                .disabled(library.playbackShortcutsSuspended || !library.canAdvance)
            Divider()
            Button("Back 10 Seconds") { library.seek(library.position - 10) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(library.playbackShortcutsSuspended || library.length <= 0 || library.outputBusy)
            Button("Forward 10 Seconds") { library.seek(library.position + 10) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(library.playbackShortcutsSuspended || library.length <= 0 || library.outputBusy)
            Divider()
            Button("Volume Up") { library.adjustVolume(by: 0.05) }
                .keyboardShortcut(.upArrow)
                .disabled(library.playbackShortcutsSuspended || (library.renderer != nil && library.receiverVolume == nil))
            Button("Volume Down") { library.adjustVolume(by: -0.05) }
                .keyboardShortcut(.downArrow)
                .disabled(library.playbackShortcutsSuspended || (library.renderer != nil && library.receiverVolume == nil))
            Divider()
            Button("Mark Dropout") { Task { await library.markDropout() } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(library.modalSheetActive || !library.canMarkDropout)
        }
        CommandMenu("Go") {
            Button("Command Menu", action: library.toggleCommandMenu)
                .keyboardShortcut("k")
                .disabled(library.modalSheetActive)
            Divider()
            ForEach(Array(Library.numberedPages.enumerated()), id: \.element) { index, page in
                Button(page.rawValue) { library.jump(to: page) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                    .disabled(library.modalSheetActive)
            }
        }
    }
}

#if !TEACUP_TEST

@main struct TeacupApp: App {
    @State private var library: Library
    private let systemNowPlaying: SystemNowPlaying
    private let textInputObserver: TextInputResponderObserver

    init() {
        SavedServer.migrateDefaultsIfNeeded()
        let library = Library(settings: .standard, persistsCheckpoint: true)
        _library = State(initialValue: library)
        systemNowPlaying = SystemNowPlaying(library: library)
        textInputObserver = TextInputResponderObserver { [weak library] active in
            if let library, library.textInputActive != active {
                library.textInputActive = active
            }
        }
    }
    var body: some Scene {
        Window("Teacup", id: "library") { Shelf(library: library) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1120, height: 720)
            .commands {
                TeacupCommands(library: library)
            }
    }
}
#endif
