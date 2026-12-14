import Foundation
import OSLog

/// Decides when a play counts as a listen, by the usual scrobbling rule: half the track or four
/// minutes, whichever comes first, for tracks longer than thirty seconds.
struct ListenTracker: Sendable {
    private enum State: Sendable {
        case tracking(listened: Double, lastPosition: Double?)
        case submitted(listened: Double)
    }

    private var state: State = .tracking(listened: 0, lastPosition: nil)

    var listened: Double {
        switch state {
        case .tracking(let listened, _), .submitted(let listened): listened
        }
    }

    var isSubmitted: Bool {
        if case .submitted = state { return true }
        return false
    }

    /// Follows the playback clock. Returns true once, when the play first counts as a listen.
    mutating func advance(to position: Double, length: Double, playing: Bool) -> Bool {
        guard case .tracking(var listened, let lastPosition) = state else { return false }
        guard position.isFinite, position >= 0 else { return false }
        if playing, let lastPosition {
            let step = position - lastPosition
            // Seeks and clock resets move the position without anything being heard.
            if step > 0, step <= 5 { listened += step }
        }
        let eligible = !length.isNaN && (length <= 0 || length > 30)
        let threshold = length > 0 ? min(length / 2, 240) : 240
        if playing, lastPosition != nil, eligible, listened >= threshold {
            state = .submitted(listened: listened)
            return true
        }
        state = .tracking(listened: listened, lastPosition: position)
        return false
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
