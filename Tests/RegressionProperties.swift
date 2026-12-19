import Foundation
import Network
import os

// MARK: - In-Process Programmable HTTP/SOAP & Telnet Test Doubles

/// Lightweight loopback HTTP/1.1 server for fast, deterministic in-process property tests.
private final class MockHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data

        var soapAction: String? {
            headers["soapaction"]?.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                .split(separator: "#").last.map(String.init)
        }

        func xmlTag(_ name: String) -> String? {
            guard let text = String(data: body, encoding: .utf8),
                  let open = text.range(of: "<\(name)>"),
                  let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
            return String(text[open.upperBound..<close.lowerBound])
        }
    }

    struct Response: Sendable {
        let status: Int
        let contentType: String
        let body: Data

        static func xml(_ text: String, status: Int = 200) -> Response {
            Response(status: status, contentType: "text/xml; charset=utf-8", body: Data(text.utf8))
        }

        static func json(_ text: String, status: Int = 200) -> Response {
            Response(status: status, contentType: "application/json", body: Data(text.utf8))
        }

        static func soap(_ action: String, service: String = "urn:schemas-upnp-org:service:AVTransport:1",
                         fields: [(String, String)], status: Int = 200) -> Response {
            let inner = fields.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
            return .xml(
                """
                <?xml version="1.0" encoding="utf-8"?>
                <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:\(action)Response xmlns:u="\(service)">\(inner)</u:\(action)Response></s:Body></s:Envelope>
                """,
                status: status
            )
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "local.teacup.test.mock-http")
    private let handlerLock: OSAllocatedUnfairLock<@Sendable (Request) async -> Response>
    private let connectionsLock = OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>(initialState: [:])
    private(set) var port: UInt16 = 0

    var origin: URL { URL(string: "http://127.0.0.1:\(port)")! }

    init(handler: @escaping @Sendable (Request) async -> Response = { _ in .xml("", status: 404) }) throws {
        self.handlerLock = OSAllocatedUnfairLock(initialState: handler)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
    }

    func setHandler(_ handler: @escaping @Sendable (Request) async -> Response) {
        handlerLock.withLock { $0 = handler }
    }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    if let p = self.listener.port?.rawValue {
                        continuation.resume(returning: p)
                    } else {
                        continuation.resume(throwing: CheckFailure("MockHTTPServer failed to bind port."))
                    }
                case .failed(let error):
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .cancelled:
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        let active = connectionsLock.withLock { dict -> [NWConnection] in
            let list = Array(dict.values)
            dict.removeAll()
            return list
        }
        for conn in active { conn.cancel() }
    }

    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        connectionsLock.withLock { $0[id] = conn }
        conn.start(queue: queue)
        Task { [weak self] in
            defer {
                conn.cancel()
                self?.connectionsLock.withLock { $0[id] = nil }
            }
            guard let self, let req = try? await self.readRequest(from: conn) else { return }
            let handler = self.handlerLock.withLock { $0 }
            let resp = await handler(req)
            let reason = resp.status == 200 ? "OK" : (resp.status == 500 ? "Internal Server Error" : "Error")
            let header = "HTTP/1.1 \(resp.status) \(reason)\r\nContent-Type: \(resp.contentType)\r\nContent-Length: \(resp.body.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(header.utf8)
            payload.append(resp.body)
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    cont.resume()
                })
            }
        }
    }

    private func readRequest(from conn: NWConnection) async throws -> Request? {
        var buffer = Data()
        let sep = Data("\r\n\r\n".utf8)
        var headerEnd: Data.Index?
        var contentLength = 0
        while true {
            if let end = headerEnd, buffer.count - end >= contentLength {
                break
            }
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data, !data.isEmpty { cont.resume(returning: data) }
                    else if isComplete { cont.resume(returning: Data()) }
                    else { cont.resume(returning: Data()) }
                }
            }
            if chunk.isEmpty { break }
            buffer.append(chunk)
            if headerEnd == nil, let range = buffer.range(of: sep) {
                headerEnd = range.upperBound
                let headerText = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                for line in headerText.components(separatedBy: "\r\n").dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        if key == "content-length" {
                            contentLength = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                }
            }
        }
        guard let end = headerEnd else { return nil }
        let headerText = String(decoding: buffer[..<(end - 4)], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }
        let body = Data(buffer[end..<min(buffer.count, end + contentLength)])
        return Request(method: String(parts[0]), path: String(parts[1]), headers: headers, body: body)
    }
}

/// Lightweight loopback Denon AVR telnet stub for testing DenonMainZone wake and network readiness.
private final class MockDenonTelnet: @unchecked Sendable {
    struct State: Sendable {
        var power: String
        var source: String
        var connections: Int = 0
        var ignoreFirstSinet: Bool
        var ignoredSinet: Bool = false
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "local.teacup.test.mock-telnet")
    private let state: OSAllocatedUnfairLock<State>
    private let connectionsLock = OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>(initialState: [:])
    private(set) var port: UInt16 = 0

    init(power: String = "ZMOFF", source: String = "SITV", ignoreFirstSinet: Bool = true) throws {
        self.state = OSAllocatedUnfairLock(initialState: State(power: power, source: source, ignoreFirstSinet: ignoreFirstSinet))
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
    }

    func reset(power: String, source: String, ignoreFirstSinet: Bool) {
        state.withLock {
            $0.power = power
            $0.source = source
            $0.connections = 0
            $0.ignoreFirstSinet = ignoreFirstSinet
            $0.ignoredSinet = false
        }
    }

    var connectionCount: Int { state.withLock { $0.connections } }
    var currentSource: String { state.withLock { $0.source } }
    var currentPower: String { state.withLock { $0.power } }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    if let p = self.listener.port?.rawValue { continuation.resume(returning: p) }
                    else { continuation.resume(throwing: CheckFailure("MockDenonTelnet failed to bind port.")) }
                case .failed(let error):
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .cancelled:
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        let active = connectionsLock.withLock { dict -> [NWConnection] in
            let list = Array(dict.values)
            dict.removeAll()
            return list
        }
        for conn in active { conn.cancel() }
    }

    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        connectionsLock.withLock { $0[id] = conn }
        state.withLock { $0.connections += 1 }
        conn.start(queue: queue)
        Task { [weak self] in
            defer {
                conn.cancel()
                self?.connectionsLock.withLock { $0[id] = nil }
            }
            guard let self else { return }
            var buf = Data()
            while true {
                let chunk: Data = (try? await withCheckedThrowingContinuation { cont in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 256) { data, _, _, error in
                        if let error { cont.resume(throwing: error) }
                        else { cont.resume(returning: data ?? Data()) }
                    }
                }) ?? Data()
                if chunk.isEmpty { break }
                buf.append(chunk)
                while let cr = buf.firstIndex(of: 13) {
                    let raw = String(decoding: buf[..<cr], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    buf.removeSubrange(...cr)
                    let reply: String? = self.state.withLock { st in
                        switch raw {
                        case "ZM?": return st.power
                        case "ZMON": st.power = "ZMON"; return "ZMON"
                        case "SI?": return st.source
                        case "SINET":
                            if st.ignoreFirstSinet && !st.ignoredSinet {
                                st.ignoredSinet = true
                                return nil
                            }
                            st.source = "SINET"
                            return "SINET"
                        default: return nil
                        }
                    }
                    if let reply {
                        let data = Data((reply + "\r").utf8)
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            conn.send(content: data, completion: .contentProcessed { _ in cont.resume() })
                        }
                    }
                }
            }
        }
    }
}

private func mockDescriptionXML(
    name: String = "Test Receiver",
    udn: String = "A001AD00-ABCD-4000-8000-D00100000099",
    withVolume: Bool = false
) -> String {
    let renderingControl = withVolume ? """
    <service>
      <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
      <controlURL>/volume</controlURL>
      <SCPDURL>/volume-schema</SCPDURL>
    </service>
    """ : ""
    return """
    <root><device><friendlyName>\(name)</friendlyName><UDN>uuid:\(udn)</UDN>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <controlURL>/control</controlURL>
      </service>
      \(renderingControl)
    </serviceList></device></root>
    """
}

private func mockVolumeSchemaXML(min: Int = 0, max: Int = 100, step: Int = 1) -> String {
    """
    <scpd><serviceStateTable><stateVariable>
      <name>Volume</name>
      <allowedValueRange><minimum>\(min)</minimum><maximum>\(max)</maximum><step>\(step)</step></allowedValueRange>
    </stateVariable></serviceStateTable></scpd>
    """
}

// MARK: - Property Framework Self-Check

private func prop_propertyFramework() throws {
    // 1. Deterministic replay from identical seeds.
    var rngA = SeededRNG(seed: 0xDEAD_BEEF_1234_5678)
    var rngB = SeededRNG(seed: 0xDEAD_BEEF_1234_5678)
    let valuesA = (0..<64).map { _ in rngA.next() }
    let valuesB = (0..<64).map { _ in rngB.next() }
    try require(valuesA == valuesB, "SeededRNG must produce identical sequences for identical seeds.")

    // 2. Integer shrinking minimizes to the exact failing boundary.
    do {
        try forAll("shrink_int", iterations: 200, seed: 42, Gen.int(in: 0...1000)) { n in
            if n >= 37 { throw CheckFailure("too big") }
        }
        throw CheckFailure("Expected shrink_int to fail.")
    } catch let failure as PropertyFailure {
        try require(failure.shrunkExample == "37", "Expected shrunk int 37, got \(failure.shrunkExample).")
        try require(failure.seed == 42, "Expected seed 42 in failure report.")
    }

    // 3. Array / action-sequence shrinking minimizes a long sequence to the minimal failing elements.
    enum TinyAction: Sendable, CustomStringConvertible {
        case noop, triggerA, triggerB
        var description: String {
            switch self {
            case .noop: "noop"
            case .triggerA: "A"
            case .triggerB: "B"
            }
        }
    }
    let actionGen = Gen<TinyAction>.actions(of: .element(of: [.noop, .triggerA, .triggerB]), count: 0...25)
    do {
        try forAll("shrink_actions", iterations: 200, seed: 99, actionGen) { steps in
            var sawA = false
            for step in steps {
                if case .triggerA = step { sawA = true }
                if case .triggerB = step, sawA { throw CheckFailure("A before B") }
            }
        }
        throw CheckFailure("Expected shrink_actions to fail.")
    } catch let failure as PropertyFailure {
        try require(failure.shrunkExample == "[A, B]", "Expected shrunk sequence [A, B], got \(failure.shrunkExample).")
    }
}

// MARK: - 2b1d650: fix: prevent autoplay repeats and unify the queue

private struct AutoplayCase: Sendable, CustomStringConvertible {
    let seed: Track
    let recent: [Track]
    let queued: [Track]
    let pool: [RelatedTrack]
    let limit: Int

    var description: String {
        "limit=\(limit), seed=\(seed.id), recent=\(recent.map(\.id)), queued=\(queued.map(\.id)), pool=\(pool.map { "\($0.track.id)(\($0.track.title)|\($0.track.albumId ?? "-")|\($0.track.album ?? "-"))" })"
    }
}

private func prop_2b1d650_autoplayCooldown() throws {
    let artists = ["Artist A", "Artist B", "Artist C", "Artist D", "Artist E"]
    let titles = ["Dawn", "Echoes", "Horizon", "Lantern", "Velvet", "Mirage", "Pulse", "Drift"]
    let suffixes = ["", " (2019 Remaster)", " - Live", " [Radio Edit]", " (Acoustic)", " - Demo", " (Remix)"]
    let albumNames = ["Album One", "Album Two", "Album Three", "Album Four", "Album Five", "Album Six"]
    let sources: [RelatedTrack.Source] = [.sonic, .song, .artist, .genre, .catalog, .library]

    func makeTrackGen(idPrefix: String, allowLocalOrVideo: Bool) -> Gen<Track> {
        let idGen = Gen.int(in: 1...18).map { "\(idPrefix)\($0)" }
        let artistGen = Gen.element(of: artists)
        let titleGen = Gen.zip(Gen.element(of: titles), Gen.element(of: suffixes)).map { $0 + $1 }
        let albumIdxGen = Gen.int(in: 0...(albumNames.count - 1))
        let albumIDModeGen = Gen.int(in: 0...2) // 0: canonical id, 1: alternate id (same name!), 2: nil
        let mediaFlagGen = allowLocalOrVideo ? Gen.int(in: 0...10) : Gen.constant(0)
        return Gen.zip(Gen.zip(idGen, artistGen), Gen.zip(titleGen, albumIdxGen), Gen.zip(albumIDModeGen, mediaFlagGen)).map { part1, part2, part3 in
            let (rawID, artist) = part1
            let (title, albumIdx) = part2
            let (albumIDMode, mediaFlag) = part3
            let isLocal = allowLocalOrVideo && mediaFlag == 9
            let isVideo = allowLocalOrVideo && mediaFlag == 10
            let id = isLocal ? "file:///tmp/\(rawID).flac" : rawID
            let albumID: String? = switch albumIDMode {
            case 0: "alb-\(albumIdx)"
            case 1: "alt-\(albumIdx)-\(rawID)"
            default: nil
            }
            return Track(
                id: id, title: title, artist: artist,
                album: albumNames[albumIdx], albumId: albumID,
                duration: 210, artistId: "art-\(artist)", genre: "Indie Rock",
                year: 2020, isVideo: isVideo ? true : nil
            )
        }
    }

    let caseGen: Gen<AutoplayCase> = Gen.zip(
        makeTrackGen(idPrefix: "t", allowLocalOrVideo: false),
        Gen.array(of: makeTrackGen(idPrefix: "t", allowLocalOrVideo: false), count: 0...14),
        Gen.array(of: makeTrackGen(idPrefix: "t", allowLocalOrVideo: false), count: 0...5),
        Gen.zip(
            Gen.array(of: Gen.zip(makeTrackGen(idPrefix: "t", allowLocalOrVideo: true), Gen.element(of: sources))
                .map { RelatedTrack(track: $0, source: $1) }, count: 0...16),
            Gen.int(in: 0...8)
        )
    ).map { seed, recent, queued, poolAndLimit in
        AutoplayCase(seed: seed, recent: recent, queued: queued, pool: poolAndLimit.0, limit: poolAndLimit.1)
    }

    func normText(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
    func refArtist(_ t: Track) -> String {
        let name = t.artist.map(normText) ?? ""
        return name.isEmpty ? (t.artistId ?? "") : name
    }
    func refSongKey(_ t: Track) -> String {
        let suffix = /(?i)\s*(?:[-–—]|\(|\[)\s*(?:\d{4}\s+)?(?:remaster(?:ed)?|radio edit|live|acoustic|instrumental|remix|alternate take|demo)\b.*$/
        let base = t.title.replacing(suffix, with: "")
        return refArtist(t) + "|" + normText(base.isEmpty ? t.title : base)
    }
    func refAlbumKeys(_ t: Track) -> Set<String> {
        var keys = Set<String>()
        if let id = t.albumId, !id.isEmpty { keys.insert("id|" + id) }
        if let name = t.album.map(normText), !name.isEmpty { keys.insert("name|" + refArtist(t) + "|" + name) }
        return keys
    }

    try forAll("prop_2b1d650_autoplayCooldown", iterations: 60, caseGen) { c in
        let blockedTracks = c.queued + [c.seed] + c.recent
        let blockedIDs = Set(blockedTracks.map(\.id))
        let blockedSongs = Set(blockedTracks.map(refSongKey))
        let blockedAlbums = Set((c.queued + c.recent.prefix(12)).flatMap(refAlbumKeys))

        let selected = RecommendationRanking.select(c.pool, seed: c.seed, recent: c.recent, queued: c.queued, limit: c.limit)
        try require(selected.count <= c.limit, "select returned \(selected.count) > limit \(c.limit)")

        func verifyNoRepeats(_ picks: [RelatedTrack], enforceRemoteNonVideo: Bool, label: String) throws {
            var seenIDs = Set<String>()
            var seenSongs = Set<String>()
            var seenAlbums = Set<String>()
            for item in picks {
                let t = item.track
                if enforceRemoteNonVideo {
                    try require(t.localURL == nil, "\(label) returned local track \(t.id)")
                    try require(t.isVideo != true, "\(label) returned video track \(t.id)")
                }
                try require(!blockedIDs.contains(t.id), "\(label) repeated blocked track ID \(t.id)")
                let sk = refSongKey(t)
                try require(!blockedSongs.contains(sk), "\(label) repeated blocked songKey \(sk)")
                let ak = refAlbumKeys(t)
                try require(blockedAlbums.isDisjoint(with: ak), "\(label) repeated blocked album \(ak)")
                try require(seenIDs.insert(t.id).inserted, "\(label) returned duplicate track ID \(t.id)")
                try require(seenSongs.insert(sk).inserted, "\(label) returned duplicate songKey \(sk)")
                try require(seenAlbums.isDisjoint(with: ak), "\(label) returned two tracks from same album \(ak)")
                seenAlbums.formUnion(ak)
            }
        }

        try verifyNoRepeats(selected, enforceRemoteNonVideo: true, label: "select")
        let filtered = RecommendationRanking.withoutRepeats(c.pool, seed: c.seed, recent: c.recent, queued: c.queued)
        try verifyNoRepeats(filtered, enforceRemoteNonVideo: false, label: "withoutRepeats")
    }
}

// MARK: - d98f69d: fix: recover stopped receiver handoffs and simplify queue

private struct StoppedHandoffCase: Sendable, CustomStringConvertible {
    let state: String?
    let uriChoice: Int // 0: current, 1: next, 2: other, 3: nil
    let hasNext: Bool
    let nearEnd: Bool
    let position: Double?
    let lastKnown: Double
    let elapsedSeconds: Int

    var description: String {
        let posText = position.map { String($0) } ?? "nil"
        return "state=\(state ?? "nil"), uriChoice=\(uriChoice), hasNext=\(hasNext), nearEnd=\(nearEnd), pos=\(posText), lastKnown=\(lastKnown), elapsed=\(elapsedSeconds)s"
    }
}

private func prop_d98f69d_stoppedHandoffRecovery() throws {
    let currentURL = URL(string: "http://127.0.0.1:9001/current.flac")!
    let nextURL = URL(string: "http://127.0.0.1:9001/next.flac")!
    let otherURL = URL(string: "http://127.0.0.1:9001/other.flac")!

    let states: [String?] = ["STOPPED", "PLAYING", "PAUSED_PLAYBACK", "TRANSITIONING", "NO_MEDIA_PRESENT", nil, "UNKNOWN"]
    let gen: Gen<StoppedHandoffCase> = Gen.zip(
        Gen.zip(Gen.element(of: states), Gen.int(in: 0...3)),
        Gen.zip(Gen.bool(), Gen.bool()),
        Gen.zip(Gen.optional(Gen.double(in: 0...300)), Gen.double(in: 0...250)),
        Gen.int(in: 0...20)
    ).map { a, b, c, elapsed in
        StoppedHandoffCase(state: a.0, uriChoice: a.1, hasNext: b.0, nearEnd: b.1,
                           position: c.0, lastKnown: c.1, elapsedSeconds: elapsed)
    }

    try forAll("prop_d98f69d_stoppedHandoffRecovery", iterations: 300, gen) { c in
        let uri: String? = switch c.uriChoice {
        case 0: currentURL.absoluteString
        case 1: nextURL.absoluteString
        case 2: otherURL.absoluteString
        default: nil
        }
        let sample = DLNAPlaybackSample(state: c.state, trackURI: uri, position: c.position, duration: 240)
        let targetNext: URL? = c.hasNext ? nextURL : nil
        let expected = (c.state == "STOPPED" && c.nearEnd && targetNext != nil && uri == targetNext?.absoluteString)
        let actual = sample.confirmsStoppedHandoff(to: targetNext, nearEnd: c.nearEnd)
        try require(actual == expected, "confirmsStoppedHandoff returned \(actual), expected \(expected)")

        let stopped = sample.stoppedPosition(lastKnown: c.lastKnown, elapsed: .seconds(c.elapsedSeconds))
        try require(stopped >= c.lastKnown, "stoppedPosition moved backward: \(stopped) < \(c.lastKnown)")
        let upper = c.lastKnown + Double(c.elapsedSeconds) + 3
        try require(stopped <= upper + 1e-9, "stoppedPosition exceeded upper bound \(upper): \(stopped)")
    }
}

// MARK: - 39284b2: fix: require progress before accepting Denon handoffs

private struct NativeHandoffCase: Sendable, CustomStringConvertible {
    let state: String?
    let matchesNext: Bool
    let position: Double?

    var description: String {
        let posText = position.map { String($0) } ?? "nil"
        return "state=\(state ?? "nil"), matchesNext=\(matchesNext), position=\(posText)"
    }
}

private func prop_39284b2_nativeHandoffRequiresProgress() throws {
    let nextURL = URL(string: "http://127.0.0.1:9002/next.flac")!
    let otherURL = URL(string: "http://127.0.0.1:9002/current.flac")!
    let states: [String?] = ["PLAYING", "PAUSED_PLAYBACK", "STOPPED", "TRANSITIONING", "NO_MEDIA_PRESENT", nil]
    let posGen: Gen<Double?> = Gen<Double?>.frequency([
        (2, Gen<Double?>.constant(nil)),
        (3, Gen<Double?>.constant(0.0)),
        (1, Gen<Double?>.constant(-1.0)),
        (4, Gen<Double>.double(in: 0.1...240.0).map { Optional($0) })
    ])
    let gen: Gen<NativeHandoffCase> = Gen.zip(Gen.element(of: states), Gen.bool(), posGen).map {
        NativeHandoffCase(state: $0, matchesNext: $1, position: $2)
    }

    try forAll("prop_39284b2_nativeHandoffRequiresProgress", iterations: 300, gen) { c in
        let sample = DLNAPlaybackSample(
            state: c.state,
            trackURI: c.matchesNext ? nextURL.absoluteString : otherURL.absoluteString,
            position: c.position,
            duration: 240
        )
        let actual = sample.confirmsNativeHandoff(to: nextURL)
        let expected: Bool
        if !c.matchesNext {
            expected = false
        } else if c.state == "PAUSED_PLAYBACK" {
            expected = true
        } else if c.state == "PLAYING" {
            expected = (c.position ?? 0) > 0
        } else {
            expected = false
        }
        try require(actual == expected, "confirmsNativeHandoff returned \(actual), expected \(expected)")
    }
}

// MARK: - 42e0460: fix: keep queued DLNA audio open through receiver buffering

private enum RelayHoldAction: Sendable, CustomStringConvertible {
    case awaitingHandoff(Bool)
    case paused(Bool)

    var description: String {
        switch self {
        case .awaitingHandoff(let v): "awaitingHandoff(\(v))"
        case .paused(let v): "paused(\(v))"
        }
    }
}

private func prop_42e0460_relayRetainsQueuedHandoff() async throws {
    let source = URL(fileURLWithPath: CommandLine.arguments[2])
    let resource = DLNAResource(source: source, contentType: "audio/flac", suffix: "flac")
    // stallLimit == .zero ensures `recentlyAdvancing` is always false, isolating awaitingHandoff & paused holds.
    let template = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", stallLimit: .zero)
    defer { template.stop() }

    let stepGen: Gen<RelayHoldAction> = Gen.oneOf([
        Gen.bool().map { .awaitingHandoff($0) },
        Gen.bool().map { .paused($0) }
    ])
    let seqGen = Gen.actions(of: stepGen, count: 1...12)

    try await forAllAsync("prop_42e0460_relayRetainsQueuedHandoff", iterations: 100, seqGen) { actions in
        let relay = try template.freshListener()
        defer { relay.stop() }
        var awaiting = false
        var paused = false
        for action in actions {
            switch action {
            case .awaitingHandoff(let v):
                awaiting = v
                relay.setAwaitingHandoff(v)
            case .paused(let v):
                paused = v
                relay.setPaused(v)
            }
            let expected = awaiting || paused
            let actual = relay.retainsBlockedWrite(logging: false)
            try require(actual == expected, "retainsBlockedWrite=\(actual), expected \(expected) (awaiting=\(awaiting), paused=\(paused))")
        }
    }
}

// MARK: - 535e114: fix: confirm playback progress after a DLNA skip

private struct ConfirmStartCase: Sendable, CustomStringConvertible {
    let state: String?
    let matchesStream: Bool
    let position: Double?
    let duration: Double?
    let requestedTime: Double
    let elapsedSeconds: Int

    var description: String {
        let posText = position.map { String($0) } ?? "nil"
        let durText = duration.map { String($0) } ?? "nil"
        return "state=\(state ?? "nil"), matches=\(matchesStream), pos=\(posText), dur=\(durText), req=\(requestedTime), elapsed=\(elapsedSeconds)s"
    }
}

private func prop_535e114_confirmStartRequiresProgress() throws {
    let streamURL = URL(string: "http://127.0.0.1:9003/track.flac")!
    let otherURL = URL(string: "http://127.0.0.1:9003/other.flac")!
    let states: [String?] = ["PLAYING", "STOPPED", "PAUSED_PLAYBACK", "TRANSITIONING", nil]
    let durGen: Gen<Double?> = Gen<Double?>.frequency([
        (2, Gen<Double?>.constant(nil)),
        (2, Gen<Double?>.constant(0.0)),
        (1, Gen<Double?>.constant(-5.0)),
        (2, Gen<Double>.double(in: 0.5...2.5).map { Optional($0) }),
        (4, Gen<Double>.double(in: 3.0...600.0).map { Optional($0) })
    ])
    let reqGen: Gen<Double> = Gen<Double>.frequency([
        (3, Gen<Double>.constant(0.0)),
        (4, Gen<Double>.double(in: 0.0...200.0))
    ])
    let posGen: Gen<Double?> = Gen<Double?>.frequency([
        (1, Gen<Double?>.constant(nil)),
        (3, Gen<Double?>.constant(0.0)),
        (6, Gen<Double>.double(in: 0.0...230.0).map { Optional($0) })
    ])
    let gen: Gen<ConfirmStartCase> = Gen.zip(
        Gen.zip(Gen.element(of: states), Gen.bool()),
        Gen.zip(posGen, durGen),
        Gen.zip(reqGen, Gen.int(in: 0...25))
    ).map { a, b, c in
        ConfirmStartCase(state: a.0, matchesStream: a.1, position: b.0, duration: b.1,
                         requestedTime: c.0, elapsedSeconds: c.1)
    }

    try forAll("prop_535e114_confirmStartRequiresProgress", iterations: 400, gen) { c in
        let sample = DLNAPlaybackSample(
            state: c.state,
            trackURI: c.matchesStream ? streamURL.absoluteString : otherURL.absoluteString,
            position: c.position,
            duration: c.duration
        )
        let actual = sample.confirmsStart(of: streamURL, at: c.requestedTime, elapsed: .seconds(c.elapsedSeconds))
        let expected: Bool
        if c.state == "PLAYING", c.matchesStream, let pos = c.position {
            let knownDur = c.duration.flatMap { $0 > 0 ? $0 : nil }
            let needsAdvance = (knownDur ?? 3) > c.requestedTime + 2
            let lower = floor(c.requestedTime) + (needsAdvance ? 1 : 0)
            let upper = c.requestedTime + Double(c.elapsedSeconds) + 2
            expected = pos >= lower && pos <= upper
        } else {
            expected = false
        }
        try require(actual == expected, "confirmsStart returned \(actual), expected \(expected)")
    }
}

// MARK: - dc0a1ef: fix: keep DLNA audio open while the receiver advances

private enum RelayProgressAction: Sendable, CustomStringConvertible {
    case awaitingHandoff(Bool)
    case paused(Bool)
    case noteProgress

    var description: String {
        switch self {
        case .awaitingHandoff(let v): "awaitingHandoff(\(v))"
        case .paused(let v): "paused(\(v))"
        case .noteProgress: "noteProgress"
        }
    }
}

private func prop_dc0a1ef_relayRetainsWhileAdvancing() async throws {
    let source = URL(fileURLWithPath: CommandLine.arguments[2])
    let resource = DLNAResource(source: source, contentType: "audio/flac", suffix: "flac")
    let template = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1", stallLimit: .seconds(60))
    defer { template.stop() }

    let stepGen: Gen<RelayProgressAction> = Gen.oneOf([
        Gen.bool().map { .awaitingHandoff($0) },
        Gen.bool().map { .paused($0) },
        Gen.constant(.noteProgress)
    ])
    let seqGen = Gen.actions(of: stepGen, count: 1...12)

    try await forAllAsync("prop_dc0a1ef_relayRetainsWhileAdvancing", iterations: 100, seqGen) { actions in
        let relay = try template.freshListener()
        defer { relay.stop() }
        var awaiting = false
        var paused = false
        var hasProgress = false

        // Initially nothing has progressed and no hold is active -> must not retain.
        try require(!relay.retainsBlockedWrite(logging: false), "Fresh relay must not retain blocked write before any hold or progress.")

        for action in actions {
            switch action {
            case .awaitingHandoff(let w):
                awaiting = w
                hasProgress = !w
                relay.setAwaitingHandoff(w)
            case .paused(let p):
                if paused != p {
                    paused = p
                    if !p { hasProgress = true }
                }
                relay.setPaused(p)
            case .noteProgress:
                hasProgress = true
                relay.noteReceiverProgress()
            }
            let expected = awaiting || paused || hasProgress
            let actual = relay.retainsBlockedWrite(logging: false)
            try require(actual == expected, "retainsBlockedWrite=\(actual), expected \(expected) (awaiting=\(awaiting), paused=\(paused), progress=\(hasProgress))")
        }
    }

    // Also check pausedBeforeProgress contract introduced in dc0a1ef.
    let states: [String?] = ["PAUSED_PLAYBACK", "PLAYING", "STOPPED", "TRANSITIONING", nil]
    let posGen: Gen<Double?> = Gen<Double?>.frequency([
        (2, Gen<Double?>.constant(nil)),
        (3, Gen<Double?>.constant(0.0)),
        (3, Gen<Double>.double(in: 0.1...120.0).map { Optional($0) })
    ])
    try forAll("prop_dc0a1ef_pausedBeforeProgress", iterations: 200, Gen.zip(Gen.element(of: states), posGen)) { state, pos in
        let sample = DLNAPlaybackSample(state: state, trackURI: nil, position: pos, duration: 180)
        let expected = (state == "PAUSED_PLAYBACK" && (pos ?? 0) == 0)
        let posText = pos.map { String($0) } ?? "nil"
        try require(sample.pausedBeforeProgress == expected,
                    "pausedBeforeProgress=\(sample.pausedBeforeProgress), expected \(expected) for state=\(state ?? "nil"), pos=\(posText)")
    }
}

// MARK: - 334daaa: fix: preserve playback and queue state across DLNA skips

private func prop_334daaa_dlnaSecondsAndReleaseDate() throws {
    // 1. Valid DLNA timestamps parse accurately.
    let validClockGen = Gen.zip(
        Gen.int(in: 0...24_000),
        Gen.int(in: 0...59),
        Gen.int(in: 0...59),
        Gen.element(of: ["", ".0", ".25", ".5", ".75"])
    )
    try forAll("prop_334daaa_dlnaSeconds_valid", iterations: 250, validClockGen) { h, m, s, frac in
        let text = String(format: "%02d:%02d:%02d%@", h, m, s, frac)
        let fracValue = Double("0" + frac) ?? 0
        let expected = Double(h * 3600 + m * 60 + s) + fracValue
        guard let parsed = dlnaSeconds(text) else {
            throw CheckFailure("dlnaSeconds rejected valid timestamp '\(text)'")
        }
        try require(abs(parsed - expected) < 1e-9, "dlnaSeconds('\(text)') = \(parsed), expected \(expected)")
    }

    // 2. Malformed or out-of-range DLNA timestamps MUST return nil.
    let badClockGen: Gen<String> = Gen.oneOf([
        // Extra colon segment with non-numeric token (the exact 334daaa compactMap bug!)
        Gen.zip(Gen.int(in: 0...10), Gen.int(in: 0...59), Gen.int(in: 0...59)).map { "\($0):bad:\($1):\($2)" },
        // Minutes >= 60 or negative
        Gen.zip(Gen.int(in: 0...10), Gen.oneOf([Gen.int(in: 60...120), Gen.int(in: -10 ... -1)]), Gen.int(in: 0...59))
            .map { "\($0):\($1):\($2)" },
        // Seconds >= 60 or negative or inf/nan
        Gen.zip(Gen.int(in: 0...10), Gen.int(in: 0...59),
                Gen.element(of: ["60", "61.5", "-1", "inf", "nan", "abc"]))
            .map { "\($0):\($1):\($2)" },
        // Hours > 24_000 or negative
        Gen.zip(Gen.oneOf([Gen.int(in: 24_001...100_000), Gen.int(in: -50 ... -1)]), Gen.int(in: 0...59), Gen.int(in: 0...59))
            .map { "\($0):\($1):\($2)" },
        // Too few or too many fields
        Gen.element(of: ["", "12:34", "00:01:02:03", "::", "NOT_IMPLEMENTED"])
    ])
    try forAll("prop_334daaa_dlnaSeconds_invalid", iterations: 250, badClockGen) { raw in
        try require(dlnaSeconds(raw) == nil, "dlnaSeconds('\(raw)') must return nil, got \(String(describing: dlnaSeconds(raw)))")
    }

    // 3. ReleaseDate validation (partial valid dates vs malformed / impossible Gregorian dates).
    let dateGen: Gen<(raw: String, expectValid: Bool)> = Gen.oneOf([
        // Valid YYYY
        Gen.int(in: 1900...2100).map { (String($0), true) },
        // Valid YYYY-MM
        Gen.zip(Gen.int(in: 1900...2100), Gen.int(in: 1...12)).map { (String(format: "%04d-%02d", $0, $1), true) },
        // Valid YYYY-MM-DD (including leap year Feb 29)
        Gen.zip(Gen.int(in: 1900...2100), Gen.int(in: 1...12), Gen.int(in: 1...31)).map { y, m, d in
            let isLeap = (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
            let maxDay = switch m {
            case 1, 3, 5, 7, 8, 10, 12: 31
            case 4, 6, 9, 11: 30
            default: isLeap ? 29 : 28
            }
            return (String(format: "%04d-%02d-%02d", y, m, d), d <= maxDay)
        },
        // Malformed non-numeric segment (the exact 334daaa bug: "2026-02-typo")
        Gen.zip(Gen.int(in: 1990...2030), Gen.int(in: 1...12), Gen.element(of: ["typo", "xx", "", "01-extra"]))
            .map { (String(format: "%04d-%02d-%@", $0, $1, $2), false) },
        // Out-of-range months or years
        Gen.oneOf([
            Gen.zip(Gen.int(in: 1990...2030), Gen.element(of: [0, 13, 99, -1])).map { ("\($0)-\($1)", false) },
            Gen.element(of: ["", "0000", "10000-01-01", "2026-02-29", "2025-04-31", "2026-02-00"]).map { ($0, false) }
        ])
    ])
    try forAll("prop_334daaa_releaseDate", iterations: 300, dateGen) { item in
        let parsed = ReleaseDate(item.raw)
        try require(parsed.isValid == item.expectValid,
                    "ReleaseDate('\(item.raw)').isValid == \(parsed.isValid), expected \(item.expectValid)")
    }
}

private func prop_334daaa_allowsStartRetry() throws {
    let streamURL = URL(string: "http://127.0.0.1:9004/playing.flac")!
    let otherURL = URL(string: "http://127.0.0.1:9004/other.flac")!
    let states: [String?] = ["PLAYING", "PAUSED_PLAYBACK", "STOPPED", "TRANSITIONING", "NO_MEDIA_PRESENT", nil]
    let uriChoice = Gen.int(in: 0...2) // 0: stream, 1: other, 2: nil
    let gen = Gen.zip(Gen.element(of: states), uriChoice, Gen.optional(Gen.double(in: 0...100)), Gen.optional(Gen.double(in: 0...300)))

    try forAll("prop_334daaa_allowsStartRetry", iterations: 300, gen) { state, u, pos, dur in
        let uri: String? = switch u {
        case 0: streamURL.absoluteString
        case 1: otherURL.absoluteString
        default: nil
        }
        let sample = DLNAPlaybackSample(state: state, trackURI: uri, position: pos, duration: dur)
        let actual = sample.allowsStartRetry(for: streamURL)
        let empty = (state == nil && uri == nil && pos == nil && dur == nil)
        let belongs = (uri == streamURL.absoluteString)
        let expected = empty || state == "STOPPED" || state == "NO_MEDIA_PRESENT" ||
            (belongs && state != "PLAYING" && state != "PAUSED_PLAYBACK")
        try require(actual == expected, "allowsStartRetry returned \(actual), expected \(expected)")
        if belongs && (state == "PLAYING" || state == "PAUSED_PLAYBACK") {
            try require(!actual, "Must never retry start when expected stream is already \(state!)")
        }
    }
}

private enum QueueModelAction: Sendable, CustomStringConvertible {
    case replace(trackIndices: [Int], start: Int, shuffle: Bool)
    case insert(trackIndices: [Int], next: Bool)
    case select(slot: Int)
    case changeUpcoming(slot: Int, offset: Int?)
    case moveUpcoming(fromSlot: Int, beforeSlot: Int)
    case clearUpcoming
    case shuffleUpcoming
    case removeOddTracks
    case roundTripCodable

    var description: String {
        switch self {
        case .replace(let ids, let s, let sh): "replace(\(ids), start:\(s), shuffle:\(sh))"
        case .insert(let ids, let next): "insert(\(ids), next:\(next))"
        case .select(let slot): "select(\(slot))"
        case .changeUpcoming(let slot, let off): "changeUpcoming(\(slot), by:\(off.map(String.init) ?? "remove"))"
        case .moveUpcoming(let f, let t): "moveUpcoming(\(f) before \(t))"
        case .clearUpcoming: "clearUpcoming"
        case .shuffleUpcoming: "shuffleUpcoming"
        case .removeOddTracks: "removeOddTracks"
        case .roundTripCodable: "roundTripCodable"
        }
    }
}

private func prop_334daaa_playbackQueueModel() throws {
    let catalog = (0..<6).map { Track(id: "trk-\($0)", title: "Song \($0)", duration: Double(120 + $0 * 30)) }
    let trackIdx = Gen.int(in: 0...(catalog.count - 1))
    let actionGen: Gen<QueueModelAction> = Gen.oneOf([
        Gen.zip(Gen.array(of: trackIdx, count: 1...6), Gen.int(in: 0...5), Gen.bool())
            .map { .replace(trackIndices: $0, start: $1, shuffle: $2) },
        Gen.zip(Gen.array(of: trackIdx, count: 1...3), Gen.bool())
            .map { .insert(trackIndices: $0, next: $1) },
        Gen.int(in: 0...8).map { .select(slot: $0) },
        Gen.zip(Gen.int(in: 0...8), Gen.optional(Gen.int(in: -3...3))).map { .changeUpcoming(slot: $0, offset: $1) },
        Gen.zip(Gen.int(in: 0...8), Gen.int(in: 0...8)).map { .moveUpcoming(fromSlot: $0, beforeSlot: $1) },
        Gen.constant(.clearUpcoming),
        Gen.constant(.shuffleUpcoming),
        Gen.constant(.removeOddTracks),
        Gen.constant(.roundTripCodable)
    ])

    try forAll("prop_334daaa_playbackQueueModel", iterations: 250, Gen.actions(of: actionGen, count: 1...18)) { actions in
        var queue = PlaybackQueue()
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        func checkInvariants(_ label: String) throws {
            let uniqueIDs = Set(queue.entries.map(\.id))
            try require(uniqueIDs.count == queue.entries.count, "\(label): duplicate entry UUIDs in queue")
            let expectedIndex = queue.currentID.flatMap { id in queue.entries.firstIndex { $0.id == id } }
            try require(queue.currentIndex == expectedIndex,
                        "\(label): cached currentIndex (\(String(describing: queue.currentIndex))) != actual (\(String(describing: expectedIndex)))")
            try require(queue.current?.id == queue.currentID, "\(label): current entry mismatch")
            let expectedFirstUpcoming = expectedIndex.map { $0 + 1 } ?? 0
            try require(queue.firstUpcoming == expectedFirstUpcoming, "\(label): firstUpcoming mismatch")
        }

        for action in actions {
            let beforeEntries = queue.entries
            let beforeCurrentID = queue.currentID
            let beforeBoundary = queue.firstUpcoming

            switch action {
            case .replace(let indices, let start, let shuffle):
                let tracks = indices.map { catalog[$0] }
                let idx = start % tracks.count
                queue.replace(with: tracks, startingAt: idx, shuffle: shuffle)
                try require(queue.currentIndex == idx && queue.current?.track.id == tracks[idx].id,
                            "replace did not select starting index \(idx)")
                try require(queue.entries.count == tracks.count, "replace altered track count")

            case .insert(let indices, let next):
                let newEntries = indices.map { PlaybackQueue.Entry(track: catalog[$0]) }
                queue.insert(newEntries, next: next)
                try require(queue.currentID == beforeCurrentID, "insert changed currentID")
                try require(queue.entries.count == beforeEntries.count + newEntries.count, "insert count mismatch")

            case .select(let slot):
                guard !queue.entries.isEmpty else { continue }
                let target = queue.entries[slot % queue.entries.count]
                let ok = queue.select(target.id)
                try require(ok && queue.currentID == target.id && queue.currentIndex == (slot % queue.entries.count),
                            "select failed to land on exact occurrence \(slot % queue.entries.count)")

            case .changeUpcoming(let slot, let offset):
                guard !queue.entries.isEmpty else { continue }
                let idx = slot % queue.entries.count
                let id = queue.entries[idx].id
                let changed = queue.changeUpcoming(id, by: offset)
                // Played/current prefix must NEVER be modified!
                try require(queue.entries.prefix(beforeBoundary).map(\.id) == beforeEntries.prefix(beforeBoundary).map(\.id),
                            "changeUpcoming mutated played/current prefix")
                try require(queue.currentID == beforeCurrentID, "changeUpcoming altered currentID")
                if idx < beforeBoundary {
                    try require(!changed, "changeUpcoming must refuse to touch played/current entry")
                }

            case .moveUpcoming(let fromSlot, let beforeSlot):
                guard !queue.entries.isEmpty else { continue }
                let fromIdx = fromSlot % queue.entries.count
                let toIdx = beforeSlot % queue.entries.count
                let fromID = queue.entries[fromIdx].id
                let toID = queue.entries[toIdx].id
                let moved = queue.moveUpcoming(fromID, before: toID)
                try require(queue.entries.prefix(beforeBoundary).map(\.id) == beforeEntries.prefix(beforeBoundary).map(\.id),
                            "moveUpcoming mutated played/current prefix")
                if fromIdx >= beforeBoundary && toIdx >= beforeBoundary && fromID != toID {
                    try require(moved, "moveUpcoming rejected valid upcoming move")
                    guard let newFrom = queue.index(of: fromID), let newTo = queue.index(of: toID) else {
                        throw CheckFailure("moveUpcoming lost moved or target entry")
                    }
                    try require(newFrom + 1 == newTo,
                                "moveUpcoming did not place source immediately before target (newFrom=\(newFrom), newTo=\(newTo))")
                } else {
                    try require(!moved, "moveUpcoming should have rejected invalid move")
                }

            case .clearUpcoming:
                let cleared = queue.clearUpcoming()
                try require(cleared == (beforeBoundary < beforeEntries.count), "clearUpcoming return mismatch")
                try require(queue.entries.map(\.id) == beforeEntries.prefix(beforeBoundary).map(\.id),
                            "clearUpcoming did not preserve exact played/current prefix")

            case .shuffleUpcoming:
                queue.shuffleUpcoming()
                try require(queue.entries.prefix(beforeBoundary).map(\.id) == beforeEntries.prefix(beforeBoundary).map(\.id),
                            "shuffleUpcoming mutated played/current prefix")
                try require(Set(queue.entries.map(\.id)) == Set(beforeEntries.map(\.id)),
                            "shuffleUpcoming lost or duplicated entries")

            case .removeOddTracks:
                queue.removeUnavailable { track in
                    Int(track.id.dropFirst(4)).map { $0 % 2 == 0 } ?? false
                }
                try require(queue.entries.allSatisfy { (Int($0.track.id.dropFirst(4)) ?? 1) % 2 == 0 },
                            "removeUnavailable retained unavailable track")

            case .roundTripCodable:
                let data = try encoder.encode(queue)
                let decoded = try decoder.decode(PlaybackQueue.self, from: data)
                try require(decoded.entries.map(\.id) == queue.entries.map(\.id)
                            && decoded.currentID == queue.currentID
                            && decoded.currentIndex == queue.currentIndex,
                            "Codable round-trip corrupted PlaybackQueue state")
                queue = decoded
            }
            try checkInvariants(action.description)
        }
    }
}

private enum DeferredReqStep: Sendable, CustomStringConvertible {
    case next
    case selectQueued(Int)
    case selectCatalog(Int)

    var description: String {
        switch self {
        case .next: "next"
        case .selectQueued(let i): "selectQueued(\(i))"
        case .selectCatalog(let i): "selectCatalog(\(i))"
        }
    }
}

@MainActor private func prop_334daaa_deferredPlaybackRequests() async throws {
    let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
    let tracks = (0..<5).map { Track(id: $0 == 0 ? path : "\(path)#t\($0)", title: "Track \($0)", duration: 30) }
    let stepGen: Gen<DeferredReqStep> = Gen.oneOf([
        Gen.constant(.next),
        Gen.int(in: 1...4).map { .selectQueued($0) },
        Gen.int(in: 0...4).map { .selectCatalog($0) }
    ])
    let seqGen = Gen.actions(of: stepGen, count: 1...6)

    try await forAllMainActor("prop_334daaa_deferredPlaybackRequests", iterations: 60, seqGen) { steps in
        let clock = TestClock()
        let library = Library(clock: clock)
        library.selectOutput(nil)
        library.files = tracks
        library.play(tracks, at: 0)
        // Pause Mac player immediately so no audio plays; we're testing request deferral state machine.
        library.toggle()

        // Simulate an in-flight receiver queue update / command deferring user requests.
        let syncToken = library.playback.allocateToken()
        library.dispatch(.beginSyncNext(commandToken: syncToken))
        try require(library.canRequestPlayback, "canRequestPlayback must stay true while deferringPlaybackRequests is true")

        var expectedTargetTrackTitle: String?
        var skipAccum = 0
        for step in steps {
            switch step {
            case .next:
                if library.canAdvance {
                    library.next()
                    let targetIdx = 1 + skipAccum
                    if tracks.indices.contains(targetIdx) {
                        expectedTargetTrackTitle = tracks[targetIdx].title
                        skipAccum += 1
                    }
                }
            case .selectQueued(let idx):
                let entryID = library.queue[idx].id
                library.requestPlayback(.queued(entryID))
                expectedTargetTrackTitle = library.queue[idx].track.title
                skipAccum = 0
            case .selectCatalog(let idx):
                library.requestPlayback(.catalog(tracks, index: idx, openQueue: false))
                expectedTargetTrackTitle = tracks[idx].title
                skipAccum = 0
            }
            try require(library.pendingPlaybackRequest != nil, "Deferred request must be captured in pendingPlaybackRequest")
        }

        library.dispatch(.finishSyncNext(commandToken: syncToken))
        try require(!library.deferringPlaybackRequests && !library.outputBusy && library.pendingPlaybackRequest == nil,
                    "finishDeferredReceiverCommand must clear deferral flags and consume pending request")
        if let expectedTargetTrackTitle {
            try require(library.current?.title == expectedTargetTrackTitle,
                        "Expected deferred request to select '\(expectedTargetTrackTitle)', got '\(library.current?.title ?? "nil")'")
        }
        // Clean up player items.
        library.macAudioPlayer.pause()
        library.macAudioPlayer.replaceCurrentItem(with: nil)
    }
}

private struct DiagEventSpec: Sendable, CustomStringConvertible {
    let streamIndex: Int // 0: active, 1: other
    let kindIndex: Int   // 0: slowSourceRead, 1: slowReceiverWrite, 2: sourceReadFailed, 3: receiverWriteTimedOut, 4: receiverSample
    let milliseconds: Int64

    var description: String {
        "stream=\(streamIndex), kind=\(kindIndex), ms=\(milliseconds)"
    }
}

private func prop_334daaa_diagnosticsTransferFault() throws {
    let eventGen = Gen.zip(
        Gen.int(in: 0...1),
        Gen.int(in: 0...4),
        Gen.element(of: [Int64(500), 1_499, 1_500, 2_500, 4_999, 5_000, 6_500])
    ).map { DiagEventSpec(streamIndex: $0, kindIndex: $1, milliseconds: $2) }

    try forAll("prop_334daaa_diagnosticsTransferFault", iterations: 200, Gen.actions(of: eventGen, count: 1...12)) { specs in
        let diagnostics = PlaybackDiagnostics()
        let start = Date.now.addingTimeInterval(-0.001)
        let activeStream = "stream-active"
        var expectedTrigger: PlaybackDiagnostics.Trigger?

        for spec in specs {
            let stream = spec.streamIndex == 0 ? activeStream : "stream-other"
            let kind: PlaybackDiagnostics.EventKind = switch spec.kindIndex {
            case 0: .slowSourceRead
            case 1: .slowReceiverWrite
            case 2: .sourceReadFailed
            case 3: .receiverWriteTimedOut
            default: .receiverSample
            }
            diagnostics.record(kind, stream: stream, milliseconds: spec.milliseconds)
            if spec.streamIndex == 0 {
                switch kind {
                case .slowSourceRead where spec.milliseconds >= 1_500:
                    expectedTrigger = .sourceStall
                case .sourceReadFailed, .receiverWriteTimedOut:
                    expectedTrigger = .transferFailed
                case .slowReceiverWrite where spec.milliseconds >= 5_000:
                    expectedTrigger = .receiverStall
                default:
                    break
                }
            }
        }

        let fault = diagnostics.recentTransferFault(stream: activeStream, since: start)
        try require(fault?.trigger == expectedTrigger,
                    "recentTransferFault trigger=\(String(describing: fault?.trigger)), expected \(String(describing: expectedTrigger))")
        if let fault {
            try require(diagnostics.recentTransferFault(stream: activeStream, since: fault.time) == nil,
                        "Fault must not re-trigger when queried with since: fault.time")
        }
    }
}

// MARK: - 620f04a (fix-like): PlaybackQueue cachedCurrentIndex & moveUpcoming + DLNAPlaybackSession.clearUpcoming

private func prop_620f04a_queueCachedIndexAndMoveUpcoming() throws {
    let tracks = (0..<8).map { Track(id: "t\($0)", title: "Track \($0)") }
    let moveGen = Gen.zip(
        Gen.int(in: 3...8),    // total tracks
        Gen.int(in: 0...4),    // currentIndex
        Gen.int(in: 0...7),    // sourceSlot
        Gen.int(in: 0...7)     // targetSlot
    )

    try forAll("prop_620f04a_queueCachedIndexAndMoveUpcoming", iterations: 300, moveGen) { count, rawStart, rawSrc, rawDst in
        var q = PlaybackQueue()
        let start = rawStart % count
        q.replace(with: Array(tracks.prefix(count)), startingAt: start, shuffle: false)
        try require(q.currentIndex == start, "Initial cachedCurrentIndex mismatch")

        let src = rawSrc % count
        let dst = rawDst % count
        let srcID = q.entries[src].id
        let dstID = q.entries[dst].id
        let beforeOrder = q.entries.map(\.id)
        let moved = q.moveUpcoming(srcID, before: dstID)

        let boundary = start + 1
        if src >= boundary && dst >= boundary && src != dst {
            try require(moved, "Valid moveUpcoming should succeed")
            // Reference implementation: remove src, then insert immediately before dstID.
            var expected = beforeOrder
            let item = expected.remove(at: src)
            let targetIndex = expected.firstIndex(of: dstID)!
            expected.insert(item, at: targetIndex)
            try require(q.entries.map(\.id) == expected, "moveUpcoming produced wrong order")
            try require(q.currentIndex == start && q.currentID == beforeOrder[start], "moveUpcoming corrupted currentIndex")
        } else {
            try require(!moved && q.entries.map(\.id) == beforeOrder, "Invalid moveUpcoming must be a no-op")
        }
    }
}

// MARK: - e8fbab3 (fix-like): DLNA playback hardening (pause retention + sleep/wake rules)

private struct SleepWakeCase: Sendable, CustomStringConvertible {
    let displayAwake: Bool
    let sleptSeconds: Int
    let limitSeconds: Int
    let sameTrack: Bool

    var description: String {
        "displayAwake=\(displayAwake), slept=\(sleptSeconds)s, limit=\(limitSeconds)s, sameTrack=\(sameTrack)"
    }
}

@MainActor private func prop_e8fbab3_dlnaHardeningSleepAndPause() async throws {
    let server = try MockHTTPServer()
    try await server.start()
    defer { server.stop() }

    let resumePlays = OSAllocatedUnfairLock<Int>(initialState: 0)
    let stateLock = OSAllocatedUnfairLock<(uri: String, paused: Bool)>(initialState: ("", false))
    server.setHandler { req in
        if req.path == "/description" {
            return .xml(mockDescriptionXML())
        }
        guard let action = req.soapAction else { return .xml("", status: 404) }
        switch action {
        case "SetAVTransportURI":
            let uri = req.xmlTag("CurrentURI") ?? ""
            stateLock.withLock { $0.uri = uri; $0.paused = false }
            return .soap("SetAVTransportURI", fields: [])
        case "Play":
            let wasPaused = stateLock.withLock { st -> Bool in
                let p = st.paused
                st.paused = false
                return p
            }
            if wasPaused { resumePlays.withLock { $0 += 1 } }
            return .soap("Play", fields: [])
        case "Pause":
            stateLock.withLock { $0.paused = true }
            return .soap("Pause", fields: [])
        case "Stop":
            return .soap("Stop", fields: [])
        case "GetTransportInfo":
            let paused = stateLock.withLock { $0.paused }
            return .soap("GetTransportInfo", fields: [("CurrentTransportState", paused ? "PAUSED_PLAYBACK" : "PLAYING")])
        case "GetPositionInfo":
            let uri = stateLock.withLock { $0.uri }
            return .soap("GetPositionInfo", fields: [("TrackURI", uri), ("RelTime", "00:00:01"), ("TrackDuration", "00:00:30")])
        default:
            return .soap(action, fields: [])
        }
    }

    guard let receiver = await DLNARenderer.reconnect(
        server.origin.appendingPathComponent("description"),
        expectedID: "A001AD00-ABCD-4000-8000-D00100000099"
    ) else { throw CheckFailure("Failed to connect to mock renderer.") }

    let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
    let track1 = Track(id: path, title: "Sleep Track 1", duration: 30)
    let track2 = Track(id: path + "#s2", title: "Sleep Track 2", duration: 30)

    let caseGen = Gen.zip(
        Gen.bool(),
        Gen.int(in: 0...400),
        Gen.element(of: [0, 60, 300]),
        Gen.bool()
    ).map { SleepWakeCase(displayAwake: $0, sleptSeconds: $1, limitSeconds: $2, sameTrack: $3) }

    try await forAllMainActor("prop_e8fbab3_dlnaHardeningSleepAndPause", iterations: 10, caseGen) { c in
        resumePlays.withLock { $0 = 0 }
        stateLock.withLock { $0 = ("", false) }
        let clock = TestClock()
        let library = Library(clock: clock)
        defer { library.stopRelay(); library.dispatch(.cancelStart) }
        library.sleepResumeLimit = .seconds(c.limitSeconds)
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        library.files = [track1, track2]
        library.play([track1, track2])

        let started = try await drive(clock, maxVirtual: .seconds(5)) {
            library.playing && !library.outputBusy && library.dlna.relay != nil
        }
        try require(started, "Mock cast did not start.")
        // Trigger sleep pause.
        library.systemWillSleep()
        try require(!library.playing, "systemWillSleep must pause playback.")
        try require(library.dlna.relay?.retainsBlockedWrite(logging: false) == true,
                    "Paused relay must retain blocked write during system sleep.")

        if !c.sameTrack {
            // User switched track before wake.
            library.requestPlayback(.queued(library.queue[1].id))
            _ = try await drive(clock, maxVirtual: .seconds(5)) { library.playing && !library.outputBusy }
            library.toggle()
            _ = try await waitUntil(timeout: .seconds(2)) { !library.outputBusy }
            resumePlays.withLock { $0 = 0 }
        }

        await clock.advance(by: .seconds(c.sleptSeconds))
        library.systemDidWake(displayAwake: c.displayAwake)

        let shouldResume = c.displayAwake && c.sameTrack && c.sleptSeconds < c.limitSeconds
        if shouldResume {
            let resumed = try await drive(clock, maxVirtual: .seconds(5)) {
                library.playing && !library.outputBusy
            }
            try require(resumed, "Expected receiver to resume after short sleep (\(c))")
        } else {
            // Give any stray task a chance to fire; playback must remain paused!
            await clock.advance(by: .seconds(1))
            for _ in 0..<4 { await Task.yield() }
            try require(!library.playing, "Receiver must stay paused for \(c)")
            if !c.displayAwake && c.sameTrack {
                // Maintenance wake must NOT discard sleepPause; a later screen wake within limit still sees it.
                try require(library.sleepPause != nil, "Maintenance wake must preserve sleepPause until display wakes.")
            }
        }
    }
}

// MARK: - e2e8a02: fix: await release scan cache writes before returning

private struct ReleaseScanCase: Sendable, CustomStringConvertible {
    let succeedBatch1: Bool
    let succeedBatch2: Bool
    let batch1ReleaseCount: Int
    let batch2ReleaseCount: Int

    var description: String {
        "b1=(ok:\(succeedBatch1), n:\(batch1ReleaseCount)), b2=(ok:\(succeedBatch2), n:\(batch2ReleaseCount))"
    }
}

@MainActor private func prop_e2e8a02_releaseScanCacheAwaited() async throws {
    let http = try MockHTTPServer()
    try await http.start()
    defer { http.stop() }

    // 42 artists -> 2 batches (40 + 2).
    let artistJSON = (1...42).map { "{\"id\":\"\($0)\",\"name\":\"Artist \(String(format: "%02d", $0))\"}" }.joined(separator: ",")
    http.setHandler { req in
        if req.path.hasPrefix("/rest/getArtists.view") {
            return .json("{\"subsonic-response\":{\"status\":\"ok\",\"version\":\"1.16.1\",\"artists\":{\"index\":[{\"artist\":[\(artistJSON)]}]}}}")
        }
        return .json("{\"subsonic-response\":{\"status\":\"ok\",\"version\":\"1.16.1\",\"albumList2\":{\"album\":[]}}}")
    }

    let subsonic = try Server(address: http.origin.absoluteString, username: "prop", password: "pw", allowLocalHTTP: true)
    let recentDate = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash))

    let gen = Gen.zip(Gen.bool(), Gen.bool(), Gen.int(in: 0...3), Gen.int(in: 0...2)).map {
        ReleaseScanCase(succeedBatch1: $0, succeedBatch2: $1, batch1ReleaseCount: $2, batch2ReleaseCount: $3)
    }

    try await forAllMainActor("prop_e2e8a02_releaseScanCacheAwaited", iterations: 25, gen) { c in
        let suite = "teacup-prop-e2e8a02-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw CheckFailure("Could not create UserDefaults suite.") }
        defer { defaults.removePersistentDomain(forName: suite) }

        let cacheKey = "new-release-albums:" + subsonic.historyKey
        let lib1 = Library(clock: TestClock())
        lib1.server = subsonic

        await lib1.loadHomeReleases(refresh: true, settings: Settings(defaults: defaults)) { batch, _, _ in
            let isSecondBatch = batch.contains { $0.id == "41" || $0.id == "42" }
            let ok = isSecondBatch ? c.succeedBatch2 : c.succeedBatch1
            guard ok else { throw MusicError(message: "Simulated batch failure") }
            let count = isSecondBatch ? c.batch2ReleaseCount : c.batch1ReleaseCount
            return (0..<count).map { i in
                ArtistRelease(id: UUID(), title: "\(isSecondBatch ? "B2" : "B1")-\(i)", format: "Album",
                              firstReleaseDate: recentDate, releases: nil, credits: nil)
            }
        }

        // CRITICAL INVARIANT (e2e8a02): immediately upon return, WITHOUT sleeping, the cache MUST already be written!
        let immediateData = defaults.data(forKey: cacheKey)
        try require(immediateData != nil, "Release scan cache was not persisted before loadHomeReleases returned!")

        // Immediately run a second scan; it must NEVER re-query already-succeeded batches.
        let queriedIDs = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        let lib2 = Library(clock: TestClock())
        lib2.server = subsonic
        await lib2.loadHomeReleases(refresh: false, settings: Settings(defaults: defaults)) { batch, _, _ in
            queriedIDs.withLock { $0.formUnion(batch.map(\.id)) }
            return []
        }

        let queried = queriedIDs.withLock { $0 }
        if c.succeedBatch1 {
            try require(!queried.contains("1"), "Immediate follow-up scan re-queried already-completed batch 1 (cache write wasn't awaited!).")
        }
        if c.succeedBatch2 {
            try require(!queried.contains("41") && !queried.contains("42"),
                        "Immediate follow-up scan re-queried already-completed batch 2 (cache write wasn't awaited!).")
        }
        if c.succeedBatch1 && c.succeedBatch2 {
            try require(queried.isEmpty, "Completed scan must not re-query any artists on immediate reload; queried \(queried.count).")
        }
    }
}

// MARK: - 99edd66: fix: smooth play/pause icon transition and remove DLNA toggle flicker

private struct ToggleFlickerCase: Sendable, CustomStringConvertible {
    let startPlaying: Bool
    let commandSucceeds: Bool
    let staleState: String
    let stalePollsBeforeConfirm: Int

    var description: String {
        "startPlaying=\(startPlaying), ok=\(commandSucceeds), stale=\(staleState)x\(stalePollsBeforeConfirm)"
    }
}

@MainActor private func prop_99edd66_dlnaToggleNoFlicker() async throws {
    let server = try MockHTTPServer()
    try await server.start()
    defer { server.stop() }

    struct MockState: Sendable {
        var uri = ""
        var transport = "PLAYING"
        var failNextToggle = false
        var staleRemaining = 0
        var staleState = "PLAYING"
        var pollsSeen = 0
    }
    let state = OSAllocatedUnfairLock<MockState>(initialState: MockState())

    server.setHandler { req in
        if req.path == "/description" { return .xml(mockDescriptionXML()) }
        guard let action = req.soapAction else { return .xml("", status: 404) }
        switch action {
        case "SetAVTransportURI":
            let uri = req.xmlTag("CurrentURI") ?? ""
            state.withLock { $0.uri = uri; $0.transport = "PLAYING" }
            return .soap("SetAVTransportURI", fields: [])
        case "Play":
            let fail = state.withLock { st -> Bool in
                if st.failNextToggle { st.failNextToggle = false; return true }
                st.transport = "PLAYING"
                return false
            }
            if fail { return .soap("Play", fields: [("errorCode", "701")], status: 500) }
            return .soap("Play", fields: [])
        case "Pause":
            let fail = state.withLock { st -> Bool in
                if st.failNextToggle { st.failNextToggle = false; return true }
                st.transport = "PAUSED_PLAYBACK"
                return false
            }
            if fail { return .soap("Pause", fields: [("errorCode", "701")], status: 500) }
            return .soap("Pause", fields: [])
        case "Stop":
            return .soap("Stop", fields: [])
        case "GetTransportInfo":
            let reported = state.withLock { st -> String in
                if st.staleRemaining > 0 {
                    st.staleRemaining -= 1
                    return st.staleState
                }
                return st.transport
            }
            return .soap("GetTransportInfo", fields: [("CurrentTransportState", reported)])
        case "GetPositionInfo":
            let uri = state.withLock { st -> String in
                st.pollsSeen += 1
                return st.uri
            }
            return .soap("GetPositionInfo", fields: [("TrackURI", uri), ("RelTime", "00:00:01"), ("TrackDuration", "00:01:00")])
        default:
            return .soap(action, fields: [])
        }
    }

    guard let receiver = await DLNARenderer.reconnect(
        server.origin.appendingPathComponent("description"),
        expectedID: "A001AD00-ABCD-4000-8000-D00100000099"
    ) else { throw CheckFailure("Failed to connect to mock renderer.") }

    let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
    let track = Track(id: path, title: "Toggle Track", duration: 60)

    let gen = Gen.zip(
        Gen.bool(),
        Gen.bool(),
        Gen.element(of: ["PLAYING", "PAUSED_PLAYBACK", "TRANSITIONING"]),
        Gen.int(in: 1...2)
    ).map { ToggleFlickerCase(startPlaying: $0, commandSucceeds: $1, staleState: $2, stalePollsBeforeConfirm: $3) }

    try await forAllMainActor("prop_99edd66_dlnaToggleNoFlicker", iterations: 16, gen) { c in
        state.withLock { $0 = MockState() }
        let clock = TestClock()
        let library = Library(clock: clock)
        defer { library.stopRelay(); library.dispatch(.cancelStart) }
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        library.files = [track]
        library.play([track])

        let started = try await drive(clock, maxVirtual: .seconds(5)) {
            library.playing && !library.outputBusy && library.dlna.relay != nil
        }
        try require(started, "Cast did not start.")

        if !c.startPlaying {
            // Put into clean paused state first (wait for real HTTP Pause without advancing virtual clock, then step one poll).
            library.toggle()
            let pauseSent = try await waitUntil(timeout: .seconds(2)) { !library.outputBusy }
            try require(pauseSent, "Initial Pause HTTP did not finish.")
            await clock.advance(by: .seconds(3))
            let paused = try await waitUntil(timeout: .seconds(2)) {
                !library.playing && !library.outputBusy && library.expectedTransportState == nil
            }
            try require(paused, "Failed to enter initial paused state.")
            // Advance partway into the 3s paused poll interval so the next poll lands strictly inside the 3s settling window.
            await clock.advance(by: .milliseconds(1500))
        }

        let targetPlaying = !c.startPlaying
        let staleTransport = c.staleState == (targetPlaying ? "PLAYING" : "PAUSED_PLAYBACK")
            ? (c.startPlaying ? "PLAYING" : "PAUSED_PLAYBACK")
            : c.staleState
        // While paused without an armed next track, polls are 3s apart so only 1 poll falls inside the 3s settling window.
        let staleCount = targetPlaying ? c.stalePollsBeforeConfirm : 1
        state.withLock {
            $0.failNextToggle = !c.commandSucceeds
            $0.staleRemaining = c.commandSucceeds ? staleCount : 0
            $0.staleState = staleTransport
            $0.pollsSeen = 0
        }

        // Toggle now!
        library.toggle()
        // 1. Optimistic state flip & quiet command immediately upon toggle().
        try require(library.playing == targetPlaying,
                    "toggle() must optimistically set playing=\(targetPlaying) immediately.")
        try require(library.outputCommandQuiet,
                    "toggle() must mark outputCommandQuiet=true so controls don't flicker disabled.")
        try require(library.expectedTransportState?.playing == targetPlaying,
                    "toggle() must arm expectedTransportState=\(targetPlaying).")

        // Wait for local HTTP Pause/Play to finish without advancing TestClock past the 3s settling window!
        let cmdFinished = try await waitUntil(timeout: .seconds(2)) { !library.outputBusy }
        try require(cmdFinished, "Toggle command did not finish.")

        if c.commandSucceeds {
            @MainActor func lastSampledAt(_ lib: Library) -> ContinuousClock.Instant? {
                if case .active(let session) = lib.playback.phase { session.polling?.lastPositionSample } else { nil }
            }
            // 2. Trigger stale poll(s) inside the 3s settling window — playing MUST NOT flicker back!
            let basePolls = state.withLock { $0.pollsSeen }
            let sampleBeforeStale = lastSampledAt(library)
            // Advance to next poll inside the 3s settling window (1s for Pause; 1.5s for Play).
            await clock.advance(by: targetPlaying ? .milliseconds(1500) : .seconds(1))
            let gotStale = try await waitUntil(timeout: .seconds(2)) {
                state.withLock { $0.pollsSeen > basePolls } && lastSampledAt(library) != sampleBeforeStale
            }
            try require(gotStale, "Expected stale poll inside 3s settling window.")
            try require(library.playing == targetPlaying,
                        "Stale poll (\(staleTransport)) flickered playing back to \(library.playing)!")

            // Step virtual clock until confirming poll clears expectedTransportState.
            for _ in 0..<6 where library.expectedTransportState != nil {
                let before = state.withLock { $0.pollsSeen }
                let sampleBefore = lastSampledAt(library)
                await clock.advance(by: targetPlaying ? .seconds(1) : .seconds(3))
                _ = try await waitUntil(timeout: .seconds(2)) {
                    library.expectedTransportState == nil
                        || (state.withLock { $0.pollsSeen > before } && lastSampledAt(library) != sampleBefore)
                }
            }
            try require(library.expectedTransportState == nil && library.playing == targetPlaying,
                        "Expected settled playing=\(targetPlaying), got \(library.playing) (expectedTransportState=\(String(describing: library.expectedTransportState)))")
        } else {
            // 3. On failure, revert MUST restore original playing state and clear expectedTransportState.
            try require(library.playing == c.startPlaying,
                        "Failed toggle must revert playing to \(c.startPlaying), got \(library.playing)")
            try require(library.expectedTransportState == nil,
                        "Failed toggle must clear expectedTransportState.")
        }
    }
}

// MARK: - 27089a2: fix: smooth DLNA seek, favorite toggle, mode icons, and volume settling

private struct SeekSettlingCase: Sendable, CustomStringConvertible {
    let targetSeconds: Int
    let staleSeconds: Int
    let commandSucceeds: Bool

    var description: String {
        "target=\(targetSeconds)s, stale=\(staleSeconds)s, ok=\(commandSucceeds)"
    }
}

@MainActor private func prop_27089a2_dlnaSeekSettling() async throws {
    let server = try MockHTTPServer()
    try await server.start()
    defer { server.stop() }

    struct SeekState: Sendable {
        var uri = ""
        var reportedPos = 1
        var staleRemaining = 0
        var stalePos = 5
        var failSeek = false
        var pollsSeen = 0
    }
    let state = OSAllocatedUnfairLock<SeekState>(initialState: SeekState())

    server.setHandler { req in
        if req.path == "/description" { return .xml(mockDescriptionXML()) }
        guard let action = req.soapAction else { return .xml("", status: 404) }
        switch action {
        case "SetAVTransportURI":
            let uri = req.xmlTag("CurrentURI") ?? ""
            state.withLock { $0.uri = uri; $0.reportedPos = 1 }
            return .soap("SetAVTransportURI", fields: [])
        case "Play":
            return .soap("Play", fields: [])
        case "Seek":
            let target = req.xmlTag("Target").flatMap(dlnaSeconds).map(Int.init) ?? 0
            let fail = state.withLock { st -> Bool in
                if st.failSeek { st.failSeek = false; return true }
                st.reportedPos = target
                return false
            }
            if fail { return .soap("Seek", fields: [("errorCode", "711")], status: 500) }
            return .soap("Seek", fields: [])
        case "Stop":
            return .soap("Stop", fields: [])
        case "GetTransportInfo":
            return .soap("GetTransportInfo", fields: [("CurrentTransportState", "PLAYING")])
        case "GetPositionInfo":
            let (uri, pos) = state.withLock { st -> (String, Int) in
                st.pollsSeen += 1
                if st.staleRemaining > 0 {
                    st.staleRemaining -= 1
                    return (st.uri, st.stalePos)
                }
                return (st.uri, st.reportedPos)
            }
            return .soap("GetPositionInfo", fields: [
                ("TrackURI", uri),
                ("RelTime", dlnaClock(Double(pos))),
                ("TrackDuration", "00:04:00")
            ])
        default:
            return .soap(action, fields: [])
        }
    }

    guard let receiver = await DLNARenderer.reconnect(
        server.origin.appendingPathComponent("description"),
        expectedID: "A001AD00-ABCD-4000-8000-D00100000099"
    ) else { throw CheckFailure("Failed to connect to mock renderer.") }

    let path = URL(fileURLWithPath: CommandLine.arguments[2]).absoluteString
    let track = Track(id: path, title: "Seek Track", duration: 240)

    let gen = Gen.zip(
        Gen.int(in: 20...220),
        Gen.int(in: 1...15),
        Gen.bool()
    ).map { SeekSettlingCase(targetSeconds: $0, staleSeconds: $1, commandSucceeds: $2) }

    try await forAllMainActor("prop_27089a2_dlnaSeekSettling", iterations: 12, gen) { c in
        state.withLock { $0 = SeekState() }
        let clock = TestClock()
        let library = Library(clock: clock)
        defer { library.stopRelay(); library.dispatch(.cancelStart) }
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)
        library.files = [track]
        library.play([track])

        let started = try await drive(clock, maxVirtual: .seconds(5)) {
            library.playing && !library.outputBusy && library.dlna.relay != nil
        }
        try require(started, "Cast did not start.")
        let priorPos = library.position

        state.withLock {
            $0.failSeek = !c.commandSucceeds
            $0.staleRemaining = c.commandSucceeds ? 2 : 0
            $0.stalePos = c.staleSeconds
            $0.pollsSeen = 0
        }

        library.seek(Double(c.targetSeconds))
        // Optimistic position update & expectedSeekPosition armed immediately!
        try require(abs(library.position - Double(c.targetSeconds)) < 1e-6,
                    "seek() must optimistically set position to \(c.targetSeconds), got \(library.position)")
        try require(library.outputCommandQuiet, "seek() must set outputCommandQuiet=true")
        try require(library.expectedSeekPosition != nil, "seek() must arm expectedSeekPosition")

        // Wait for Seek HTTP request to complete without advancing virtual time past the 3s settling window.
        let finished = try await waitUntil(timeout: .seconds(2)) { !library.outputBusy }
        try require(finished, "Seek command did not finish.")

        if c.commandSucceeds {
            // Advance 1s to trigger the first stale poll inside the 3s settling window: stale pre-seek RelTime MUST NOT overwrite position!
            let basePolls = state.withLock { $0.pollsSeen }
            let sawStale1 = try await drive(clock, maxVirtual: .seconds(2)) {
                state.withLock { $0.pollsSeen >= basePolls + 1 }
            }
            try require(sawStale1, "Expected first poll after seek.")
            // Wait briefly for the poll response to be processed on MainActor.
            _ = try await waitUntil(timeout: .seconds(1)) { state.withLock { $0.pollsSeen >= basePolls + 1 } }
            for _ in 0..<4 { await Task.yield() }
            try require(abs(library.position - Double(c.targetSeconds)) < 1e-6,
                        "Stale poll (\(c.staleSeconds)s) snapped position back to \(library.position) during seek settling!")

            // Next confirming poll clears expectedSeekPosition.
            let settled = try await drive(clock, maxVirtual: .seconds(5)) {
                library.expectedSeekPosition == nil
            }
            try require(settled && abs(library.position - Double(c.targetSeconds)) <= 3,
                        "Expected settled position near \(c.targetSeconds), got \(library.position)")
        } else {
            try require(abs(library.position - priorPos) < 1e-6,
                        "Failed seek must revert position to \(priorPos), got \(library.position)")
            try require(library.expectedSeekPosition == nil, "Failed seek must clear expectedSeekPosition")
        }
    }
}

@MainActor private func prop_27089a2_receiverVolumeSettling() async throws {
    let server = try MockHTTPServer()
    try await server.start()
    defer { server.stop() }

    struct VolState: Sendable {
        var volume = 50
        var staleVolume = 50
        var returnStaleGet = false
        var setCalls = 0
        var getCalls = 0
    }
    let state = OSAllocatedUnfairLock<VolState>(initialState: VolState())

    server.setHandler { req in
        if req.path == "/description" { return .xml(mockDescriptionXML(withVolume: true)) }
        if req.path == "/volume-schema" { return .xml(mockVolumeSchemaXML(min: 0, max: 100, step: 1)) }
        guard let action = req.soapAction else { return .xml("", status: 404) }
        switch action {
        case "GetVolume":
            let v = state.withLock { st -> Int in
                st.getCalls += 1
                return st.returnStaleGet ? st.staleVolume : st.volume
            }
            return .soap("GetVolume", service: "urn:schemas-upnp-org:service:RenderingControl:1",
                         fields: [("CurrentVolume", String(v))])
        case "SetVolume":
            let desired = req.xmlTag("DesiredVolume").flatMap(Int.init) ?? 50
            state.withLock { st in
                st.setCalls += 1
                st.volume = desired
            }
            return .soap("SetVolume", service: "urn:schemas-upnp-org:service:RenderingControl:1", fields: [])
        default:
            return .soap(action, fields: [])
        }
    }

    guard let receiver = await DLNARenderer.reconnect(
        server.origin.appendingPathComponent("description"),
        expectedID: "A001AD00-ABCD-4000-8000-D00100000099"
    ) else { throw CheckFailure("Failed to connect to mock volume renderer.") }

    let gen = Gen.zip(Gen.int(in: 10...80), Gen.int(in: 0...100))
        .suchThat { $0 != $1 }

    try await forAllMainActor("prop_27089a2_receiverVolumeSettling", iterations: 12, gen) { initialVol, targetVol in
        state.withLock { $0 = VolState(volume: initialVol, staleVolume: initialVol, returnStaleGet: false) }
        let clock = TestClock()
        let library = Library(clock: clock)
        defer { library.monitorVolume(nil) }
        library.addDiscoveredOutput(receiver)
        library.selectOutput(receiver)

        let ready = try await waitUntil(timeout: .seconds(2)) {
            library.receiverVolumeRange != nil && library.receiverVolume != nil && clock.nextDeadline != nil
        }
        try require(ready, "Volume monitor did not initialize.")

        // Advance to 500ms before monitorVolume's exact next poll deadline so that after SetVolume (at +110ms),
        // the poll wakes ~390ms later — strictly inside the 2s receiverVolumeSettlingUntil window.
        guard let nextPoll = clock.nextDeadline else { throw CheckFailure("Missing volume monitor sleeper.") }
        let beforePoll = nextPoll.advanced(by: .milliseconds(-500))
        if clock.now < beforePoll {
            await clock.advance(to: beforePoll)
        }
        state.withLock {
            $0.returnStaleGet = true
            $0.staleVolume = initialVol
        }

        let targetFraction = Double(targetVol) / 100.0
        library.changeReceiverVolume(targetFraction)
        try require(library.receiverVolumeSettlingUntil != nil, "changeReceiverVolume must set settling deadline.")

        // Wait for volumeWriter to register its 110ms sleep, advance 110ms, then wait for real HTTP SetVolume!
        try await clock.waitForSleepers(2)
        await clock.advance(by: .milliseconds(110))
        let wrote = try await waitUntil(timeout: .seconds(2)) {
            state.withLock { $0.setCalls == 1 } && library.volumeWriter == nil
        }
        try require(wrote, "SetVolume did not complete.")

        // Advance past nextPoll (still ~1.5s inside the 2s settling window):
        // Without 27089a2's receiverVolumeSettlingUntil guard, monitorVolume calls GetVolume,
        // receives staleVolume (initialVol), and snaps receiverVolume back!
        let getsBefore = state.withLock { $0.getCalls }
        await clock.advance(to: nextPoll.advanced(by: .milliseconds(10)))
        _ = try await waitUntil(timeout: .milliseconds(25)) {
            state.withLock { $0.getCalls > getsBefore }
        }
        for _ in 0..<4 { await Task.yield() }
        let getsAfter = state.withLock { $0.getCalls }
        try require(getsAfter == getsBefore, "Volume monitor polled receiver during 2s settling window!")
        try require(abs((library.receiverVolume ?? -1) - targetFraction) < 1e-6,
                    "Stale volume overwrote receiverVolume during settling window!")
    }
}

private struct FavoriteCase: Sendable, CustomStringConvertible {
    let trackNum: Int
    let prior: Bool?
    let target: Bool
    let succeeds: Bool
    let rating: Int

    var description: String {
        "track=\(trackNum), prior=\(prior.map(String.init) ?? "nil"), target=\(target), ok=\(succeeds), rating=\(rating)"
    }
}

@MainActor private func prop_27089a2_optimisticFavoriteAndRating() async throws {
    let server = try MockHTTPServer()
    try await server.start()
    defer { server.stop() }

    let shouldSucceed = OSAllocatedUnfairLock<Bool>(initialState: true)
    let seenRequest = OSAllocatedUnfairLock<Bool>(initialState: false)
    server.setHandler { _ in
        seenRequest.withLock { $0 = true }
        let ok = shouldSucceed.withLock { $0 }
        if ok {
            return .json("{\"subsonic-response\":{\"status\":\"ok\",\"version\":\"1.16.1\"}}")
        } else {
            return .json("{\"subsonic-response\":{\"status\":\"failed\",\"version\":\"1.16.1\",\"error\":{\"code\":70,\"message\":\"Denied\"}}}")
        }
    }
    let subsonic = try Server(address: server.origin.absoluteString, username: "fav", password: "pw", allowLocalHTTP: true)

    let gen = Gen.zip(
        Gen.int(in: 1...20),
        Gen.optional(Gen.bool()),
        Gen.bool(),
        Gen.bool(),
        Gen.int(in: 0...5)
    ).map { FavoriteCase(trackNum: $0, prior: $1, target: $2, succeeds: $3, rating: $4) }

    try await forAllMainActor("prop_27089a2_optimisticFavoriteAndRating", iterations: 30, gen) { c in
        let library = Library(clock: TestClock())
        library.server = subsonic
        let track = Track(id: "song-\(c.trackNum)", title: "Fav Song")

        // Seed prior override if present.
        if let prior = c.prior {
            shouldSucceed.withLock { $0 = true }
            await library.setFavorite(track, to: prior)
        }
        let revBefore = library.favoriteRevision
        shouldSucceed.withLock { $0 = c.succeeds }
        seenRequest.withLock { $0 = false }

        // Start mutation in a task and check optimistic state BEFORE awaiting network completion.
        let task = Task { @MainActor in
            await library.setFavorite(track, to: c.target)
        }
        // Yield once so MainActor starts setFavorite up to the await server.request suspension point.
        await Task.yield()
        if !seenRequest.withLock({ $0 }) {
            try require(library.favoriteOverrides[track.id] == c.target,
                        "setFavorite must apply optimistic override before server responds.")
        }
        await task.value

        if c.succeeds {
            try require(library.favoriteOverrides[track.id] == c.target, "Successful favorite did not retain target \(c.target)")
            try require(library.favoriteRevision == revBefore + 1, "Successful favorite must increment favoriteRevision")
        } else {
            try require(library.favoriteOverrides[track.id] == c.prior,
                        "Failed favorite must revert to prior \(String(describing: c.prior)), got \(String(describing: library.favoriteOverrides[track.id]))")
            try require(library.favoriteRevision == revBefore, "Failed favorite must not increment favoriteRevision")
        }

        // Also verify setRating optimistic revert on failure.
        shouldSucceed.withLock { $0 = c.succeeds }
        await library.setRating(track, to: c.rating)
        if c.succeeds {
            try require(library.ratingOverrides[track.id] == c.rating, "Successful rating did not persist")
        } else {
            try require(library.ratingOverrides[track.id] == nil, "Failed rating must revert to nil")
        }
    }
}

// MARK: - e8b0bea: fix: improve waveform playback sync and speed up Denon standby wake

private struct ClockPhaseCase: Sendable, CustomStringConvertible {
    let trueStart: Double
    let quantized: Bool
    let deltas: [Double]
    let uncertainty: Double
    let seekJump: Double

    var description: String {
        "start=\(String(format: "%.2f", trueStart)), quantized=\(quantized), deltas=\(deltas.map { String(format: "%.2f", $0) }), unc=\(String(format: "%.2f", uncertainty)), jump=\(String(format: "%.1f", seekJump))"
    }
}

private func prop_e8b0bea_receiverClockPhaseAndIndicator() throws {
    // 1. ReceiverClockPhase: sub-second tracking, stall detection, and seek discontinuity detection.
    let phaseGen = Gen.zip(
        Gen.double(in: 0.0...120.0),
        Gen.bool(),
        Gen.array(of: Gen.double(in: 0.35...2.8), count: 3...10),
        Gen.double(in: 0.0...0.25),
        Gen.double(in: 5.0...60.0)
    ).map { ClockPhaseCase(trueStart: $0, quantized: $1, deltas: $2, uncertainty: $3, seekJump: $4) }

    try forAll("prop_e8b0bea_receiverClockPhase", iterations: 300, phaseGen) { c in
        var phase = ReceiverClockPhase()
        let baseInstant = ContinuousClock.now
        var elapsed = 0.0

        // Feed true advancing samples.
        for (i, dt) in c.deltas.enumerated() {
            if i > 0 { elapsed += dt }
            let now = baseInstant.advanced(by: .milliseconds(Int64((elapsed * 1000).rounded())))
            let truePos = c.trueStart + elapsed
            let reported = c.quantized ? floor(truePos) : truePos
            let res = phase.observe(position: reported, at: now, uncertainty: c.uncertainty, quantized: c.quantized)
            try require(res.advancing, "True advancing playback was misclassified as stalled at step \(i)")
            try require(!res.discontinuity, "True advancing playback was misclassified as discontinuity at step \(i)")
            let maxError = c.quantized ? (0.5 + c.uncertainty + 0.05) : (0.05 + c.uncertainty)
            try require(abs(res.position - truePos) <= maxError,
                        "Phase estimate \(res.position) drifted from true \(truePos) by > \(maxError)")
        }

        // Feed a seek discontinuity (+seekJump) -> MUST report discontinuity == true and re-anchor.
        elapsed += 1.0
        let seekInstant = baseInstant.advanced(by: .milliseconds(Int64((elapsed * 1000).rounded())))
        let jumpedPos = c.quantized ? floor(c.trueStart + elapsed + c.seekJump) : (c.trueStart + elapsed + c.seekJump)
        let seekRes = phase.observe(position: jumpedPos, at: seekInstant, uncertainty: c.uncertainty, quantized: c.quantized)
        try require(seekRes.discontinuity, "Large seek jump (+\(c.seekJump)s) must trigger discontinuity=true")
        try require(abs(seekRes.position - jumpedPos) <= 1.0 + c.uncertainty,
                    "Post-seek estimate \(seekRes.position) did not re-anchor near \(jumpedPos)")

        // Feed repeated identical reported position after > (1.0 + 2*uncertainty)s -> MUST detect stall (advancing == false)!
        elapsed += 1.0 + 2.0 * c.uncertainty + 0.25
        let stallInstant = baseInstant.advanced(by: .milliseconds(Int64((elapsed * 1000).rounded())))
        let stallRes = phase.observe(position: jumpedPos, at: stallInstant, uncertainty: c.uncertainty, quantized: c.quantized)
        try require(!stallRes.advancing, "Frozen receiver clock for \(String(format: "%.2f", 1.0 + 2.0 * c.uncertainty + 0.25))s must yield advancing=false")
    }

    // 2. PlayingIndicatorClock: smooth easing for <=0.5s corrections, snap for >0.5s, cap at 1.5s, freeze when !advancing.
    let indicatorGen = Gen.zip(
        Gen.double(in: 1.0...200.0),
        Gen.double(in: -0.45...0.45),
        Gen.double(in: 0.6...30.0),
        Gen.double(in: 0.0...5.0)
    )
    try forAll("prop_e8b0bea_playingIndicatorClock", iterations: 300, indicatorGen) { startPos, smallDelta, bigJump, waitSec in
        let t0 = ContinuousClock.now
        var clock = PlayingIndicatorClock()
        clock.sync(to: startPos, at: t0, easing: false, advancing: true)

        // Extrapolation cap: after waitSec, position == startPos + min(waitSec, 1.5).
        let t1 = t0.advanced(by: .milliseconds(Int64((waitSec * 1000).rounded())))
        let expected1 = startPos + min(Double(Int64((waitSec * 1000).rounded())) / 1000.0, 1.5)
        try require(abs(clock.position(at: t1) - expected1) < 1e-3,
                    "Extrapolation cap violated: got \(clock.position(at: t1)), expected \(expected1)")

        // Small correction with easing: continuous at sync instant, converges by +0.65s!
        let preSync = clock.position(at: t1)
        let targetSmall = max(0, preSync + smallDelta)
        if abs(preSync - targetSmall) <= 0.5 {
            clock.sync(to: targetSmall, at: t1, easing: true, advancing: true)
            try require(abs(clock.position(at: t1) - preSync) < 1e-6,
                        "Easing small correction jumped immediately at sync instant!")
            let tSettled = t1.advanced(by: .milliseconds(650))
            try require(abs(clock.position(at: tSettled) - (targetSmall + 0.65)) < 1e-3,
                        "Small correction did not converge after 0.65s")
        }

        // Large jump (> 0.5s) MUST snap immediately even with easing: true!
        let jumped = clock.position(at: t1) + bigJump
        clock.sync(to: jumped, at: t1, easing: true, advancing: true)
        try require(abs(clock.position(at: t1) - jumped) < 1e-6,
                    "Large jump (>0.5s) must snap immediately")

        // When advancing == false, position stays frozen regardless of elapsed time.
        clock.sync(to: jumped, at: t1, easing: true, advancing: false)
        let tLater = t1.advanced(by: .seconds(10))
        try require(abs(clock.position(at: tLater) - jumped) < 1e-6,
                    "Stopped indicator clock must remain frozen")
    }

    // 3. DLNAPlaybackSample.withPrior(_:for:)
    let stream = URL(string: "http://127.0.0.1:9005/track.flac")!
    let other = URL(string: "http://127.0.0.1:9005/other.flac")!
    let priorGen = Gen.zip(
        Gen.element(of: ["PLAYING", "PAUSED_PLAYBACK", "STOPPED", nil] as [String?]),
        Gen.bool(),
        Gen.double(in: 0...100),
        Gen.double(in: 0...100)
    )
    try forAll("prop_e8b0bea_sampleWithPrior", iterations: 250, priorGen) { prevState, sameURI, prevPos, currPos in
        let prev = DLNAPlaybackSample(state: prevState, trackURI: sameURI ? stream.absoluteString : other.absoluteString,
                                      position: prevPos, duration: 200)
        let curr = DLNAPlaybackSample(state: "PLAYING", trackURI: stream.absoluteString, position: currPos, duration: 200)
        let combined = curr.withPrior(prev, for: stream)
        let shouldAttach = (prevState == "PLAYING" && sameURI && prevPos < currPos)
        try require((combined.priorPosition != nil) == shouldAttach,
                    "withPrior attached=\(combined.priorPosition != nil), expected \(shouldAttach)")
    }
}

private struct DenonWakeCase: Sendable, CustomStringConvertible {
    let earlyRejections: Int
    let alreadyOnNetwork: Bool
    let ignoreFirstSinet: Bool

    var description: String {
        "rejects=\(earlyRejections), alreadyNet=\(alreadyOnNetwork), ignoreFirstSinet=\(ignoreFirstSinet)"
    }
}

@MainActor private func prop_e8b0bea_denonWakeEarlyRejectionRetry() async throws {
    let http = try MockHTTPServer()
    try await http.start()
    defer { http.stop() }

    let telnet = try MockDenonTelnet()
    try await telnet.start()
    defer { telnet.stop() }

    struct WakeHTTPState: Sendable {
        var rejectsRemaining = 0
        var loads = 0
        var plays = 0
        var uri = ""
        var playing = false
    }
    let httpState = OSAllocatedUnfairLock<WakeHTTPState>(initialState: WakeHTTPState())

    http.setHandler { req in
        if req.path == "/description" {
            return .xml(mockDescriptionXML(name: "Denon AVR-X1700H"))
        }
        guard let action = req.soapAction else { return .xml("", status: 404) }
        switch action {
        case "SetAVTransportURI":
            let uri = req.xmlTag("CurrentURI") ?? ""
            let reject = httpState.withLock { st -> Bool in
                st.loads += 1
                if st.rejectsRemaining > 0 {
                    st.rejectsRemaining -= 1
                    return true
                }
                st.uri = uri
                st.playing = false
                return false
            }
            if reject { return .soap("SetAVTransportURI", fields: [("errorCode", "701")], status: 500) }
            return .soap("SetAVTransportURI", fields: [])
        case "Play":
            httpState.withLock { st in
                st.plays += 1
                st.playing = true
            }
            return .soap("Play", fields: [])
        case "GetTransportInfo":
            let playing = httpState.withLock { $0.playing }
            return .soap("GetTransportInfo", fields: [("CurrentTransportState", playing ? "PLAYING" : "STOPPED")])
        case "GetPositionInfo":
            let (uri, playing) = httpState.withLock { ($0.uri, $0.playing) }
            return .soap("GetPositionInfo", fields: [
                ("TrackURI", uri),
                ("RelTime", playing ? "00:00:02" : "00:00:00"),
                ("TrackDuration", "00:03:00")
            ])
        default:
            return .soap(action, fields: [])
        }
    }

    guard let denon = await DLNARenderer.reconnect(
        http.origin.appendingPathComponent("description"),
        expectedID: "A001AD00-ABCD-4000-8000-D00100000099"
    ) else { throw CheckFailure("Failed to connect to mock Denon renderer.") }

    let source = URL(fileURLWithPath: CommandLine.arguments[2])
    let resource = DLNAResource(source: source, contentType: "audio/flac", suffix: "flac")
    let relay = try await DLNARelay.prepare(resource: resource, peer: "127.0.0.1")
    defer { relay.stop() }
    let stream = try await relay.start()

    let gen = Gen.zip(Gen.int(in: 0...3), Gen.bool(), Gen.bool()).map {
        DenonWakeCase(earlyRejections: $0, alreadyOnNetwork: $1, ignoreFirstSinet: $2)
    }

    try await forAllMainActor("prop_e8b0bea_denonWakeEarlyRejectionRetry", iterations: 6, gen) { c in
        telnet.reset(power: "ZMOFF", source: c.alreadyOnNetwork ? "SINET" : "SITV", ignoreFirstSinet: c.ignoreFirstSinet)
        httpState.withLock { $0 = WakeHTTPState(rejectsRemaining: c.earlyRejections) }

        let clock = TestClock()
        guard let wokeAt = await denon.wakeDenonIfInStandby(telnetPort: telnet.port, clock: clock) else {
            throw CheckFailure("wakeDenonIfInStandby failed to detect standby.")
        }
        // Single telnet session used for ZM? + ZMON + SINET!
        try require(telnet.connectionCount == 1,
                    "wakeDenonIfInStandby opened \(telnet.connectionCount) telnet connections instead of 1.")

        let sample = try await driveTask(clock) {
            try await denon.startAfterDenonWake(
                stream, mime: resource.mime, title: "Wake Track", artist: "Artist",
                relay: relay, wokeAt: wokeAt, telnetPort: telnet.port,
                earliestProbeDelay: .milliseconds(100),
                readinessCeilingDelay: .seconds(4),
                minimumSubmitDelay: .milliseconds(200),
                settleAfterNetwork: .milliseconds(100),
                retryInterval: .milliseconds(300),
                clock: clock
            ) {}
        }
        try require(sample.state == "PLAYING" && sample.belongs(to: stream),
                    "startAfterDenonWake did not confirm playback after \(c.earlyRejections) early rejections.")
        try require(telnet.currentSource == "SINET", "Denon did not reach SINET input.")
        let loads = httpState.withLock { $0.loads }
        try require(loads == c.earlyRejections + 1, "Expected \(c.earlyRejections + 1) load attempts, got \(loads).")
    }
}

// MARK: - Registration

let regressionPropertyChecks: [CheckCase] = [
    CheckCase(parallel: "prop_propertyFramework") { try prop_propertyFramework() },
    CheckCase(parallel: "prop_2b1d650_autoplayCooldown") { try prop_2b1d650_autoplayCooldown() },
    CheckCase(parallel: "prop_d98f69d_stoppedHandoffRecovery") { try prop_d98f69d_stoppedHandoffRecovery() },
    CheckCase(parallel: "prop_39284b2_nativeHandoffRequiresProgress") { try prop_39284b2_nativeHandoffRequiresProgress() },
    CheckCase(parallel: "prop_42e0460_relayRetainsQueuedHandoff") { try await prop_42e0460_relayRetainsQueuedHandoff() },
    CheckCase(parallel: "prop_535e114_confirmStartRequiresProgress") { try prop_535e114_confirmStartRequiresProgress() },
    CheckCase(parallel: "prop_dc0a1ef_relayRetainsWhileAdvancing") { try await prop_dc0a1ef_relayRetainsWhileAdvancing() },
    CheckCase(parallel: "prop_334daaa_dlnaSecondsAndReleaseDate") { try prop_334daaa_dlnaSecondsAndReleaseDate() },
    CheckCase(parallel: "prop_334daaa_allowsStartRetry") { try prop_334daaa_allowsStartRetry() },
    CheckCase(parallel: "prop_334daaa_playbackQueueModel") { try prop_334daaa_playbackQueueModel() },
    CheckCase("prop_334daaa_deferredPlaybackRequests") { try await prop_334daaa_deferredPlaybackRequests() },
    CheckCase(parallel: "prop_334daaa_diagnosticsTransferFault") { try prop_334daaa_diagnosticsTransferFault() },
    CheckCase(parallel: "prop_620f04a_queueCachedIndexAndMoveUpcoming") { try prop_620f04a_queueCachedIndexAndMoveUpcoming() },
    CheckCase("prop_e8fbab3_dlnaHardeningSleepAndPause") { try await prop_e8fbab3_dlnaHardeningSleepAndPause() },
    CheckCase("prop_e2e8a02_releaseScanCacheAwaited") { try await prop_e2e8a02_releaseScanCacheAwaited() },
    CheckCase("prop_99edd66_dlnaToggleNoFlicker") { try await prop_99edd66_dlnaToggleNoFlicker() },
    CheckCase("prop_27089a2_dlnaSeekSettling") { try await prop_27089a2_dlnaSeekSettling() },
    CheckCase("prop_27089a2_receiverVolumeSettling") { try await prop_27089a2_receiverVolumeSettling() },
    CheckCase("prop_27089a2_optimisticFavoriteAndRating") { try await prop_27089a2_optimisticFavoriteAndRating() },
    CheckCase(parallel: "prop_e8b0bea_receiverClockPhaseAndIndicator") { try prop_e8b0bea_receiverClockPhaseAndIndicator() },
    CheckCase("prop_e8b0bea_denonWakeEarlyRejectionRetry") { try await prop_e8b0bea_denonWakeEarlyRejectionRetry() },
]
