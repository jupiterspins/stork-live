// Stork Live: mouth motion computed on the device, with no server. A port of src/local-motion.js.
// A small network (two strided convolutions + two GRU layers) turns 16 kHz speech into the 16 mouth controls, 25 times a second.
// It is a streaming model: feed it sound in pieces of any size and it returns every video frame that has become computable.
// The arithmetic is done with Accelerate (vDSP); the bookkeeping is the JavaScript's, line for line.
import Foundation
import Accelerate

/// The network itself (`Student` in local-motion.js). Not safe to call from two threads at once.
public final class LipModel {
    public static let sampleRate = 16000.0
    public static let mouthControls = 16
    private static let NFFT = 512, WIN = 400, HOP = 160, NMEL = 80, BINS = 257, KM = 16

    /// How many video frames the network looks ahead: its row f is video frame f - lookAhead.
    public let lookAhead: Int
    private let H: Int
    private let fb: [Float], mmu: [Float], msd: [Float], ymu: [Float], ysd: [Float], gain: [Float]
    private let c1w: [Float], c1b: [Float], c2w: [Float], c2b: [Float]
    private let g0wi: [Float], g0wh: [Float], g0bi: [Float], g0bh: [Float], g1wi: [Float], g1wh: [Float], g1bi: [Float], g1bh: [Float], ow: [Float], ob: [Float]
    private let hann: [Float]
    private let dft: vDSP_DFT_Setup

    // streaming state
    private var buf: [Float] = [], base = 0                       // samples not yet fully consumed; base = stream index of buf[0]
    private var mel: [[Float]] = [], melBase = 0, nMel = 0        // normalised mel frames still needed by conv1
    private var c1: [[Float]] = [], c1Base = 0, nC1 = 0, nOut = 0
    private var h1: [Float], h2: [Float]
    // scratch
    private var re = [Float](repeating: 0, count: 512), im = [Float](repeating: 0, count: 512), ore = [Float](repeating: 0, count: 512), oim = [Float](repeating: 0, count: 512)
    private var power = [Float](repeating: 0, count: 257), melSum = [Float](repeating: 0, count: 80)
    private var gi: [Float], gh: [Float]

    /// The weights that ship with the package (assets/motion.json + motion.bin of the web client).
    public static func bundled() throws -> LipModel {
        guard let j = Bundle.module.url(forResource: "motion", withExtension: "json"), let b = Bundle.module.url(forResource: "motion", withExtension: "bin")
        else { throw AvatarPack.LoadError.missing("lip model in the package") }
        return try LipModel(pack: try AvatarPack(manifest: Data(contentsOf: j), blob: Data(contentsOf: b)))
    }

    public init(pack P: AvatarPack) throws {
        let meta = try P.floats("meta")
        guard meta.count >= 2 else { throw AvatarPack.LoadError.badManifest("lip model: meta has fewer than 2 numbers") }
        lookAhead = Int(meta[0]); H = Int(meta[1])
        fb = try P.floats("fb"); mmu = try P.floats("mmu"); msd = try P.floats("msd"); ymu = try P.floats("ymu"); ysd = try P.floats("ysd"); gain = try P.floats("gain")
        c1w = try P.floats("c1w"); c1b = try P.floats("c1b"); c2w = try P.floats("c2w"); c2b = try P.floats("c2b")
        g0wi = try P.floats("g0wi"); g0wh = try P.floats("g0wh"); g0bi = try P.floats("g0bi"); g0bh = try P.floats("g0bh")
        g1wi = try P.floats("g1wi"); g1wh = try P.floats("g1wh"); g1bi = try P.floats("g1bi"); g1bh = try P.floats("g1bh"); ow = try P.floats("ow"); ob = try P.floats("ob")
        let N = LipModel.NMEL, K = LipModel.KM
        guard H > 0, fb.count == N * LipModel.BINS, mmu.count == N, msd.count == N, ymu.count == K, ysd.count == K, gain.count == K,
              c1w.count == 128 * N * 4, c1b.count == 128, c2w.count == 192 * 128 * 4, c2b.count == 192,
              g0wi.count == 3 * H * 192, g0wh.count == 3 * H * H, g0bi.count == 3 * H, g0bh.count == 3 * H,
              g1wi.count == 3 * H * H, g1wh.count == 3 * H * H, g1bi.count == 3 * H, g1bh.count == 3 * H, ow.count == K * H, ob.count == K
        else { throw AvatarPack.LoadError.badManifest("lip model: array sizes are not the ones this client was written for") }
        hann = (0..<LipModel.WIN).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(LipModel.WIN))) }
        guard let s = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(LipModel.NFFT), .FORWARD) else { throw AvatarPack.LoadError.badManifest("lip model: no FFT") }
        dft = s
        h1 = [Float](repeating: 0, count: H); h2 = [Float](repeating: 0, count: H)
        gi = [Float](repeating: 0, count: 3 * H); gh = [Float](repeating: 0, count: 3 * H)
    }

    deinit { vDSP_DFT_DestroySetup(dft) }

    public func reset() {
        buf = []; base = 0; mel = []; melBase = 0; nMel = 0; c1 = []; c1Base = 0; nC1 = 0; nOut = 0
        for i in 0..<H { h1[i] = 0; h2[i] = 0 }
    }

    /// One normalised log-mel frame from buf[off ..< off + 400]
    private func melFrame(_ off: Int) -> [Float] {
        let WIN = LipModel.WIN, N = LipModel.NMEL, B = LipModel.BINS
        buf.withUnsafeBufferPointer { b in vDSP_vmul(b.baseAddress! + off, 1, hann, 1, &re, 1, vDSP_Length(WIN)) }
        for i in WIN..<LipModel.NFFT { re[i] = 0 }
        vDSP_DFT_Execute(dft, re, im, &ore, &oim)                                         // im stays all zeros: the input is real
        ore.withUnsafeMutableBufferPointer { r in oim.withUnsafeMutableBufferPointer { i in
            var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
            vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(B))
        } }
        vDSP_mmul(fb, 1, power, 1, &melSum, 1, vDSP_Length(N), 1, vDSP_Length(B))        // the mel filters, 80 x 257
        var out = [Float](repeating: 0, count: N)
        for m in 0..<N { out[m] = Float((log(Double(max(melSum[m], 1e-5))) - Double(mmu[m])) / Double(msd[m])) }
        return out
    }

    /// Kernel 4 over 4 queued frames -> one output frame, SiLU
    private func conv(_ frames: ArraySlice<[Float]>, _ W: [Float], _ b: [Float], _ cin: Int, _ cout: Int) -> [Float] {
        var x = [Float](repeating: 0, count: cin * 4)                                      // laid out as the weights are: channel, then tap
        for (k, f) in frames.enumerated() { for c in 0..<cin { x[c * 4 + k] = f[c] } }
        var out = [Float](repeating: 0, count: cout)
        vDSP_mmul(W, 1, x, 1, &out, 1, vDSP_Length(cout), 1, vDSP_Length(cin * 4))
        for o in 0..<cout { let s = Double(out[o] + b[o]); out[o] = Float(s / (1 + exp(-s))) }
        return out
    }

    /// PyTorch gate order: reset, update, new
    private func gru(_ x: [Float], _ h: inout [Float], _ Wi: [Float], _ Wh: [Float], _ bi: [Float], _ bh: [Float], _ nin: Int) {
        let H = self.H
        vDSP_mmul(Wi, 1, x, 1, &gi, 1, vDSP_Length(3 * H), 1, vDSP_Length(nin)); vDSP_vadd(gi, 1, bi, 1, &gi, 1, vDSP_Length(3 * H))
        vDSP_mmul(Wh, 1, h, 1, &gh, 1, vDSP_Length(3 * H), 1, vDSP_Length(H)); vDSP_vadd(gh, 1, bh, 1, &gh, 1, vDSP_Length(3 * H))
        for j in 0..<H {
            let r = 1 / (1 + exp(-Double(gi[j] + gh[j]))), z = 1 / (1 + exp(-Double(gi[H + j] + gh[H + j]))), n = tanh(Double(gi[2 * H + j]) + r * Double(gh[2 * H + j]))
            h[j] = Float((1 - z) * n + z * Double(h[j]))
        }
    }

    /// Feed the next piece of 16 kHz mono sound (any length). Returns every video frame that became computable: its number and its 16 mouth controls.
    public func push(_ pcm: [Float]) -> [(frame: Int, controls: [Float])] {
        let HOP = LipModel.HOP, WIN = LipModel.WIN, KM = LipModel.KM
        buf.append(contentsOf: pcm)
        var res: [(frame: Int, controls: [Float])] = []
        while nMel * HOP + WIN <= base + buf.count { mel.append(melFrame(nMel * HOP - base)); nMel += 1 }             // mel frame t = samples [160 t, 160 t + 400)
        while nC1 * 2 + 4 <= nMel { let i = nC1 * 2 - melBase; c1.append(conv(mel[i..<(i + 4)], c1w, c1b, LipModel.NMEL, 128)); nC1 += 1 }   // conv1 j = mel 2j .. 2j+3
        var d = nC1 * 2 - melBase; if d > 0 { mel.removeFirst(d); melBase += d }
        while nOut * 2 + 4 <= nC1 {                                                                                    // conv2 f = conv1 2f .. 2f+3
            let i = nOut * 2 - c1Base, x = conv(c1[i..<(i + 4)], c2w, c2b, 128, 192)
            gru(x, &h1, g0wi, g0wh, g0bi, g0bh, 192); gru(h1, &h2, g1wi, g1wh, g1bi, g1bh, H)
            var y = [Float](repeating: 0, count: KM)
            vDSP_mmul(ow, 1, h2, 1, &y, 1, vDSP_Length(KM), 1, vDSP_Length(H))
            for o in 0..<KM { y[o] = Float(Double(ymu[o]) + Double(gain[o]) * Double(y[o] + ob[o]) * Double(ysd[o])) }
            let frame = nOut - lookAhead; if frame >= 0 { res.append((frame, y)) }; nOut += 1                          // network row f is video frame f - lookAhead
        }
        d = nOut * 2 - c1Base; if d > 0 { c1.removeFirst(d); c1Base += d }
        let keep = max(0, min(buf.count, nMel * HOP - base)); if keep > 0 { buf.removeFirst(keep); base += keep }
        return res
    }
}

/// A motion source (`LocalMotion` in local-motion.js): the network plus the silence gate that holds the mouth at rest when nobody is speaking.
/// Nothing leaves the device.
public final class LocalMotion {
    public let model: LipModel
    private let rest: [Float]?
    private var rms: [Double] = [], rmsBase = 0, acc: [Float] = [], gate = 0.0    // rms[i] is the loudness of 40 ms frame rmsBase + i

    /// Loudness (RMS of a 40 ms frame) above which the silence gate lets the mouth move. The web client's 0.012 by default; lower it for quiet
    /// sound (tapped call audio), raise it for a noisy line. Set it between pushes, from the thread that pushes.
    public var silenceThreshold: Double = 0.012
    /// Multiplies every sample before the network and the gate see it. 1 by default.
    public var inputGain: Float = 1

    /// Seconds the sound must be held back so that the lips and the voice line up.
    public var delay: Double { Double(model.lookAhead * 40 + 75 + 60) / 1000 }

    /// `rest`: the first presenter's resting mouth (16 controls); with nil the gate is off.
    public init(model: LipModel, rest: [Float]?) { self.model = model; self.rest = rest }

    /// The bundled network with the bundled resting mouth: what the web client runs by default.
    public static func bundled() throws -> LocalMotion {
        LocalMotion(model: try LipModel.bundled(), rest: try IdleDriver.bundledIdle().floats("rest"))
    }

    /// Start a new stream.
    public func open() { model.reset(); rms = []; rmsBase = 0; acc = []; gate = 0 }

    /// Feed 16 kHz mono sound. Returns the first new frame's number and 16 controls per new frame, or nil when no frame became computable.
    public func push(_ pcm: [Float]) -> (firstFrame: Int, controls: [Float])? {
        let KM = LipModel.mouthControls
        let pcm = inputGain == 1 ? pcm : pcm.map { $0 * inputGain }
        // loudness per 40 ms frame, for the silence gate (same rule as the server: speech within 2 frames back / 3 ahead opens it at once)
        acc.append(contentsOf: pcm); var o = 0
        while o + 640 <= acc.count { var s = 0.0; for i in 0..<640 { s += Double(acc[o + i]) * Double(acc[o + i]) }; rms.append((s / 640).squareRoot()); o += 640 }
        if o > 0 { acc.removeFirst(o) }
        let out = model.push(pcm); if out.isEmpty { return nil }
        var v = [Float](repeating: 0, count: out.count * KM)
        for (i, e) in out.enumerated() {
            var y = e.controls; let f = e.frame
            if let rest = rest {
                var loud = 0.0; var k = max(rmsBase, f - 2); while k < min(rmsBase + rms.count, f + 4) { loud = max(loud, rms[k - rmsBase]); k += 1 }
                let tgt = loud > silenceThreshold ? 1.0 : 0.0; gate = tgt > gate ? tgt : max(0, gate - 0.17)
                for j in 0..<KM { y[j] = Float(Double(rest[j]) + gate * (Double(y[j]) - Double(rest[j]))) }
            }
            for j in 0..<KM { v[i * KM + j] = y[j] }
        }
        // loudness older than the newest frame can use is dropped, so a long stream does not grow (the JavaScript keeps it all)
        let drop = min(rms.count, out[out.count - 1].frame - 2 - rmsBase); if drop > 256 { rms.removeFirst(drop); rmsBase += drop }
        return (out[0].frame, v)
    }
}
