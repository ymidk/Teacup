import Foundation

final class PlaybackDiagnostics: @unchecked Sendable {
    static let shared = PlaybackDiagnostics()
    private static let lookback: TimeInterval = 45
    private let lock = NSLock()
    private var events: [Event] = []

    struct Mark: Codable, Sendable {
        let time: Date
        let title: String
        let artist: String?
        let output: String
        let positionSeconds: Double?
        let playing: Bool
        let stream: String?
    }

    enum EventKind: String, Codable, Sendable {
        case receiverSample, receiverPollFailed, audioRequested, sourceReadFailed
        case slowSourceRead, slowReceiverWrite, receiverWriteInterrupted, receiverWriteTimedOut
    }

    struct Event: Codable, Sendable {
        let time: Date
        let kind: EventKind
        let stream: String?
        let transport: String?
        let expectedStream: Bool?
        let positionSeconds: Double?
        let byteOffset: UInt64?
        let milliseconds: Int64?
    }

    enum Trigger: String, Codable, Sendable {
        case sourceStall, transferFailed, receiverPaused, receiverStopped
    }

    struct Report: Codable, Sendable {
        let trigger: Trigger?
        let mark: Mark
        let events: [Event]
    }

    private static let validStates: Set<String> = [
        "STOPPED", "PLAYING", "TRANSITIONING", "PAUSED_PLAYBACK", "NO_MEDIA_PRESENT",
        "RECORDING", "PAUSED_RECORDING"
    ]

    func record(_ kind: EventKind, stream: String?, sample: DLNAPlaybackSample? = nil,
                expected: URL? = nil, byteOffset: UInt64? = nil, milliseconds: Int64? = nil) {
        let status = sample?.state.map { Self.validStates.contains($0) ? $0 : "UNKNOWN" }
        let event = Event(time: .now, kind: kind, stream: stream, transport: status,
                          expectedStream: expected.flatMap { url in sample.map { $0.belongs(to: url) } },
                          positionSeconds: Self.validPosition(sample?.position),
                          byteOffset: byteOffset, milliseconds: milliseconds)
        lock.withLock {
            events.append(event)
            if events.count > 240 { events.removeFirst(events.count - 240) }
        }
    }

    func recentTransferFault(stream: String, since start: Date) -> (time: Date, trigger: Trigger)? {
        lock.withLock {
            for event in events.reversed() where event.stream == stream && event.time > start {
                switch event.kind {
                case .slowSourceRead where (event.milliseconds ?? 0) >= 1_500:
                    return (event.time, .sourceStall)
                case .sourceReadFailed, .receiverWriteTimedOut:
                    return (event.time, .transferFailed)
                default:
                    continue
                }
            }
            return nil
        }
    }

    func report(for mark: Mark, trigger: Trigger? = nil) -> Report {
        let start = mark.time.addingTimeInterval(-Self.lookback)
        let end = mark.time.addingTimeInterval(3)
        let recent = lock.withLock { events.filter { $0.time >= start && $0.time <= end } }
        return Report(trigger: trigger, mark: mark, events: recent.sorted { $0.time < $1.time })
    }

    static func validPosition(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    static func save(_ report: Report, to directory: URL? = nil) throws -> URL {
        let files = FileManager.default
        let folder: URL
        if let directory {
            folder = directory
        } else {
            let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true)
            folder = support
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "local.soundshelf.dev", isDirectory: true)
                .appendingPathComponent("Playback Reports", isDirectory: true)
        }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = report.trigger.map { "Latest-\($0.rawValue).json" }
            ?? "Dropout-\(Int(report.mark.time.timeIntervalSince1970))-\(UUID().uuidString).json"
        let url = folder.appendingPathComponent(name)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(report).write(to: url, options: .atomic)
        return url
    }
}
