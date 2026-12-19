// How many frames a second the view asks for: the upstream 0.2.2 fallback for a device that misses 40 ms steps (30 a second after two
// misses, one frame per step after six), combined with the 0.3 cap for a hot device or Low Power Mode as min(cap, fallback).
//
// A miss is a gap of 2 to 5 steps between two drawn steps (a longer gap is a pause, not slowness). Misses are ignored for `grace` seconds
// after the avatar loads, after the app comes back from the background and after the device cools down (start-up hitches are not
// slowness), and while the rate is capped below 25 on purpose (skipping steps is expected then). Every `decay` seconds without a miss one
// miss is forgotten, so a device that had a bad moment climbs back to the full rate.
import Foundation

struct FramePacing {
    static let grace = 3.0, decay = 10.0
    /// Draws the graphics chip refused in a row before the rate drops to 30.
    static let behindLimit = 30

    private(set) var missed = 0
    private var graceUntil = -Double.infinity, lastChange = 0.0, behind = 0

    /// Misses are not counted until `now + grace`.
    mutating func startGrace(_ now: Double) { graceUntil = now + FramePacing.grace; lastChange = now }

    /// A new step was drawn `gap` steps after the previous one. `counting`: false while the rate is capped below 25 on purpose.
    /// Returns true when the rate to ask for has changed.
    mutating func stepped(gap: Int, now: Double, counting: Bool = true) -> Bool {
        let before = fallback
        if counting, now >= graceUntil, (2...5).contains(gap) { missed += 1; lastChange = now }
        else if missed > 0, now - lastChange >= FramePacing.decay { missed -= 1; lastChange = now }
        return fallback != before
    }

    /// The graphics chip refused a frame (three already waiting). Returns true when the rate to ask for has changed.
    mutating func refused(now: Double) -> Bool {
        guard now >= graceUntil else { return false }
        behind += 1
        guard behind > FramePacing.behindLimit else { return false }
        behind = 0
        let before = fallback
        missed = max(missed, 2); lastChange = now
        return fallback != before
    }

    /// The cap the misses impose: nil (none), 30, or 25 (one frame per step).
    var fallback: Int? { missed >= 6 ? 25 : missed >= 2 ? 30 : nil }

    /// The rate to ask for: `maxFPS` (25…120), at most the fallback, and at most `degradedFPS` while degraded.
    func target(maxFPS: Int, degraded: Bool, degradedFPS: Int) -> Int {
        var fps = max(25, min(120, maxFPS))
        if let f = fallback { fps = min(fps, f) }
        if degraded { fps = min(fps, max(1, degradedFPS)) }
        return fps
    }
}
