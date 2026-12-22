import Darwin
import Foundation
import Network
import os
import OSLog

let playbackLog = Logger(subsystem: "local.teacup.player", category: "DLNA")

private struct DLNAReplyTrace: Sendable {
    let action: String
    let body: Data
    let byteCount: Int
    let status: Int?
    let mime: String?
    let parsed: Bool
    let values: [String: String]

    func summary(expected stream: URL) -> String {
        let reply = DLNAReplyXML(expected: stream)
        let reader = XMLParser(data: body)
        reader.shouldResolveExternalEntities = false
        reader.delegate = reply
        let complete = reader.parse()
        let failure = complete ? "" : " XML read stopped at \(reader.lineNumber):\(reader.columnNumber)"
        let fields = ["CurrentTransportState", "CurrentTransportStatus", "TrackURI", "RelTime", "TrackDuration", "errorCode"]
            .map { "\($0)=\(DLNAReplyXML.safeValue(values[$0], field: $0, expected: stream))" }
            .joined(separator: " ")
        return "\(action) HTTP \(status.map(String.init) ?? "?") \(mime ?? "?") \(byteCount)B; app parser \(parsed ? "accepted" : "rejected") \(fields); wire \(reply.output)\(failure)"
    }
}

// Read the wire XML separately so a bug in the playback parser cannot erase the evidence.
private final class DLNAReplyXML: NSObject, XMLParserDelegate {
    private static let fields: Set<String> = [
        "CurrentTransportState", "CurrentTransportStatus", "CurrentSpeed", "Track", "TrackURI",
        "RelTime", "AbsTime", "TrackDuration", "RelCount", "AbsCount", "errorCode"
    ]
    private let expected: URL
    private var entries: [(tag: String, field: String, text: String)] = []
    private(set) var output = ""

    init(expected: URL) { self.expected = expected }

    static func safeValue(_ value: String?, field: String, expected: URL) -> String {
        guard let value else { return "[absent]" }
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "[empty]" }
        if field == "TrackURI" {
            if clean == "NOT_IMPLEMENTED" { return clean }
            return clean == expected.absoluteString ? "[expected stream URL]" : "[different URL]"
        }
        if clean == "NOT_IMPLEMENTED" { return clean }
        if field == "CurrentTransportState" || field == "CurrentTransportStatus" {
            return ["STOPPED", "PLAYING", "TRANSITIONING", "PAUSED_PLAYBACK", "PAUSED_RECORDING",
                    "RECORDING", "NO_MEDIA_PRESENT", "OK", "ERROR_OCCURRED"].contains(clean) ? clean : "[unrecognized]"
        }
        return clean.count <= 32 && clean.utf8.allSatisfy { (48...57).contains($0) || [43, 45, 46, 58].contains($0) }
            ? clean : "[unrecognized]"
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let tag = String(elementName.prefix(80))
        let field = String(tag.split(separator: ":").last ?? "")
        entries.append((tag, field, ""))
        if output.count < 1400 { output += "<\(tag)>" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let index = entries.indices.last, Self.fields.contains(entries[index].field) else { return }
        if entries[index].text.count < 2048 { entries[index].text += String(string.prefix(2048)) }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let value = String(data: CDATABlock.prefix(2048), encoding: .utf8) {
            self.parser(parser, foundCharacters: value)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let entry = entries.popLast(), output.count < 1400 else { return }
        if Self.fields.contains(entry.field) {
            output += Self.safeValue(entry.text, field: entry.field, expected: expected)
        } else if ["TrackMetaData", "CurrentURIMetaData", "NextURIMetaData"].contains(entry.field) {
            output += "[redacted]"
        }
        output += "</\(entry.tag)>"
    }
}

enum DLNAAction: String, Sendable {
    case play = "Play"
    case pause = "Pause"
    case stop = "Stop"
    case seek = "Seek"
    case getTransportInfo = "GetTransportInfo"
    case getPositionInfo = "GetPositionInfo"
    case setAVTransportURI = "SetAVTransportURI"
    case setNextAVTransportURI = "SetNextAVTransportURI"
    case getVolume = "GetVolume"
    case setVolume = "SetVolume"
}

enum DLNATransportState: Equatable, Hashable, Sendable {
    case playing
    case paused
    case stopped
    case transitioning
    case noMedia
    case other(String)

    init?(rawValue: String) {
        guard !rawValue.isEmpty else { return nil }
        switch rawValue {
        case "PLAYING": self = .playing
        case "PAUSED_PLAYBACK": self = .paused
        case "STOPPED": self = .stopped
        case "TRANSITIONING": self = .transitioning
        case "NO_MEDIA_PRESENT": self = .noMedia
        default: self = .other(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .playing: "PLAYING"
        case .paused: "PAUSED_PLAYBACK"
        case .stopped: "STOPPED"
        case .transitioning: "TRANSITIONING"
        case .noMedia: "NO_MEDIA_PRESENT"
        case .other(let value): value
        }
    }
}

struct DLNAError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct DLNAPlaybackSample: Sendable {
    struct PriorPosition: Sendable {
        let position: Double
        let sampledAt: ContinuousClock.Instant
        let uncertainty: Double
        let quantized: Bool
    }

    let state: String?
    var transportState: DLNATransportState? { state.flatMap(DLNATransportState.init(rawValue:)) }
    let trackURI: String?
    var position: Double?
    let duration: Double?
    var sampledAt: ContinuousClock.Instant = .now
    var sampleUncertainty: Double = 0
    var positionQuantized: Bool = true
    var priorPosition: PriorPosition? = nil

    func withPrior(_ previous: DLNAPlaybackSample?, for stream: URL) -> DLNAPlaybackSample {
        guard let previous, previous.transportState == .playing, previous.belongs(to: stream),
              let previousPosition = previous.position, let currentPosition = position,
              previousPosition < currentPosition else { return self }
        var copy = self
        copy.priorPosition = PriorPosition(
            position: previousPosition,
            sampledAt: previous.sampledAt,
            uncertainty: previous.sampleUncertainty,
            quantized: previous.positionQuantized
        )
        return copy
    }

    func belongs(to stream: URL) -> Bool {
        trackURI == stream.absoluteString
    }

    var hasEmptyTransport: Bool {
        state == nil && trackURI == nil && position == nil && duration == nil
    }

    func allowsStartRetry(for stream: URL) -> Bool {
        hasEmptyTransport || transportState == .stopped || transportState == .noMedia ||
            (belongs(to: stream) && transportState != .playing && transportState != .paused)
    }

    enum StartRecovery {
        case play, loadAndPlay
    }

    func startRecovery(for stream: URL) -> StartRecovery? {
        guard transportState == .stopped || transportState == .noMedia else { return nil }
        return belongs(to: stream) ? .play : .loadAndPlay
    }

    func confirmsStart(of stream: URL, at requestedTime: Double, elapsed: Duration) -> Bool {
        guard transportState == .playing, belongs(to: stream), let position else { return false }
        let elapsedSeconds = Double(elapsed.components.seconds)
        let knownDuration = duration.flatMap { $0 > 0 ? $0 : nil }
        let needsPositionAdvance = (knownDuration ?? 3) > requestedTime + 2
        let lowerBound = floor(requestedTime) + (needsPositionAdvance ? 1 : 0)
        return position >= lowerBound && position <= requestedTime + elapsedSeconds + 2
    }

    var pausedBeforeProgress: Bool {
        transportState == .paused && (position ?? 0) == 0
    }

    func confirmsNativeHandoff(to next: URL) -> Bool {
        belongs(to: next) && (transportState == .paused || (transportState == .playing && (position ?? 0) > 0))
    }

    func confirmsStoppedHandoff(to next: URL?, nearEnd: Bool) -> Bool {
        guard transportState == .stopped, nearEnd, let next else { return false }
        return belongs(to: next)
    }

    func stoppedPosition(lastKnown: Double, elapsed: Duration) -> Double {
        let upperBound = lastKnown + Double(elapsed.components.seconds) + 3
        guard let position, position <= upperBound else { return lastKnown }
        return max(lastKnown, position)
    }

    func offsettingPosition(by offset: Double) -> DLNAPlaybackSample {
        guard offset > 0 else { return self }
        var copy = self
        if let p = position { copy.position = p + offset }
        if let prior = priorPosition {
            copy.priorPosition = PriorPosition(
                position: prior.position + offset, sampledAt: prior.sampledAt,
                uncertainty: prior.uncertainty, quantized: prior.quantized
            )
        }
        return copy
    }
}

struct DLNAStartTimeout: LocalizedError {
    let receiver: String
    var sample: DLNAPlaybackSample? = nil
    var stream: URL? = nil
    var errorDescription: String? { "\(receiver) didn’t start this track. Press Play to try again." }
}

struct DLNARenderer: Identifiable, Equatable, Sendable {
    let name: String
    let address: String
    let control: URL
    let service: String
    let descriptionURL: URL
    private let udn: UUID?
    private let audioControl: Control?
    var id: URL { control }
    var rememberedID: String { udn?.uuidString ?? control.absoluteString }
    var supportsVolume: Bool { audioControl != nil }

    private struct Control: Equatable, Sendable {
        let endpoint: URL
        let service: String
        let schema: URL
    }

    private static let http = URLSession(
        configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil
    )
    private static let prefetchHTTP = URLSession(
        configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil
    )

    static func discover(onFound: @escaping @Sendable (Self) async -> Void = { _ in }) async throws -> [Self] {
        let (responses, continuation) = AsyncThrowingStream.makeStream(of: (url: URL, peer: String).self)
        let scan = Task.detached {
            do {
                try search { continuation.yield($0) }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        continuation.onTermination = { _ in scan.cancel() }
        defer { scan.cancel() }
        return try await withThrowingTaskGroup(of: Self?.self, returning: [Self].self) { group in
            for try await device in responses {
                group.addTask {
                    let found = await describe(device.url, peer: device.peer)
                    if let found { await onFound(found) }
                    return found
                }
            }
            var found: [Self] = []
            for try await result in group {
                if let result, !found.contains(where: { $0.id == result.id }) { found.append(result) }
            }
            return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private static func search(yield: ((url: URL, peer: String)) -> Void) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw DLNAError(message: "Couldn’t open local network discovery.") }
        defer { close(fd) }
        var ttl: UInt8 = 2
        _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout.size(ofValue: ttl)))
        var target = ipv4("239.255.255.250", port: 1900)
        let request = [
            "M-SEARCH * HTTP/1.1", "HOST: 239.255.255.250:1900", "MAN: \"ssdp:discover\"",
            "MX: 2", "ST: urn:schemas-upnp-org:device:MediaRenderer:1", "", ""
        ].joined(separator: "\r\n")
        let sent = Data(request.utf8).withUnsafeBytes { bytes in
            withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    sendto(fd, bytes.baseAddress, bytes.count, 0, address, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent > 0 else {
            let failure = errno
            if [EPERM, EACCES, EHOSTUNREACH, ENETUNREACH].contains(failure) {
                throw DLNAError(message: "DLNA discovery is blocked. Check your network connection and allow Teacup in System Settings → Privacy & Security → Local Network.")
            }
            let detail = String(cString: strerror(failure))
            throw DLNAError(message: "Couldn’t send DLNA discovery: \(detail).")
        }

        var results = Set<URL>()
        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !Task.isCancelled, DispatchTime.now().uptimeNanoseconds < deadline, results.count < 24 {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, min(250, Int32((deadline - now) / 1_000_000 + 1)))
            if ready < 0 && errno != EINTR { break }
            guard ready > 0, descriptor.revents & Int16(POLLIN) != 0 else { continue }
            var peer = sockaddr_in()
            var peerLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            var buffer = [UInt8](repeating: 0, count: 4096)
            let received = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    buffer.withUnsafeMutableBytes {
                        recvfrom(fd, $0.baseAddress, $0.count, 0, address, &peerLength)
                    }
                }
            }
            guard received > 0, let sender = dotted(peer.sin_addr), isLocalAddress(peer.sin_addr),
                  let reply = String(bytes: buffer.prefix(received), encoding: .utf8),
                  reply.hasPrefix("HTTP/1.1 200") else { continue }
            let location = reply.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("location:") }
            guard let value = location?.dropFirst("location:".count).trimmingCharacters(in: .whitespaces),
                  let url = URL(string: value), safeEndpoint(url, peer: sender) else { continue }
            if results.insert(url).inserted { yield((url, sender)) }
        }
    }

    private static func safeEndpoint(_ url: URL, peer: String) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return false }
        return parts.host == peer && (parts.scheme == "http" || parts.scheme == "https")
            && parts.user == nil && parts.password == nil && parts.fragment == nil
    }

    static func reconnect(_ url: URL, expectedID: String) async -> Self? {
        var ip = in_addr()
        guard let host = url.host, inet_pton(AF_INET, host, &ip) == 1, isLocalAddress(ip),
              safeEndpoint(url, peer: host),
              let device = await describe(url, peer: host, timeout: 1),
              device.rememberedID == expectedID else { return nil }
        return device
    }

    private static func describe(_ url: URL, peer: String, timeout: TimeInterval = 3) async -> Self? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        guard let (body, response) = try? await http.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, body.count <= 256_000 else { return nil }
        let description = UPnPDescription()
        guard description.parse(body) else { return nil }
        let base = description.values["URLBase"].flatMap { URL(string: $0) }
        let deviceRoot = base.flatMap { safeEndpoint($0, peer: peer) ? $0 : nil } ?? url
        guard let item = description.services.first(where: { $0.type.hasPrefix("urn:schemas-upnp-org:service:AVTransport:") }),
              let control = URL(string: item.path, relativeTo: deviceRoot)?.absoluteURL,
              safeEndpoint(control, peer: peer) else { return nil }
        let name = description.name.isEmpty ? peer : String(description.name.prefix(100))
        let audioControl = description.services.first { $0.type.hasPrefix("urn:schemas-upnp-org:service:RenderingControl:") }
            .flatMap { item -> Control? in
                guard let endpoint = URL(string: item.path, relativeTo: deviceRoot)?.absoluteURL,
                      let schemaPath = item.schema,
                      let schema = URL(string: schemaPath, relativeTo: deviceRoot)?.absoluteURL,
                      safeEndpoint(endpoint, peer: peer), safeEndpoint(schema, peer: peer) else { return nil }
                return Control(endpoint: endpoint, service: item.type, schema: schema)
            }
        return Self(name: name, address: peer, control: control, service: item.type,
                    descriptionURL: url, udn: description.udn, audioControl: audioControl)
    }

    func isSelectable() async -> Bool {
        if let reply = try? await call(.getTransportInfo, timeout: 0.8),
           let state = reply["CurrentTransportState"], !state.isEmpty {
            return true
        }
        // A reachable Denon in standby can be selected and woken by the output picker.
        guard supportsDenonWake, !Task.isCancelled else { return false }
        return await DenonMainZone.isInStandby(at: address)
    }

    func call(_ action: DLNAAction, _ fields: [(String, String)] = [], timeout: TimeInterval = 5) async throws -> [String: String] {
        try await request(action, fields, endpoint: control, service: service, timeout: timeout)
    }

    func volumeRange() async throws -> DLNAVolumeRange {
        guard let audioControl else { throw DLNAError(message: "\(name) does not report a volume control.") }
        var request = URLRequest(url: audioControl.schema)
        request.timeoutInterval = 4
        let (data, response) = try await Self.http.data(for: request)
        let schema = UPnPVolumeSchema()
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 256_000, schema.parse(data), let range = schema.range else {
            throw DLNAError(message: "\(name) did not report a usable volume range.")
        }
        return range
    }

    func volume() async throws -> Int {
        guard let audioControl else { throw DLNAError(message: "\(name) does not report a volume control.") }
        let reply = try await request(.getVolume, [("Channel", "Master")],
                                      endpoint: audioControl.endpoint, service: audioControl.service)
        guard let raw = reply["CurrentVolume"], let value = Int(raw) else {
            throw DLNAError(message: "\(name) did not report its current volume.")
        }
        return value
    }

    func setVolume(_ value: Int) async throws {
        guard let audioControl else { throw DLNAError(message: "\(name) does not report a volume control.") }
        _ = try await request(.setVolume, [("Channel", "Master"), ("DesiredVolume", String(value))],
                              endpoint: audioControl.endpoint, service: audioControl.service)
    }

    private func request(_ action: DLNAAction, _ fields: [(String, String)],
                         endpoint: URL, service: String, timeout: TimeInterval = 5,
                         recordReply: ((DLNAReplyTrace) -> Void)? = nil) async throws -> [String: String] {
        let actionName = action.rawValue
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service)#\(actionName)\"", forHTTPHeaderField: "SOAPACTION")
        let tags = ([("InstanceID", "0")] + fields).map { "<\($0.0)>\(xml($0.1))</\($0.0)>" }.joined()
        request.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body><u:\(actionName) xmlns:u="\(xml(service))">\(tags)</u:\(actionName)></s:Body></s:Envelope>
        """.utf8)
        let (body, response) = try await Self.http.data(for: request)
        let parser = UPnPValues()
        let parsed = body.count <= 256_000 && parser.parse(body)
        let statusCode = (response as? HTTPURLResponse)?.statusCode
        if let recordReply {
            recordReply(DLNAReplyTrace(action: actionName, body: Data(body.prefix(16_384)), byteCount: body.count,
                                       status: statusCode, mime: response.mimeType, parsed: parsed, values: parser.values))
        }
        guard parsed, let status = statusCode else {
            throw DLNAError(message: "\(name) sent an unreadable DLNA response.")
        }
        if !(200..<300).contains(status) || parser.values["errorCode"] != nil {
            let code = parser.values["errorCode"] ?? String(status)
            throw DLNAError(message: "\(name) couldn’t complete \(actionName) (DLNA error \(code)).")
        }
        return parser.values
    }

    func playbackSample(clock: any AppClock = ContinuousClock()) async throws -> DLNAPlaybackSample {
        try await playbackSample(recordReply: nil, clock: clock)
    }

    private func playbackSample(timeout: TimeInterval = 5, recordReply: (@Sendable (DLNAReplyTrace) -> Void)?,
                                clock: any AppClock = ContinuousClock()) async throws -> DLNAPlaybackSample {
        async let transport = request(.getTransportInfo, [], endpoint: control, service: service,
                                      timeout: timeout, recordReply: recordReply)
        async let positionReply: (values: [String: String], sampledAt: ContinuousClock.Instant, halfRTT: Double) = {
            let started = clock.now
            let values = try await request(.getPositionInfo, [], endpoint: control, service: service,
                                           timeout: timeout, recordReply: recordReply)
            let finished = clock.now
            let halfRTT = max(0, durationSeconds(started.duration(to: finished))) / 2
            return (values, started.advanced(by: .seconds(halfRTT)), halfRTT)
        }()
        let (transportValues, positionInfo) = try await (transport, positionReply)
        let rawRelTime = positionInfo.values["RelTime"]
        return DLNAPlaybackSample(
            state: transportValues["CurrentTransportState"],
            trackURI: positionInfo.values["TrackURI"],
            position: dlnaSeconds(rawRelTime),
            duration: dlnaSeconds(positionInfo.values["TrackDuration"]),
            sampledAt: positionInfo.sampledAt,
            sampleUncertainty: positionInfo.halfRTT,
            positionQuantized: !(rawRelTime?.contains(".") ?? false)
        )
    }

    private func waitForPlayback(_ stream: URL, from requestedTime: Double,
                                 alternateStartTime: Double? = nil,
                                 relay: DLNARelay? = nil, window: Duration = .seconds(8),
                                 retryEarly: Bool = false,
                                 clock: any AppClock = ContinuousClock()) async throws -> DLNAPlaybackSample {
        let start = clock.now
        var deadline = start.advanced(by: window)
        var observations: [String] = []
        var firstReplies: [DLNAReplyTrace] = []
        var lastReplies: [DLNAReplyTrace] = []
        var lastSample: DLNAPlaybackSample?
        var firstPoll = true
        while clock.now < deadline {
            try await clock.sleep(for: .milliseconds(firstPoll ? 80 : 120))
            firstPoll = false
            let elapsed = start.duration(to: clock.now)
            let collector = OSAllocatedUnfairLock<[DLNAReplyTrace]>(initialState: [])
            let sample = try? await playbackSample(timeout: 1.5, recordReply: { trace in
                collector.withLock { $0.append(trace) }
            }, clock: clock)
            try Task.checkCancellation()
            let replies = collector.withLock { $0 }
            if let sample {
                let previous = lastSample
                lastSample = sample
                if retryEarly, sample.transportState == .playing || sample.transportState == .transitioning, sample.belongs(to: stream) {
                    // Denon can deliver audio before its position starts advancing, and can spend
                    // several seconds buffering a stream that replaces one already playing.
                    deadline = start.advanced(by: .seconds(10))
                }
                let checkElapsed = start.duration(to: clock.now)
                let confirmedPrimary = sample.confirmsStart(of: stream, at: requestedTime, elapsed: checkElapsed)
                let confirmedAlternate = alternateStartTime.map {
                    sample.confirmsStart(of: stream, at: $0, elapsed: checkElapsed)
                } ?? false
                if confirmedPrimary || confirmedAlternate {
                    if let relay {
                        playbackLog.notice("Stream \(relay.traceID, privacy: .public) confirmed PLAYING at \(sample.position ?? 0, privacy: .public)s.")
                    }
                    return sample.withPrior(previous, for: stream)
                }
            }
            if !replies.isEmpty {
                if firstReplies.isEmpty { firstReplies = replies }
                lastReplies = replies
            }
            let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            if let sample {
                let state = sample.state ?? "missing"
                let uri = sample.belongs(to: stream) ? "matches" : (sample.trackURI?.isEmpty == false ? "different" : "missing")
                let position = sample.position.map { String($0) } ?? "missing"
                observations.append("\(millis)ms \(state) uri=\(uri) position=\(position)")
            } else {
                observations.append("\(millis)ms status read failed")
            }
            if retryEarly, let sample {
                let grace = relay?.audioTransferStarted == true ? Duration.milliseconds(2200) : .seconds(1)
                if start.duration(to: clock.now) >= grace,
                   sample.hasEmptyTransport || sample.transportState == .noMedia ||
                   (sample.transportState == .stopped && !sample.belongs(to: stream)) { break }
            }
        }
        let trace = observations.joined(separator: " | ")
        playbackLog.error("Start confirmation timed out at requested position \(requestedTime, privacy: .public). \(trace, privacy: .public)")
        for (poll, replies) in [("first", firstReplies), ("last", lastReplies)] {
            for reply in replies {
                playbackLog.error("Startup SOAP \(poll, privacy: .public) poll: \(reply.summary(expected: stream), privacy: .public)")
            }
        }
        throw DLNAStartTimeout(receiver: name, sample: lastSample, stream: stream)
    }

    @discardableResult
    private func play(_ url: URL, mime: String, title: String, artist: String?, relay: DLNARelay,
                      preSeekTo: Double = 0) async throws -> Bool {
        let description = metadata(url, mime: mime, title: title, artist: artist)
        playbackLog.notice("Stream \(relay.traceID, privacy: .public) sending SetAVTransportURI.")
        _ = try await call(.setAVTransportURI, [("CurrentURI", url.absoluteString), ("CurrentURIMetaData", description)], timeout: 2.5)
        try Task.checkCancellation()
        var preSeekAccepted = false
        if preSeekTo >= 1 && relay.startOffset == 0 {
            do {
                _ = try await call(.seek, [("Unit", "REL_TIME"), ("Target", dlnaClock(preSeekTo))], timeout: 2.0)
                preSeekAccepted = true
                playbackLog.notice("Stream \(relay.traceID, privacy: .public) accepted pre-Play Seek to \(dlnaClock(preSeekTo), privacy: .public).")
            } catch {
                try Task.checkCancellation()
            }
        }
        playbackLog.notice("Stream \(relay.traceID, privacy: .public) URI acknowledged; sending Play.")
        _ = try await call(.play, [("Speed", "1")], timeout: 2.5)
        playbackLog.notice("Stream \(relay.traceID, privacy: .public) Play acknowledged.")
        return preSeekAccepted
    }

    var supportsDenonWake: Bool {
        name.localizedCaseInsensitiveContains("Denon")
    }

    func wakeDenonIfInStandby(telnetPort: UInt16 = 23, clock: any AppClock = ContinuousClock()) async -> ContinuousClock.Instant? {
        guard supportsDenonWake, !Task.isCancelled else { return nil }
        guard let wake = await DenonMainZone.wakeIfInStandby(at: address, port: telnetPort, clock: clock) else { return nil }
        playbackLog.notice("Denon standby wake requested.")
        return wake
    }

    @MainActor func startAfterDenonWake(
        _ stream: URL, mime: String, title: String, artist: String?, relay: DLNARelay,
        wokeAt: ContinuousClock.Instant, telnetPort: UInt16 = 23,
        earliestProbeDelay: Duration = .milliseconds(1500),
        readinessCeilingDelay: Duration = .seconds(9),
        minimumSubmitDelay: Duration = .seconds(3),
        settleAfterNetwork: Duration = .seconds(1),
        retryInterval: Duration = .milliseconds(2500),
        commandTimeout: TimeInterval = 2.5,
        clock: any AppClock = ContinuousClock(),
        didSubmit: () -> Void
    ) async throws -> DLNAPlaybackSample {
        let metadata = metadata(stream, mime: mime, title: title, artist: artist)
        func command(_ action: DLNAAction, _ fields: [(String, String)]) async throws -> Bool {
            try Task.checkCancellation()
            do {
                _ = try await call(action, fields, timeout: commandTimeout)
                return true
            } catch let error as URLError where [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                                                 .cannotFindHost, .notConnectedToInternet].contains(error.code) {
                playbackLog.notice("Denon \(action.rawValue, privacy: .public) not ready yet (\(error.code.rawValue)); will check transport.")
                return false
            } catch is DLNAError {
                playbackLog.notice("Denon \(action.rawValue, privacy: .public) rejected during wake; will retry once ready.")
                return false
            }
        }

        let fields = [("CurrentURI", stream.absoluteString), ("CurrentURIMetaData", metadata)]
        let earliestProbe = wokeAt.advanced(by: earliestProbeDelay)
        let readinessCeiling = wokeAt.advanced(by: readinessCeilingDelay)
        if clock.now < earliestProbe {
            try await clock.sleep(until: earliestProbe)
        }
        var readiness = DenonMainZone.NetworkReadiness.notReady
        while clock.now < readinessCeiling {
            try Task.checkCancellation()
            readiness = await DenonMainZone.ensureNetworkInput(at: address, port: telnetPort)
            if readiness != .notReady { break }
            try await clock.sleep(for: .milliseconds(400))
        }
        if readiness != .notReady {
            let minimum = wokeAt.advanced(by: minimumSubmitDelay)
            let settleUntil = readiness == .switched
                ? max(clock.now.advanced(by: settleAfterNetwork), minimum)
                : minimum
            if clock.now < settleUntil {
                try await clock.sleep(until: settleUntil)
            }
            let elapsed = durationSeconds(wokeAt.duration(to: clock.now))
            playbackLog.notice("Denon main zone and network input ready \(elapsed, format: .fixed(precision: 1), privacy: .public)s after wake.")
        }

        func submit(_ recovery: DLNAPlaybackSample.StartRecovery = .loadAndPlay, stopFirst: Bool = false) async throws -> Bool {
            if stopFirst {
                _ = try? await command(.stop, [])
            }
            if recovery == .loadAndPlay {
                guard try await command(.setAVTransportURI, fields) else { return false }
            }
            return try await command(.play, [("Speed", "1")])
        }

        let firstSubmitted = clock.now
        didSubmit()
        playbackLog.notice("Denon cold start submitting the selected stream.")
        var lastSubmitSucceeded = try await submit(.loadAndPlay)
        var lastSubmit = clock.now
        var retries = 0
        var triedPlayOnly = false
        let retryCutoff = max(firstSubmitted.advanced(by: .seconds(18)), wokeAt.advanced(by: .seconds(26)))
        let deadline = max(firstSubmitted.advanced(by: .seconds(26)), wokeAt.advanced(by: .seconds(36)))
        var lastSample: DLNAPlaybackSample?
        while clock.now < deadline {
            try Task.checkCancellation()
            let sample = try? await playbackSample(timeout: 0.8, recordReply: nil, clock: clock)
            try Task.checkCancellation()
            if let sample {
                let previous = lastSample
                lastSample = sample
                if sample.belongs(to: stream), sample.transportState == .playing || sample.transportState == .transitioning {
                    lastSubmitSucceeded = true
                }
                let coldElapsed = firstSubmitted.duration(to: clock.now)
                let confirmedZero = sample.confirmsStart(of: stream, at: 0, elapsed: coldElapsed)
                let confirmedOffset = relay.startOffset > 0
                    && sample.confirmsStart(of: stream, at: relay.startOffset, elapsed: coldElapsed)
                if confirmedZero || confirmedOffset {
                    let total = durationSeconds(wokeAt.duration(to: clock.now))
                    playbackLog.notice("Denon cold start confirmed with advancing position in \(total, format: .fixed(precision: 1), privacy: .public)s.")
                    return sample.withPrior(previous, for: stream)
                }
            }
            let now = clock.now
            let droppedTransfer = relay.hasDroppedAudioTransfer
            let stuckThreshold = max(retryInterval + .seconds(2), .seconds(9))
            let waitBeforeRetry = droppedTransfer
                ? retryInterval
                : (lastSubmitSucceeded && relay.audioTransferStarted ? retryInterval + .seconds(2) : retryInterval)
            if retries < 6, now < retryCutoff, now >= lastSubmit.advanced(by: waitBeforeRetry) {
                var recovery: DLNAPlaybackSample.StartRecovery?
                var reason = ""
                if droppedTransfer {
                    // The woken Denon fetched audio and dropped the HTTP connection without starting playback
                    // (even if UPnP still reports TRANSITIONING or PLAYING at 0:00). Reset and reload.
                    recovery = .loadAndPlay
                    reason = "dropped audio transfer (state=\(sample?.state ?? "nil"))"
                } else if let sample {
                    recovery = sample.startRecovery(for: stream)
                    if recovery == .play, relay.audioTransferStarted || triedPlayOnly {
                        recovery = .loadAndPlay
                    }
                    if recovery != nil {
                        reason = "state=\(sample.state ?? "nil")"
                    } else if now >= lastSubmit.advanced(by: stuckThreshold) {
                        // Still stuck in TRANSITIONING or frozen at 0:00 long after Play; reset and reload.
                        recovery = .loadAndPlay
                        reason = "stuck state=\(sample.state ?? "nil") pos=\(sample.position.map { String(format: "%.1f", $0) } ?? "nil")"
                    }
                } else if !lastSubmitSucceeded || now >= lastSubmit.advanced(by: stuckThreshold) {
                    recovery = .loadAndPlay
                    reason = lastSubmitSucceeded ? "no transport reply" : "submit failed"
                }
                if let recovery {
                    retries += 1
                    let needsStop = recovery == .loadAndPlay && (droppedTransfer || relay.audioTransferStarted)
                    playbackLog.notice("Denon cold start retry \(retries, privacy: .public) (\(recovery == .play ? "Play" : "SetAVTransportURI + Play", privacy: .public), \(reason, privacy: .public)).")
                    if recovery == .play { triedPlayOnly = true }
                    lastSubmitSucceeded = try await submit(recovery, stopFirst: needsStop)
                    lastSubmit = clock.now
                }
            }
            try await clock.sleep(for: .milliseconds(200))
        }
        let summary = lastSample.map {
            "state=\($0.state ?? "nil") pos=\($0.position.map { String(format: "%.1f", $0) } ?? "nil") match=\($0.belongs(to: stream))"
        } ?? "no transport reply"
        playbackLog.error("Denon cold start timed out (\(summary, privacy: .public), audioStarted=\(relay.audioTransferStarted, privacy: .public), dropped=\(relay.hasDroppedAudioTransfer, privacy: .public), retries=\(retries, privacy: .public)).")
        throw DLNAStartTimeout(receiver: name, sample: lastSample, stream: stream)
    }

    func startPlayback(_ url: URL, mime: String, title: String, artist: String?, resumeAt: Double,
                       relay: DLNARelay, clock: any AppClock = ContinuousClock()) async throws
        -> (sample: DLNAPlaybackSample, resumed: Bool, relay: DLNARelay, stream: URL, streamOffset: Double) {
        var activeRelay = relay
        var stream = url
        var succeeded = false
        defer {
            if activeRelay !== relay && !succeeded { activeRelay.stop() }
        }

        let preSeekTarget = activeRelay.startOffset > 0 ? 0 : resumeAt
        let startWatch = clock.now
        var preSeekAccepted = try await play(stream, mime: mime, title: title, artist: artist,
                                             relay: activeRelay, preSeekTo: preSeekTarget)
        let alternateStart: Double? = activeRelay.startOffset > 0
            ? activeRelay.startOffset
            : (preSeekAccepted ? resumeAt : nil)
        let started: DLNAPlaybackSample
        do {
            started = try await waitForPlayback(stream, from: 0, alternateStartTime: alternateStart,
                                                relay: activeRelay, window: .seconds(4), retryEarly: true, clock: clock)
        } catch let failure as DLNAStartTimeout {
            guard activeRelay.startOffset > 0 || (failure.sample?.allowsStartRetry(for: stream) == true) else { throw failure }
            try Task.checkCancellation()
            if activeRelay.startOffset > 0 {
                playbackLog.notice("Sliced FLAC start timed out; retrying with full unsliced audio and Seek.")
                activeRelay = try await relay.freshListener(resumeAt: 0)
            } else {
                playbackLog.notice("Retrying receiver startup with a fresh URL for the prepared audio.")
                activeRelay = try relay.freshListener()
            }
            stream = try await activeRelay.start()
            let retryPreSeek = activeRelay.startOffset > 0 ? 0 : resumeAt
            preSeekAccepted = try await play(stream, mime: mime, title: title, artist: artist,
                                             relay: activeRelay, preSeekTo: retryPreSeek)
            let retryAlt: Double? = activeRelay.startOffset > 0
                ? activeRelay.startOffset
                : (preSeekAccepted ? resumeAt : nil)
            started = try await waitForPlayback(stream, from: 0, alternateStartTime: retryAlt,
                                                relay: activeRelay, window: .seconds(6), clock: clock)
        }
        if activeRelay.startOffset > 0 {
            let effectiveOffset = (started.position ?? 0) < max(1, activeRelay.startOffset - 2)
                ? activeRelay.startOffset : 0
            playbackLog.notice("Stream \(activeRelay.traceID, privacy: .public) started at FLAC offset \(activeRelay.startOffset, format: .fixed(precision: 2), privacy: .public)s (effectiveOffset=\(effectiveOffset, format: .fixed(precision: 2), privacy: .public)s, no post-Play Seek).")
            succeeded = true
            return (started, true, activeRelay, stream, effectiveOffset)
        }
        if preSeekAccepted, resumeAt >= 1,
           started.confirmsStart(of: stream, at: resumeAt, elapsed: startWatch.duration(to: clock.now)) {
            succeeded = true
            return (started, true, activeRelay, stream, 0)
        }
        let (sample, resumed) = try await resumePlayback(stream, from: started, at: resumeAt, clock: clock)
        succeeded = true
        return (sample, resumed, activeRelay, stream, 0)
    }

    func resumePlayback(_ stream: URL, from started: DLNAPlaybackSample, at time: Double,
                        clock: any AppClock = ContinuousClock())
        async throws -> (DLNAPlaybackSample, Bool) {
        guard time >= 1 else { return (started, true) }
        try Task.checkCancellation()
        do {
            _ = try await call(.seek, [("Unit", "REL_TIME"), ("Target", dlnaClock(time))])
            return (try await waitForPlayback(stream, from: time, clock: clock), true)
        } catch {
            try Task.checkCancellation()
            let sample = try await playbackSample(clock: clock)
            guard sample.belongs(to: stream), sample.transportState == .playing, let position = sample.position else {
                throw DLNAStartTimeout(receiver: name, sample: sample, stream: stream)
            }
            return (sample, abs(position - time) <= 2)
        }
    }

    func setNext(_ url: URL, mime: String, title: String, artist: String?) async throws {
        let description = metadata(url, mime: mime, title: title, artist: artist)
        _ = try await call(.setNextAVTransportURI, [("NextURI", url.absoluteString), ("NextURIMetaData", description)])
    }

    func clearNext() async throws {
        _ = try await call(.setNextAVTransportURI, [("NextURI", ""), ("NextURIMetaData", "")])
    }

    private func metadata(_ url: URL, mime: String, title: String, artist: String?) -> String {
        """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <item id="teacup" parentID="0" restricted="1"><dc:title>\(xml(title))</dc:title><upnp:artist>\(xml(artist ?? ""))</upnp:artist><upnp:class>object.item.audioItem.musicTrack</upnp:class><res protocolInfo="http-get:*:\(xml(mime)):*">\(xml(url.absoluteString))</res></item></DIDL-Lite>
        """
    }
}

private class UPnPValues: NSObject, XMLParserDelegate {
    var values: [String: String] = [:]
    private var text: [String] = []

    func parse(_ data: Data) -> Bool {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        return parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text.append("")
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !text.isEmpty else { return }
        text[text.count - 1] += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.popLast()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !value.isEmpty { values[elementName] = value }
    }
}

private final class UPnPDescription: UPnPValues {
    var name = ""
    var udn: UUID?
    var services: [(type: String, path: String, schema: String?)] = []

    override func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                         qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "service" {
            values["serviceType"] = nil
            values["controlURL"] = nil
            values["SCPDURL"] = nil
        }
        super.parser(parser, didStartElement: elementName, namespaceURI: namespaceURI, qualifiedName: qName, attributes: attributeDict)
    }

    override func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        super.parser(parser, didEndElement: elementName, namespaceURI: namespaceURI, qualifiedName: qName)
        if elementName == "friendlyName" && name.isEmpty { name = values[elementName] ?? "" }
        if elementName == "UDN", udn == nil, let value = values[elementName], value.lowercased().hasPrefix("uuid:") {
            udn = UUID(uuidString: String(value.dropFirst(5)))
        }
        if elementName == "service", let type = values["serviceType"], let path = values["controlURL"] {
            services.append((type, path, values["SCPDURL"]))
        }
    }
}

struct DLNAVolumeRange: Sendable {
    let minimum: Int
    let maximum: Int
    let step: Int

    func fraction(for value: Int) -> Double {
        Double(min(maximum, max(minimum, value)) - minimum) / Double(maximum - minimum)
    }

    func value(at fraction: Double) -> Int {
        let offset = min(1, max(0, fraction)) * Double(maximum - minimum)
        return min(maximum, minimum + Int((offset / Double(step)).rounded()) * step)
    }
}

private final class UPnPVolumeSchema: UPnPValues {
    var range: DLNAVolumeRange?

    override func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                         qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "stateVariable" {
            for key in ["name", "minimum", "maximum", "step"] { values[key] = nil }
        }
        super.parser(parser, didStartElement: elementName, namespaceURI: namespaceURI, qualifiedName: qName, attributes: attributeDict)
    }

    override func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        super.parser(parser, didEndElement: elementName, namespaceURI: namespaceURI, qualifiedName: qName)
        guard elementName == "stateVariable", values["name"] == "Volume",
              let low = values["minimum"].flatMap(UInt16.init),
              let high = values["maximum"].flatMap(UInt16.init), high > low else { return }
        let step = Int(values["step"].flatMap(UInt16.init) ?? 1)
        range = DLNAVolumeRange(minimum: Int(low), maximum: Int(high), step: max(1, min(step, Int(high - low))))
    }
}

private func xml(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}

func dlnaSeconds(_ time: String?) -> Double? {
    guard let time else { return nil }
    let parts = time.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 3, let hours = Int(parts[0]), (0...24_000).contains(hours),
          let minutes = Int(parts[1]), (0..<60).contains(minutes),
          let seconds = Double(parts[2]), (0..<60).contains(seconds) else { return nil }
    return Double(hours * 3600 + minutes * 60) + seconds
}

func dlnaClock(_ seconds: Double) -> String {
    let time = Int(max(0, min(seconds, 86_400_000)))
    return String(format: "%02d:%02d:%02d", time / 3600, (time / 60) % 60, time % 60)
}

enum DenonMainZone {
    enum NetworkReadiness: Equatable, Sendable {
        case notReady, switched, alreadyNetwork
    }

    private final class Session {
        private let fd: Int32
        private var line: [UInt8] = []
        private var pending: [UInt8] = []

        init?(peer: String, port: UInt16, timeout: Duration) {
            var endpoint = ipv4(peer, port: port)
            guard isLocalAddress(endpoint.sin_addr) else { return nil }
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { return nil }
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); return nil }
            var suppressSIGPIPE: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &suppressSIGPIPE,
                             socklen_t(MemoryLayout<Int32>.size)) == 0 else { close(fd); return nil }
            let deadline = ContinuousClock.now.advanced(by: timeout)
            let connected = withUnsafePointer(to: &endpoint) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if connected != 0 {
                guard errno == EINPROGRESS, Self.ready(fd, events: Int16(POLLOUT), before: deadline) else {
                    close(fd)
                    return nil
                }
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                    close(fd)
                    return nil
                }
            }
            self.fd = fd
        }

        deinit { close(fd) }

        func exchange(_ raw: String, timeout: Duration, matching: (String) -> Bool) -> String? {
            let payload = Array((raw + "\r").utf8)
            guard payload.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == payload.count else { return nil }
            if let reply = consumePending(matching: matching) { return reply }
            let deadline = ContinuousClock.now.advanced(by: timeout)
            var buffer = [UInt8](repeating: 0, count: 256)
            while Self.ready(fd, events: Int16(POLLIN), before: deadline) {
                let count = recv(fd, &buffer, buffer.count, 0)
                guard count > 0 else { return nil }
                pending.append(contentsOf: buffer.prefix(count))
                if let reply = consumePending(matching: matching) { return reply }
            }
            return nil
        }

        private func consumePending(matching: (String) -> Bool) -> String? {
            var index = 0
            while index < pending.count {
                let byte = pending[index]
                index += 1
                if byte == 13 {
                    let reply = String(decoding: line, as: UTF8.self)
                    line.removeAll(keepingCapacity: true)
                    if matching(reply) {
                        pending.removeFirst(index)
                        return reply
                    }
                } else if byte != 10 {
                    guard line.count < 256 else {
                        pending.removeAll(keepingCapacity: true)
                        line.removeAll(keepingCapacity: true)
                        return nil
                    }
                    line.append(byte)
                }
            }
            pending.removeAll(keepingCapacity: true)
            return nil
        }

        private static func ready(_ fd: Int32, events: Int16, before deadline: ContinuousClock.Instant) -> Bool {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            let millis = remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            return poll(&descriptor, 1, Int32(max(1, millis))) > 0 && descriptor.revents & events != 0
        }
    }

    static func isInStandby(at peer: String, port: UInt16 = 23) async -> Bool {
        await Task.detached {
            guard let session = Session(peer: peer, port: port, timeout: .milliseconds(900)) else { return false }
            return session.exchange("ZM?", timeout: .milliseconds(900), matching: { $0 == "ZMON" || $0 == "ZMOFF" }) == "ZMOFF"
        }.value
    }

    static func wakeIfInStandby(at peer: String, port: UInt16 = 23, clock: any AppClock = ContinuousClock()) async -> ContinuousClock.Instant? {
        await Task.detached {
            guard let session = Session(peer: peer, port: port, timeout: .milliseconds(900)),
                  session.exchange("ZM?", timeout: .milliseconds(900), matching: { $0 == "ZMON" || $0 == "ZMOFF" }) == "ZMOFF"
            else { return nil }
            let wake = clock.now
            _ = session.exchange("ZMON", timeout: .milliseconds(600), matching: { $0 == "ZMON" })
            // Ask for the network input right away; if ignored during power-on, ensureNetworkInput retries it.
            _ = session.exchange("SINET", timeout: .milliseconds(250), matching: { $0 == "SINET" })
            return wake
        }.value
    }

    static func ensureNetworkInput(at peer: String, port: UInt16 = 23) async -> NetworkReadiness {
        await Task.detached {
            guard let session = Session(peer: peer, port: port, timeout: .milliseconds(500)),
                  session.exchange("ZM?", timeout: .milliseconds(500), matching: { $0 == "ZMON" || $0 == "ZMOFF" }) == "ZMON"
            else { return .notReady }
            guard let source = session.exchange("SI?", timeout: .milliseconds(500), matching: { $0.hasPrefix("SI") })
            else { return .notReady }
            if source == "SINET" { return .alreadyNetwork }
            return session.exchange("SINET", timeout: .milliseconds(600), matching: { $0 == "SINET" }) == "SINET"
                ? .switched : .notReady
        }.value
    }
}

private func ipv4(_ host: String, port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    _ = inet_pton(AF_INET, host, &address.sin_addr)
    return address
}

private func dotted(_ ip: in_addr) -> String? {
    var address = ip
    var output = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard inet_ntop(AF_INET, &address, &output, socklen_t(output.count)) != nil else { return nil }
    return String(decoding: output.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func isLocalAddress(_ ip: in_addr) -> Bool {
    let value = UInt32(bigEndian: ip.s_addr)
    let a = value >> 24
    let b = (value >> 16) & 255
    return a == 10 || a == 127 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b))
        || (a == 169 && b == 254) || (a == 100 && (64...127).contains(b))
}

private func sourceAddress(for peer: String) -> String? {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var target = ipv4(peer, port: 1900)
    let status = withUnsafePointer(to: &target) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard status == 0 else { return nil }
    var local = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafeMutablePointer(to: &local) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    return result == 0 ? dotted(local.sin_addr) : nil
}

struct DLNAResource: Sendable {
    let source: URL
    let mime: String
    let suffix: String

    init(source: URL, contentType: String?, suffix: String?) {
        self.source = source
        let extensionName = (suffix ?? source.pathExtension).lowercased()
        let formats = [
            "aac": "audio/aac", "aif": "audio/aiff", "aiff": "audio/aiff",
            "flac": "audio/flac", "m4a": "audio/mp4", "mp3": "audio/mpeg",
            "oga": "audio/ogg", "ogg": "audio/ogg", "opus": "audio/ogg",
            "wav": "audio/wav", "wma": "audio/x-ms-wma"
        ]
        self.suffix = formats[extensionName] == nil ? "audio" : extensionName
        mime = formats[extensionName] ?? contentType.flatMap { $0.hasPrefix("audio/") ? $0 : nil } ?? "application/octet-stream"
    }
}

final class AudioDownload: Sendable {
    private struct State: Sendable {
        var task: URLSessionDownloadTask?
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var isCancelled: Bool { state.withLock { $0.cancelled } }

    func start(_ task: URLSessionDownloadTask) {
        state.withLock { state in
            if state.cancelled { task.cancel() }
            else {
                state.task = task
                task.resume()
            }
        }
    }

    func cancel() {
        state.withLock { state in
            state.cancelled = true
            state.task?.cancel()
        }
    }
}

private final class DLNAAudioFile: Sendable {
    private static let blockSize: UInt64 = 512 * 1024
    let length: UInt64
    private let fd: Int32
    private let bufferedLength: UInt64
    private let waveformLock = OSAllocatedUnfairLock(initialState: ())
    private let ranges: RemoteAudioRanges?

    private init(_ url: URL, totalLength: UInt64? = nil, ranges: RemoteAudioRanges? = nil) throws {
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY)
        }
        guard descriptor >= 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        let end = lseek(descriptor, 0, SEEK_END)
        guard end > 0 else {
            close(descriptor)
            throw DLNAError(message: "The audio file is empty.")
        }
        self.fd = descriptor
        self.ranges = ranges
        self.bufferedLength = UInt64(end)
        self.length = totalLength ?? UInt64(end)
    }

    deinit { close(fd) }

    static func prepare(_ source: URL, using session: URLSession, fullyBuffered: Bool) async throws -> DLNAAudioFile {
        if source.isFileURL { return try DLNAAudioFile(source) }
        do {
            return try await open(source, using: session, probeRange: !fullyBuffered)
        } catch is InvalidInitialRange where !fullyBuffered {
            return try await open(source, using: session, probeRange: false)
        }
    }

    private struct InvalidInitialRange: Error {}

    private static func safeMimeType(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty, raw.count <= 64,
              raw.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return raw
    }

    private static func readErrorBody(from url: URL?, maxBytes: Int = 65_536) -> (data: Data?, byteCount: Int64?) {
        guard let url else { return (nil, nil) }
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return (nil, nil) }
        let byteCount = Int64(size)
        guard size > 0, size <= maxBytes, let data = try? Data(contentsOf: url) else {
            return (nil, byteCount)
        }
        return (data, byteCount)
    }

    private static func subsonicErrorCode(in data: Data?) -> Int? {
        guard let data,
              let reply = try? JSONDecoder().decode(Envelope.self, from: data).response,
              reply.status != "ok" else { return nil }
        return reply.error?.code ?? 0
    }

    private static func rejectedResponseError(response: HTTPURLResponse, bodyURL: URL?, probeRange: Bool) -> DLNAError {
        let status = response.statusCode
        let mime = safeMimeType(response.mimeType)
        let (body, byteCount) = readErrorBody(from: bodyURL)
        let subsonicCode = subsonicErrorCode(in: body)
        let sizeLabel = byteCount.map { "\($0)B" } ?? "?B"
        if let subsonicCode {
            playbackLog.error("Audio stream rejected: HTTP \(status, privacy: .public), MIME \(mime ?? "[none]", privacy: .public), \(sizeLabel, privacy: .public), Subsonic code \(subsonicCode, privacy: .public) (probeRange=\(probeRange, privacy: .public)).")
            switch subsonicCode {
            case 70:
                return DLNAError(message: "The music server couldn’t find this track (code 70).")
            case 40...44:
                return DLNAError(message: "The music server rejected your credentials (code \(subsonicCode)).")
            case 50:
                return DLNAError(message: "Your account isn’t allowed to stream this track (code 50).")
            default:
                return DLNAError(message: "The music server couldn’t stream this track (code \(subsonicCode)).")
            }
        }
        playbackLog.error("Audio stream rejected: HTTP \(status, privacy: .public), MIME \(mime ?? "[none]", privacy: .public), \(sizeLabel, privacy: .public) (probeRange=\(probeRange, privacy: .public)).")
        if status == 404 {
            return DLNAError(message: "The music server couldn’t find this track (HTTP 404).")
        }
        if status != 200 {
            return DLNAError(message: "The music server did not return a playable audio file (HTTP \(status)).")
        }
        if let mime {
            return DLNAError(message: "The music server did not return a playable audio file (\(mime)).")
        }
        return DLNAError(message: "The music server did not return a playable audio file.")
    }

    private static func open(_ source: URL, using session: URLSession, probeRange: Bool) async throws -> DLNAAudioFile {
        var request = URLRequest(url: source, timeoutInterval: 30)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if probeRange { request.setValue("bytes=0-\(blockSize - 1)", forHTTPHeaderField: "Range") }
        let download = AudioDownload()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request) { temporaryURL, response, error in
                    do {
                        if let error = error as? URLError {
                            if error.code == .cancelled { throw CancellationError() }
                            throw ServerTransportError(code: error.code)
                        }
                        if error != nil { throw DLNAError(message: "Couldn’t download the track.") }
                        guard let response = response as? HTTPURLResponse else {
                            if probeRange { throw InvalidInitialRange() }
                            playbackLog.error("Audio stream rejected: non-HTTP response (probeRange=false).")
                            throw DLNAError(message: "The music server did not return a playable audio file.")
                        }
                        if probeRange && [400, 405, 416, 501].contains(response.statusCode) { throw InvalidInitialRange() }
                        guard let temporaryURL, let type = response.mimeType,
                              type.hasPrefix("audio/") || type == "application/octet-stream" else {
                            throw rejectedResponseError(response: response, bodyURL: temporaryURL, probeRange: probeRange)
                        }
                        if response.statusCode == 206, probeRange {
                            guard let span = RemoteAudioRanges.span(response), span.start == 0,
                                  span.end == min(blockSize, span.length) - 1,
                                  response.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true else {
                                throw InvalidInitialRange()
                            }
                            let first = try Data(contentsOf: temporaryURL)
                            guard UInt64(first.count) == span.end + 1 else { throw InvalidInitialRange() }
                            let etag = response.value(forHTTPHeaderField: "ETag")
                            let validator = etag.flatMap { $0.hasPrefix("\"") ? $0 : nil }
                                ?? response.value(forHTTPHeaderField: "Last-Modified")
                            let ranges = RemoteAudioRanges(url: source, session: session, length: span.length,
                                                           blockSize: blockSize, first: first, validator: validator)
                            continuation.resume(returning: try DLNAAudioFile(temporaryURL, totalLength: span.length, ranges: ranges))
                        } else {
                            guard response.statusCode == 200 else {
                                throw rejectedResponseError(response: response, bodyURL: temporaryURL, probeRange: probeRange)
                            }
                            let file = try DLNAAudioFile(temporaryURL)
                            if response.expectedContentLength > 0 && UInt64(response.expectedContentLength) != file.length {
                                playbackLog.error("Audio stream incomplete: expected \(response.expectedContentLength, privacy: .public)B, got \(file.length, privacy: .public)B.")
                                throw DLNAError(message: "The music server returned an incomplete audio file.")
                            }
                            continuation.resume(returning: file)
                        }
                    } catch { continuation.resume(throwing: error) }
                }
                download.start(task)
            }
        } onCancel: { download.cancel() }
    }

    func waveform(publishPreview: @escaping @Sendable (AudioLevelTrace) async -> Void) async
        -> (trace: AudioLevelTrace?, complete: Bool) {
        let complete = bufferedLength == length
        guard length <= AudioLevelTrace.maximumBytes else { return (nil, false) }
        if complete, let opening = await sampleBuffered(partial: false, limit: 90) {
            await publishPreview(opening)
        }
        guard !Task.isCancelled else { return (nil, complete) }
        return (await sampleBuffered(partial: !complete), complete)
    }

    private func sampleBuffered(partial: Bool, limit: Int? = nil) async -> AudioLevelTrace? {
        let task = Task.detached(priority: .utility) { [self] in
            waveformLock.withLock { _ in
                guard !Task.isCancelled else { return nil as AudioLevelTrace? }
                // URLSession removes the path. The relay’s descriptor remains open and its reads use pread.
                guard lseek(fd, 0, SEEK_SET) == 0 else { return nil }
                let url = URL(fileURLWithPath: "/dev/fd/\(fd)")
                return AudioLevelTrace.read(url, preview: partial, sampleLimit: limit, cancelled: { Task.isCancelled })
            }
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func read(at offset: UInt64, count: Int) async throws -> Data {
        if let ranges { return try await ranges.read(at: offset, count: count) }
        var data = Data(count: count)
        let received = data.withUnsafeMutableBytes { buffer in
            while true {
                let received = pread(fd, buffer.baseAddress, count, off_t(offset))
                if received != -1 || errno != EINTR { return received }
            }
        }
        guard received > 0 else { throw DLNAError(message: "Couldn’t read the prepared audio file.") }
        if received < count { data.count = received }
        return data
    }
}

actor RemoteAudioRanges {
    private struct PendingFetch {
        let id: UInt64
        let task: Task<Data, Error>
    }

    private let url: URL
    private let session: URLSession
    private let length: UInt64
    private let blockSize: UInt64
    private let validator: String?
    private var blocks: [UInt64: Data]
    private var pending: [UInt64: PendingFetch] = [:]
    private var nextFetchID: UInt64 = 0

    init(url: URL, session: URLSession, length: UInt64, blockSize: UInt64, first: Data, validator: String?) {
        precondition(blockSize > 0 && length > 0 && UInt64(first.count) == min(blockSize, length),
                     "RemoteAudioRanges requires non-empty audio and a complete opening block.")
        self.url = url
        self.session = session
        self.length = length
        self.blockSize = blockSize
        self.validator = validator
        blocks = [0: first]
    }

    var cachedBlockOffsets: Set<UInt64> { Set(blocks.keys) }

    private nonisolated static func decimal(_ text: Substring) -> UInt64? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return UInt64(text)
    }

    nonisolated static func span(_ response: HTTPURLResponse) -> (start: UInt64, end: UInt64, length: UInt64)? {
        guard let text = response.value(forHTTPHeaderField: "Content-Range"), text.hasPrefix("bytes ") else { return nil }
        let slashParts = text.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard slashParts.count == 2 else { return nil }
        let dashParts = slashParts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard dashParts.count == 2,
              let start = decimal(dashParts[0]),
              let end = decimal(dashParts[1]),
              let length = decimal(slashParts[1]),
              start <= end, end < length, length <= UInt64(Int64.max) else { return nil }
        return (start, end, length)
    }

    private func startFetch(for start: UInt64) -> PendingFetch {
        if let existing = pending[start] { return existing }
        let end = min(start + blockSize, length) - 1
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        if let validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
        let rangeRequest = request
        let task = Task { [session, length] in
            let (bytes, response) = try await session.data(for: rangeRequest)
            guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                  let span = Self.span(http), span.start == start, span.end == end, span.length == length,
                  UInt64(bytes.count) == end - start + 1 else {
                throw DLNAError(message: "The music server sent an incomplete audio range.")
            }
            return bytes
        }
        nextFetchID &+= 1
        let fetch = PendingFetch(id: nextFetchID, task: task)
        pending[start] = fetch
        return fetch
    }

    private func prefetchIfNeeded(after start: UInt64) {
        let next = start + blockSize
        guard next < length, blocks[next] == nil, pending[next] == nil else { return }
        let fetch = startFetch(for: next)
        Task { [weak self] in
            if let data = try? await fetch.task.value {
                await self?.storeBlock(data, at: next)
            }
            await self?.clearPending(at: next, id: fetch.id)
        }
    }

    private func storeBlock(_ block: Data, at start: UInt64) {
        if blocks[start] == nil, blocks.count >= 6,
           let oldest = blocks.keys.filter({ $0 != 0 && $0 != start }).min() {
            blocks[oldest] = nil
        }
        blocks[start] = block
    }

    private func clearPending(at start: UInt64, id: UInt64) {
        if pending[start]?.id == id { pending[start] = nil }
    }

    func read(at offset: UInt64, count: Int) async throws -> Data {
        guard count > 0, offset < length else {
            throw DLNAError(message: "Requested audio range is out of bounds.")
        }
        let start = offset / blockSize * blockSize
        let block: Data
        if let cached = blocks[start] {
            block = cached
        } else {
            let fetch = startFetch(for: start)
            defer { clearPending(at: start, id: fetch.id) }
            block = try await fetch.task.value
            storeBlock(block, at: start)
        }
        prefetchIfNeeded(after: start)
        let index = Int(offset - start)
        return block[index..<min(index + count, block.count)]
    }
}

final class DLNARelay: Sendable {
    private struct State: Sendable {
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var connectionTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var stopped = false
        var requestedAudio = false
        var awaitingHandoff = false
        var paused = false
        // Counts the holds (handoff waits and pauses) begun so far, so a write can tell one interrupted it.
        var holds = 0
        var audioConnections = 0
        var droppedWhilePaused = false
        var startupTransferDropped = false
        // The watchdog timers stop while the Mac sleeps, so receiver progress is timed on the same clock.
        var lastReceiverProgress: SuspendingClock.Instant?
        var loggedPrefetchWait = false
        var loggedPauseWait = false
        var sentAudio = false
    }

    private static let http = URLSession(
        configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil
    )
    private static let prefetchHTTP = URLSession(
        configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil
    )
    private let listener: NWListener
    private let peer: String
    private let local: String
    private let audio: DLNAAudioFile
    private let slice: FLACStreamSlice?
    var startOffset: Double { slice?.startSeconds ?? 0 }
    var sourceByteCount: UInt64 { audio.length }
    var byteCount: UInt64 {
        if let slice { return UInt64(slice.header.count) + (audio.length - slice.bodyOffset) }
        return audio.length
    }

    func waveform(publishPreview: @escaping @Sendable (AudioLevelTrace) async -> Void) async
        -> (trace: AudioLevelTrace?, complete: Bool) {
        await audio.waveform(publishPreview: publishPreview)
    }
    private let mime: String
    private let suffix: String
    let traceID = UUID().uuidString
    private let path: String
    private let work = DispatchQueue(label: "local.teacup.dlna-relay")
    private let headerTimeout: DispatchTimeInterval
    private static let writeTimeout = DispatchTimeInterval.seconds(10)
    // How long the receiver may leave a write waiting, with no sign of playback, before the connection is dropped.
    private let stallLimit: Duration
    private let state = OSAllocatedUnfairLock(initialState: State())
    var audioTransferStarted: Bool { state.withLock { $0.sentAudio } }
    /// True when the receiver fetched audio bytes and then dropped the HTTP connection without pausing or stopping cleanly.
    var hasDroppedAudioTransfer: Bool {
        state.withLock { $0.sentAudio && $0.startupTransferDropped && $0.audioConnections == 0 }
    }
    var isStopped: Bool { state.withLock { $0.stopped } }
    var activeConnectionCount: Int { state.withLock { $0.connections.count } }
    var trackedTaskCount: Int { state.withLock { $0.connectionTasks.count } }

    static func prepare(resource: DLNAResource, peer: String, fullyBuffered: Bool = false,
                        resumeAt: Double = 0,
                        stallLimit: Duration = .seconds(10),
                        headerTimeout: DispatchTimeInterval = .seconds(5),
                        clock: any AppClock = ContinuousClock()) async throws -> DLNARelay {
        let audio: DLNAAudioFile
        let session = fullyBuffered ? prefetchHTTP : http
        if fullyBuffered || resource.source.isFileURL {
            audio = try await DLNAAudioFile.prepare(resource.source, using: session, fullyBuffered: fullyBuffered)
        } else {
            audio = try await withThrowingTaskGroup(of: DLNAAudioFile.self) { tasks in
                tasks.addTask { try await DLNAAudioFile.prepare(resource.source, using: session, fullyBuffered: fullyBuffered) }
                tasks.addTask {
                    try await clock.sleep(for: .seconds(8))
                    throw DLNAError(message: "The music server took too long to open this track. Press Play to try again.")
                }
                defer { tasks.cancelAll() }
                guard let prepared = try await tasks.next() else { throw CancellationError() }
                return prepared
            }
        }
        let slice: FLACStreamSlice? = if !fullyBuffered, resumeAt >= 1, resource.suffix == "flac" {
            await FLACStreamSlice.prepare(from: audio, targetSeconds: resumeAt)
        } else {
            nil
        }
        return try DLNARelay(audio: audio, slice: slice, mime: resource.mime, suffix: resource.suffix, peer: peer,
                             stallLimit: stallLimit, headerTimeout: headerTimeout)
    }

    func setAwaitingHandoff(_ waiting: Bool) {
        state.withLock { state in
            state.awaitingHandoff = waiting
            if waiting { state.holds += 1 }
            state.lastReceiverProgress = waiting ? nil : .now
        }
    }

    /// A paused receiver stops reading. Keeping its connection lets Play continue from the same byte;
    /// a receiver that has to request the stream again starts the track over.
    func setPaused(_ value: Bool) {
        state.withLock { state in
            guard state.paused != value else { return }
            state.paused = value
            if value {
                state.holds += 1
                state.loggedPauseWait = false
            } else {
                state.lastReceiverProgress = .now
            }
        }
    }

    /// The receiver lost its audio connection during a pause and has not asked for the stream again.
    var needsRestartAfterPause: Bool {
        state.withLock { $0.droppedWhilePaused && $0.audioConnections == 0 }
    }

    func noteReceiverProgress() {
        state.withLock { $0.lastReceiverProgress = .now }
    }

    func freshListener(resumeAt: Double) async throws -> DLNARelay {
        let nextSlice = (resumeAt >= 1 && suffix == "flac")
            ? await FLACStreamSlice.prepare(from: audio, targetSeconds: resumeAt)
            : nil
        return try DLNARelay(audio: audio, slice: nextSlice, mime: mime, suffix: suffix, peer: peer,
                             stallLimit: stallLimit, headerTimeout: headerTimeout)
    }

    func freshListener() throws -> DLNARelay {
        try DLNARelay(audio: audio, slice: slice, mime: mime, suffix: suffix, peer: peer,
                      stallLimit: stallLimit, headerTimeout: headerTimeout)
    }

    private init(audio: DLNAAudioFile, slice: FLACStreamSlice? = nil, mime: String, suffix: String, peer: String,
                 stallLimit: Duration, headerTimeout: DispatchTimeInterval) throws {
        guard let local = sourceAddress(for: peer) else {
            throw DLNAError(message: "Couldn’t find a network route to the DLNA device.")
        }
        self.audio = audio
        self.slice = slice
        self.mime = mime
        self.suffix = suffix
        self.peer = peer
        self.local = local
        self.stallLimit = stallLimit
        self.headerTimeout = headerTimeout
        path = "/" + UUID().uuidString + "." + suffix
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(local), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        if state.withLock({ $0.stopped }) { throw CancellationError() }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.accept(connection)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)
            let resumeOnce: @Sendable (Result<URL, Error>) -> Void = { result in
                let shouldResume = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume { continuation.resume(with: result) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    if let port = self.listener.port,
                       let url = URL(string: "http://\(self.local):\(port.rawValue)\(self.path)") {
                        resumeOnce(.success(url))
                    } else {
                        resumeOnce(.failure(DLNAError(message: "Couldn’t open the DLNA audio relay.")))
                    }
                case .failed(let error), .waiting(let error):
                    self.listener.stateUpdateHandler = nil
                    resumeOnce(.failure(error))
                case .cancelled:
                    self.listener.stateUpdateHandler = nil
                    resumeOnce(.failure(CancellationError()))
                default: break
                }
            }
            let alreadyStopped = state.withLock { state -> Bool in
                if state.stopped { return true }
                listener.start(queue: work)
                return false
            }
            if alreadyStopped {
                listener.stateUpdateHandler = nil
                resumeOnce(.failure(CancellationError()))
            }
        }
    }

    func stop() {
        let (active, tasks) = state.withLock { state in
            state.stopped = true
            let active = Array(state.connections.values)
            let tasks = Array(state.connectionTasks.values)
            state.connections = [:]
            state.connectionTasks = [:]
            return (active, tasks)
        }
        listener.cancel()
        tasks.forEach { $0.cancel() }
        active.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        guard case .hostPort(let host, _) = connection.endpoint,
              String(describing: host) == peer else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        let accepted = state.withLock { state in
            guard !state.stopped, state.connections.count < 12 else { return false }
            state.connections[id] = connection
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.start(queue: work)
        let task = Task {
            defer {
                connection.cancel()
                state.withLock { state in
                    state.connections[id] = nil
                    state.connectionTasks[id] = nil
                }
            }
            do {
                try await respond(to: connection)
                try await finish(connection)
            } catch {
                // Receivers may close a request early when seeking or starting another request.
            }
        }
        state.withLock { state in
            if state.stopped || state.connections[id] == nil {
                task.cancel()
            } else {
                state.connectionTasks[id] = task
            }
        }
    }

    private func respond(to connection: NWConnection) async throws {
        guard let text = try await requestHeader(from: connection) else { return }
        let lines = text.components(separatedBy: "\r\n")
        let request = lines.first?.split(separator: " ") ?? []
        guard request.count == 3, request[0] == "GET" || request[0] == "HEAD", request[1] == path else {
            try await writeHeader("404 Not Found", ["Content-Length": "0"], to: connection)
            return
        }
        let head = request[0] == "HEAD"
        if !head {
            let firstRequest = state.withLock { state in
                guard !state.requestedAudio else { return false }
                state.requestedAudio = true
                return true
            }
            if firstRequest {
                PlaybackDiagnostics.shared.record(.audioRequested, stream: traceID)
                playbackLog.notice("Stream \(self.traceID, privacy: .public) receiver requested audio.")
            }
        }
        let range = lines.first { $0.lowercased().hasPrefix("range:") }?
            .dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
        let length = byteCount
        guard let bytes = ByteSpan(range: range, length: length) else {
            try await writeHeader("416 Range Not Satisfiable", [
                "Content-Range": "bytes */\(length)", "Content-Length": "0"
            ], to: connection)
            return
        }
        var headers = ["Accept-Ranges": "bytes", "Content-Length": String(bytes.count)]
        if range != nil { headers["Content-Range"] = "bytes \(bytes.start)-\(bytes.last)/\(length)" }
        try await writeHeader(range == nil ? "200 OK" : "206 Partial Content", headers, to: connection)
        guard !head else { return }
        state.withLock { state in
            state.audioConnections += 1
            state.droppedWhilePaused = false
            state.startupTransferDropped = false
        }
        defer { state.withLock { $0.audioConnections -= 1 } }
        var offset = bytes.start
        let endOffset = bytes.end
        var lastSlowRead: ContinuousClock.Instant?
        var lastSlowWrite: ContinuousClock.Instant?
        // Timed on the clock that stops during system sleep: sleeping is not the receiver stalling.
        let writeStartedLock = OSAllocatedUnfairLock<SuspendingClock.Instant?>(initialState: nil)
        let writeTimer = writeWatchdog(for: connection, writeStarted: writeStartedLock)
        defer { writeTimer.cancel() }
        while offset < endOffset {
            let readStarted = ContinuousClock.now
            let data: Data
            do {
                data = try await readStream(at: offset, count: Int(min(endOffset - offset, 65_536)))
            } catch {
                let failure = error as NSError
                PlaybackDiagnostics.shared.record(.sourceReadFailed, stream: traceID, byteOffset: offset)
                playbackLog.error("Audio read failed at byte \(offset, privacy: .public); error \(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
                throw error
            }
            let writeStarted = ContinuousClock.now
            logSlowTransfer(.slowSourceRead, "read from source", from: readStarted, to: writeStarted, at: offset, lastLog: &lastSlowRead)
            let hold = state.withLock { (count: $0.holds, active: $0.awaitingHandoff || $0.paused) }
            writeStartedLock.withLock { $0 = .now }
            do {
                try await sendRaw(data, to: connection)
            } catch {
                writeStartedLock.withLock { $0 = nil }
                state.withLock {
                    if $0.paused && !$0.stopped { $0.droppedWhilePaused = true }
                    if !$0.paused && !$0.stopped && !$0.awaitingHandoff { $0.startupTransferDropped = true }
                }
                logSlowTransfer(.receiverWriteInterrupted, "write interrupted", from: writeStarted, to: .now, at: offset,
                                lastLog: &lastSlowWrite, heldSince: hold)
                throw error
            }
            writeStartedLock.withLock { $0 = nil }
            logSlowTransfer(.slowReceiverWrite, "write to receiver", from: writeStarted, to: .now, at: offset,
                            lastLog: &lastSlowWrite, heldSince: hold)
            if offset == bytes.start { state.withLock { $0.sentAudio = true } }
            offset += UInt64(data.count)
        }
    }

    private func readStream(at offset: UInt64, count: Int) async throws -> Data {
        guard let slice else { return try await audio.read(at: offset, count: count) }
        let headerLength = UInt64(slice.header.count)
        if offset < headerLength {
            let start = Int(offset)
            let end = Int(min(headerLength, offset + UInt64(count)))
            return slice.header[start..<end]
        }
        return try await audio.read(at: slice.bodyOffset + (offset - headerLength), count: count)
    }

    // A receiver with a full buffer routinely leaves a write waiting a second or two.
    private static let loggedReceiverWrite = Duration.seconds(3)

    private func logSlowTransfer(_ kind: PlaybackDiagnostics.EventKind, _ phase: String,
                                 from start: ContinuousClock.Instant, to end: ContinuousClock.Instant,
                                 at offset: UInt64, lastLog: inout ContinuousClock.Instant?,
                                 heldSince hold: (count: Int, active: Bool)? = nil) {
        let elapsed = start.duration(to: end)
        guard elapsed >= .milliseconds(750),
              lastLog.map({ $0.duration(to: end) >= .seconds(5) }) ?? true,
              state.withLock({ state in
                  // A write that waited out a handoff or a pause was held on purpose, however long it took.
                  let held = hold.map { $0.active || $0.count != state.holds } ?? false
                  return !state.awaitingHandoff && !state.paused && !state.stopped && !held
              }) else { return }
        lastLog = end
        let parts = elapsed.components
        let milliseconds = parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
        PlaybackDiagnostics.shared.record(kind, stream: traceID, byteOffset: offset, milliseconds: milliseconds)
        guard kind != .slowReceiverWrite || elapsed >= Self.loggedReceiverWrite else { return }
        playbackLog.notice("Stream \(self.traceID, privacy: .public) slow \(phase, privacy: .public) at byte \(offset, privacy: .public): \(milliseconds, privacy: .public) ms.")
    }

    /// Whether a blocked write should keep its connection: the receiver is holding the stream on purpose
    /// or was confirmed playing moments ago.
    func retainsBlockedWrite(logging: Bool = true) -> Bool {
        let (retain, wait) = state.withLock { state -> (Bool, String?) in
            var wait: String?
            if logging, state.awaitingHandoff, !state.loggedPrefetchWait {
                state.loggedPrefetchWait = true
                wait = "queued receiver paused reading before handoff"
            } else if logging, state.paused, !state.awaitingHandoff, !state.loggedPauseWait {
                state.loggedPauseWait = true
                wait = "receiver paused"
            }
            let recentlyAdvancing = state.lastReceiverProgress.map {
                $0.duration(to: .now) < stallLimit
            } ?? false
            return (state.awaitingHandoff || state.paused || recentlyAdvancing, wait)
        }
        if let wait {
            playbackLog.notice("Stream \(self.traceID, privacy: .public) \(wait, privacy: .public); retaining the audio connection.")
        }
        return retain
    }

    private func connectionDeadline(_ interval: DispatchTimeInterval, for connection: NWConnection) -> DispatchWorkItem {
        let timeout = DispatchWorkItem { [weak connection] in connection?.cancel() }
        work.asyncAfter(deadline: .now() + interval, execute: timeout)
        return timeout
    }

    private func transferDeadline(_ interval: DispatchTimeInterval, for connection: NWConnection,
                                  writing: Bool = false) -> DispatchSourceTimer {
        let timeout = DispatchSource.makeTimerSource(queue: work)
        timeout.schedule(deadline: .now() + interval, repeating: interval)
        timeout.setEventHandler { [weak self, weak connection] in
            guard let self else { return }
            if !retainsBlockedWrite(logging: writing) {
                if writing {
                    PlaybackDiagnostics.shared.record(.receiverWriteTimedOut, stream: traceID)
                    playbackLog.notice("Stream \(self.traceID, privacy: .public) receiver write timed out during playback.")
                }
                connection?.cancel()
            }
        }
        timeout.resume()
        return timeout
    }

    private func requestHeader(from connection: NWConnection) async throws -> String? {
        let timeout = connectionDeadline(headerTimeout, for: connection)
        defer { timeout.cancel() }
        var header = Data()
        let end = Data("\r\n\r\n".utf8)
        let limit = 16_384
        while header.count < limit {
            let next = try await receive(connection)
            guard !next.isEmpty else { return nil }
            header.append(next)
            if let boundary = header.range(of: end) {
                guard boundary.upperBound <= limit else { return nil }
                return String(data: header.prefix(upTo: boundary.lowerBound), encoding: .utf8)
            }
        }
        return nil
    }

    private func finish(_ connection: NWConnection) async throws {
        try await send(nil, to: connection, final: true)
        // Let the receiver consume the final bytes and close its end of the connection.
        let timeout = transferDeadline(.seconds(3), for: connection)
        defer { timeout.cancel() }
        _ = try await receive(connection)
    }

    private func writeHeader(_ status: String, _ headers: [String: String], to connection: NWConnection) async throws {
        let extra = headers.filter { !$0.value.contains("\r") && !$0.value.contains("\n") }
            .map { "\($0.key): \($0.value)\r\n" }.joined()
        let mime = mime.filter { !$0.isNewline }
        try await send(Data(("HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\nConnection: close\r\n"
                            + "transferMode.dlna.org: Streaming\r\n"
                            + extra + "\r\n").utf8), to: connection)
    }

    private func receive(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }

    private func writeWatchdog(
        for connection: NWConnection,
        writeStarted: OSAllocatedUnfairLock<SuspendingClock.Instant?>
    ) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: work)
        let stallMillis = Int(stallLimit.components.seconds * 1_000 + stallLimit.components.attoseconds / 1_000_000_000_000_000)
        let tick = DispatchTimeInterval.milliseconds(max(10, stallMillis / 5))
        timer.schedule(deadline: .now() + tick, repeating: tick)
        timer.setEventHandler { [weak self, weak connection] in
            guard let self else { return }
            let stalled = writeStarted.withLock { $0.map { $0.duration(to: .now) >= stallLimit } ?? false }
            guard stalled else { return }
            if !retainsBlockedWrite() {
                PlaybackDiagnostics.shared.record(.receiverWriteTimedOut, stream: traceID)
                playbackLog.notice("Stream \(self.traceID, privacy: .public) receiver write timed out during playback.")
                connection?.cancel()
            }
        }
        timer.resume()
        return timer
    }

    private func sendRaw(_ data: Data?, to connection: NWConnection, final: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func send(_ data: Data?, to connection: NWConnection, final: Bool = false) async throws {
        let timeout = transferDeadline(Self.writeTimeout, for: connection, writing: true)
        defer { timeout.cancel() }
        try await sendRaw(data, to: connection, final: final)
    }
}

struct ByteSpan: Equatable, Sendable {
    let start: UInt64
    let count: UInt64
    var last: UInt64 { start + count - 1 }
    var end: UInt64 { start + count }

    private static func decimal(_ text: Substring) -> UInt64? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return UInt64(text)
    }

    init?(range: String?, length: UInt64) {
        guard length > 0 else { return nil }
        guard let range else { self.start = 0; self.count = length; return }
        guard range.hasPrefix("bytes=") else { return nil }
        let fields = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 2 else { return nil }
        if fields[0].isEmpty {
            guard let suffix = Self.decimal(fields[1]), suffix > 0 else { return nil }
            count = min(suffix, length)
            start = length - count
        } else {
            guard let from = Self.decimal(fields[0]), from < length else { return nil }
            let to: UInt64
            if fields[1].isEmpty { to = length - 1 }
            else {
                guard let last = Self.decimal(fields[1]), last >= from else { return nil }
                to = min(last, length - 1)
            }
            start = from
            count = to - from + 1
        }
    }
}

/// Constructs a valid FLAC stream header + exact proven frame-boundary byte offset
/// so a DLNA receiver can resume mid-track with no audible 0:00 blip or post-Play Seek.
struct FLACStreamSlice: Sendable {
    let header: Data
    let bodyOffset: UInt64
    let startSeconds: Double
    let totalDuration: Double

    private struct StreamInfo {
        let raw: Data
        let minBlockSize: UInt16
        let maxBlockSize: UInt16
        let maxFrameSize: UInt32
        let sampleRate: UInt32
        let channels: Int
        let bitsPerSample: Int
        let totalSamples: UInt64
    }

    private struct SeekPoint {
        let sampleNumber: UInt64
        let streamOffset: UInt64
        let frameSamples: UInt16
    }

    private struct FrameHeader {
        let sampleNumber: UInt64
        let blockSize: UInt64
        let headerEnd: Int
    }

    private static let crc8Table: [UInt8] = (0..<256).map { i in
        var c = UInt8(i)
        for _ in 0..<8 { c = (c & 0x80) != 0 ? ((c << 1) ^ 0x07) : (c << 1) }
        return c
    }

    private static let crc16Table: [UInt16] = (0..<256).map { i in
        var c = UInt16(i) << 8
        for _ in 0..<8 { c = (c & 0x8000) != 0 ? ((c << 1) ^ 0x8005) : (c << 1) }
        return c
    }

    private static func crc8(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> UInt8 {
        var c: UInt8 = 0
        for i in start..<end { c = crc8Table[Int(c ^ bytes[i])] }
        return c
    }

    private static func crc16(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> UInt16 {
        var c: UInt16 = 0
        for i in start..<end {
            c = (c << 8) ^ crc16Table[Int((c >> 8) ^ UInt16(bytes[i]))]
        }
        return c
    }

    private static func be16(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> UInt16 {
        (UInt16(b[i]) << 8) | UInt16(b[i + 1])
    }

    private static func be24(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> UInt32 {
        (UInt32(b[i]) << 16) | (UInt32(b[i + 1]) << 8) | UInt32(b[i + 2])
    }

    private static func be64(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<8 { v = (v << 8) | UInt64(b[i + k]) }
        return v
    }

    private static func parseFrameHeader(_ b: UnsafeBufferPointer<UInt8>, at i: Int, info: StreamInfo) -> FrameHeader? {
        guard i + 6 < b.count else { return nil }
        guard b[i] == 0xFF, (b[i + 1] & 0xFE) == 0xF8, (b[i + 3] & 0x01) == 0 else { return nil }
        let variableBlockSize = (b[i + 1] & 0x01) != 0
        let bsCode = b[i + 2] >> 4
        let srCode = b[i + 2] & 0x0F
        let chCode = b[i + 3] >> 4
        let ssCode = (b[i + 3] >> 1) & 0x07
        guard bsCode != 0, srCode != 15, chCode <= 10, ssCode != 3, ssCode != 7 else { return nil }

        let frameChannels = chCode <= 7 ? Int(chCode) + 1 : 2
        guard frameChannels == info.channels else { return nil }

        let frameBits: Int = switch ssCode {
        case 0: info.bitsPerSample
        case 1: 8
        case 2: 12
        case 4: 16
        case 5: 20
        case 6: 24
        default: -1
        }
        guard frameBits == info.bitsPerSample else { return nil }

        var p = i + 4
        let first = b[p]
        let utf8Len: Int
        var coded: UInt64
        if first < 0x80 { utf8Len = 1; coded = UInt64(first) }
        else if (first & 0xE0) == 0xC0 { utf8Len = 2; coded = UInt64(first & 0x1F) }
        else if (first & 0xF0) == 0xE0 { utf8Len = 3; coded = UInt64(first & 0x0F) }
        else if (first & 0xF8) == 0xF0 { utf8Len = 4; coded = UInt64(first & 0x07) }
        else if (first & 0xFC) == 0xF8 { utf8Len = 5; coded = UInt64(first & 0x03) }
        else if (first & 0xFE) == 0xFC { utf8Len = 6; coded = UInt64(first & 0x01) }
        else if first == 0xFE && variableBlockSize { utf8Len = 7; coded = 0 }
        else { return nil }

        guard p + utf8Len + 5 <= b.count else { return nil }
        for k in 1..<utf8Len {
            let cont = b[p + k]
            guard (cont & 0xC0) == 0x80 else { return nil }
            coded = (coded << 6) | UInt64(cont & 0x3F)
        }
        p += utf8Len

        let blockSize: UInt64
        switch bsCode {
        case 1: blockSize = 192
        case 2...5: blockSize = UInt64(576) << UInt64(bsCode - 2)
        case 6: blockSize = UInt64(b[p]) + 1; p += 1
        case 7: blockSize = UInt64(be16(b, p)) + 1; p += 2
        default: blockSize = UInt64(256) << UInt64(bsCode - 8)
        }

        let sampleRate: UInt32
        switch srCode {
        case 0: sampleRate = info.sampleRate
        case 1: sampleRate = 88_200
        case 2: sampleRate = 176_400
        case 3: sampleRate = 192_000
        case 4: sampleRate = 8_000
        case 5: sampleRate = 16_000
        case 6: sampleRate = 22_050
        case 7: sampleRate = 24_000
        case 8: sampleRate = 32_000
        case 9: sampleRate = 44_100
        case 10: sampleRate = 48_000
        case 11: sampleRate = 96_000
        case 12: sampleRate = UInt32(b[p]) * 1_000; p += 1
        case 13: sampleRate = UInt32(be16(b, p)); p += 2
        case 14: sampleRate = UInt32(be16(b, p)) * 10; p += 2
        default: return nil
        }
        guard sampleRate == info.sampleRate, p < b.count else { return nil }
        guard crc8(b, from: i, to: p) == b[p] else { return nil }

        let sampleNumber: UInt64
        if variableBlockSize {
            sampleNumber = coded
        } else {
            guard info.minBlockSize > 0 else { return nil }
            let (prod, overflow) = coded.multipliedReportingOverflow(by: UInt64(info.minBlockSize))
            guard !overflow else { return nil }
            sampleNumber = prod
        }
        guard sampleNumber < info.totalSamples else { return nil }
        return FrameHeader(sampleNumber: sampleNumber, blockSize: blockSize, headerEnd: p + 1)
    }

    private static func findBestProvenFrame(
        in data: Data, bufferOrigin: UInt64, fileLength: UInt64,
        info: StreamInfo, maxFrameBytes: Int, targetSample: UInt64
    ) -> (fileOffset: UInt64, sampleNumber: UInt64)? {
        data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            guard b.count >= 16 else { return nil }
            let atEOF = bufferOrigin + UInt64(b.count) == fileLength

            func verifyFrame(at i: Int, header f1: FrameHeader) -> (nextOffset: Int, nextHeader: FrameHeader?)? {
                let searchEnd = min(b.count, i + maxFrameBytes + 16)
                var j = f1.headerEnd + 2
                while j < searchEnd {
                    if b[j] == 0xFF, j + 1 < b.count, (b[j + 1] & 0xFE) == 0xF8,
                       let f2 = parseFrameHeader(b, at: j, info: info),
                       f2.sampleNumber == f1.sampleNumber + f1.blockSize {
                        let storedCRC = be16(b, j - 2)
                        if crc16(b, from: i, to: j - 2) == storedCRC {
                            return (j, f2)
                        }
                    }
                    j += 1
                }
                if atEOF, f1.sampleNumber + f1.blockSize == info.totalSamples, b.count - i >= 10 {
                    let storedCRC = be16(b, b.count - 2)
                    if crc16(b, from: i, to: b.count - 2) == storedCRC {
                        return (b.count, nil)
                    }
                }
                return nil
            }

            let firstScanLimit = min(b.count - 8, maxFrameBytes + 16)
            var i = 0
            while i < firstScanLimit {
                if b[i] == 0xFF, (b[i + 1] & 0xFE) == 0xF8,
                   let f1 = parseFrameHeader(b, at: i, info: info),
                   let verified = verifyFrame(at: i, header: f1) {
                    var bestOffset = i
                    var bestSample = f1.sampleNumber
                    var nextPos = verified.nextOffset
                    var nextHdr = verified.nextHeader
                    while let nh = nextHdr, nh.sampleNumber <= targetSample {
                        bestOffset = nextPos
                        bestSample = nh.sampleNumber
                        guard let step = verifyFrame(at: nextPos, header: nh) else { break }
                        nextPos = step.nextOffset
                        nextHdr = step.nextHeader
                    }
                    return (bufferOrigin + UInt64(bestOffset), bestSample)
                }
                i += 1
            }
            return nil
        }
    }

    private static func readExact(_ audio: DLNAAudioFile, at offset: UInt64, count: Int) async -> Data? {
        guard count > 0, offset + UInt64(count) <= audio.length else { return nil }
        var result = Data()
        result.reserveCapacity(count)
        var pos = offset
        let end = offset + UInt64(count)
        while pos < end {
            guard let chunk = try? await audio.read(at: pos, count: Int(end - pos)), !chunk.isEmpty else { return nil }
            result.append(chunk)
            pos += UInt64(chunk.count)
        }
        return result
    }

    fileprivate static func prepare(from audio: DLNAAudioFile, targetSeconds: Double) async -> FLACStreamSlice? {
        guard targetSeconds.isFinite, targetSeconds >= 1, audio.length >= 64 else { return nil }
        guard let magic = await readExact(audio, at: 0, count: 4),
              magic.elementsEqual([0x66, 0x4C, 0x61, 0x43]) else { return nil }

        var pos: UInt64 = 4
        var streamInfo: StreamInfo?
        var seekPoints: [SeekPoint] = []
        let metadataCap = min(audio.length, 16 * 1024 * 1024)

        while pos + 4 <= metadataCap {
            guard let hdr = await readExact(audio, at: pos, count: 4) else { return nil }
            let isLast = (hdr[0] & 0x80) != 0
            let blockType = hdr[0] & 0x7F
            let blockLength = UInt64(hdr[1]) << 16 | UInt64(hdr[2]) << 8 | UInt64(hdr[3])
            pos += 4
            guard pos + blockLength <= audio.length else { return nil }

            if blockType == 0, blockLength == 34 {
                guard let body = await readExact(audio, at: pos, count: 34) else { return nil }
                let parsed: StreamInfo? = body.withUnsafeBytes { raw in
                    let b = raw.bindMemory(to: UInt8.self)
                    let minBS = be16(b, 0)
                    let maxBS = be16(b, 2)
                    let maxFS = be24(b, 7)
                    let packed = be64(b, 10)
                    let sr = UInt32((packed >> 44) & 0xFFFFF)
                    let ch = Int((packed >> 41) & 0x07) + 1
                    let bps = Int((packed >> 36) & 0x1F) + 1
                    let total = packed & ((UInt64(1) << 36) - 1)
                    guard sr > 0, (1...8).contains(ch), (4...32).contains(bps), total > 0 else { return nil }
                    return StreamInfo(raw: body, minBlockSize: minBS, maxBlockSize: maxBS,
                                      maxFrameSize: maxFS, sampleRate: sr, channels: ch,
                                      bitsPerSample: bps, totalSamples: total)
                }
                guard let parsed else { return nil }
                streamInfo = parsed
            } else if blockType == 3, blockLength > 0, blockLength % 18 == 0, blockLength <= 1_048_576 {
                if let body = await readExact(audio, at: pos, count: Int(blockLength)) {
                    body.withUnsafeBytes { raw in
                        let b = raw.bindMemory(to: UInt8.self)
                        var p = 0
                        while p + 18 <= b.count {
                            let sample = be64(b, p)
                            let offset = be64(b, p + 8)
                            let count = be16(b, p + 16)
                            if sample != UInt64.max {
                                seekPoints.append(SeekPoint(sampleNumber: sample, streamOffset: offset, frameSamples: count))
                            }
                            p += 18
                        }
                    }
                }
            }
            pos += blockLength
            if isLast { break }
        }

        guard let info = streamInfo else { return nil }
        let firstFrameOffset = pos
        guard firstFrameOffset < audio.length else { return nil }

        let totalDuration = Double(info.totalSamples) / Double(info.sampleRate)
        let targetSample = UInt64(max(0, targetSeconds) * Double(info.sampleRate))
        guard targetSample < info.totalSamples,
              info.totalSamples - targetSample >= UInt64(info.sampleRate) else { return nil }

        let maxFrameBytes = min(max(Int(info.maxFrameSize), 65_536), 262_144)
        let windowBytes = min(maxFrameBytes * 2 + 16_384, 262_144)

        var lowByte = firstFrameOffset
        var lowSample: UInt64 = 0
        var highByte = audio.length
        var highSample = info.totalSamples
        for sp in seekPoints {
            let fileOff = firstFrameOffset + sp.streamOffset
            guard fileOff < audio.length else { continue }
            if sp.sampleNumber <= targetSample, sp.sampleNumber >= lowSample {
                lowSample = sp.sampleNumber
                lowByte = fileOff
            } else if sp.sampleNumber > targetSample, sp.sampleNumber < highSample {
                highSample = sp.sampleNumber
                highByte = fileOff
            }
        }

        var best: (fileOffset: UInt64, sampleNumber: UInt64)?
        let toleranceSamples = UInt64(info.sampleRate)

        for iteration in 0..<6 {
            guard lowByte < highByte else { break }
            let guess: UInt64
            if iteration == 0, lowSample > 0, targetSample - lowSample <= toleranceSamples {
                guess = lowByte
            } else {
                let sampleSpan = max(UInt64(1), highSample > lowSample ? highSample - lowSample : 1)
                let frac = min(1.0, max(0.0, Double(targetSample - min(targetSample, lowSample)) / Double(sampleSpan)))
                let byteSpan = highByte - lowByte
                let estimated = lowByte + UInt64(Double(byteSpan) * frac)
                let back = UInt64(min(maxFrameBytes / 2, Int(estimated - lowByte)))
                guess = max(lowByte, estimated - back)
            }
            let readLen = Int(min(UInt64(windowBytes), audio.length - guess))
            guard readLen >= 16, let window = await readExact(audio, at: guess, count: readLen) else { break }
            guard let found = findBestProvenFrame(in: window, bufferOrigin: guess, fileLength: audio.length,
                                                  info: info, maxFrameBytes: maxFrameBytes, targetSample: targetSample) else {
                break
            }
            if found.sampleNumber <= targetSample {
                if best == nil || found.sampleNumber > best!.sampleNumber { best = found }
                if targetSample - found.sampleNumber <= toleranceSamples { break }
                if found.fileOffset <= lowByte { break }
                lowByte = found.fileOffset
                lowSample = found.sampleNumber
            } else {
                if found.fileOffset >= highByte { break }
                highByte = found.fileOffset
                highSample = found.sampleNumber
            }
        }

        guard let chosen = best, chosen.fileOffset >= firstFrameOffset, chosen.sampleNumber < info.totalSamples else {
            return nil
        }

        var newInfo = info.raw
        let remainingSamples = info.totalSamples - chosen.sampleNumber
        let origPacked: UInt64 = newInfo.withUnsafeBytes { be64($0.bindMemory(to: UInt8.self), 10) }
        let mask36: UInt64 = (UInt64(1) << 36) - 1
        let updatedPacked = (origPacked & ~mask36) | (remainingSamples & mask36)
        for k in 0..<8 {
            newInfo[10 + k] = UInt8((updatedPacked >> UInt64((7 - k) * 8)) & 0xFF)
        }
        for k in 18..<34 { newInfo[k] = 0 }

        let chosenRelOffset = chosen.fileOffset - firstFrameOffset
        let shiftedSeek = seekPoints.compactMap { sp -> SeekPoint? in
            guard sp.sampleNumber >= chosen.sampleNumber, sp.streamOffset >= chosenRelOffset else { return nil }
            return SeekPoint(sampleNumber: sp.sampleNumber - chosen.sampleNumber,
                             streamOffset: sp.streamOffset - chosenRelOffset,
                             frameSamples: sp.frameSamples)
        }

        var header = Data()
        header.reserveCapacity(4 + 38 + (shiftedSeek.isEmpty ? 0 : 4 + shiftedSeek.count * 18))
        header.append(contentsOf: [0x66, 0x4C, 0x61, 0x43])
        header.append(contentsOf: [shiftedSeek.isEmpty ? 0x80 : 0x00, 0x00, 0x00, 34])
        header.append(newInfo)
        if !shiftedSeek.isEmpty {
            let len = shiftedSeek.count * 18
            header.append(contentsOf: [0x83, UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
            for sp in shiftedSeek {
                for k in 0..<8 { header.append(UInt8((sp.sampleNumber >> UInt64((7 - k) * 8)) & 0xFF)) }
                for k in 0..<8 { header.append(UInt8((sp.streamOffset >> UInt64((7 - k) * 8)) & 0xFF)) }
                header.append(UInt8((sp.frameSamples >> 8) & 0xFF))
                header.append(UInt8(sp.frameSamples & 0xFF))
            }
        }

        return FLACStreamSlice(
            header: header,
            bodyOffset: chosen.fileOffset,
            startSeconds: Double(chosen.sampleNumber) / Double(info.sampleRate),
            totalDuration: totalDuration
        )
    }
}
