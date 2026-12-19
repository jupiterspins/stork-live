import XCTest
import Foundation
import Metal
import CoreGraphics
import QuartzCore
@_spi(Testing) @testable import StorkLive

/// These tests read a real avatar file. They look for face `a` in $STORKLIVE_AVATARS, then in a `stork-live-avatars` folder beside this repo
/// (https://www.npmjs.com/package/stork-live-avatars); without one they are skipped.
final class AvatarPackTests: XCTestCase {
    static func avatarBase(_ name: String) throws -> String {
        var dirs: [String] = []
        if let d = ProcessInfo.processInfo.environment["STORKLIVE_AVATARS"] { dirs.append(d) }
        var repo = URL(fileURLWithPath: #filePath)                       // …/sdk/swift/Tests/StorkLiveTests/AvatarPackTests.swift
        for _ in 0..<5 { repo.deleteLastPathComponent() }                // the repository
        dirs.append(repo.deletingLastPathComponent().appendingPathComponent("stork-live-avatars").path)
        dirs.append(repo.appendingPathComponent("examples/avatars").path)
        for d in dirs where FileManager.default.fileExists(atPath: d + "/" + name + ".json") && FileManager.default.fileExists(atPath: d + "/" + name + ".bin") { return d + "/" + name }
        throw XCTSkip("avatar '\(name)' not found; set STORKLIVE_AVATARS to a folder holding \(name).json and \(name).bin")
    }

    func testArrayShapesMatchManifest() throws {
        let base = try AvatarPackTests.avatarBase("a")
        let pack = try AvatarPack(base: base)
        let man = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: base + ".json"))) as! [String: Any]
        let binSize = (try FileManager.default.attributesOfItem(atPath: base + ".bin")[.size] as! NSNumber).intValue
        XCTAssertEqual(pack.byteCount, binSize)
        XCTAssertEqual(pack.format?.version, 1)

        var seen = 0
        for (k, any) in man where !k.hasPrefix("__") {
            let m = any as! [String: Any], stored = (m["shape"] as! [NSNumber]).map { $0.intValue }, dtype = m["dtype"] as! String
            let e = try XCTUnwrap(pack.entries[k], "missing \(k)")
            // what pack.js makes of each encoding
            var shape = stored, type = dtype
            if m["q16"] != nil { type = "float32" }
            else if m["bary2"] != nil { shape = [stored[0], 3]; type = "float32" }
            else if (m["as"] as? String) == "int32" { type = "int32" }
            else if m["attrs"] != nil { shape = [stored[0], stored[1], 14] }
            XCTAssertEqual(e.shape, shape, k)
            XCTAssertEqual(e.values.count, shape.reduce(1, *), k)
            switch e.values {
            case .float32: XCTAssertEqual(type, "float32", k)
            case .int32: XCTAssertEqual(type, "int32", k)
            case .int8: XCTAssertEqual(type, "int8", k)
            case .uint8: XCTAssertEqual(type, "uint8", k)
            case .uint16: XCTAssertEqual(type, "uint16", k)
            }
            seen += 1
        }
        XCTAssertEqual(seen, pack.entries.count)

        // the sizes the renderer relies on, taken from `meta` = [size, centre, distance, fps, zdim, bound Gaussians, free Gaussians, skirt]
        let meta = try pack.floats("meta")
        let NF = Int(meta[5]), NR = Int(meta[6])
        XCTAssertEqual(Int(meta[0]), 512)
        XCTAssertEqual(try pack.shape("bary"), [NF, 3])
        XCTAssertEqual(try pack.shape("tid"), [NF])
        XCTAssertEqual(try pack.shape("f_q"), [NF, 4])
        XCTAssertEqual(try pack.shape("r_pos"), [NR, 3])
        XCTAssertEqual(try pack.shape("r_q"), [NR, 4])
        let NA = try pack.int32s("act").count
        XCTAssertEqual(try pack.shape("Bq"), [NA, 24, 14])
        XCTAssertEqual(try pack.shape("Bscale"), [24, 14])
        let KM = try pack.shape("rig_Bm")[0], KE = try pack.shape("rig_Be")[0]
        XCTAssertEqual(KM, 16); XCTAssertEqual(KE, 3)
        XCTAssertEqual(try pack.shape("rig_Bm")[1], try pack.int32s("rig_lower").count * 3)
        XCTAssertEqual(try pack.shape("rig_Be")[1], try pack.int32s("rig_eyes").count * 3)
        XCTAssertEqual(try pack.shape("W0"), [64, KM + KE + 7 + Int(meta[4])])
        XCTAssertEqual(try pack.shape("rig_mean"), [478, 3])

        // decoded values are sane: barycentric weights sum to one, triangle ids are in range, quaternions are near unit length
        let bary = try pack.floats("bary"), tid = try pack.int32s("tid"), NT = try pack.shape("tri")[0]
        for i in stride(from: 0, to: NF, by: 997) { XCTAssertEqual(bary[i * 3] + bary[i * 3 + 1] + bary[i * 3 + 2], 1, accuracy: 1e-5) }
        XCTAssertTrue(tid.allSatisfy { $0 >= 0 && $0 < Int32(NT) })
        let attrs = ((man["Bq"] as! [String: Any])["attrs"] as? [NSNumber])?.map { $0.intValue } ?? Array(0..<14)
        let Bq = try pack.int8s("Bq")
        for c in 0..<14 where !attrs.contains(c) { for i in stride(from: 0, to: NA * 24, by: 101) { XCTAssertEqual(Bq[i * 14 + c], 0) } }
    }

    func testRefusesNewerFormat() throws {
        let man = #"{"__format": {"name": "stork-live-avatar", "version": 2}, "x": {"dtype": "float32", "shape": [1], "offset": 0, "bytes": 4}}"#
        XCTAssertThrowsError(try AvatarPack(manifest: Data(man.utf8), blob: Data(count: 4))) { e in
            guard case AvatarPack.LoadError.newerFormat(2) = e else { return XCTFail("wrong error: \(e)") }
        }
    }

    func testEncodings() throws {
        // a hand-made pack: one array per encoding
        var blob = Data()
        func put<T>(_ v: [T]) -> Int { let o = blob.count; v.withUnsafeBytes { blob.append(contentsOf: $0) }; while blob.count % 4 != 0 { blob.append(0) }; return o }
        let oq = put([UInt16(0), 65535, 100, 200]), ob = put([UInt16(65535), 0, 13107, 26214]), oi = put([UInt16(7), 65535]), oa = put([Int8(1), -2, 3, -4])
        let man = """
        {"q": {"dtype": "uint16", "shape": [2, 2], "offset": \(oq), "q16": {"lo": [-1.5, 10], "scale": [0.001, 2]}},
         "b": {"dtype": "uint16", "shape": [2, 2], "offset": \(ob), "bary2": true},
         "i": {"dtype": "uint16", "shape": [2], "offset": \(oi), "as": "int32"},
         "a": {"dtype": "int8", "shape": [2, 1, 2], "offset": \(oa), "attrs": [2, 13]}}
        """
        let p = try AvatarPack(manifest: Data(man.utf8), blob: blob)
        XCTAssertEqual(try p.floats("q"), [Float(-1.5), Float(10 + 65535.0 * 2), Float(-1.5 + 100 * 0.001), Float(10 + 200.0 * 2)])
        XCTAssertEqual(try p.floats("b"), [1, 0, 0, Float(13107.0 / 65535), Float(26214.0 / 65535), Float(1 - 13107.0 / 65535 - 26214.0 / 65535)])
        XCTAssertEqual(try p.shape("b"), [2, 3])
        XCTAssertEqual(try p.int32s("i"), [7, 65535])
        var want = [Int8](repeating: 0, count: 28); want[2] = 1; want[13] = -2; want[14 + 2] = 3; want[14 + 13] = -4
        XCTAssertEqual(try p.int8s("a"), want)
        XCTAssertEqual(try p.shape("a"), [2, 1, 14])
        XCTAssertNil(p.format)
    }

    func testRendererDrawsAFace() throws {
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a"))
        let r: AvatarRenderer
        do { r = try AvatarRenderer(pack: pack) } catch AvatarRenderer.RenderError.noDevice { throw XCTSkip("no Metal device here") }
        XCTAssertEqual(r.size, 512); XCTAssertEqual(r.controls, 19); XCTAssertEqual(r.count, 137_600)
        try r.frame(bs: [Float](repeating: 0, count: r.controls), pose: [Float](repeating: 0, count: 7))
        let px = r.readRGBA()
        XCTAssertEqual(px.count, 512 * 512 * 4)
        var lit = 0; for i in stride(from: 0, to: px.count, by: 4) where Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) > 30 { lit += 1 }
        XCTAssertGreaterThan(lit, 512 * 512 / 4, "most of the picture should be covered")
    }

    func testMarkIsAlwaysDrawnOnAFreeFace() throws {
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a"))
        XCTAssertTrue(pack.has("wm_pill_png"), "face a is a free face and carries the mark")
        let r: AvatarRenderer
        do { r = try AvatarRenderer(pack: pack) } catch AvatarRenderer.RenderError.noDevice { throw XCTSkip("no Metal device here") }
        XCTAssertTrue(r.hasMark)
        let rect = try XCTUnwrap(r.markLinkRect)
        XCTAssertEqual(rect, CGRect(x: 512 - 180 - 12, y: 512 - 38 - 12, width: 180, height: 38))
        // the lockup's orange disc is where the file says it is, at any time after the fade-in
        let zeros = [Float](repeating: 0, count: r.controls), pose = [Float](repeating: 0, count: 7)
        for t in [1.0, 10.0, 24.5, 26.0 * 40 + 3] {
            r.markTimeOverride = t
            try r.frame(bs: zeros, pose: pose)
            let px = r.readRGBA(), i = ((Int(rect.minY) + 25) * 512 + Int(rect.minX) + 25) * 4      // inside the disc (orange, or the white bird on it)
            XCTAssertGreaterThan(Int(px[i]), 200, "red at t = \(t)")
        }
        // and by the clock, with no time given
        r.markTimeOverride = nil
        Thread.sleep(forTimeInterval: 0.6)
        try r.frame(bs: zeros, pose: pose)
        let px = r.readRGBA(), i = ((Int(rect.minY) + 25) * 512 + Int(rect.minX) + 25) * 4
        XCTAssertGreaterThan(Int(px[i]), 200)
    }

    func testMarkStates() {
        XCTAssertEqual(Watermark.state(0.5), .fly); XCTAssertEqual(Watermark.state(2.0), .fly); XCTAssertEqual(Watermark.state(2.5), .rest)
        XCTAssertEqual(Watermark.state(22.5), .fly); XCTAssertEqual(Watermark.state(24), .away); XCTAssertEqual(Watermark.state(26.5), .fly); XCTAssertEqual(Watermark.state(30), .rest)
    }

    func testDrawnFramesBlendBetweenSteps() throws {
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a")), idle = try IdleDriver.bundledIdle()
        let rest = try idle.floats("rest"), open = try idle.floats("eye_open"), closed = try idle.floats("eye_closed"), head = try idle.floats("head")
        var d = try IdleDriver(avatar: pack, idle: idle, mouthControls: 16, random: { 0.5 }); d.idle = .track
        d.step(0, heard: false); d.step(1, heard: false)                                          // head rows 951, 952
        let a = Array(head[(951 * 7)..<(952 * 7)]), b = Array(head[(952 * 7)..<(953 * 7)])
        var f = d.frame(1, 0.5, mouth: nil, dt: 20)
        for q in 0..<7 { XCTAssertEqual(f.pose[q], a[q] + 0.5 * (b[q] - a[q]), accuracy: 1e-6) }  // halfway between the two steps
        // a blink is blended too: halfway from open (step 39) to closing (step 40, weight 0.55)
        for i in 2...39 { d.step(i, heard: false) }
        f = d.frame(39, 0.5, mouth: nil, dt: 20)
        XCTAssertEqual(f.bs[16], Float(Double(open[0]) + 0.275 * (Double(closed[0]) - Double(open[0]))), accuracy: 1e-5)
        // the mouth moves by 0.34 per 40 ms, so half that in 20 ms
        var m = rest; m[0] = rest[0] - 3
        f = d.frame(39, 0.5, mouth: m, dt: 20)
        XCTAssertEqual(f.bs[0], Float(Double(rest[0]) + 0.17 * (Double(m[0]) - Double(rest[0]))), accuracy: 1e-5)
    }

    func testIdleDriverFollowsTheWebTick() throws {
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a")), idle = try IdleDriver.bundledIdle()
        let rest = try idle.floats("rest"), open = try idle.floats("eye_open"), closed = try idle.floats("eye_closed"), head = try idle.floats("head")
        var d = try IdleDriver(avatar: pack, idle: idle, mouthControls: 16, random: { 0.5 })      // head starts at floor(0.5 * (2500 - 600)) = 950
        d.idle = .track                                                                            // the head as before 0.2.1: the track itself
        var f = d.tick(0, mouth: nil)
        XCTAssertEqual(f.bs.count, 19); XCTAssertEqual(Array(f.bs[0..<16]), rest); XCTAssertEqual(Array(f.bs[16...]), open)
        XCTAssertEqual(f.pose, Array(head[(951 * 7)..<(952 * 7)]))
        // the first blink starts at frame 40: closing, closed, opening, nearly open
        for i in 1..<40 { f = d.tick(i, mouth: nil); XCTAssertEqual(Array(f.bs[16...]), open) }
        for (n, w) in [0.55, 1, 0.75, 0.25].enumerated() {
            f = d.tick(40 + n, mouth: nil)
            for k in 0..<3 { XCTAssertEqual(f.bs[16 + k], Float(Double(open[k]) + w * (Double(closed[k]) - Double(open[k])))) }
        }
        f = d.tick(44, mouth: nil); XCTAssertEqual(Array(f.bs[16...]), open)                    // next blink at 44 + 62 + floor(0.5 * 63) = 137
        for i in 45..<137 { f = d.tick(i, mouth: nil); XCTAssertEqual(Array(f.bs[16...]), open) }
        f = d.tick(137, mouth: nil); XCTAssertNotEqual(Array(f.bs[16...]), open)
        // a speech frame pulls the mouth towards it by 0.34 a frame; without one it eases back by 0.2 a frame
        var m = rest; m[0] = rest[0] - 3
        f = d.tick(138, mouth: m); XCTAssertEqual(f.bs[0], Float(Double(rest[0]) + 0.34 * (Double(m[0]) - Double(rest[0]))))
        f = d.tick(139, mouth: nil); XCTAssertEqual(f.bs[0], Float(Double(rest[0]) + (0.34 - 0.2) * (Double(m[0]) - Double(rest[0]))))
        f = d.tick(140, mouth: nil); XCTAssertEqual(f.bs[0], rest[0])
        // the head track loops back to row 50
        var e = try IdleDriver(avatar: pack, idle: idle, mouthControls: 16, random: { 0.99999 })   // starts at 1899
        e.idle = .track
        var last: [Float] = []
        for i in 0..<601 { last = e.tick(i, mouth: nil).pose }
        XCTAssertEqual(last, Array(head[(50 * 7)..<(51 * 7)]))
    }

    /// Silent: the head hardly moves ('natural' sways about a degree, 'still' only breathes); heard: it follows the talking track, as 'track' does.
    func testIdleHeadWhileSilentAndWhileHeard() throws {
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a")), idle = try IdleDriver.bundledIdle()
        let deg = { (x: Float) -> Double in Double(x) / 5 * 180 / Double.pi }
        func run(_ mode: StorkLiveIdle, heard: (Int) -> Bool, frames: Int = 500) throws -> (poses: [[Float]], track: [[Float]]) {
            var seed = 0.123
            let rnd = { () -> Double in seed = (seed * 9301 + 0.49297).truncatingRemainder(dividingBy: 1); return seed }
            var d = try IdleDriver(avatar: pack, idle: idle, mouthControls: 16, random: rnd); d.idle = mode
            var poses: [[Float]] = [], track: [[Float]] = []
            seed = 0.123
            var r = try IdleDriver(avatar: pack, idle: idle, mouthControls: 16, random: rnd); r.idle = .track   // same random stream, so the same track rows
            for i in 0..<frames { poses.append(d.tick(i, mouth: nil, heard: heard(i)).pose); track.append(r.tick(i, mouth: nil).pose) }
            return (poses, track)
        }
        func speed(_ p: [[Float]], _ range: Range<Int>) -> Double {      // degrees a second of the three rotation numbers
            var s = 0.0; for i in range.dropFirst() { s += (0..<3).map { k in pow(deg(p[i][k]) - deg(p[i - 1][k]), 2) }.reduce(0, +).squareRoot() }
            return s / Double(range.count - 1) * IdleDriver.fps
        }
        let silentTrack = try run(.track, heard: { _ in false }), silentNatural = try run(.natural, heard: { _ in false }), silentStill = try run(.still, heard: { _ in false })
        let trackSpeed = speed(silentTrack.poses, 0..<500), naturalSpeed = speed(silentNatural.poses, 0..<500), stillSpeed = speed(silentStill.poses, 0..<500)
        print("silent head speed, deg/s: track \(trackSpeed) natural \(naturalSpeed) still \(stillSpeed)")
        XCTAssertGreaterThan(trackSpeed, 3)
        XCTAssertLessThan(naturalSpeed, 1); XCTAssertLessThan(stillSpeed, naturalSpeed); XCTAssertLessThan(stillSpeed, 0.3)
        // heard from frame 100 to 300: after the crossfade (about 0.6 s) the pose is the track's; 1.2 s after the sound stops it is calm again
        let talk = try run(.natural, heard: { $0 >= 100 && $0 < 300 })
        for i in 150..<300 { for k in 0..<7 { XCTAssertEqual(talk.poses[i][k], talk.track[i][k], accuracy: 0.02 * max(1, abs(talk.track[i][k]))) } }
        XCTAssertLessThan(speed(talk.poses, 400..<500), 1)
        // no jump bigger than the track's own largest step at the switches
        var trackMax = 0.0; for i in 1..<500 { trackMax = max(trackMax, (0..<3).map { k in abs(deg(talk.track[i][k]) - deg(talk.track[i - 1][k])) }.max()!) }
        for i in 90..<400 { let step = (0..<3).map { k in abs(deg(talk.poses[i][k]) - deg(talk.poses[i - 1][k])) }.max()!; XCTAssertLessThanOrEqual(step, trackMax + 0.5) }
    }

    func testLiveDrawingDoesNotWait() throws {
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a"))
        let r: AvatarRenderer
        do { r = try AvatarRenderer(pack: pack) } catch AvatarRenderer.RenderError.noDevice { throw XCTSkip("no Metal device here") }
        var d = try IdleDriver(avatar: pack, idle: try IdleDriver.bundledIdle(), mouthControls: r.mouthControls)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 900, height: 600, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .private
        let target = try XCTUnwrap(r.device.makeTexture(descriptor: desc))
        let lock = NSLock(); var done = 0, failed = 0, image: CGImage? = nil
        var asked = 0, accepted = 0
        let finished = expectation(description: "all frames drawn")
        while accepted < 60 && asked < 100_000 {
            let f = d.tick(asked, mouth: nil); asked += 1
            let last = accepted == 59
            let ok = r.drawLive(bs: f.bs, pose: f.pose, target: target, present: nil, snapshot: last ? { im in lock.lock(); image = im; lock.unlock() } : nil) { rep in
                lock.lock(); done += 1; if rep.failed { failed += 1 }; let all = done == 60; lock.unlock()
                if all { finished.fulfill() }
            }
            if ok { accepted += 1 } else { usleep(500) }                    // three frames in flight: the call returns false at once instead of waiting
        }
        XCTAssertEqual(accepted, 60)
        wait(for: [finished], timeout: 20)
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(failed, 0)
        let im = try XCTUnwrap(image); XCTAssertEqual(im.width, 512); XCTAssertEqual(im.height, 512)
    }

    func testLipModelStreamsTheSameInAnyPieces() throws {
        // two seconds of made-up sound: a swept tone with a little noise, then silence
        var x: UInt32 = 12345; var pcm = [Float](repeating: 0, count: 48000)
        for i in 0..<32000 { x = x &* 1664525 &+ 1013904223; let t = Double(i) / 16000
            pcm[i] = Float(0.3 * sin(2 * Double.pi * (150 + 300 * t) * t) * (0.5 + 0.5 * sin(2 * Double.pi * 3 * t)) + 0.02 * (Double(x >> 8) / 8388608 - 1)) }
        func run(_ piece: Int) throws -> [(frame: Int, controls: [Float])] {
            let m = try LipModel.bundled(); var out: [(frame: Int, controls: [Float])] = [], o = 0
            while o < pcm.count { out += m.push(Array(pcm[o..<min(o + piece, pcm.count)])); o += piece }
            return out
        }
        let a = try run(1024), b = try run(333), c = try run(48000)
        XCTAssertEqual(try LipModel.bundled().lookAhead, 2)
        XCTAssertGreaterThan(a.count, 60); XCTAssertEqual(a.count, b.count); XCTAssertEqual(a.count, c.count)
        XCTAssertEqual(a.first?.frame, 0)
        for i in 0..<a.count { XCTAssertEqual(a[i].frame, i); XCTAssertEqual(a[i].controls, b[i].controls); XCTAssertEqual(a[i].controls, c[i].controls); XCTAssertEqual(a[i].controls.count, 16) }
        // the mouth moves while there is sound
        var spread: Float = 0; for i in 1..<50 { spread = max(spread, abs(a[i].controls[0] - a[i - 1].controls[0])) }
        XCTAssertGreaterThan(spread, 0.05)
        // with the silence gate, the mouth is back at rest once the sound has stopped
        let motion = try LocalMotion.bundled(); motion.open()
        XCTAssertEqual(motion.delay, 0.215, accuracy: 1e-9)
        let rest = try IdleDriver.bundledIdle().floats("rest")
        var last: [Float] = [], o = 0
        while o < pcm.count { if let r = motion.push(Array(pcm[o..<min(o + 1024, pcm.count)])) { last = Array(r.controls.suffix(16)) }; o += 1024 }
        XCTAssertEqual(last, rest)
    }

    // MARK: live audio (muted; these run in real time and need an audio output)

    /// Made-up speech-like sound: a swept, pulsing tone.
    static func tone(seconds: Double, rate: Double) -> [Float] {
        (0..<Int(seconds * rate)).map { let t = Double($0) / rate; return Float(0.3 * sin(2 * Double.pi * (160 + 200 * t) * t) * (0.6 + 0.4 * sin(2 * Double.pi * 4 * t))) }
    }

    /// Calls `mouth(at:)` once per video frame, as the view does, until `until` returns true or `seconds` have passed. Returns the times frames were shown.
    @discardableResult static func tick(_ sp: SpeechSession, seconds: Double, until: (() -> Bool)? = nil) -> [Double] {
        var shown: [Double] = []; let end = CACurrentMediaTime() + seconds; var next = CACurrentMediaTime()
        while CACurrentMediaTime() < end {
            let now = CACurrentMediaTime()
            if sp.mouth(at: now) != nil { shown.append(now) }
            if let u = until, u() { break }
            next += 0.04; let wait = min(next, end) - CACurrentMediaTime(); if wait > 0 { usleep(UInt32(wait * 1e6)) }
        }
        return shown
    }

    func liveSession() throws -> SpeechSession {
        let sp = SpeechSession(motion: try LocalMotion.bundled(), delay: nil, volume: 0)
        do { try sp.append([0], sampleRate: 16000) } catch { throw XCTSkip("no audio output here: \(error)") }     // starts the audio engine; counts as reply 1
        sp.interrupt()
        return sp
    }

    func burstyReply(rate: Double) throws {
        let sp = try liveSession()
        XCTAssertEqual(sp.delay, 0.319, accuracy: 1e-9)
        // ---- reply 1: 3 s of sound arriving in 0.25 s, in pieces of 20 to 200 ms
        let sound = AvatarPackTests.tone(seconds: 3, rate: rate), sizes = [0.02, 0.2, 0.05, 0.12, 0.2, 0.08, 0.03, 0.15]
        let a0 = CACurrentMediaTime(); var o = 0, k = 0
        while o < sound.count {
            let n = min(sound.count - o, Int(sizes[k % sizes.count] * rate)); k += 1
            try sp.append(Array(sound[o..<(o + n)]), sampleRate: rate); o += n
            if k % 3 == 0 { usleep(20_000) }
        }
        XCTAssertLessThan(CACurrentMediaTime() - a0, 1.0, "the burst should arrive much faster than real time")
        XCTAssertTrue(sp.isOpen); XCTAssertEqual(sp.replies, 2)
        XCTAssertEqual(sp.audioSeconds, 3, accuracy: 0.001)
        XCTAssertEqual(sp.heardEnd - sp.tPlay, 3, accuracy: 0.005, "queued without gaps: three seconds of sound end three seconds after they start")
        XCTAssertEqual(sp.tStart - a0, sp.delay, accuracy: 0.05, "the first piece leaves for the loudspeaker `delay` after it arrived")
        let tPlay1 = sp.tPlay
        let shown = AvatarPackTests.tick(sp, seconds: 6) { !sp.isOpen }
        // the lip-frame schedule: frame f is due at tPlay + (f - 1) / 25, so frames start with the sound and stop with it (plus the model's short tail)
        XCTAssertEqual(sp.late, 0, "nothing is late")
        XCTAssertGreaterThanOrEqual(sp.drawn, 75); XCTAssertLessThanOrEqual(sp.drawn, 75 + 27)
        XCTAssertEqual(try XCTUnwrap(shown.first), tPlay1, accuracy: 0.09)
        XCTAssertGreaterThan(try XCTUnwrap(shown.last), tPlay1 + 2.9)
        XCTAssertEqual(try XCTUnwrap(sp.firstLipSeconds), sp.tPlay - a0, accuracy: 0.09)
        XCTAssertFalse(sp.isOpen, "a second without sound ends the reply")
        XCTAssertLessThan(sp.framesWaiting, 5)
        // ---- a gap, then reply 2 starts cleanly on a new time line
        AvatarPackTests.tick(sp, seconds: 0.5)
        let b0 = CACurrentMediaTime()
        try sp.append(Array(sound[0..<Int(2 * rate)]), sampleRate: rate)
        XCTAssertEqual(sp.replies, 3); XCTAssertEqual(sp.drawn, 0); XCTAssertEqual(sp.late, 0)
        XCTAssertEqual(sp.tStart - b0, sp.delay, accuracy: 0.05)
        XCTAssertEqual(sp.heardEnd - sp.tPlay, 2, accuracy: 0.005)
        // ---- interrupted 0.8 s in: queued sound is dropped and no more frames are given
        let before = AvatarPackTests.tick(sp, seconds: 0.8 + sp.delay)
        XCTAssertGreaterThan(before.count, 12)
        sp.interrupt()
        XCTAssertFalse(sp.isOpen); XCTAssertEqual(sp.framesWaiting, 0)
        XCTAssertNil(sp.mouth(at: CACurrentMediaTime()))
        let after = AvatarPackTests.tick(sp, seconds: 0.4)
        XCTAssertEqual(after.count, 0, "no lip frames after an interruption")
        XCTAssertEqual(sp.late, 0)
        // ---- and the next reply after the interruption is clean again
        try sp.append(Array(sound[0..<Int(0.6 * rate)]), sampleRate: rate)
        XCTAssertEqual(sp.replies, 4)
        let third = AvatarPackTests.tick(sp, seconds: 3) { !sp.isOpen }
        XCTAssertGreaterThanOrEqual(third.count, 15); XCTAssertEqual(sp.late, 0)
    }

    func testBurstyLiveAudioAt24kHz() throws { try burstyReply(rate: 24000) }
    func testBurstyLiveAudioAt16kHz() throws { try burstyReply(rate: 16000) }

    func testLiveAudioPausesAndStaysBounded() throws {
        let sp = try liveSession()
        let rate = 24000.0, sound = AvatarPackTests.tone(seconds: 1, rate: rate)
        // a stream that keeps up in real time (100 ms pieces every 100 ms) is joined without gaps
        let a0 = CACurrentMediaTime()
        for i in 0..<8 {
            try sp.append(Array(sound[(i * 2400)..<((i + 1) * 2400)]), sampleRate: rate)
            AvatarPackTests.tick(sp, seconds: a0 + Double(i + 1) * 0.1 - CACurrentMediaTime())
        }
        XCTAssertEqual(sp.heardEnd - sp.tPlay, 0.8, accuracy: 0.001, "no silence was put between pieces that arrived on time")
        XCTAssertEqual(sp.replies, 2)
        // a pause of 0.5 s inside the reply is filled with silence: same reply, one time line, and the pause is on it
        AvatarPackTests.tick(sp, seconds: 0.5)
        let b = CACurrentMediaTime()
        try sp.append(sound, sampleRate: rate)
        XCTAssertEqual(sp.replies, 2)
        XCTAssertEqual(sp.heardEnd - sp.tPlay, (b - a0) + 1.0, accuracy: 0.06, "the late piece is heard `delay` after it arrived")
        AvatarPackTests.tick(sp, seconds: 4) { !sp.isOpen }
        XCTAssertEqual(sp.late, 0)
        // many short replies: nothing accumulates
        for _ in 0..<6 {
            try sp.append(Array(sound[0..<4800]), sampleRate: rate)
            AvatarPackTests.tick(sp, seconds: 0.3)
            sp.interrupt()
            XCTAssertEqual(sp.framesWaiting, 0)
        }
        // sound that nobody shows (no view ticking) keeps at most three minutes of frames
        let long = [Float](repeating: 0, count: 16000 * 30)
        for _ in 0..<8 { try sp.append(long, sampleRate: 16000) }                    // four minutes
        let deadline = CACurrentMediaTime() + 20
        while sp.modelMsPerSecond == 0 || CACurrentMediaTime() < deadline { if sp.framesWaiting > 4400 { break }; usleep(50_000) }
        usleep(500_000)
        XCTAssertLessThanOrEqual(sp.framesWaiting, 4501 + 30)
        sp.interrupt()
    }
}
