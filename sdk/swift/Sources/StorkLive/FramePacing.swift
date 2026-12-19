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

    /// A fresh start (a new avatar, back from the background, drawing again after a pause): misses and refused draws are forgotten,
    /// and misses are not counted until `now + grace`.
    mutating func reset(_ now: Double) { missed = 0; behind = 0; startGrace(now) }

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

/// The view's clock: the avatar's motion steps 25 times a second; pictures are drawn at the rate `FramePacing` asks for.
///
/// The display link runs at `displayRate` (at least 60 a second) whatever that rate is, and this decides in code which of its callbacks
/// draw: a display link asked for 25 or 30 runs at a whole fraction of the screen's refresh (24 on a 120 Hz screen, 20 on 60 Hz) and
/// would never visit some steps. Every callback goes through the step bookkeeping (the spoken-frame count, the lip counters, blinks,
/// head, gestures), drawn or not, as the web client does since 0.2.4; a callback that comes after more than one step (a hitch, a
/// slower display link) stands for each step it passed, up to a second's worth.
struct FrameClock {
    static let fps = 25.0
    /// Most steps one callback stands for (a longer gap is a pause; what was spoken in it is counted up to this).
    static let maxSteps = 25

    private(set) var t0 = 0.0, shown = -1
    private var lastDraw = -Double.infinity
    /// Whether a picture has been drawn in the current step.
    private(set) var stepDrawn = false

    struct Tick {
        /// The step at this moment and how far into it (0..<1).
        var i: Int, fr: Double
        /// The first callback of step `i`.
        var newStep: Bool
        /// Steps since the step before (0 on a callback inside the same step, 1 normally, 2 or more after a gap; -1 for the very first).
        var gap: Int
        /// Steps this callback stands for: 0 inside the same step, else 1 plus the steps passed without a callback (at most `maxSteps`).
        var steps: Int
        /// Whether to draw a picture on this callback.
        var draw: Bool
        /// The picture drawn now is the first of step `i`.
        var firstOfStep: Bool
    }

    /// The display link's own rate for a view drawing at most `maxFPS` a second: at least 60, so that every 40 ms step is visited.
    static func displayRate(maxFPS: Int) -> Int { max(60, min(120, maxFPS)) }

    /// A new time line from `t0` (a new avatar).
    mutating func restart(_ t0: Double) { self.t0 = t0; resync() }
    /// Drawing again after a pause (background, off screen): the next callback starts afresh, so the pause is neither a gap nor counted.
    mutating func resync() { shown = -1; lastDraw = -Double.infinity; stepDrawn = false }

    /// One display-link callback at `now`. `fps`: the rate to draw at (25 means one picture per step, the first callback of each);
    /// `everyStep`: draw at least the first callback of every step (recordings want one picture per step).
    mutating func tick(now: Double, fps: Int, everyStep: Bool = false) -> Tick {
        let x = (now - t0) * FrameClock.fps, i = Int(x.rounded(.down)), fr = x - Double(i)
        let newStep = i != shown
        let gap = shown >= 0 ? i - shown : -1
        let steps = !newStep ? 0 : gap < 1 ? 1 : min(FrameClock.maxSteps, gap)
        if newStep { shown = i; stepDrawn = false }
        var draw: Bool
        if fps == 25 { draw = !stepDrawn }                                                      // one picture per step
        else { draw = now - lastDraw >= 1 / Double(max(1, fps)) - 0.002 }                       // the web client's rule: 2 ms early is in time
        if everyStep && !stepDrawn { draw = true }
        return Tick(i: i, fr: fr, newStep: newStep, gap: gap, steps: steps, draw: draw, firstOfStep: draw && !stepDrawn)
    }

    /// A picture was handed to the display at `now`.
    mutating func drew(_ now: Double) { lastDraw = now; stepDrawn = true }
}
