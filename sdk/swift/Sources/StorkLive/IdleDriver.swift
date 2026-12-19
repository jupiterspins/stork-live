// What keeps the avatar alive before, between and after speech: the resting mouth, blinks, and the head movement.
// A port of the per-frame part of `_tick` and of `_headPose` in src/stork-live.js. One call to `tick` is one video frame (25 a second).
import Foundation

/// How the head moves while the avatar is silent. While sound is heard she moves like a speaker in every mode.
public enum StorkLiveIdle: String, Sendable, CaseIterable {
    /// A slow, small sway and breathing (the default).
    case natural
    /// The head holds still; she only breathes and blinks.
    case still
    /// The speaking head movement all the time, as before 0.2.1.
    case track
}

/// Where the conversation is, for the face's silent behaviour. Sound that is heard always moves her like a speaker.
public enum StorkLiveConversationState: String, Sendable, CaseIterable {
    /// Nobody is talking: the silent movement chosen by `idle` (the default).
    case idle
    /// The person is talking: she faces the camera and now and then nods a little, sometimes with a slight widening of the eyes.
    case listening
    /// The agent is working on a reply: a brief glance aside, now and then.
    case thinking
    /// She is speaking: the head follows heard sound (as `idle` does while sound is heard).
    case speaking
}

struct IdleDriver {
    static let fps = 25.0

    let KM: Int, KE: Int
    private let rest: [Float], eyeOpen: [Float], eyeClosed: [Float], head: [Float], nHead: Int
    // An avatar other than the first presenter carries a translation table: motion is always made for the first presenter's controls.
    private let rt: (W: [Float], pm: [Float], gain: [Float], mean: [Float])?
    private var blend = 0.0, lastMouth: [Float], nextBlink = 40, headI: Int
    private var random: () -> Double
    private(set) var bs: [Float]
    /// How the head moves while she is silent.
    var idle: StorkLiveIdle = .natural
    // The track in idle.bin is a presenter's real head movement while TALKING. Played while the avatar is silent it looks like a person
    // speaking with the mouth shut, so it is used only while sound is heard; between sentences the head settles on the track's average pose.
    private var headMean = [Double](repeating: 0, count: 7), headSd = [Double](repeating: 0, count: 7)
    private var sway: [(k: Int, w: Double, ph: Double)] = []
    private(set) var talk = 0.0
    /// Where the conversation is; changes only her silent behaviour.
    var conversation: StorkLiveConversationState = .idle { didSet { if conversation != oldValue { stateChanged = true } } }
    /// Nods and glances (off under Reduce Motion).
    var gesturesEnabled = true
    private var stateChanged = false
    // gestures: a nod is a pitch bump; a glance eases the head aside and back; the eyes may widen a little with a nod
    private var nodStart = -1, nodLen = 16, nodAmp = 0.0, nodDouble = false, widen = 0.0
    private var nextNod = 0, lastGesture = -1000, nodAsked = false
    private var glance = 0.0, glanceTarget = 0.0, glanceUntil = -1, nextGlance = 0
    private var focus = 1.0                                 // sway amplitude multiplier: smaller while listening (toward the camera)
    /// Fewest frames between two gestures (1.5 s).
    static let gestureGap = 38

    /// The idle assets that ship with the package (assets/idle.json + idle.bin of the web client).
    static func bundledIdle() throws -> AvatarPack {
        guard let j = Bundle.module.url(forResource: "idle", withExtension: "json"), let b = Bundle.module.url(forResource: "idle", withExtension: "bin")
        else { throw AvatarPack.LoadError.missing("idle assets in the package") }
        return try AvatarPack(manifest: Data(contentsOf: j), blob: Data(contentsOf: b))
    }

    init(avatar A: AvatarPack, idle: AvatarPack, mouthControls: Int, random: @escaping () -> Double = { Double.random(in: 0..<1) }) throws {
        KM = mouthControls
        rest = A.has("rt_rest") ? try A.floats("rt_rest") : try idle.floats("rest")
        eyeOpen = A.has("rt_eye_open") ? try A.floats("rt_eye_open") : try idle.floats("eye_open")
        eyeClosed = A.has("rt_eye_closed") ? try A.floats("rt_eye_closed") : try idle.floats("eye_closed")
        KE = eyeOpen.count
        head = try idle.floats("head"); nHead = try idle.shape("head")[0]
        guard rest.count >= KM, eyeClosed.count >= KE, head.count >= nHead * 7, nHead > 0 else { throw AvatarPack.LoadError.badManifest("idle assets do not fit this avatar") }
        if A.has("rt_W") {
            let W = try A.floats("rt_W"), pm = try A.floats("rt_pred_mean"), gain = try A.floats("rt_gain"), mean = try A.floats("rt_mean")
            guard W.count >= KM * KM + KM, pm.count >= KM, gain.count >= KM, mean.count >= KM else { throw AvatarPack.LoadError.badManifest("translation table is too small") }
            rt = (W, pm, gain, mean)
        } else { rt = nil }
        lastMouth = Array(rest.prefix(KM))
        bs = [Float](repeating: 0, count: KM + KE)
        self.random = random
        headI = Int((random() * Double(nHead - 600)).rounded(.down)); if headI < 0 || headI >= nHead { headI = 0 }
        for i in 0..<nHead { for k in 0..<7 { headMean[k] += Double(head[i * 7 + k]) / Double(nHead) } }
        for i in 0..<nHead { for k in 0..<7 { headSd[k] += pow(Double(head[i * 7 + k]) - headMean[k], 2) / Double(nHead) } }
        for k in 0..<7 { headSd[k] = headSd[k].squareRoot() }
        // slow sway: per channel, three sines with periods of 6 to 23 seconds and random phases
        for k in 0..<7 { for _ in 0..<3 { sway.append((k, 2 * Double.pi / (6 + random() * 17) / IdleDriver.fps, random() * 6.3)) } }
    }

    /// First presenter's mouth controls -> this avatar's.
    private func retarget(_ m: [Float]) -> [Float] {
        guard let rt = rt else { return m }
        var o = [Float](repeating: 0, count: KM)
        for j in 0..<KM {
            var s = Double(rt.W[KM * KM + j]); for i in 0..<KM { s += Double(m[i]) * Double(rt.W[i * KM + j]) }
            o[j] = Float(Double(rt.mean[j]) + (s - Double(rt.pm[j])) * Double(rt.gain[j]))
        }
        return o
    }

    /// Frame number `i` since the avatar started. `mouth`: the speech frame due now (the first presenter's mouth controls), or nil when there is none.
    /// `heard`: sound is being heard now (held 0.6 s over short pauses by the caller). Returns the controls and the 7 head-pose numbers to draw.
    mutating func tick(_ i: Int, mouth: [Float]?, heard: Bool = false) -> (bs: [Float], pose: [Float]) {
        // mouth: the speech frame due now if it has arrived, else ease back to rest
        if let m = mouth, m.count >= KM { lastMouth = retarget(m); blend = min(1, blend + 0.34) } else { blend = max(0, blend - 0.2) }
        for j in 0..<KM { bs[j] = Float(Double(rest[j]) + blend * (Double(lastMouth[j]) - Double(rest[j]))) }
        // eyes: a blink is four frames (closing, closed, opening, nearly open), every 2.5 to 5 seconds
        let b = i - nextBlink, w = b >= 0 && b < 4 ? [0.55, 1, 0.75, 0.25][b] : 0.0
        if b >= 4 { nextBlink = i + 62 + Int((random() * 63).rounded(.down)) }
        let g = gestures(i, heard: heard)
        let ew = w > 0 ? w : -0.12 * g.widen                                     // a slight widening (past "open") never during a blink
        for k in 0..<KE { bs[KM + k] = Float(Double(eyeOpen[k]) + ew * (Double(eyeClosed[k]) - Double(eyeOpen[k]))) }
        // head: a looping track of real head movement while talking; a slow sway or stillness while silent
        headI = headI + 1 < nHead ? headI + 1 : min(50, nHead - 1)
        var pose = headPose(i, heard: heard)
        if g.pitch != 0 || g.yaw != 0 {
            let quiet = 1 - talk * talk * (3 - 2 * talk)                          // gestures fade out while she speaks
            pose[0] += Float(g.pitch * quiet); pose[1] += Float(g.yaw * quiet)
        }
        return (bs, pose)
    }

    /// Asks for one nod at the next moment the rate limit allows (while listening or idle).
    mutating func nod() { nodAsked = true }

    /// The listening nods and the thinking glances for frame `i`: pitch and yaw to add, and how much the eyes widen (0 to 1).
    private mutating func gestures(_ i: Int, heard: Bool) -> (pitch: Double, yaw: Double, widen: Double) {
        let state = conversation
        if stateChanged {
            stateChanged = false
            nextNod = i + 25 + Int(random() * 50)                                   // the first nod 1 to 3 s into listening
            nextGlance = i + 4 + Int(random() * 8)                                  // the first glance soon after thinking starts
            if state != .thinking { glanceUntil = -1 }
        }
        focus += ((state == .listening ? 0.45 : 1.0) - focus) * 0.05
        guard gesturesEnabled else { nodStart = -1; nodAsked = false; glanceTarget = 0; glance += (0 - glance) * 0.15; return (0, glance, 0) }
        // nods: while listening at random, rate-limited; or when asked
        let free = nodStart < 0 && i - lastGesture >= IdleDriver.gestureGap && !heard
        if free && (nodAsked || (state == .listening && i >= nextNod)) {
            nodStart = i; nodLen = 13 + Int(random() * 7); nodAmp = (0.7 + 0.6 * random()) * headSd[0]
            nodDouble = random() < 0.3; widen = random() < 0.4 ? 1 : 0
            nextNod = i + 62 + Int(random() * 113)                                  // 2.5 to 7 s apart
            nodAsked = false
        }
        var pitch = 0.0, wid = 0.0
        if nodStart >= 0 {
            let total = nodDouble ? nodLen * 2 - 3 : nodLen, k = i - nodStart
            if k >= total { nodStart = -1; lastGesture = i }
            else {
                let u = Double(k % nodLen) / Double(nodLen), second = k >= nodLen
                let bump = sin(Double.pi * u); pitch = nodAmp * bump * bump * (second ? 0.6 : 1)
                wid = widen * sin(Double.pi * Double(k) / Double(total))
            }
        }
        // glances: while thinking, aside for about a second, every 2.5 to 5 s
        if state == .thinking, i >= nextGlance, glanceUntil < i, i - lastGesture >= IdleDriver.gestureGap / 2 {
            glanceTarget = (random() < 0.5 ? -1 : 1) * (1.2 + 0.6 * random()) * headSd[1]
            glanceUntil = i + 20 + Int(random() * 15)
            nextGlance = glanceUntil + 62 + Int(random() * 63)
        }
        if glanceUntil >= 0, i > glanceUntil || state != .thinking { glanceTarget = 0; if abs(glance) < 1e-4 { glanceUntil = -1; lastGesture = i } }
        glance += (glanceTarget - glance) * 0.15
        return (pitch, glance, wid)
    }

    // Drawing between the 25-a-second steps (0.2.2, as the web client): `step` runs once per 40 ms step (blinks, head pose),
    // `frame` once per drawn frame (up to 60 a second) and blends the last two head poses, the blink and the mouth by where the
    // moment falls. The head is drawn 40 ms behind, which nobody sees, and no longer moves in steps.
    // The conversation gestures (listening nods, thinking glances, the eyes widening with a nod) are worked out per step as in `tick`
    // and blended with the head the same way.
    private var poseA = [Float](repeating: 0, count: 7), poseB = [Float](repeating: 0, count: 7), stepped = false
    private var widenA = 0.0, widenB = 0.0

    mutating func step(_ i: Int, heard: Bool) {
        if i - nextBlink >= 4 { nextBlink = i + 62 + Int((random() * 63).rounded(.down)) }
        let g = gestures(i, heard: heard)
        headI = headI + 1 < nHead ? headI + 1 : min(50, nHead - 1)
        var p = headPose(i, heard: heard)
        if g.pitch != 0 || g.yaw != 0 {
            let quiet = 1 - talk * talk * (3 - 2 * talk)                          // gestures fade out while she speaks
            p[0] += Float(g.pitch * quiet); p[1] += Float(g.yaw * quiet)
        }
        poseA = stepped ? poseB : p; poseB = p
        widenA = stepped ? widenB : g.widen; widenB = g.widen; stepped = true
    }

    /// `fr`: how far this moment is past step `i` (0 to 1). `mouth`: the (smoothed) mouth now, or nil. `dt`: milliseconds since the last drawn frame.
    mutating func frame(_ i: Int, _ fr: Double, mouth: [Float]?, dt: Double) -> (bs: [Float], pose: [Float]) {
        let k = dt / 40
        if let m = mouth, m.count >= KM { lastMouth = retarget(m); blend = min(1, blend + 0.34 * k) } else { blend = max(0, blend - 0.2 * k) }
        for j in 0..<KM { bs[j] = Float(Double(rest[j]) + blend * (Double(lastMouth[j]) - Double(rest[j]))) }
        let nb = nextBlink, wb = { (n: Int) -> Double in let b = n - nb; return b >= 0 && b < 4 ? [0.55, 1, 0.75, 0.25][b] : 0 }
        let w = wb(i) + fr * (wb(i + 1) - wb(i)), wid = widenA + fr * (widenB - widenA)
        let ew = w > 0 ? w : -0.12 * wid                                         // a slight widening (past "open") never during a blink
        for q in 0..<KE { bs[KM + q] = Float(Double(eyeOpen[q]) + ew * (Double(eyeClosed[q]) - Double(eyeOpen[q]))) }
        var pose = [Float](repeating: 0, count: 7)
        for q in 0..<7 { pose[q] = poseA[q] + Float(fr) * (poseB[q] - poseA[q]) }
        return (bs, pose)
    }

    private mutating func headPose(_ i: Int, heard: Bool) -> [Float] {
        let tr = head[(headI * 7)..<(headI * 7 + 7)]
        if idle == .track { return Array(tr) }
        let target = heard ? 1.0 : 0.0
        talk += (target - talk) * (heard ? 0.07 : 0.035)                       // about 0.6 s into talking, 1.2 s back to listening
        let t = talk * talk * (3 - 2 * talk)                                   // eased
        // breathing: about 15 breaths a minute, a fraction of a degree of pitch and a little rise
        let br = sin(2 * Double.pi * 0.25 * Double(i) / IdleDriver.fps)
        let still = idle == .still, amp = still ? 0 : 0.18 * focus             // sway at 18% of the talking movement (less while listening)
        var p = headMean
        if amp > 0 { for s in sway { p[s.k] += amp * headSd[s.k] * 0.8 * sin(s.w * Double(i) + s.ph) } }
        p[0] += br * 0.012 * (still ? 0.6 : 1); p[4] += br * 0.006 * (still ? 0.6 : 1)
        var out = [Float](repeating: 0, count: 7)
        for k in 0..<7 { out[k] = Float(p[k] + t * (Double(tr[tr.startIndex + k]) - p[k])) }
        return out
    }
}
