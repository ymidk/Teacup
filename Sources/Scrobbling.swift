import Foundation
import OSLog

/// Decides when a play counts as a listen, by the usual scrobbling rule: half the track or four
/// minutes, whichever comes first, for tracks longer than thirty seconds.
struct ListenTracker {
    private(set) var listened = 0.0
    private var submitted = false
    private var lastPosition: Double?

    /// Follows the playback clock. Returns true once, when the play first counts as a listen.
    mutating func advance(to position: Double, length: Double, playing: Bool) -> Bool {
        defer { lastPosition = position }
        guard playing, let lastPosition else { return false }
        let step = position - lastPosition
        // Seeks and clock resets move the position without anything being heard.
        if step > 0, step <= 5 { listened += step }
        guard !submitted, length <= 0 || length > 30 else { return false }
        guard listened >= (length > 0 ? min(length / 2, 240) : 240) else { return false }
        submitted = true
        return true
    }
}

extension Server {
    /// Tells the server a track started (`submission` false) or counted as a listen. A listen updates
    /// the server's play counts and is passed on to any service the server forwards plays to.
    func scrobble(_ id: String, submission: Bool, at time: Date = .now) async {
        var parameters = ["id": id, "submission": submission ? "true" : "false"]
        if submission { parameters["time"] = String(Int64(time.timeIntervalSince1970 * 1_000)) }
        do {
            _ = try await request("scrobble", parameters)
        } catch {
            Logger(subsystem: "local.teacup.player", category: "server")
                .notice("Couldn’t report a play to the server. Error \((error as NSError).code, privacy: .public).")
        }
    }
}
