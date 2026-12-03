// What keeps the avatar alive before, between and after speech: the resting mouth, blinks, and a looping track of real head movement.
// A port of the per-frame part of `_tick` in src/stork-live.js. One call to `tick` is one video frame (25 a second).
import Foundation

struct IdleDriver {
    static let fps = 25.0

    let KM: Int, KE: Int
    private let rest: [Float], eyeOpen: [Float], eyeClosed: [Float], head: [Float], nHead: Int
    // An avatar other than the first presenter carries a translation table: motion is always made for the first presenter's controls.
    private let rt: (W: [Float], pm: [Float], gain: [Float], mean: [Float])?
    private var blend = 0.0, lastMouth: [Float], nextBlink = 40, headI: Int
    private var random: () -> Double
    private(set) var bs: [Float]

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
    /// Returns the controls and the 7 head-pose numbers to draw.
    mutating func tick(_ i: Int, mouth: [Float]?) -> (bs: [Float], pose: [Float]) {
        // mouth: the speech frame due now if it has arrived, else ease back to rest
        if let m = mouth, m.count >= KM { lastMouth = retarget(m); blend = min(1, blend + 0.34) } else { blend = max(0, blend - 0.2) }
        for j in 0..<KM { bs[j] = Float(Double(rest[j]) + blend * (Double(lastMouth[j]) - Double(rest[j]))) }
        // eyes: a blink is four frames (closing, closed, opening, nearly open), every 2.5 to 5 seconds
        let b = i - nextBlink, w = b >= 0 && b < 4 ? [0.55, 1, 0.75, 0.25][b] : 0.0
        if b >= 4 { nextBlink = i + 62 + Int((random() * 63).rounded(.down)) }
        for k in 0..<KE { bs[KM + k] = Float(Double(eyeOpen[k]) + w * (Double(eyeClosed[k]) - Double(eyeOpen[k]))) }
        // head: a looping track of real head movement
        headI = headI + 1 < nHead ? headI + 1 : min(50, nHead - 1)
        return (bs, Array(head[(headI * 7)..<(headI * 7 + 7)]))
    }
}
