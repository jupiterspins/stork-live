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
        XCTAssertEqual(v.preferredFramesPerSecond, 60, "the display link runs at 60 whatever the rate; the rate is kept in code")
        v.maxFramesPerSecond = 30
        XCTAssertEqual(v.normalFramesPerSecond, 30, "the 0.3 name is the same setting")
        XCTAssertEqual(v.targetFramesPerSecond, v.isDegraded ? min(30, v.degradedFramesPerSecond) : 30)
        XCTAssertEqual(v.preferredFramesPerSecond, 60)
        v.maxFramesPerSecond = 120
        XCTAssertEqual(v.preferredFramesPerSecond, 120)
    }

    // MARK: every 25 fps step is counted, whatever the drawing rate (review of 0.2.2)

    /// Display-link callbacks at `linkHz` for `seconds`, drawing at `fps`; returns steps counted, pictures drawn and first-of-step pictures.
    func simulate(linkHz: Double, fps: Int, seconds: Double = 20, everyStep: Bool = false, phase: Double = 0.0137)
        -> (steps: Int, draws: Int, stepPictures: Int, stepsVisited: Int) {
        var c = FrameClock(); let t0 = 1000.0; c.restart(t0)
        var steps = 0, draws = 0, pictures = 0, visited = 0, k = 0
        while true {
            let now = t0 + phase + Double(k) / linkHz; k += 1
            if now - t0 > seconds { break }
            let tk = c.tick(now: now, fps: fps, everyStep: everyStep)
            steps += tk.steps; if tk.newStep { visited += 1 }
            if tk.draw { draws += 1; if tk.firstOfStep { pictures += 1 }; c.drew(now) }
        }
        return (steps, draws, pictures, visited)
    }

    func testEveryStepIsCountedAtEveryDrawingRateOn60And120HzScreens() {
        for screen in [60.0, 120.0] {
            for maxFPS in [60, 120] {
                let link = min(screen, Double(FrameClock.displayRate(maxFPS: maxFPS)))       // what the display link runs at
                for fps in [60, 30, 25, 20, 15] where fps <= maxFPS {
                    let r = simulate(linkHz: link, fps: fps)
                    XCTAssertEqual(Double(r.steps) / 20, 25.0, accuracy: 0.051, "steps counted, \(screen) Hz screen, link \(link), drawing \(fps)")
                    XCTAssertEqual(r.stepsVisited, r.steps, "every step visited by a callback (\(link) Hz, \(fps))")
                    XCTAssertEqual(Double(r.draws) / 20, Double(min(fps, Int(link))), accuracy: 0.11, "pictures per second (\(link) Hz, \(fps))")
                }
            }
        }
    }

    func testStepsPassedWithoutACallbackAreStillCounted() {
        // a display link at a whole fraction of the refresh (what 0.2.2 asked for at 25 or 30 a second): 24 on 120 Hz, 20 on 60 Hz, 15
        for link in [24.0, 20.0, 15.0, 30.0] {
            let r = simulate(linkHz: link, fps: 25)
            XCTAssertEqual(Double(r.steps) / 20, 25.0, accuracy: 0.051, "steps counted with callbacks at \(link) Hz")
            XCTAssertLessThan(r.stepsVisited, r.steps + 1)
        }
    }

    func testRecordingsGetOnePictureForEveryStep() {
        for (link, fps) in [(60.0, 60), (60.0, 30), (60.0, 20), (60.0, 15), (120.0, 20), (120.0, 25)] {
            let r = simulate(linkHz: link, fps: fps, everyStep: true)
            XCTAssertEqual(r.stepPictures, r.steps, "one picture per step at \(fps) on \(link) Hz")
            XCTAssertGreaterThanOrEqual(r.draws, r.steps)
        }
    }

    func testHostLipCountersDoNotLoseStepsAtTwentyFramesPerSecond() throws {
        let ref = try pushedTone()
        let a = try XCTUnwrap(ref.streamAnchor), from = a + ref.lipLatency + 0.1, to = from + 1.6
        // reference: one call per step, exactly 25 a second
        var t = from
        while t < to { _ = ref.mouth(at: t); t += 0.04 }
        let reference = ref.framesShown
        XCTAssertGreaterThan(reference, 30)
        // the same stretch at 20 pictures a second, steps counted by the clock (callbacks at 60 Hz, and at 20 Hz: steps skipped)
        for link in [60.0, 20.0] {
            let p = try pushedTone()
            XCTAssertEqual(try XCTUnwrap(p.streamAnchor), a, accuracy: 1e-9)
            var c = FrameClock(); c.restart(from - 0.02); let start = p.framesShown
            var k = 0
            while true {
                let now = from + Double(k) / link; k += 1
                if now >= to { break }
                let tk = c.tick(now: now, fps: 20)
                if tk.newStep { _ = p.mouth(at: now, steps: tk.steps) }
                if tk.draw { c.drew(now) }
            }
            XCTAssertEqual(p.framesShown - start, reference, accuracy: 2, "lip frames shown, callbacks at \(link) Hz")
        }
    }

    // MARK: counters start afresh on a load and on resume (review of 0.2.2)

    func testMissesAndTheStepClockStartAfreshOnLoadAndResume() throws {
        var p = FramePacing()
        for k in 0..<7 { _ = p.stepped(gap: 3, now: 10 + Double(k) * 0.1) }
        for _ in 0..<5 { _ = p.refused(now: 11) }
        XCTAssertEqual(p.fallback, 25)
        p.reset(20)
        XCTAssertEqual(p.missed, 0); XCTAssertNil(p.fallback)
        _ = p.stepped(gap: 3, now: 20.2); XCTAssertEqual(p.missed, 0, "the grace period applies after a reset")
        for _ in 0..<FramePacing.behindLimit { _ = p.refused(now: 24) }
        XCTAssertNil(p.fallback, "refused draws before the reset were forgotten too")
        // a pause of 80-200 ms (2 to 5 steps) across a resume is neither a gap nor counted steps
        var c = FrameClock(); c.restart(100)
        _ = c.tick(now: 100.01, fps: 60); _ = c.tick(now: 100.05, fps: 60)
        c.resync()
        let tk = c.tick(now: 100.21, fps: 60)
        XCTAssertEqual(tk.gap, -1); XCTAssertEqual(tk.steps, 1); XCTAssertTrue(tk.draw)
        // the view: a new avatar starts with no misses
        let v = StorkLiveView()
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a"))
        try v.load(pack: pack)
        let later = CACurrentMediaTime() + 10
        for k in 0..<7 { _ = v.pacing.stepped(gap: 3, now: later + Double(k) * 0.1) }
        XCTAssertEqual(v.pacing.fallback, 25)
        try v.load(pack: pack)
        XCTAssertEqual(v.pacing.missed, 0); XCTAssertNil(v.pacing.fallback)
        XCTAssertEqual(v.clock.shown, -1)
    }

    // MARK: host audio gets the same smoothing, with no added delay

    /// 2 s of tone pushed in 10 ms pieces in real time on a fake clock.
    func pushedTone() throws -> HostAudioPipeline {
        final class Clock { var now = 500.0 }
        let p = HostAudioPipeline(), clock = Clock()
        p.clock = { clock.now }
        let speech = AvatarPackTests.tone(seconds: 2, rate: 48000)
        let n = 480, fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
        var o = 0
        while o < speech.count {
            let k = min(n, speech.count - o); b.frameLength = AVAudioFrameCount(k)
            for i in 0..<k { b.floatChannelData![0][i] = speech[o + i] }
            clock.now += Double(k) / 48000; p.push(b); p.drainSync(); o += k
        }
        return p
    }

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
        // frame f is due (held for a step) from anchor + latency + (f - 1) / 25 to + f / 25, so on average it is centred on f / 25: the
        // smoothed mouth with w = 0 is exactly frame f at anchor + latency + f / 25 (the lips are `lipLatency` after the pushed sound,
        // as before 0.2.2; 0.2.2 showed it at the middle of its due time, 20 ms earlier)
        let a = try XCTUnwrap(p.streamAnchor)
        let lat = p.lipLatency, f = 26, mid = a + lat + (Double(f) - 0.5) / 25, at = a + lat + Double(f) / 25
        XCTAssertEqual(lat, 0.265, accuracy: 1e-9)
        let raw = try XCTUnwrap(p.mouth(at: mid))
        let s0 = try XCTUnwrap(p.smoothMouth(at: at, w: 0))
        for k in 0..<16 { XCTAssertEqual(s0[k], raw[k], accuracy: 1e-6) }
        // half a step earlier it is half way from frame f - 1 to frame f
        let prev = try XCTUnwrap(p.mouth(at: mid - 0.04)), next = try XCTUnwrap(p.mouth(at: mid + 0.04))
        let half = try XCTUnwrap(p.smoothMouth(at: mid, w: 0))
        for k in 0..<16 { XCTAssertEqual(half[k], 0.5 * prev[k] + 0.5 * raw[k], accuracy: 1e-5) }
        // smoothing mixes in the neighbours: [w, 1 - 2w, w]
        let s = try XCTUnwrap(p.smoothMouth(at: at, w: 0.2))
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
