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

#if !TEACUP_TEST
@main struct TeacupApp: App {
    @StateObject private var library: Library
    private let systemNowPlaying: SystemNowPlaying

    init() {
        SavedServer.migrateDefaultsIfNeeded()
        let library = Library(checkpointDefaults: .standard)
        _library = StateObject(wrappedValue: library)
        systemNowPlaying = SystemNowPlaying(library: library)
    }
    var body: some Scene {
        Window("Teacup", id: "library") { Shelf(library: library) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1120, height: 720)
            .commands {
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
                }
                CommandMenu("Playback") {
                    Button("Play/Pause", action: library.toggle)
                        .keyboardShortcut(.space, modifiers: [])
                        .disabled(library.queue.isEmpty || !library.canStartPlayback)
                    Button("Previous Track", action: library.previous)
                        .keyboardShortcut(.leftArrow)
                        .disabled(library.current == nil || !library.canStartPlayback)
                    Button("Next Track", action: library.next)
                        .keyboardShortcut(.rightArrow)
                        .disabled(!library.canAdvance)
                    Divider()
                    Button("Back 10 Seconds") { library.seek(library.position - 10) }
                        .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                        .disabled(library.length <= 0 || library.outputBusy)
                    Button("Forward 10 Seconds") { library.seek(library.position + 10) }
                        .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                        .disabled(library.length <= 0 || library.outputBusy)
                    Divider()
                    Button("Volume Up") { library.adjustVolume(by: 0.05) }
                        .keyboardShortcut(.upArrow)
                        .disabled(library.renderer != nil && library.receiverVolume == nil)
                    Button("Volume Down") { library.adjustVolume(by: -0.05) }
                        .keyboardShortcut(.downArrow)
                        .disabled(library.renderer != nil && library.receiverVolume == nil)
                    Divider()
                    Button("Mark Dropout") { Task { await library.markDropout() } }
                        .keyboardShortcut("d", modifiers: [.command, .shift])
                        .disabled(!library.canMarkDropout)
                }
            }
    }
}
#endif
