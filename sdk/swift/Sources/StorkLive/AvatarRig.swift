// The processor's share of a frame, as in src/gpu.js `frame()` and src/order.js:
// the head transform, 478 mesh vertices (+ skirt), ~930 triangle frames, 24 blend weights, one depth per Gaussian, and the back-to-front sort.
//
// JavaScript computes in doubles and stores into Float32Array. Every store below rounds to Float at the same place,
// so the numbers handed to the graphics chip (and the draw order) match the web client's.
import Foundation

final class AvatarRig {
    // sizes
    let SIZE: Int, C: Double, D: Double, fps: Double, zdim: Int
    let NF: Int, NR: Int, N: Int, K: Int, NA: Int, KM: Int, KE: Int, NB: Int, NV: Int, NT: Int
    let skirt: Double, nSk: Int
    // small copies of the avatar's arrays
    private let rigMean: [Float], rigLower: [Int32], rigEyes: [Int32], rigBm: [Float], rigBe: [Float], rigStd: [Float], tri: [Int32]
    private let W0: [Float], b0: [Float], W1: [Float], b1: [Float], W2: [Float], b2: [Float], Bscale: [Float], skIdx: [Int32]
    // what the draw order needs
    private let tid: [Int32], bary: [Float], fOff: [Float], rPos: [Float], rW: [Float], act: [Int32], Bz: [Int8]
    // scratch
    private var can: [Float], V: [Float], zs: [Float], keys: [UInt16], counts: [UInt32], cond: [Float], c2: [Float]
    private(set) var ck: [Float]                 // 96 x vec4: blend weight x scale, per blend set and attribute slot
    private(set) var R = [Float](repeating: 0, count: 9)   // row-major, as in gpu.js
    private(set) var sc: Double = 1, twx: Double = 0, twy: Double = 0, twz: Double = 0

    init(pack A: AvatarPack) throws {
        let meta = try A.floats("meta")
        guard meta.count >= 7 else { throw AvatarPack.LoadError.badManifest("meta has fewer than 7 numbers") }
        SIZE = Int(meta[0]); C = Double(meta[1]); D = Double(meta[2]); fps = Double(meta[3]); zdim = Int(meta[4]); NF = Int(meta[5]); NR = Int(meta[6]); N = NF + NR
        let bqShape = try A.shape("Bq")
        K = bqShape[1]
        act = try A.int32s("act"); NA = act.count
        KM = try A.shape("rig_Bm")[0]; KE = try A.shape("rig_Be")[0]; NB = KM + KE; NV = try A.shape("rig_mean")[0]; NT = try A.shape("tri")[0]
        rigMean = try A.floats("rig_mean"); rigLower = try A.int32s("rig_lower"); rigEyes = try A.int32s("rig_eyes")
        rigBm = try A.floats("rig_Bm"); rigBe = try A.floats("rig_Be"); rigStd = try A.floats("rig_std"); tri = try A.int32s("tri")
        W0 = try A.floats("W0"); b0 = try A.floats("b0"); W1 = try A.floats("W1"); b1 = try A.floats("b1"); W2 = try A.floats("W2"); b2 = try A.floats("b2"); Bscale = try A.floats("Bscale")
        skirt = meta.count > 7 ? Double(meta[7]) : 0
        skIdx = A.has("skirt_idx") ? try A.int32s("skirt_idx") : []
        nSk = skirt > 0 ? skIdx.count : 0
        tid = try A.int32s("tid"); bary = try A.floats("bary"); fOff = try A.floats("f_off"); rPos = try A.floats("r_pos"); rW = try A.floats("r_w")
        // depth offsets only (one byte per blend set per moving Gaussian), for the draw order
        let Bq = try A.int8s("Bq")
        var bz = [Int8](repeating: 0, count: NA * K)
        for n in 0..<NA { for k in 0..<K { bz[n * K + k] = Bq[(n * K + k) * 14 + 2] } }
        Bz = bz
        can = [Float](repeating: 0, count: NV * 3); V = [Float](repeating: 0, count: (NV + nSk) * 3); zs = [Float](repeating: 0, count: N)
        keys = [UInt16](repeating: 0, count: N); counts = [UInt32](repeating: 0, count: 65536)
        cond = [Float](repeating: 0, count: NB + 7 + zdim); ck = [Float](repeating: 0, count: 96 * 4); c2 = [Float](repeating: 0, count: K)
        // the checks the web client leaves to the browser (a bad index there reads `undefined`; here it would read outside the array)
        guard rigStd.count >= NB, rigBm.count >= KM * rigLower.count * 3, rigBe.count >= KE * rigEyes.count * 3, Bscale.count >= K * 14, K * 16 <= ck.count,
              tid.count >= NF, bary.count >= NF * 3, fOff.count >= NF * 3, rPos.count >= NR * 3, rW.count >= NR
        else { throw AvatarPack.LoadError.badManifest("array sizes do not agree with each other") }
        let nVert = Int32(NV + nSk)
        guard tri.allSatisfy({ $0 >= 0 && $0 < nVert }), rigLower.allSatisfy({ $0 >= 0 && $0 < Int32(NV) }), rigEyes.allSatisfy({ $0 >= 0 && $0 < Int32(NV) }),
              skIdx.allSatisfy({ $0 >= 0 && $0 < Int32(NV) }), tid.allSatisfy({ $0 >= 0 && $0 < Int32(NT) }), act.allSatisfy({ $0 >= 0 && $0 < Int32(N) }), nSk == 0 || NV >= 468
        else { throw AvatarPack.LoadError.badManifest("an index points outside its array") }
    }

    /// What the sort needs from one frame: a copy, so the order can be worked out on another thread while later frames are prepared
    /// (the message the web client posts to its worker).
    struct SortInput { var td: [Float]; var R: [Float]; var sc: Double; var twz: Double; var c2: [Float] }

    /// Everything the processor works out for one frame except the draw order. `td` receives 8 texels (32 floats) per triangle.
    func update(bs: [Float], pose: [Float], exactZ: Bool, td: UnsafeMutablePointer<Float>) {
        precondition(bs.count >= NB && pose.count >= 7, "a frame needs \(NB) controls and 7 pose numbers")
        // ---- head transform
        let rx = Double(pose[0]) / 5, ry = Double(pose[1]) / 5, rz = Double(pose[2]) / 5, th = hyp(rx, ry, rz)
        if th < 1e-8 { for i in 0..<9 { R[i] = 0 }; R[0] = 1; R[4] = 1; R[8] = 1 } else {
            let x = rx / th, y = ry / th, z = rz / th, c = cos(th), s = sin(th), t = 1 - c
            R[0] = Float(c + x * x * t); R[1] = Float(x * y * t - z * s); R[2] = Float(x * z * t + y * s)
            R[3] = Float(y * x * t + z * s); R[4] = Float(c + y * y * t); R[5] = Float(y * z * t - x * s)
            R[6] = Float(z * x * t - y * s); R[7] = Float(z * y * t + x * s); R[8] = Float(c + z * z * t)
        }
        let R0 = Double(R[0]), R1 = Double(R[1]), R2 = Double(R[2]), R3 = Double(R[3]), R4 = Double(R[4]), R5 = Double(R[5]), R6 = Double(R[6]), R7 = Double(R[7]), R8 = Double(R[8])
        let tx = Double(pose[3]) * 50, ty = Double(pose[4]) * 50, tz = Double(pose[5]) * 50
        sc = 1 + Double(pose[6]) / 10
        let sc = self.sc
        // ---- face mesh from the controls, posed, in world units
        let nLower = rigLower.count, nEyes = rigEyes.count
        for i in 0..<(NV * 3) { can[i] = rigMean[i] }
        for k in 0..<KM {
            let w = Double(bs[k]) * Double(rigStd[k]), o = k * nLower * 3
            for i in 0..<nLower { let v = Int(rigLower[i]) * 3, b = o + i * 3
                can[v] = Float(Double(can[v]) + w * Double(rigBm[b])); can[v + 1] = Float(Double(can[v + 1]) + w * Double(rigBm[b + 1])); can[v + 2] = Float(Double(can[v + 2]) + w * Double(rigBm[b + 2])) }
        }
        for k in 0..<KE {
            let w = Double(bs[KM + k]) * Double(rigStd[KM + k]), o = k * nEyes * 3
            for i in 0..<nEyes { let v = Int(rigEyes[i]) * 3, b = o + i * 3
                can[v] = Float(Double(can[v]) + w * Double(rigBe[b])); can[v + 1] = Float(Double(can[v + 1]) + w * Double(rigBe[b + 1])); can[v + 2] = Float(Double(can[v + 2]) + w * Double(rigBe[b + 2])) }
        }
        for i in 0..<NV { let x = Double(can[i * 3]), y = Double(can[i * 3 + 1]), z = Double(can[i * 3 + 2])
            V[i * 3] = Float(sc * (R0 * x + R1 * y + R2 * z) + tx - C); V[i * 3 + 1] = Float(sc * (R3 * x + R4 * y + R5 * z) + ty - C); V[i * 3 + 2] = Float(sc * (R6 * x + R7 * y + R8 * z) + tz + D) }
        if nSk > 0 {   // skirt: extra vertices pushed outwards from the lower face outline, so the chin's rim moves with the jaw
            var cx = 0.0, cy = 0.0; for i in 0..<468 { cx += Double(V[i * 3]); cy += Double(V[i * 3 + 1]) }; cx /= 468; cy /= 468
            let d = skirt
            for i in 0..<nSk { let b = Int(skIdx[i]) * 3, o = (NV + i) * 3
                let ux = Double(V[b]) - cx, uy = Double(V[b + 1]) - cy, l = max((ux * ux + uy * uy).squareRoot(), 1e-6)
                V[o] = Float(Double(V[b]) + d * ux / l); V[o + 1] = Float(Double(V[b + 1]) + d * uy / l); V[o + 2] = V[b + 2] }
        }
        // ---- triangles: corners, frame (e1, e2, n) and the frame's quaternion
        V.withUnsafeBufferPointer { V in
            tri.withUnsafeBufferPointer { tri in
                for t in 0..<NT {
                    let a = Int(tri[t * 3]) * 3, b = Int(tri[t * 3 + 1]) * 3, c = Int(tri[t * 3 + 2]) * 3, o = t * 32
                    let ax = Double(V[a]), ay = Double(V[a + 1]), az = Double(V[a + 2])
                    var e1x = Double(V[b]) - ax, e1y = Double(V[b + 1]) - ay, e1z = Double(V[b + 2]) - az
                    var l = max(hyp(e1x, e1y, e1z), 1e-12); e1x /= l; e1y /= l; e1z /= l
                    let cx = Double(V[c]) - ax, cy = Double(V[c + 1]) - ay, cz = Double(V[c + 2]) - az
                    var nx = e1y * cz - e1z * cy, ny = e1z * cx - e1x * cz, nz = e1x * cy - e1y * cx
                    l = max(hyp(nx, ny, nz), 1e-12); nx /= l; ny /= l; nz /= l
                    let e2x = ny * e1z - nz * e1y, e2y = nz * e1x - nx * e1z, e2z = nx * e1y - ny * e1x
                    let w = max(1 + e1x + e2y + nz, 1e-8).squareRoot() / 2
                    var x = max(1 + e1x - e2y - nz, 1e-8).squareRoot() / 2, y = max(1 - e1x + e2y - nz, 1e-8).squareRoot() / 2, z = max(1 - e1x - e2y + nz, 1e-8).squareRoot() / 2
                    if e2z - ny < 0 { x = -x }; if nx - e1z < 0 { y = -y }; if e1y - e2x < 0 { z = -z }
                    l = (w * w + x * x + y * y + z * z).squareRoot()
                    td[o] = V[a]; td[o + 1] = V[a + 1]; td[o + 2] = V[a + 2]; td[o + 3] = Float(w / l)
                    td[o + 4] = V[b]; td[o + 5] = V[b + 1]; td[o + 6] = V[b + 2]; td[o + 7] = Float(x / l)
                    td[o + 8] = V[c]; td[o + 9] = V[c + 1]; td[o + 10] = V[c + 2]; td[o + 11] = Float(y / l)
                    td[o + 12] = Float(e1x); td[o + 13] = Float(e1y); td[o + 14] = Float(e1z); td[o + 15] = Float(z / l)
                    td[o + 16] = Float(e2x); td[o + 17] = Float(e2y); td[o + 18] = Float(e2z); td[o + 20] = Float(nx); td[o + 21] = Float(ny); td[o + 22] = Float(nz)
                }
            }
        }
        // ---- blend weights from the small network
        for i in 0..<cond.count { cond[i] = 0 }
        for i in 0..<NB { cond[i] = bs[i] }
        for i in 0..<7 { cond[NB + i] = pose[i] }
        let coef = AvatarRig.dense(W2, b2, AvatarRig.dense(W1, b1, AvatarRig.dense(W0, b0, cond, true), true), false)
        for k in 0..<K { for d in 0..<14 { ck[k * 16 + d] = Float(Double(coef[k]) * Double(Bscale[k * 14 + d])) } }
        // ---- one depth per Gaussian (before offsets) for the back-to-front order
        twx = sc * (R0 * C + R1 * C) + tx - C; twy = sc * (R3 * C + R4 * C) + ty - C; twz = sc * (R6 * C + R7 * C) + tz
        for k in 0..<K { c2[k] = exactZ ? Float(Double(ck[k * 16 + 2]) / 127) : 0 }
    }

    func sortInput(td: UnsafePointer<Float>) -> SortInput {
        SortInput(td: [Float](UnsafeBufferPointer(start: td, count: NT * 32)), R: R, sc: sc, twz: twz, c2: c2)
    }

    /// The back-to-front draw order for the frame `input` was taken from. Uses its own scratch arrays: one call at a time, on any thread.
    func sort(_ input: SortInput, into order: UnsafeMutablePointer<UInt32>) {
        input.td.withUnsafeBufferPointer { depthFace($0.baseAddress!) }
        depthFree(input.R, input.sc, input.twz); exactDepth(input.c2)
        sortBackToFront(order)
    }

    private static func dense(_ W: [Float], _ b: [Float], _ x: [Float], _ act: Bool) -> [Float] {
        let no = b.count, ni = x.count
        var y = [Float](repeating: 0, count: no)
        W.withUnsafeBufferPointer { W in
            x.withUnsafeBufferPointer { x in
                for o in 0..<no { var s = Double(b[o]); let r = o * ni
                    for i in 0..<ni { s += Double(W[r + i]) * Double(x[i]) }
                    y[o] = Float(act ? s / (1 + exp(-s)) : s) }
            }
        }
        return y
    }

    // ---- src/order.js

    private func depthFace(_ td: UnsafePointer<Float>) {
        zs.withUnsafeMutableBufferPointer { zs in tid.withUnsafeBufferPointer { tid in bary.withUnsafeBufferPointer { bary in fOff.withUnsafeBufferPointer { foff in
            for i in 0..<NF { let o = Int(tid[i]) * 32, i3 = i * 3
                // JavaScript adds these six products left to right
                var s = Double(bary[i3]) * Double(td[o + 2])
                s += Double(bary[i3 + 1]) * Double(td[o + 6]); s += Double(bary[i3 + 2]) * Double(td[o + 10])
                s += Double(td[o + 14]) * Double(foff[i3]); s += Double(td[o + 18]) * Double(foff[i3 + 1]); s += Double(td[o + 22]) * Double(foff[i3 + 2])
                zs[i] = Float(s) }
        } } } }
    }

    private func depthFree(_ R: [Float], _ sc: Double, _ twz: Double) {
        let r6 = Double(R[6]), r7 = Double(R[7]), r8 = Double(R[8]), D = self.D, NF = self.NF
        zs.withUnsafeMutableBufferPointer { zs in rPos.withUnsafeBufferPointer { rp in rW.withUnsafeBufferPointer { rw in
            for j in 0..<NR { let j3 = j * 3, z0 = Double(rp[j3 + 2]), w = Double(rw[j])
                zs[NF + j] = Float(w * (sc * (r6 * Double(rp[j3]) + r7 * Double(rp[j3 + 1]) + r8 * (z0 - D)) + twz + D) + (1 - w) * z0) }
        } } }
    }

    private func exactDepth(_ c2: [Float]) {
        let K = self.K
        zs.withUnsafeMutableBufferPointer { zs in Bz.withUnsafeBufferPointer { Bz in act.withUnsafeBufferPointer { act in c2.withUnsafeBufferPointer { c2 in
            for n in 0..<NA { var s = 0.0; let b = n * K
                for k in 0..<K { s += Double(c2[k]) * Double(Bz[b + k]) }
                let i = Int(act[n]); zs[i] = Float(Double(zs[i]) + 6 * tanh(s)) }
        } } } }
    }

    /// A 16-bit counting sort, far to near. Gaussians that fall in the same depth bucket keep their index order (the sort is stable), as on the web.
    private func sortBackToFront(_ order: UnsafeMutablePointer<UInt32>) {
        let N = self.N
        zs.withUnsafeBufferPointer { zs in keys.withUnsafeMutableBufferPointer { keys in counts.withUnsafeMutableBufferPointer { counts in
            var zmin = Double.infinity, zmax = -Double.infinity
            for i in 0..<N { let z = Double(zs[i]); if z < zmin { zmin = z }; if z > zmax { zmax = z } }
            let kk = 65535 / max(zmax - zmin, 1e-6)
            for j in 0..<65536 { counts[j] = 0 }
            for i in 0..<N {
                let v = (Double(zs[i]) - zmin) * kk
                let q = v.isFinite ? Int(v) : 0                                   // JavaScript's `| 0`: cut towards zero, and anything that is not a number becomes 0
                let key = UInt16(truncatingIfNeeded: 65535 - q)
                keys[i] = key; counts[Int(key)] += 1
            }
            var acc: UInt32 = 0
            for j in 0..<65536 { let n = counts[j]; counts[j] = acc; acc += n }
            for i in 0..<N { let k = Int(keys[i]); order[Int(counts[k])] = UInt32(i); counts[k] += 1 }
        } } }
    }
}

@inline(__always) private func hyp(_ a: Double, _ b: Double, _ c: Double) -> Double { (a * a + b * b + c * c).squareRoot() }
