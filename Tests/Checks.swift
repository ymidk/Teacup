import Darwin
import Foundation

struct CheckFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckFailure(message) }
}

@main struct Checks {
    @MainActor static func main() async {
        do {
            let origin = URL(string: CommandLine.arguments[1])!
            try connectionChecks()
            try autoplayChecks()
            try await autoplayLibraryCheck(origin)
            try await relayChecks()
            try await relayHandoffBackpressureCheck(origin)
            try await recoveryChecks(origin)
            try await replacementCheck(origin)
            try await handoffCheck(origin, playing: true)
            try await handoffCheck(origin, playing: false)
            try await falseStartCheck(origin)
            try await waveformCheck(origin)
            print("All SoundShelf checks passed.")
        } catch {
            print("FAIL:", error.localizedDescription)
            exit(1)
        }
    }

    static func connectionChecks() throws {
        func connect(_ address: String, allowHTTP: Bool = false) -> Server? {
            try? Server(address: address, username: "tester", password: "fixture-password", allowLocalHTTP: allowHTTP)
        }
        try require(connect("music.example.com:8443")?.root.absoluteString == "https://music.example.com:8443",
                    "Bare addresses must default to HTTPS.")
        try require(connect("http://192.168.1.10:4533") == nil, "HTTP must require opt-in.")
        try require(connect("http://192.168.1.10:4533", allowHTTP: true) != nil,
                    "An opted-in private IPv4 server must work.")
        try require(connect("http://public.example.com", allowHTTP: true) == nil, "Plaintext DNS hosts must be rejected.")
        try require(connect("http://203.0.113.20", allowHTTP: true) == nil, "Plaintext public IPs must be rejected.")
        try require(connect("https://user:password@music.example.com") == nil, "URL credentials must be rejected.")
        let url = connect("https://music.example.com")?.url("ping")
        try require(url?.absoluteString.contains("fixture-password") == false, "The password must not appear in the URL.")
        print("Connection policy passed.")
    }

    static func autoplayChecks() throws {
        let seed = Track(id: "seed", title: "Seed", artist: "Artist", album: "Seed Album", albumId: "seed-album")
        let recentAlbum = Track(id: "heard-six-ago", title: "Heard It", artist: "Artist",
                                album: "Recent Album", albumId: "recent-album")
        let olderSong = Track(id: "older", title: "Older Song", artist: "Artist", albumId: "older-album")
        let recent = [seed] + (1...5).map { Track(id: "before-\($0)", title: "Before \($0)") } + [recentAlbum]
            + (7...16).map { Track(id: "before-\($0)", title: "Before \($0)") } + [olderSong]
        let queued = Track(id: "queued", title: "Queued", albumId: "upcoming-album")
        let matches = [
            recentAlbum,
            Track(id: "same-album", title: "Different Song", artist: "Guest", albumId: "recent-album"),
            Track(id: "same-album-no-id", title: "Another Song", artist: "Artist", album: "Recent Album"),
            Track(id: "remaster", title: "Older Song (2018 Remaster)", artist: "Artist", albumId: "remasters"),
            Track(id: "upcoming-sibling", title: "Upcoming Sibling", albumId: "upcoming-album"),
            Track(id: "fresh-first", title: "Fresh First", artist: "Artist", albumId: "fresh-album"),
            Track(id: "fresh-sibling", title: "Fresh Sibling", artist: "Artist", albumId: "fresh-album"),
            Track(id: "fresh-second", title: "Fresh Second", artist: "Different Artist", albumId: "different-album")
        ].map { RelatedTrack(track: $0, source: .sonic) }
        let picks = RecommendationRanking.select(matches, seed: seed, recent: recent, queued: [queued], limit: 10)
        try require(Set(picks.map(\.id)) == ["fresh-first", "fresh-second"],
                    "Autoplay must skip recent songs and albums and use each queued album only once.")
        let playbackDuringSearch = Track(id: "heard-while-searching", title: "Another Track", albumId: "fresh-album")
        let refreshed = RecommendationRanking.withoutRepeats(picks, seed: seed,
                                                             recent: [playbackDuringSearch] + recent, queued: [queued])
        try require(refreshed.map(\.id) == ["fresh-second"],
                    "Suggestions from a pending search must respect music played while searching.")
        print("Autoplay cooldown passed.")
    }

    static func autoplayLibraryCheck(_ origin: URL) async throws {
        let server = try Server(address: origin.absoluteString, username: "tester", password: "fixture-password",
                                allowLocalHTTP: true)
        let seed = Track(id: "seed", title: "Seed", albumId: "seed-album")
        let heard = Track(id: "heard", title: "Heard", albumId: "heard-album")
        let recent = [seed] + (1...5).map { Track(id: "before-\($0)", title: "Before \($0)") } + [heard]
        let picks = try await server.relatedTracks(to: seed, recentlyPlayed: recent, excluding: [], limit: 1)
        try require(picks.map(\.id) == ["unplayed-library-song"],
                    "When sonic matches come from a recent album, autoplay should find an unplayed album in the library.")
        print("Autoplay Navidrome fallback passed.")
    }

    static func relayChecks() async throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let relay = try await DLNARelay.prepare(resource: DLNAResource(source: file, contentType: "audio/flac", suffix: "flac"),
                                               peer: "127.0.0.1")
        defer { relay.stop() }
        let url = try await relay.start()
        var stalled: [Int32] = []
        defer { for fd in stalled { close(fd) } }
        for _ in 0..<12 {
            let fd = try connectRelay(url)
            stalled.append(fd)
            let incoming = Array("GET ".utf8)
            _ = incoming.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        }
        for fd in stalled {
            var connection = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&connection, 1, 8_000)
            var byte: UInt8 = 0
            try require(ready == 1 && recv(fd, &byte, 1, 0) <= 0,
                        "Each incomplete header should be closed by the relay deadline.")
        }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-15", forHTTPHeaderField: "Range")
        let (body, reply) = try await URLSession.shared.data(for: request)
        try require((reply as? HTTPURLResponse)?.statusCode == 206 && body.count == 16,
                    "A valid range must still work after the stalled connection is closed.")
        print("Relay deadline and byte range passed.")
    }

    static func connectRelay(_ url: URL, receiveBuffer: Int32? = nil) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try require(fd >= 0, "Fixture socket could not open.")
        if var receiveBuffer {
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
        }
        var peer = sockaddr_in()
        peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        peer.sin_family = sa_family_t(AF_INET)
        peer.sin_port = UInt16(url.port!).bigEndian
        _ = inet_pton(AF_INET, "127.0.0.1", &peer.sin_addr)
        let connected = withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            throw CheckFailure("Fixture client could not reach the local relay.")
        }
        return fd
    }

    static func relayHandoffBackpressureCheck(_ origin: URL) async throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
            .appendingPathComponent("backpressure-audio.flac")
        let original = try Data(contentsOf: file)
        let source = origin.appendingPathComponent("buffered-flac")
        let relay = try await DLNARelay.prepare(resource: DLNAResource(source: source, contentType: "audio/flac", suffix: "flac"),
                                               peer: "127.0.0.1", fullyBuffered: true)
        defer { relay.stop() }
        relay.setAwaitingHandoff(true)
        let url = try await relay.start()
        let fd = try connectRelay(url, receiveBuffer: 16_384)
        defer { close(fd) }
        let request = Data("GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
        let sent = request.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        try require(sent == request.count, "The renderer fixture could not request the queued stream.")
        // A renderer may open the next stream early and leave its receive window full.
        try await Task.sleep(for: .seconds(11))
        relay.setAwaitingHandoff(false)
        try await Task.sleep(for: .seconds(7))
        relay.noteReceiverProgress()
        try await Task.sleep(for: .seconds(4))
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            var connection = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&connection, 1, 1_000)
            if ready <= 0 { continue }
            let received = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if received <= 0 { break }
            response.append(contentsOf: buffer.prefix(received))
        }
        guard let headers = response.range(of: Data("\r\n\r\n".utf8)) else {
            throw CheckFailure("Queued audio did not return an HTTP response.")
        }
        try require(response.suffix(from: headers.upperBound) == original,
                    "Buffered FLAC must survive pausing reads during prefetch and while receiver playback advances.")
        print("Queued receiver backpressure and FLAC integrity passed.")
    }

    static func renderer(_ origin: URL, route: String) async throws -> DLNARenderer {
        let endpoint = origin.appendingPathComponent(route).appendingPathComponent("description")
        guard let device = await DLNARenderer.reconnect(endpoint, expectedID: "A001AD00-ABCD-4000-8000-D00100000001")
        else { throw CheckFailure("Could not connect to fixture renderer.") }
        return device
    }

    struct Counts: Decodable {
        let loads: Int
        let plays: Int
        let stops: Int
        let playedOld: Bool
    }

    static func counts(_ origin: URL, route: String) async throws -> Counts {
        let (body, _) = try await URLSession.shared.data(from: origin.appendingPathComponent(route).appendingPathComponent("counts"))
        return try JSONDecoder().decode(Counts.self, from: body)
    }

    @MainActor static func recoveryChecks(_ origin: URL) async throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: file, contentType: "audio/flac", suffix: "flac")
        for (route, loads, plays) in [("missing-uri", 2, 1), ("missing-play", 1, 2), ("lost-reply", 1, 1)] {
            let device = try await renderer(origin, route: route)
            let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1")
            defer { relay.stop() }
            let stream = try await relay.start()
            let sample = try await device.startAfterDenonWake(stream, mime: resource.mime, title: "Fixture", artist: nil,
                relay: relay, wokeAt: ContinuousClock.now.advanced(by: .seconds(-15)), didSubmit: {})
            let count = try await counts(origin, route: route)
            try require(sample.belongs(to: stream) && (sample.position ?? 0) > 0,
                        "Recovery must verify advancing position for the chosen stream.")
            try require(count.loads == loads && count.plays == plays && !count.playedOld,
                        "Unexpected commands or the wrong stream played in \(route).")
            print("Receiver recovery passed:", route)
        }
    }

    @MainActor static func replacementCheck(_ origin: URL) async throws {
        for route in ["replace", "pause", "switch-output"] {
            let device = try await renderer(origin, route: route)
            let session = DLNAPlaybackSession()
            let file = URL(fileURLWithPath: CommandLine.arguments[2])
            let resource = DLNAResource(source: file, contentType: "audio/flac", suffix: "flac")
            var abandonedCompleted = false
            let first = Track(id: "first", title: "First")
            let second = Track(id: "second", title: "Second")
            session.start(first, resource: resource, on: device, at: 0) { _ in abandonedCompleted = true }
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while try await counts(origin, route: route).plays == 0 {
                try require(ContinuousClock.now < deadline, "The first Play did not reach the test receiver.")
                try await Task.sleep(for: .milliseconds(50))
            }
            try require(session.cancelStart(), "The pending playback should be cancellable.")
            await session.whenIdle()
            if route == "replace" {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    session.start(second, resource: resource, on: device, at: 0) { result in
                        continuation.resume(with: result.map { _ in () })
                    }
                }
            }
            let state = try await counts(origin, route: route)
            try require(!abandonedCompleted && state.stops == 1 && state.plays == (route == "replace" ? 2 : 1),
                        "Cancelled playback must stop once and never complete or retry.")
            session.stopTransport()
            print("Pending playback cancellation passed:", route)
        }
    }

    @MainActor static func handoffCheck(_ origin: URL, playing: Bool) async throws {
        let route = playing ? "handoff" : "stopped-handoff"
        let device = try await renderer(origin, route: route)
        let session = DLNAPlaybackSession()
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: file, contentType: "audio/flac", suffix: "flac")
        let first = Track(id: "first", title: "First")
        let second = Track(id: "second", title: "Second")
        defer { session.stopTransport(); session.clearUpcoming() }
        let started = try await withCheckedThrowingContinuation { continuation in
            session.start(first, resource: resource, on: device, at: 0) { continuation.resume(with: $0) }
        }
        session.prepareUpcoming(second, resource: resource, device: device)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !session.hasQueueUpdate {
            try require(ContinuousClock.now < deadline, "The next relay did not become ready.")
            try await Task.sleep(for: .milliseconds(50))
        }
        await session.updateQueue(on: device)
        guard let armed = session.armed, let stream = armed.stream else { throw CheckFailure("The receiver did not arm the next relay.") }
        try require(stream != started.stream, "Queued audio must have its own URL.")
        _ = try await URLSession.shared.data(from: origin.appendingPathComponent(route).appendingPathComponent("advance"))
        if playing {
            try await Task.sleep(for: .seconds(1))
            let sample = try await device.playbackSample()
            try require(sample.confirmsNativeHandoff(to: stream) && session.adopt(armed),
                        "The session must adopt the receiver’s advancing native transition.")
        } else {
            let premature = try await device.playbackSample()
            try require(premature.state == "PLAYING" && premature.belongs(to: stream) &&
                        !premature.confirmsNativeHandoff(to: stream),
                        "A PLAYING reply at 0:00 must leave the next stream armed for recovery.")
            _ = try await URLSession.shared.data(from: origin.appendingPathComponent(route).appendingPathComponent("stall"))
            let sample = try await device.playbackSample()
            try require(!sample.confirmsStoppedHandoff(to: stream, nearEnd: false),
                        "Do not restart a different stream during the current song.")
            try require(!sample.confirmsStoppedHandoff(to: started.stream, nearEnd: true),
                        "An unrelated receiver URI must not count as a handoff.")
            try require(sample.confirmsStoppedHandoff(to: stream, nearEnd: true),
                        "Recognize when the receiver switched to the queued stream and stayed stopped.")
            let recovered = try await withCheckedThrowingContinuation { continuation in
                session.start(second, resource: resource, on: device, at: 0) { continuation.resume(with: $0) }
            }
            try require(recovered.sample.state == "PLAYING" && recovered.sample.belongs(to: recovered.stream)
                        && recovered.stream != stream,
                        "Explicitly starting queued audio must use a fresh URL, independent of the prefetched connection.")
        }
        let count = try await counts(origin, route: route)
        try require(count.plays == (playing ? 1 : 2) && count.stops == 0,
                    "The receiver should receive an extra Play only when the native handoff stalls.")
        print(playing ? "Native receiver handoff passed." : "Stopped next-track handoff passed.")
    }

    static func falseStartCheck(_ origin: URL) async throws {
        let device = try await renderer(origin, route: "false-start-paused")
        let source = URL(fileURLWithPath: CommandLine.arguments[2])
        let resource = DLNAResource(source: source, contentType: "audio/flac", suffix: "flac")
        let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1")
        defer { relay.stop() }
        let stream = try await relay.start()
        _ = try await URLSession.shared.data(from: stream)
        try require(relay.audioTransferStarted, "The fixture must simulate a receiver that has already read audio.")
        let zeroDuration = DLNAPlaybackSample(state: "PLAYING", trackURI: stream.absoluteString, position: 0, duration: 0)
        try require(!zeroDuration.confirmsStart(of: stream, at: 0, elapsed: .seconds(1)),
                    "A receiver reporting zero duration must still show progress.")
        do {
            _ = try await device.startPlayback(stream, mime: resource.mime, title: "Skipped Track",
                                               artist: nil, resumeAt: 0, relay: relay)
            throw CheckFailure("PLAYING at 0:00 before a pause must not count as a successful start.")
        } catch let failure as DLNAStartTimeout {
            try require(failure.sample?.pausedBeforeProgress == true && failure.errorDescription != nil,
                        "A receiver that immediately pauses before advancing must surface a start error.")
        }
        let count = try await counts(origin, route: "false-start-paused")
        try require(count.plays == 1 && count.stops == 0,
                    "An explicit pause must not be overridden by another Play.")
        print("False receiver start reports an error.")
    }

    static func waveformCheck(_ origin: URL) async throws {
        guard let trace = await AudioLevelTrace.sampleStream(origin.appendingPathComponent("waveform")) else {
            throw CheckFailure("Waveform analysis could not decode a streamed audio file.")
        }
        try require(trace.level(at: 0.5) == 0 && trace.level(at: 1.5) > 0.5 && trace.level(at: 2.5) == 0,
                    "The waveform must follow the decoded audio from quiet to loud and back.")
        print("Streamed waveform matches the audio.")
    }
}
