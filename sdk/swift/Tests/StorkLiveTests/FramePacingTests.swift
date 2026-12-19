import XCTest
import Foundation
import AVFoundation
@_spi(Testing) @testable import StorkLive

/// The merge of upstream 0.2.2 (smoothing, up to 60 fps, missed-step fallback) with 0.3 (heat cap, host audio, conversation gestures).
final class FramePacingTests: XCTestCase {

    /// Steps 25 a second from `from` for `seconds`, each `gap` steps after the last; returns the clock.
    @discardableResult
    func run(_ p: inout FramePacing, from: Double, seconds: Double, gap: Int = 1, counting: Bool = true) -> Double {
        var t = from
        while t < from + seconds { t += Double(gap) / 25; _ = p.stepped(gap: gap, now: t, counting: counting) }
        return t
    }

    func testMissesAreIgnoredForThreeSecondsAfterLoadOrResume() {
        var p = FramePacing()
        p.startGrace(100)
        for k in 0..<10 { _ = p.stepped(gap: 3, now: 100 + Double(k) * 0.25) }      // load-time hitches, all within 3 s
        XCTAssertEqual(p.missed, 0); XCTAssertNil(p.fallback)
        XCTAssertFalse(p.refused(now: 101), "refused draws in the grace period do not count either")
        _ = p.stepped(gap: 3, now: 103.1); _ = p.stepped(gap: 3, now: 103.2)
        XCTAssertEqual(p.missed, 2); XCTAssertEqual(p.fallback, 30)
        // back from the background: a new grace period
        p.startGrace(200)
        for k in 0..<10 { _ = p.stepped(gap: 2, now: 200 + Double(k) * 0.2) }
        XCTAssertEqual(p.missed, 2)
    }

    func testOnlyGapsOfTwoToFiveStepsAreMisses() {
        var p = FramePacing()
        for (k, gap) in [1, 6, 10, 50, 1, 6].enumerated() { _ = p.stepped(gap: gap, now: 10 + Double(k) * 0.1) }
        XCTAssertEqual(p.missed, 0, "a longer gap is a pause, not slowness")
        for (k, gap) in [2, 3, 4, 5, 2, 5].enumerated() { _ = p.stepped(gap: gap, now: 11 + Double(k) * 0.1) }
        XCTAssertEqual(p.missed, 6); XCTAssertEqual(p.fallback, 25, "six misses: one frame per step")
        XCTAssertEqual(p.target(maxFPS: 60, degraded: false, degradedFPS: 20), 25)
    }

    func testOneMissIsForgottenEveryTenSecondsSoTheRateClimbsBack() {
        var p = FramePacing()
        for k in 0..<6 { _ = p.stepped(gap: 2, now: 10 + Double(k) * 0.1) }
        XCTAssertEqual(p.fallback, 25)
        var t = run(&p, from: 10.5, seconds: 9.8)
        XCTAssertEqual(p.missed, 6, "nothing forgotten before 10 s")
        t = run(&p, from: t, seconds: 0.4)
        XCTAssertEqual(p.missed, 5); XCTAssertEqual(p.fallback, 30)
        t = run(&p, from: t, seconds: 30)
        XCTAssertEqual(p.missed, 2); XCTAssertEqual(p.fallback, 30)
        t = run(&p, from: t, seconds: 10.1)
        XCTAssertEqual(p.missed, 1); XCTAssertNil(p.fallback, "back to the full rate")
        XCTAssertEqual(p.target(maxFPS: 60, degraded: false, degradedFPS: 20), 60)
        // a new miss restarts the 10 s
        _ = p.stepped(gap: 2, now: t + 0.04); _ = run(&p, from: t + 0.04, seconds: 9.5)
        XCTAssertEqual(p.missed, 2)
        // the graphics chip falling behind drops to 30, and that too is forgotten in time
        var q = FramePacing()
        for k in 0...FramePacing.behindLimit { _ = q.refused(now: 5 + Double(k) * 0.02) }
        XCTAssertEqual(q.fallback, 30)
        _ = run(&q, from: 6, seconds: 20.1)
        XCTAssertNil(q.fallback)
    }

    func testHeatCapAndFallbackCombineAsTheirMinimum() {
        var p = FramePacing()
        XCTAssertEqual(p.target(maxFPS: 60, degraded: false, degradedFPS: 20), 60)
        XCTAssertEqual(p.target(maxFPS: 200, degraded: false, degradedFPS: 20), 120)
        XCTAssertEqual(p.target(maxFPS: 60, degraded: true, degradedFPS: 20), 20)
        // degraded below 25: skipped steps are expected and are not misses (the view passes counting: false)
        _ = run(&p, from: 0, seconds: 5, gap: 2, counting: false)
        XCTAssertEqual(p.missed, 0)
        _ = p.stepped(gap: 2, now: 6); _ = p.stepped(gap: 2, now: 6.1)
        XCTAssertEqual(p.target(maxFPS: 60, degraded: false, degradedFPS: 20), 30)
        XCTAssertEqual(p.target(maxFPS: 60, degraded: true, degradedFPS: 20), 20, "min(cap, fallback)")
        XCTAssertEqual(p.target(maxFPS: 60, degraded: true, degradedFPS: 45), 30, "min(cap, fallback)")
    }

    func testTheViewStartsAtTheFullRateAndHonoursTheCap() throws {
        let v = StorkLiveView()
        try v.load(pack: try AvatarPack(base: try AvatarPackTests.avatarBase("a")))
        let expect = v.isDegraded ? min(60, v.degradedFramesPerSecond) : 60
        XCTAssertEqual(v.targetFramesPerSecond, expect)
        XCTAssertEqual(v.preferredFramesPerSecond, expect)
        v.maxFramesPerSecond = 30
        XCTAssertEqual(v.normalFramesPerSecond, 30, "the 0.3 name is the same setting")
        XCTAssertEqual(v.targetFramesPerSecond, v.isDegraded ? min(30, v.degradedFramesPerSecond) : 30)
    }

    // MARK: host audio gets the same smoothing, with no added delay

    func testHostAudioMouthIsSmoothedAndBlendedWithoutDelay() throws {
        let p = HostAudioPipeline()
        let box = UnsafeMutablePointer<Double>.allocate(capacity: 1); defer { box.deallocate() }
        let start = 500.0; box.pointee = start; p.clock = { box.pointee }
        let speech = AvatarPackTests.tone(seconds: 2, rate: 48000)
        let n = 480, fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
        var o = 0
        while o < speech.count {                                                     // 10 ms pieces in real time on the fake clock
            let k = min(n, speech.count - o); b.frameLength = AVAudioFrameCount(k)
            for i in 0..<k { b.floatChannelData![0][i] = speech[o + i] }
            box.pointee += Double(k) / 48000; p.push(b); p.drainSync(); o += k
        }
        // frame f is due at anchor + latency + (f - 1) / 25; at the middle of frame f's 40 ms, the smoothed mouth with w = 0 is that frame
        let a = try XCTUnwrap(p.streamAnchor)
        let lat = p.lipLatency, f = 26, mid = a + lat + (Double(f) - 0.5) / 25
        let raw = try XCTUnwrap(p.mouth(at: mid))
        let s0 = try XCTUnwrap(p.smoothMouth(at: mid, w: 0))
        for k in 0..<16 { XCTAssertEqual(s0[k], raw[k], accuracy: 1e-6) }
        // smoothing mixes in the neighbours: [w, 1 - 2w, w]
        let prev = try XCTUnwrap(p.mouth(at: mid - 0.04)), next = try XCTUnwrap(p.mouth(at: mid + 0.04))
        let s = try XCTUnwrap(p.smoothMouth(at: mid, w: 0.2))
        for k in 0..<16 { XCTAssertEqual(s[k], 0.2 * prev[k] + 0.6 * raw[k] + 0.2 * next[k], accuracy: 1e-5) }
        // no added delay: whenever a step's own frame is due and made, the smoothed mouth is there too
        for j in 0..<40 {
            let t = a + lat + Double(j) * 0.013
            if p.mouth(at: t) != nil { XCTAssertNotNil(p.smoothMouth(at: t, w: 0.2), "at \(t - a)") }
        }
    }

    // MARK: conversation gestures blend with the drawn frames

    func testNodsAndGlancesSurviveTheBlendedDrawing() throws {
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a")), idle = try IdleDriver.bundledIdle()
        func run(_ state: StorkLiveConversationState) throws -> (pitch: [Double], yaw: [Double]) {
            var seed = 0.321
            let rnd = { () -> Double in seed = (seed * 9301 + 0.49297).truncatingRemainder(dividingBy: 1); return seed }
            var d = try IdleDriver(avatar: pack, idle: idle, mouthControls: 16, random: rnd); d.idle = .still; d.conversation = state
            var pitch: [Double] = [], yaw: [Double] = [], lastYaw: Double? = nil, maxJump = 0.0
            for i in 0..<750 {
                d.step(i, heard: false)
                for fr in [0.0, 0.4, 0.8] {                                         // 60 a second, roughly
                    let f = d.frame(i, fr, mouth: nil, dt: 16)
                    pitch.append(Double(f.pose[0])); yaw.append(Double(f.pose[1]))
                    if let l = lastYaw { maxJump = max(maxJump, abs(Double(f.pose[1]) - l)) }; lastYaw = Double(f.pose[1])
                }
            }
            XCTAssertLessThan(maxJump, 0.05, "no step in the head between drawn frames")
            return (pitch, yaw)
        }
        func spread(_ x: [Double]) -> Double { (x.max() ?? 0) - (x.min() ?? 0) }
        let base = try run(.idle), listen = try run(.listening), think = try run(.thinking)
        XCTAssertGreaterThan(spread(listen.pitch), spread(base.pitch) * 3, "listening: nods")
        XCTAssertGreaterThan(spread(think.yaw), spread(base.yaw) * 3, "thinking: a glance aside")
    }
}
