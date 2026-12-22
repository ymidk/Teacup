import AppKit
import AVFoundation
import CoreAudio
import ImageIO
import SwiftUI

private struct AppClockKey: EnvironmentKey {
    static let defaultValue: any AppClock = ContinuousClock()
}

extension EnvironmentValues {
    var appClock: any AppClock {
        get { self[AppClockKey.self] }
        set { self[AppClockKey.self] = newValue }
    }
}

// Teacup dark palette.
let canvas = Color(red: 0x29 / 255.0, green: 0x25 / 255.0, blue: 0x24 / 255.0)
let surface = Color(red: 0x40 / 255.0, green: 0x3B / 255.0, blue: 0x36 / 255.0)
let chrome = Color(red: 0x38 / 255.0, green: 0x2B / 255.0, blue: 0x24 / 255.0)
let textColor = Color(red: 0xFD / 255.0, green: 0xF1 / 255.0, blue: 0xE1 / 255.0)
let mutedText = Color(red: 0xD4 / 255.0, green: 0xBA / 255.0, blue: 0xA7 / 255.0)
let selection = Color(red: 0xBB / 255.0, green: 0x84 / 255.0, blue: 0xFD / 255.0)

let navigationHeight: CGFloat = 49
let playerClearance: CGFloat = 96

/// The app's only corner radii. Pick the one that names the role rather than adding a value in between.
enum Radius {
    /// Labels and fields inside another control.
    static let small: CGFloat = 5
    /// Buttons, text fields and artwork.
    static let control: CGFloat = 8
    /// Rows, cards and banners.
    static let card: CGFloat = 12
    /// Surfaces that float over the window: the rail, queue, transport and player.
    static let panel: CGFloat = 20
}

/// The app's only animation timings.
enum Motion {
    /// Hover, press and other direct feedback.
    case quick
    /// Panels, pages and selection.
    case standard
    /// Scrolling to a new place.
    case slow
    /// A symbol swapping for another.
    case spring

    func animation(reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return switch self {
        case .quick: .easeOut(duration: 0.12)
        case .standard: .easeInOut(duration: 0.18)
        case .slow: .easeInOut(duration: 0.25)
        case .spring: .snappy(duration: 0.18)
        }
    }
}

/// The app's mark as pixel art: a porcelain teacup with violet steam that rises while music plays.
/// Give it a size that is a multiple of 16 so every pixel stays crisp.
@MainActor struct TeacupMark: View {
    let size: CGFloat
    var steaming = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appClock) private var clock
    @State private var frame = 0

    /// `c` is porcelain and `s` its shaded side. The rows above are left for the steam.
    private static let cup = [
        "cccccccccccc....",
        "ccccccccccsscc..",
        "ccccccccccss..c.",
        "ccccccccccss..c.",
        ".ccccccccssccc..",
        ".cccccccsss.....",
        "..ccccssss......"
    ]
    private static let cupTop = 8
    /// Each wisp's column, top row and place in the sway, so the three never move as one.
    private static let wisps = [(x: 2, top: 2, phase: 0), (x: 5, top: 0, phase: 3), (x: 8, top: 1, phase: 1)]
    private static let sway = [0, 0, 1, 1]

    var body: some View {
        ZStack {
            cup("c").fill(textColor)
            cup("s").fill(mutedText)
            // Steam thins out in steps as it rises.
            steam(rows: 0..<2).fill(selection.opacity(0.4))
            steam(rows: 2..<4).fill(selection.opacity(0.7))
            steam(rows: 4..<7).fill(selection)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: steaming && !reduceMotion) {
            guard steaming, !reduceMotion else { return }
            while !Task.isCancelled {
                do { try await clock.sleep(for: .milliseconds(240)) } catch { return }
                frame = (frame + 1) % Self.sway.count
            }
        }
    }

    private func cup(_ color: Character) -> Path {
        pixels(Self.cup.enumerated().flatMap { y, row in
            row.enumerated().filter { $0.element == color }.map { (x: $0.offset, y: Self.cupTop + y) }
        })
    }

    /// The sway moves up one row per frame, which reads as the steam climbing.
    private func steam(rows: Range<Int>) -> Path {
        pixels(Self.wisps.flatMap { wisp in
            rows.filter { $0 >= wisp.top }.map { y in
                (x: wisp.x + Self.sway[(y + frame + wisp.phase) % Self.sway.count], y: y)
            }
        })
    }

    private func pixels(_ points: [(x: Int, y: Int)]) -> Path {
        let unit = size / 16
        return Path { path in
            for point in points {
                path.addRect(CGRect(x: CGFloat(point.x) * unit, y: CGFloat(point.y) * unit, width: unit, height: unit))
            }
        }
    }
}

private struct MotionModifier<Value: Equatable>: ViewModifier {
    let motion: Motion
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(motion.animation(reduceMotion: reduceMotion), value: value)
    }
}

extension View {
    /// Animates changes to `value` with one of the app's timings, or not at all when Reduce Motion is on.
    func motion<Value: Equatable>(_ motion: Motion, value: Value) -> some View {
        modifier(MotionModifier(motion: motion, value: value))
    }

    func frostedSurface<S: Shape>(in shape: S, shade: Color = canvas.opacity(0.28)) -> some View {
        background {
            shape.fill(.regularMaterial)
                .overlay { shape.fill(shade) }
        }
        .overlay {
            shape.stroke(
                LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.05)],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 0.75
            )
            .allowsHitTesting(false)
        }
    }

    func verticalEdgeFade(_ edge: CGFloat) -> some View {
        mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: edge)
                Rectangle().fill(.black)
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: edge)
            }
        }
    }
}

enum CatalogCover {
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    private static func memoryKey(_ id: UUID, maxPixels: Int) -> String {
        "cover-art-archive|\(id.uuidString)#\(maxPixels)"
    }

    @MainActor static func cachedArtwork(_ id: UUID, maxPixels: Int = 250) -> NSImage? {
        ArtworkMemoryCache.shared.image(for: memoryKey(id, maxPixels: maxPixels))
    }

    @MainActor static func artwork(_ id: UUID, maxPixels: Int = 250) async -> NSImage? {
        let memKey = memoryKey(id, maxPixels: maxPixels)
        if let cached = ArtworkMemoryCache.shared.image(for: memKey) { return cached }
        let key = "cover-art-archive|\(id.uuidString)"
        guard let cgImage = await CoverCache.shared.cgImage(for: key, maxPixels: maxPixels, load: { await download(id) }) else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        ArtworkMemoryCache.shared.store(image, for: memKey, cost: cgImage.width * cgImage.height * 4)
        return image
    }

    private static func download(_ id: UUID, thumbnail: Bool = true) async -> Data? {
        let file = thumbnail ? "front-250" : "front"
        guard var url = URL(string: "https://coverartarchive.org/release-group/\(id.uuidString.lowercased())/\(file)") else { return nil }
        for _ in 0..<5 {
            let request = URLRequest(url: url, timeoutInterval: 6)
            guard let (bytes, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 200 {
                guard bytes.count <= 8_000_000, CGImageSourceCreateWithData(bytes as CFData, nil) != nil else { return nil }
                return bytes
            }
            if http.statusCode == 404, thumbnail, url.host != "coverartarchive.org" {
                return await download(id, thumbnail: false)
            }
            guard [301, 302, 303, 307, 308].contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let target = URL(string: location, relativeTo: url)?.absoluteURL,
                  var parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
                  let host = parts.host?.lowercased(),
                  host == "coverartarchive.org" || host == "archive.org" || host.hasSuffix(".archive.org"),
                  parts.user == nil, parts.password == nil, parts.port == nil,
                  parts.scheme == "https" || parts.scheme == "http" else { return nil }
            parts.scheme = "https"
            guard let destination = parts.url else { return nil }
            url = destination
        }
        return nil
    }
}

struct HoverZoomModifier: ViewModifier {
    let enabled: Bool
    let reduceMotion: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        if enabled {
            content
                .scaleEffect(hovering && !reduceMotion ? 1.035 : 1)
                .motion(.standard, value: hovering)
                .onHover { hovering = $0 }
        } else {
            content
        }
    }
}

@MainActor struct RecordArt: View {
    let id: String?
    let server: Server?
    var pixels = 360
    var release: HomeRelease? = nil
    var zoomsOnHover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artwork: NSImage?
    @State private var loadedKey: String?

    private var artworkKey: String? {
        let local = server.flatMap { server in id.map { server.root.absoluteString + "|" + server.username + "|" + $0 + "|\(pixels)" } }
        let parts = [local, release?.id].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "|")
    }

    private var cachedImage: NSImage? {
        if let id, let server, let local = server.cachedArtwork(id, size: pixels) {
            return local
        }
        if let catalog = release?.catalog, let archived = CatalogCover.cachedArtwork(catalog.id, maxPixels: pixels) {
            return archived
        }
        return nil
    }

    var body: some View {
        let displayed = (loadedKey == artworkKey ? artwork : nil) ?? cachedImage
        LinearGradient(colors: [chrome, surface],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                if let displayed {
                    Image(nsImage: displayed)
                        .resizable()
                        .scaledToFill()
                        .modifier(HoverZoomModifier(enabled: zoomsOnHover, reduceMotion: reduceMotion))
                } else {
                    GeometryReader { geometry in
                        let size = min(geometry.size.width, geometry.size.height)
                        ZStack {
                            ForEach(0..<6) { ring in
                                Circle()
                                    .stroke(selection.opacity(ring == 0 ? 0.4 : 0.15), lineWidth: 1)
                                    .frame(width: size * (0.22 + Double(ring) * 0.13))
                            }
                            Circle().fill(selection).frame(width: size * 0.085)
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .stroke(.white.opacity(0.09), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
            .task(id: artworkKey) {
                let key = artworkKey
                if let cached = cachedImage {
                    artwork = cached
                    loadedKey = key
                    return
                }
                artwork = nil
                loadedKey = key
                if let id, let server, let local = await server.artwork(id, size: pixels), !Task.isCancelled {
                    withAnimation(Motion.quick.animation(reduceMotion: reduceMotion)) {
                        artwork = local
                        loadedKey = key
                    }
                    return
                }
                guard !Task.isCancelled, let catalog = release?.catalog,
                      let archived = await CatalogCover.artwork(catalog.id, maxPixels: pixels), !Task.isCancelled else { return }
                withAnimation(Motion.quick.animation(reduceMotion: reduceMotion)) {
                    artwork = archived
                    loadedKey = key
                }
            }
    }
}

/// Shows a subtle progress indicator only after `delay` elapses so fast loads and cache hits never flash a spinner.
@MainActor struct DelayedProgressView: View {
    let title: String?
    var delay: Duration = .milliseconds(180)
    @Environment(\.appClock) private var clock
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    init(_ title: String? = nil, delay: Duration = .milliseconds(180)) {
        self.title = title
        self.delay = delay
    }

    var body: some View {
        Group {
            if let title {
                ProgressView(title).controlSize(.small)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(!visible)
        .task {
            do { try await clock.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(Motion.quick.animation(reduceMotion: reduceMotion)) {
                visible = true
            }
        }
    }
}

@MainActor struct ArtistCredit: View {
    let library: Library
    let name: String
    var id: String? = nil
    var catalogID: UUID? = nil
    var beforeOpening: () -> Void = {}

    var body: some View {
        Button {
            beforeOpening()
            Task { await library.openArtist(name, id: id, catalogID: catalogID) }
        } label: {
            Text(name).lineLimit(1)
        }
        .buttonStyle(TextLinkButton())
        .foregroundStyle(mutedText)
        .accessibilityLabel("Open artist \(name)")
        .help("Open artist \(name)")
    }
}

@MainActor struct ArtistCreditList: View {
    let library: Library
    let credits: [CreditedArtist]
    var separator = ", "
    var beforeOpening: () -> Void = {}

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(credits.enumerated()), id: \.element.id) { index, credit in
                if index > 0 {
                    Text(separator).foregroundStyle(mutedText).lineLimit(1)
                }
                ArtistCredit(library: library, name: credit.name, id: credit.artistID,
                             catalogID: credit.catalogID, beforeOpening: beforeOpening)
            }
        }
    }
}

struct AudioLevelTrace: Sendable {
    static let samplesPerSecond = 40.0
    static let maximumDuration = 1_200.0
    static let maximumBytes = 96 * 1_024 * 1_024
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()
    private static let previewBytes = 1024 * 1024
    struct Window: Sendable {
        let bands: SIMD4<Float>
        let overall: Float
    }

    private let levels: [Window]
    private let windowsPerSecond: Double

    static func sample(_ url: URL) async -> Self? {
        let task = Task.detached(priority: .utility) {
            read(url, preview: false, cancelled: { Task.isCancelled })
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func sampleStream(_ source: URL, publishPreview: (@Sendable (Self) async -> Void)? = nil) async -> Self? {
        if let publishPreview, let initial = await download(source, preview: true) {
            if initial.complete { return initial.trace }
            await publishPreview(initial.trace)
        }
        guard !Task.isCancelled else { return nil }
        return await download(source, preview: false)?.trace
    }

    private static func download(_ source: URL, preview: Bool) async -> (trace: Self, complete: Bool)? {
        let download = AudioDownload()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var request = URLRequest(url: source, timeoutInterval: 10)
                if preview {
                    request.setValue("bytes=0-\(previewBytes - 1)", forHTTPHeaderField: "Range")
                    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                }
                let task = session.downloadTask(with: request) { url, response, error in
                    guard error == nil, let url, let response = response as? HTTPURLResponse,
                          let mime = response.mimeType, mime.hasPrefix("audio/") || mime == "application/octet-stream",
                          let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                          size > 0, size <= maximumBytes, !download.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let range = response.value(forHTTPHeaderField: "Content-Range") ?? ""
                    let isPrefix = preview && response.statusCode == 206 && range.hasPrefix("bytes 0-") && size <= previewBytes
                    let complete = response.statusCode == 200 || (isPrefix && range == "bytes 0-\(size - 1)/\(size)")
                    guard complete || isPrefix,
                          let trace = read(url, preview: !complete, cancelled: { download.isCancelled }) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: (trace, complete))
                }
                task.priority = URLSessionTask.lowPriority
                download.start(task)
            }
        } onCancel: {
            download.cancel()
        }
    }

    static func read(_ url: URL, preview: Bool, sampleLimit: Int? = nil, cancelled: () -> Bool) -> Self? {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        else { return nil }
        let format = file.processingFormat
        let rate = format.sampleRate
        guard (8_000...384_000).contains(rate), file.length > 0,
              Double(file.length) / rate <= maximumDuration else { return nil }
        let framesPerSample = max(1, Int((rate / samplesPerSecond).rounded()))
        let capacity = AVAudioFrameCount(framesPerSample * (preview || sampleLimit != nil ? 8 : 24))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        let step = max(1, Int(rate / 32_000))
        let cutoffs: SIMD4<Float> = [130, 550, 2_200, 0]
        let scale = Float(2 * Double.pi * Double(step) / rate)
        let smoothing = SIMD4<Float>(1 - exp(-cutoffs[0] * scale), 1 - exp(-cutoffs[1] * scale),
                                     1 - exp(-cutoffs[2] * scale), 0)
        let channelCount = Int(format.channelCount)
        var filters = Array(repeating: SIMD4<Float>.zero, count: channelCount)
        var levels: [Window] = []
        var windowEnergy = SIMD4<Float>.zero
        var windowTotalEnergy: Float = 0
        var windowSamples = 0
        var framesInWindow = 0

        func finishWindow() {
            let divisor = Float(max(1, windowSamples))
            let average = windowEnergy / divisor
            let bands = SIMD4(visibleLevel(average[0]), visibleLevel(average[1]),
                              visibleLevel(average[2]), visibleLevel(average[3]))
            let decibels = 10 * log10(max(1e-8, windowTotalEnergy / divisor))
            let overall = min(1, max(0, (decibels + 36) / 31))
            levels.append(Window(bands: bands, overall: overall * overall))
            windowEnergy = .zero
            windowTotalEnergy = 0
            windowSamples = 0
            framesInWindow = 0
        }

        do {
            while file.framePosition < file.length, sampleLimit.map({ levels.count < $0 }) ?? true {
                if cancelled() { return nil }
                try file.read(into: buffer, frameCount: capacity)
                let count = Int(buffer.frameLength)
                guard count > 0, let channels = buffer.floatChannelData else { break }
                var offset = 0
                while offset < count, sampleLimit.map({ levels.count < $0 }) ?? true {
                    let take = min(count - offset, framesPerSample - framesInWindow)
                    let startPhase = (step - (framesInWindow % step)) % step
                    let first = offset + startPhase
                    let end = offset + take
                    if first < end {
                        for channel in 0..<channelCount {
                            var filter = filters[channel]
                            for frame in stride(from: first, to: end, by: step) {
                                let amplitude = channels[channel][frame]
                                filter += (SIMD4(repeating: amplitude) - filter) * smoothing
                                let bands = SIMD4(filter[0], filter[1] - filter[0],
                                                  filter[2] - filter[1], amplitude - filter[2])
                                windowEnergy += bands * bands
                                windowTotalEnergy += amplitude * amplitude
                                windowSamples += 1
                            }
                            filters[channel] = filter
                        }
                    }
                    framesInWindow += take
                    offset += take
                    if framesInWindow == framesPerSample { finishWindow() }
                }
            }
        } catch {
            guard preview else { return nil }
        }
        if framesInWindow > 0, sampleLimit.map({ levels.count < $0 }) ?? true {
            finishWindow()
        }
        return levels.isEmpty ? nil : Self(levels: levels, windowsPerSecond: rate / Double(framesPerSample))
    }

    private static func visibleLevel(_ energy: Float) -> Float {
        let decibels = 10 * log10(max(1e-8, energy))
        return min(1, max(0, (decibels + 46) / 43))
    }

    func window(at seconds: Double) -> Window? {
        guard seconds.isFinite, seconds >= 0, seconds < Self.maximumDuration else { return nil }
        let sample = seconds * windowsPerSecond
        let index = Int(sample)
        guard levels.indices.contains(index) else { return nil }
        let current = levels[index]
        let next = levels[min(index + 1, levels.count - 1)]
        let fraction = Float(sample - Double(index))
        return Window(bands: current.bands + (next.bands - current.bands) * fraction,
                      overall: current.overall + (next.overall - current.overall) * fraction)
    }
}

func durationSeconds(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1e18
}

/// Estimates a receiver's sub-second playback position from integer-second RelTime samples.
struct ReceiverClockPhase: Sendable {
    private var origin: ContinuousClock.Instant?
    private var low = 0.0
    private var high = 0.0
    private var lastSampleAt: ContinuousClock.Instant?
    private var lastReported: Double?

    mutating func reset() {
        origin = nil
        low = 0
        high = 0
        lastSampleAt = nil
        lastReported = nil
    }

    func position(at now: ContinuousClock.Instant) -> Double? {
        guard let origin else { return nil }
        let elapsed = max(0, durationSeconds(origin.duration(to: now)))
        return max(0, elapsed + (low + high) / 2)
    }

    @discardableResult
    mutating func observe(position reported: Double, at instant: ContinuousClock.Instant,
                          uncertainty: Double = 0, quantized: Bool = true)
        -> (position: Double, advancing: Bool, discontinuity: Bool) {
        let halfRTT = min(0.5, max(0, uncertainty))
        if !quantized {
            let base = origin ?? instant
            origin = base
            let elapsed = durationSeconds(base.duration(to: instant))
            let dt = lastSampleAt.map { max(0, durationSeconds($0.duration(to: instant))) } ?? 0
            let stalled = lastReported == reported && dt >= 0.9
            let previousEstimate = lastSampleAt != nil ? elapsed + (low + high) / 2 : reported
            let discontinuity = lastSampleAt != nil && abs(previousEstimate - reported) > 0.5
            low = reported - elapsed - halfRTT
            high = reported - elapsed + halfRTT
            lastSampleAt = instant
            lastReported = reported
            return (max(0, reported), !stalled, discontinuity)
        }

        if let base = origin, let previousAt = lastSampleAt {
            let elapsed = durationSeconds(base.duration(to: instant))
            // Integer-second RelTime reports floor(truePosition), so truePosition lies in [reported, reported + 1).
            let sampleLow = reported - elapsed - halfRTT
            let sampleHigh = reported + 1.0 - elapsed + halfRTT
            let dt = max(0, durationSeconds(previousAt.duration(to: instant)))
            let drift = dt * 0.002
            let narrowedLow = max(low - drift, sampleLow)
            let narrowedHigh = min(high + drift, sampleHigh)
            if narrowedLow <= narrowedHigh {
                low = narrowedLow
                high = narrowedHigh
                lastSampleAt = instant
                lastReported = reported
                return (max(0, elapsed + (low + high) / 2), true, false)
            }
            if lastReported == reported && dt >= 0.9 {
                origin = nil
                low = 0
                high = 0
                lastSampleAt = instant
                lastReported = reported
                return (max(0, reported), false, true)
            }
            origin = instant
            low = reported - halfRTT
            high = reported + 1.0 + halfRTT
            lastSampleAt = instant
            lastReported = reported
            return (max(0, reported + 0.5), true, true)
        }

        if let previousAt = lastSampleAt, lastReported == reported,
           durationSeconds(previousAt.duration(to: instant)) >= 0.9 {
            lastSampleAt = instant
            return (max(0, reported), false, true)
        }

        let hadPrevious = lastSampleAt != nil
        origin = instant
        low = reported - halfRTT
        high = reported + 1.0 + halfRTT
        lastSampleAt = instant
        lastReported = reported
        return (max(0, reported + 0.5), true, hadPrevious)
    }
}

struct PlayingIndicatorClock {
    private var sampledAt = ContinuousClock.now
    private var sample = 0.0
    private var correction = 0.0
    private var advancing = true

    mutating func sync(to position: Double, at now: ContinuousClock.Instant, easing: Bool, advancing: Bool = true) {
        let difference = self.position(at: now) - position
        correction = advancing && easing && abs(difference) <= 0.5 ? difference : 0
        sample = position
        sampledAt = now
        self.advancing = advancing
    }

    func position(at now: ContinuousClock.Instant) -> Double {
        guard advancing else { return max(0, sample) }
        let seconds = max(0, durationSeconds(sampledAt.duration(to: now)))
        return max(0, sample + min(seconds, 1.5) + correction * max(0, 1 - seconds / 0.65))
    }
}

enum PlayingIndicatorLevels {
    static func bars(trace: AudioLevelTrace?, position: Double, animationTime: Double) -> [Float] {
        if let trace, let current = trace.window(at: position) {
            // Smooth over roughly one sample on each side of the interpolated playhead.
            let early = trace.window(at: position - 0.025) ?? current
            let late = trace.window(at: position + 0.025) ?? current
            let bands = (early.bands + current.bands * 2 + late.bands) / 4
            let center = (early.overall + current.overall * 2 + late.overall) / 4
            return [center * (0.25 + 0.25 * bands[0]),
                    center * (0.48 + 0.29 * bands[1]),
                    center,
                    center * (0.48 + 0.29 * bands[2]),
                    center * (0.25 + 0.25 * bands[3])]
        }
        // A subdued pulse indicates playback while decoded samples are unavailable.
        func pulse(_ phase: Double) -> Float {
            Float(0.18 + 0.09 * sin(animationTime * 4.3 + phase))
        }
        return [pulse(0) * 0.5, pulse(0.9) * 0.7, pulse(1.35) * 1.25, pulse(1.8) * 0.7, pulse(2.7) * 0.5]
    }
}

@MainActor struct PlaybackPositionReader<Content: View>: View {
    let clock: PlaybackPosition
    @ViewBuilder let content: (Double) -> Content

    var body: some View { content(clock.seconds) }
}

struct PlayingIndicator: View {
    let playing: Bool
    let visible: Bool
    let clock: PlaybackPosition
    let trace: AudioLevelTrace?
    var tint = selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var animating: Bool { playing && visible && !reduceMotion }

    var body: some View {
        Group {
            if animating {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                    let sample = clock.indicatorSample(at: .now)
                    let bars = sample.advancing
                        ? PlayingIndicatorLevels.bars(trace: trace, position: sample.position,
                            animationTime: timeline.date.timeIntervalSinceReferenceDate)
                        : Array(repeating: Float(0), count: 5)
                    Canvas { context, size in
                        let width = 1.8
                        let gap = 1.6
                        let totalWidth = Double(bars.count) * width + Double(bars.count - 1) * gap
                        var x = (size.width - totalWidth) / 2
                        for bar in bars {
                            let height = 2 + 16 * Double(bar)
                            let rect = CGRect(x: x, y: (size.height - height) / 2, width: width, height: height)
                            context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .foreground)
                            x += width + gap
                        }
                    }
                }
            } else {
                Image(systemName: "waveform").font(.system(size: 14, weight: .medium))
            }
        }
        .foregroundStyle(tint.opacity(playing ? 1 : 0.70))
        .frame(width: 19, height: 19)
        .accessibilityHidden(true)
    }
}

/// Tells a row whether the pointer is over it, for controls that only appear on hover.
struct HoverReader<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovered = false

    var body: some View {
        content(hovered).onHover { hovered = $0 }
    }
}

struct SubtleRow: ViewModifier {
    var fill: Color = .clear
    var pressed = false
    var showsKeyboardFocus = false
    var cornerRadius = Radius.card
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    private var highlight: Double {
        guard isEnabled else { return 0 }
        if pressed { return 0.56 }
        return hovered || showsKeyboardFocus && focused ? 0.34 : 0
    }

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill)
                    .motion(.quick, value: fill)
            }
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.white.opacity(highlight * 0.45))
                    .motion(.quick, value: highlight)
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

struct SubtleButton: ButtonStyle {
    var row = false
    var prominent = false
    var framed = false
    /// The hover highlight's outline, for a button that sits inside a container that is not a plain rounded rectangle.
    var highlight: AnyShape? = nil
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if row {
            configuration.label
                .modifier(SubtleRow(pressed: configuration.isPressed, showsKeyboardFocus: true))
                .opacity(isEnabled ? 1 : 0.36)
        } else {
            configuration.label
                .padding(.horizontal, prominent || framed ? 12 : 0)
                .padding(.vertical, prominent || framed ? 5 : 0)
                .fontWeight(prominent ? .semibold : nil)
                .contentShape(Rectangle())
                .modifier(ButtonFeedback(pressed: configuration.isPressed,
                                         container: framed ? surface : nil,
                                         highlight: highlight))
        }
    }
}

struct PrefetchAlbumOnHover: ViewModifier {
    let server: Server?
    let albumID: String
    @Environment(\.appClock) private var clock
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering = $0 }
            .task(id: hovering) {
                guard hovering, let server else { return }
                do {
                    try await clock.sleep(for: .milliseconds(150))
                    _ = try await AlbumDetailCache.shared.detail(on: server, id: albumID)
                } catch {}
            }
    }
}

struct TextLinkButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(ButtonFeedback(pressed: configuration.isPressed, underlined: true))
    }
}

struct ButtonFeedback: ViewModifier {
    var pressed = false
    var underlined = false
    var container: Color? = nil
    var highlight: AnyShape? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    func body(content: Content) -> some View {
        let active = isEnabled && (hovered || focused)
        content
            .underline(underlined && active)
            .opacity(isEnabled ? (pressed ? 0.72 : 1) : 0.38)
            .background {
                if let container {
                    RoundedRectangle(cornerRadius: Radius.control)
                        .fill(pressed ? textColor.opacity(0.24) : active ? textColor.opacity(0.14) : container)
                } else if !underlined {
                    let fill = pressed ? Color.white.opacity(0.18) : active ? Color.white.opacity(0.10) : .clear
                    if let highlight {
                        highlight.fill(fill)
                    } else {
                        GeometryReader { geometry in
                            // A bare word or glyph gets room around it; a control with its own frame is already big enough.
                            let bare = geometry.size.height < 20
                            RoundedRectangle(cornerRadius: Radius.control)
                                .fill(fill)
                                .padding(.horizontal, bare ? -6 : 0)
                                .padding(.vertical, bare ? -3 : 0)
                        }
                    }
                }
            }
            .scaleEffect(pressed && !reduceMotion && isEnabled ? 0.96 : 1)
            .motion(.quick, value: active)
            .motion(.quick, value: pressed)
            .onHover { hovered = $0 }
    }
}

/// A quick label for an icon-only control. The label is drawn by `controlTooltipLayer()` at the top of the window,
/// below the control, so it never covers the control and nothing beside or below the control covers it.
struct ControlTooltip: ViewModifier {
    let label: String
    var alignment: Alignment = .bottom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appClock) private var clock
    @State private var hovered = false
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .anchorPreference(key: ControlTooltipKey.self, value: .bounds) { bounds in
                visible ? [ControlTooltipKey.Item(label: label, trailing: alignment.horizontal == .trailing, bounds: bounds)] : []
            }
            .onHover { value in
                hovered = value
                if !value {
                    withAnimation(Motion.quick.animation(reduceMotion: reduceMotion)) { visible = false }
                }
            }
            .task(id: hovered) {
                guard hovered else { return }
                do {
                    try await clock.sleep(for: .milliseconds(450))
                    if hovered && !Task.isCancelled {
                        withAnimation(Motion.standard.animation(reduceMotion: reduceMotion)) { visible = true }
                    }
                } catch {}
            }
    }
}

struct ControlTooltipKey: PreferenceKey {
    struct Item {
        let label: String
        let trailing: Bool
        let bounds: Anchor<CGRect>
    }

    static let defaultValue: [Item] = []
    static func reduce(value: inout [Item], nextValue: () -> [Item]) { value += nextValue() }
}

extension View {
    /// Draws the labels of every `ControlTooltip` inside this view, above everything else in it.
    func controlTooltipLayer() -> some View {
        overlayPreferenceValue(ControlTooltipKey.self) { items in
            GeometryReader { geometry in
                ForEach(items, id: \.label) { item in
                    let control = geometry[item.bounds]
                    Text(item.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(textColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(surface, in: RoundedRectangle(cornerRadius: Radius.small))
                        .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                        .fixedSize()
                        // A zero-height strip along the control's bottom edge: the label hangs below it.
                        .frame(width: control.width, height: 0, alignment: item.trailing ? .topTrailing : .top)
                        .offset(x: control.minX, y: control.maxY + 4)
                        .transition(.opacity)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

@MainActor struct SymbolButton: View {
    let symbol: String
    let label: String
    var active = false
    var font: Font = .system(size: 15, weight: .medium)
    var width: CGFloat = 30
    var height: CGFloat = 32
    var activeColor: Color = selection
    var inactiveColor: Color = textColor
    var highlight: AnyShape? = nil
    var isToggle = false
    var tooltip: Alignment? = nil
    var helpText: String? = nil
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let base = Button(action: action) {
            Image(systemName: symbol)
                .font(font)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .motion(.spring, value: symbol)
                .frame(width: width, height: height)
                .foregroundStyle(active ? activeColor : inactiveColor)
                .motion(.standard, value: active)
                .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(highlight: highlight))
        .accessibilityLabel(label)
        .accessibilityAddTraits(isToggle && active ? .isSelected : [])

        if let tooltip {
            base.modifier(ControlTooltip(label: label, alignment: tooltip))
        } else {
            base.help(helpText ?? label)
        }
    }
}

@MainActor struct IconMenu<Content: View>: View {
    var symbol = "ellipsis.circle"
    let label: String
    var width: CGFloat = 36
    var height: CGFloat = 26
    var font: Font? = nil
    var tooltip = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let menu = Menu(content: content) {
            Image(systemName: symbol)
                .font(font)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .modifier(ButtonFeedback())
        .accessibilityLabel(label)

        if tooltip {
            menu.modifier(ControlTooltip(label: label))
        } else {
            menu.help(label)
        }
    }
}

@MainActor struct SearchBar: View {
    let placeholder: String
    @Binding var text: String
    var searching = false
    var focus: FocusState<Bool>.Binding? = nil
    var onSubmit: (() -> Void)? = nil
    var onClear: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(mutedText).accessibilityHidden(true)
            field
            if searching {
                ProgressView().controlSize(.small).accessibilityLabel("Searching")
            }
            if !text.isEmpty {
                Button {
                    text = ""
                    onClear?()
                } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(SubtleButton())
                .accessibilityLabel("Clear Search")
                .help("Clear Search")
            }
        }
        .padding(10)
        .background(surface, in: RoundedRectangle(cornerRadius: Radius.control))
    }

    @ViewBuilder private var field: some View {
        let base = TextField(placeholder, text: $text).textFieldStyle(.plain)
        if let focus {
            base.focused(focus).onSubmit { onSubmit?() }
        } else {
            base
        }
    }
}

@MainActor struct NoticeBanner: View {
    let message: String
    var floating = false
    let dismiss: () -> Void

    var body: some View {
        let content = HStack(alignment: floating ? .center : .top, spacing: floating ? 10 : 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(floating ? .body : .caption)
                .foregroundStyle(.orange)
                .padding(.top, floating ? 0 : 2)
            Text(message)
                .font(floating ? .callout : .caption)
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
            if !floating { Spacer() }
            SymbolButton(symbol: "xmark", label: floating ? "Dismiss notice" : "Dismiss Message",
                         font: floating ? .caption.weight(.semibold) : .system(size: 15, weight: .medium),
                         width: floating ? 24 : 30, height: floating ? 24 : 32,
                         tooltip: floating ? nil : .bottom, helpText: "Dismiss", action: dismiss)
        }
        if floating {
            content
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 420, alignment: .leading)
                .frostedSurface(in: RoundedRectangle(cornerRadius: Radius.card), shade: chrome.opacity(0.68))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
        } else {
            content
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(surface.opacity(0.9), in: RoundedRectangle(cornerRadius: Radius.card))
        }
    }
}

@MainActor struct FailureBanner: View {
    let message: String
    var tinted = false
    var retry: (() -> Void)? = nil

    var body: some View {
        HStack {
            Label(message, systemImage: "exclamationmark.circle").font(.callout)
            if tinted { Spacer() }
            if let retry {
                Button("Retry", action: retry).buttonStyle(SubtleButton())
            }
        }
        .padding(tinted ? 12 : 0)
        .background(tinted ? selection.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: Radius.card))
    }
}

@MainActor struct SectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.trailing = trailing
    }

    init(_ title: String) where Trailing == EmptyView {
        self.title = title
        self.trailing = { EmptyView() }
    }

    var body: some View {
        HStack(alignment: .center) {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Spacer()
            trailing()
        }
    }
}

@MainActor struct ChevronRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(mutedText).accessibilityHidden(true)
            }
            .padding(9)
            .contentShape(Rectangle())
        }
        .buttonStyle(SubtleButton(row: true))
    }
}

@MainActor struct ArtworkRow: View {
    let title: String
    let subtitle: String?
    let cover: String?
    let server: Server?
    var artSize: CGFloat = 42
    var pixels = 120
    var card = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: card ? 10 : 12) {
                RecordArt(id: cover, server: server, pixels: pixels, zoomsOnHover: true)
                    .frame(width: artSize, height: artSize)
                VStack(alignment: .leading, spacing: card ? 4 : 3) {
                    Text(title).font(.callout.weight(.semibold)).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(mutedText).lineLimit(1) }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(mutedText).accessibilityHidden(true)
            }
            .padding(card ? 8 : 7)
            .contentShape(Rectangle())
            .background(card ? surface : .clear, in: RoundedRectangle(cornerRadius: Radius.card))
        }
        .buttonStyle(SubtleButton(row: true))
    }
}

@MainActor struct EmptyState: View {
    let title: String
    var text: String? = nil
    /// Shows the teacup when nil.
    var icon: String? = nil
    var card = true

    var body: some View {
        if card {
            VStack(alignment: .leading, spacing: 8) {
                symbol.foregroundStyle(selection)
                Text(title).font(.headline)
                if let text { Text(text).foregroundStyle(mutedText) }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(surface, in: RoundedRectangle(cornerRadius: Radius.card))
        } else {
            VStack(spacing: 8) {
                symbol
                Text(title).font(.callout)
            }
            .foregroundStyle(mutedText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 34)
        }
    }

    @ViewBuilder private var symbol: some View {
        if let icon {
            Image(systemName: icon).font(.title2).accessibilityHidden(true)
        } else {
            TeacupMark(size: 32)
        }
    }
}

@MainActor struct MediaCard: View {
    let title: String
    let cover: String?
    let server: Server?
    var release: HomeRelease? = nil
    var externalURL: URL? = nil
    var canPlay = false
    var onOpen: (() -> Void)? = nil
    var onPlay: (() -> Void)? = nil
    @State private var hovered = false

    var body: some View {
        Group {
            if let externalURL {
                Link(destination: externalURL) {
                    VStack(alignment: .leading, spacing: 6) {
                        artwork
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(5)
                                    .background(.black.opacity(0.65), in: Circle())
                                    .padding(7)
                                    .accessibilityHidden(true)
                            }
                        Text(title).font(.callout.weight(.semibold)).foregroundStyle(textColor).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TextLinkButton())
                .help("View \(title) on MusicBrainz (opens in browser)")
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .bottomTrailing) {
                        Button { onOpen?() } label: { artwork }
                            .buttonStyle(.plain)
                            .help(title)
                        if hovered && canPlay, let onPlay {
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
                            .accessibilityLabel("Play \(title)")
                            .help("Play \(title)")
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                        }
                    }
                    .onHover { hovered = $0 }
                    Button { onOpen?() } label: {
                        Text(title).font(.callout.weight(.semibold)).foregroundStyle(textColor).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(TextLinkButton())
                    .help(title)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
        }
    }

    private var artwork: some View {
        RecordArt(id: cover, server: server, release: release, zoomsOnHover: true)
            .aspectRatio(1, contentMode: .fit)
    }
}

struct MacOutput: Equatable {
    let name: String
    let symbol: String

    static func current() -> Self {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let device = number(kAudioHardwarePropertyDefaultOutputDevice, on: system), device != kAudioObjectUnknown else {
            return Self(name: "This Mac", symbol: "laptopcomputer")
        }
        var property = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: result))
        let status = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &result)
        let name = status == noErr ? (result?.takeRetainedValue() as String? ?? "This Mac") : "This Mac"
        let transport = number(kAudioDevicePropertyTransportType, on: device)
        let words = name.lowercased()
        if words.contains("airpods") {
            return Self(name: name, symbol: words.contains("max") ? "airpods.max" : "airpods")
        }
        if ["headphone", "headset", "earphone", "earbud", "buds"].contains(where: words.contains) ||
            number(kAudioDevicePropertyJackIsConnected, on: device, scope: kAudioDevicePropertyScopeOutput) == 1 {
            return Self(name: name, symbol: "headphones")
        }
        if transport == kAudioDeviceTransportTypeAirPlay { return Self(name: name, symbol: "airplay.audio") }
        if transport == kAudioDeviceTransportTypeBuiltIn {
            return Self(name: name, symbol: words.contains("macbook") ? "laptopcomputer" : "desktopcomputer")
        }
        return Self(name: name, symbol: "hifispeaker")
    }

    private static func number(_ selector: AudioObjectPropertySelector, on object: AudioObjectID,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var property = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectHasProperty(object, &property),
              AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}
