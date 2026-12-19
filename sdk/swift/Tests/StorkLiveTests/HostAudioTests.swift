import XCTest
import Foundation
import AVFoundation
import Metal
import QuartzCore
@_spi(Testing) @testable import StorkLive

final class HostAudioTests: XCTestCase {

    // MARK: the ring

    func testRingWrapsAroundAndDropsWhatDoesNotFit() {
        let r = AudioRing(capacity: 1000)
        XCTAssertEqual(r.capacity, 1024)
        var out = [Float](repeating: 0, count: 2048)
        var next: Float = 0, expect: Float = 0
        for round in 0..<10 {                                                   // 700 in, 700 out, ten times: wraps around the 1024 slots
            XCTAssertEqual(r.produce(700) { _ in next += 1; return next }, 700, "round \(round)")
            let n = out.withUnsafeMutableBufferPointer { r.read(into: $0.baseAddress!, max: 2048) }
            XCTAssertEqual(n, 700)
            for i in 0..<n { expect += 1; XCTAssertEqual(out[i], expect) }
        }
        XCTAssertEqual(r.writtenTotal, 7000); XCTAssertEqual(r.readTotal, 7000); XCTAssertEqual(r.droppedTotal, 0)
        // full: what does not fit is dropped and counted, never overwritten
        XCTAssertEqual(r.produce(1500) { Float($0) }, 1024)
        XCTAssertEqual(r.droppedTotal, 476); XCTAssertEqual(r.available, 1024)
        let n = out.withUnsafeMutableBufferPointer { r.read(into: $0.baseAddress!, max: 2048) }
        XCTAssertEqual(n, 1024); XCTAssertEqual(out[0], 0); XCTAssertEqual(out[1023], 1023)
        // skip (flush) never passes the writer
        r.produce(100) { _ in 1 }
        r.skip(to: r.readTotal + 40); XCTAssertEqual(r.available, 60)
        r.skip(to: 1_000_000); XCTAssertEqual(r.available, 0)
    }

    func testRingOneProducerOneConsumerOnTwoThreads() {
        let r = AudioRing(capacity: 4096), total = 2_000_000
        let done = expectation(description: "producer")
        Thread.detachNewThread {
            var i = 0
            while i < total {                                                   // as an audio thread would: only what fits
                if r.capacity - r.available < 480 { usleep(50); continue }
                i += r.produce(min(480, total - i)) { Float((i + $0) % 65536) }
            }
            done.fulfill()
        }
        var got = 0, bad = 0, out = [Float](repeating: 0, count: 1000)
        let end = Date().addingTimeInterval(20)
        while got < total && Date() < end {
            let n = out.withUnsafeMutableBufferPointer { r.read(into: $0.baseAddress!, max: 1000) }
            for k in 0..<n where out[k] != Float((got + k) % 65536) { bad += 1 }
            got += n; if n == 0 { usleep(20) }
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(got, total)
        XCTAssertEqual(bad, 0, "every sample arrives once, in order")
        XCTAssertEqual(r.droppedTotal, 0)
    }

    // MARK: downmix

    func drain(_ r: AudioRing) -> [Float] {
        var out = [Float](repeating: 0, count: r.available)
        let n = out.withUnsafeMutableBufferPointer { r.read(into: $0.baseAddress!, max: $0.count) }
        return Array(out.prefix(n))
    }

    func testDownmixInt16AndFloatInterleavedAndPlanar() {
        let r = AudioRing(capacity: 1024)
        let i16: [Int16] = [16384, -16384, 32767, 32767, -32768, 0]                       // 3 stereo frames
        i16.withUnsafeBufferPointer { _ = Downmix.interleaved($0.baseAddress!, frames: 3, channels: 2, into: r, Downmix.int16) }
        var m = drain(r)
        XCTAssertEqual(m.count, 3); XCTAssertEqual(m[0], 0, accuracy: 1e-6); XCTAssertEqual(m[1], 32767 / 32768, accuracy: 1e-6); XCTAssertEqual(m[2], -0.5, accuracy: 1e-6)
        let f: [Float] = [0.2, 0.4, 0.6, -1, -1, -1]                                       // 2 frames of 3 channels
        f.withUnsafeBufferPointer { _ = Downmix.interleaved($0.baseAddress!, frames: 2, channels: 3, into: r, Downmix.float) }
        m = drain(r); XCTAssertEqual(m[0], 0.4, accuracy: 1e-6); XCTAssertEqual(m[1], -1, accuracy: 1e-6)
        // planar, through AVAudioPCMBuffer, as LiveKit hands it over
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4)!; b.frameLength = 4
        for i in 0..<4 { b.floatChannelData![0][i] = Float(i) * 0.1; b.floatChannelData![1][i] = Float(i) * 0.3 }
        let p = HostAudioPipeline(); p.push(b)
        m = drain(p.ring); XCTAssertEqual(m.count, 4); for i in 0..<4 { XCTAssertEqual(m[i], Float(i) * 0.2, accuracy: 1e-6) }
        // Int16 interleaved stereo buffer
        let fi = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!
        let bi = AVAudioPCMBuffer(pcmFormat: fi, frameCapacity: 3)!; bi.frameLength = 3
        let d = bi.int16ChannelData![0]; for k in 0..<6 { d[k] = i16[k] }
        p.push(bi)
        m = drain(p.ring); XCTAssertEqual(m.count, 3); XCTAssertEqual(m[1], 32767 / 32768, accuracy: 1e-6); XCTAssertEqual(m[2], -0.5, accuracy: 1e-6)
        // Float32 interleaved stereo buffer
        let ff = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 2, interleaved: true)!
        let bf = AVAudioPCMBuffer(pcmFormat: ff, frameCapacity: 2)!; bf.frameLength = 2
        let q = bf.floatChannelData![0]; q[0] = 1; q[1] = 0; q[2] = -0.5; q[3] = -0.5
        p.push(bf)
        m = drain(p.ring); XCTAssertEqual(m, [0.5, -0.5])
    }

    // MARK: resampling

    static func sine(_ hz: Double, seconds: Double, rate: Double, amp: Double = 0.5) -> [Float] {
        (0..<Int(seconds * rate)).map { Float(amp * sin(2 * Double.pi * hz * Double($0) / rate)) }
    }
    static func rms(_ x: ArraySlice<Float>) -> Double { (x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count))).squareRoot() }
    static func crossings(_ x: ArraySlice<Float>) -> Int { var n = 0, prev = x.first ?? 0; for v in x.dropFirst() { if (prev < 0) != (v < 0) { n += 1 }; prev = v }; return n }

    func resample(_ x: [Float], from: Double, pieces: [Int] = [4096]) -> [Float] {
        let rs = StreamResampler(from: from, to: 16000); var out: [Float] = [], o = 0, k = 0
        while o < x.count { let n = min(pieces[k % pieces.count], x.count - o); x.withUnsafeBufferPointer { rs.process($0.baseAddress! + o, count: n, into: &out) }; o += n; k += 1 }
        return out
    }

    func testResampleTo16kHzKeepsSpeechBandAndDropsWhatWouldAlias() {
        for rate in [48000.0, 44100, 24000, 16000, 8000] {
            let x = HostAudioTests.sine(440, seconds: 1, rate: rate), y = resample(x, from: rate)
            XCTAssertEqual(Double(y.count), 16000, accuracy: 2, "\(rate): one second in, one second out")
            let mid = y[2000..<14000]
            XCTAssertEqual(HostAudioTests.rms(mid), 0.5 / 2.0.squareRoot(), accuracy: 0.02, "\(rate): a 440 Hz tone keeps its level")
            XCTAssertEqual(Double(HostAudioTests.crossings(mid)), 440 * 2 * 0.75, accuracy: 4, "\(rate): and its pitch")
        }
        // 12 kHz at 48 kHz would fold to 4 kHz at 16 kHz: the low-pass removes it
        let hi = resample(HostAudioTests.sine(12000, seconds: 1, rate: 48000), from: 48000)
        XCTAssertLessThan(HostAudioTests.rms(hi[2000..<14000]), 0.01, "above the new Nyquist frequency is filtered, not aliased")
        // the same stream in odd pieces comes out the same
        let s = AvatarPackTests.tone(seconds: 1, rate: 48000)
        let whole = resample(s, from: 48000), pieces = resample(s, from: 48000, pieces: [1, 480, 7, 1023, 4800, 13])
        XCTAssertEqual(whole.count, pieces.count)
        for i in 0..<min(whole.count, pieces.count) { XCTAssertEqual(whole[i], pieces[i], accuracy: 1e-5) }
    }

    // MARK: the pipeline

    /// Pushes `x` (mono, `rate`) as 10 ms stereo Int16 buffers in real time on a fake clock, draining after each, and returns the clock.
    @discardableResult
    func play(_ p: HostAudioPipeline, _ x: [Float], rate: Double, clock: inout Double) -> Double {
        let n = Int(rate / 100); var o = 0
        let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 2, interleaved: true)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
        while o < x.count {
            let k = min(n, x.count - o); b.frameLength = AVAudioFrameCount(k)
            let d = b.int16ChannelData![0]
            for i in 0..<k { let v = Int16(max(-32767, min(32767, x[o + i] * 32767))); d[2 * i] = v; d[2 * i + 1] = v }
            clock += Double(k) / rate
            p.push(b); p.drainSync(); o += k
        }
        return clock
    }

    func testHostAudioMakesLipFramesOnTheTimeLineAndShutsOnSilence() throws {
        let p = HostAudioPipeline(); var now = 1000.0
        let box = UnsafeMutablePointer<Double>.allocate(capacity: 1); defer { box.deallocate() }
        p.clock = { box.pointee }
        let motion = try LocalMotion.bundled()
        XCTAssertEqual(p.lipLatency, motion.delay + 0.05, accuracy: 1e-9)
        let rest = try IdleDriver.bundledIdle().floats("rest")
        let speech = AvatarPackTests.tone(seconds: 2, rate: 48000), silence = [Float](repeating: 0, count: 48000 * 2)
        box.pointee = now
        // 2 s of sound
        let start = now
        var c = now; c = play(p, speech, rate: 48000, clock: &c); box.pointee = c; now = c
        // its frames: frame f is due at start + latency + (f - 1) / 25; look at the middle of the sound
        XCTAssertGreaterThan(p.framesProduced, 35, "about 25 frames a second of sound")
        let t = start + p.lipLatency + 1.0
        let m = try XCTUnwrap(p.mouth(at: t), "the frame for 1 s into the sound is there")
        let open = zip(m.prefix(16), rest.prefix(16)).map { abs($0 - $1) }.max()!
        XCTAssertGreaterThan(open, 0.05, "the mouth moves while there is sound")
        XCTAssertTrue(p.heard(at: t))
        // 2 s of silence: the gate shuts the mouth, the head is told it is silence
        c = play(p, silence, rate: 48000, clock: &c); box.pointee = c
        let late = start + 2 + p.lipLatency + 0.9
        if let shut = p.mouth(at: late) { XCTAssertEqual(zip(shut.prefix(16), rest.prefix(16)).map { abs($0 - $1) }.max()!, 0, accuracy: 1e-4, "silence: the mouth is at rest") }
        XCTAssertFalse(p.heard(at: late))
        // flush: nothing is shown for what was pushed before it
        c = play(p, Array(speech.prefix(24000)), rate: 48000, clock: &c); box.pointee = c
        p.flush(); p.drainSync()
        XCTAssertNil(p.mouth(at: c + p.lipLatency - 0.2), "flushed")
        // a long gap ends the stream
        box.pointee = c + 1; p.drainSync()
        XCTAssertNil(p.mouth(at: c + 1))
    }

    func testHostModeFromTheView() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device here") }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let before = (session.category, session.mode, session.categoryOptions)
        #endif
        let v = StorkLiveView(); v.audioMode = .host
        let x = AvatarPackTests.tone(seconds: 0.5, rate: 48000)
        x.withUnsafeBufferPointer { v.pushPlayedAudio($0, sampleRate: 48000) }
        let end = Date().addingTimeInterval(1.5)
        while v.hostAudio.framesProduced == 0 && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertGreaterThan(v.hostAudio.framesProduced, 0, "the view's consumer drains the ring on its own")
        XCTAssertFalse(v.hasSpeechSession, "host mode makes no audio output of its own")
        do { try v.appendAudio(x, sampleRate: 48000); XCTFail("appendAudio plays; not in host mode") } catch let e as StorkLiveError { if case .wrongAudioMode = e {} else { XCTFail("\(e)") } }
        XCTAssertFalse(v.hasSpeechSession)
        #if os(iOS)
        XCTAssertEqual(session.category, before.0); XCTAssertEqual(session.mode, before.1); XCTAssertEqual(session.categoryOptions, before.2)
        #endif
        v.audioMode = .managed
        XCTAssertFalse(v.hostAudio.isRunning)
    }

    #if os(iOS)
    final class FakeAudioSession: AudioSessionControl {
        var calls: [String] = []
        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws { calls.append("category \(category.rawValue) \(mode.rawValue) \(options.rawValue)") }
        func setActive(_ active: Bool) throws { calls.append("active \(active)") }
        var outputLatency: TimeInterval { 0.01 }
    }

    func testSessionPolicy() throws {
        let fake = FakeAudioSession()
        let managed = SpeechSession(motion: try LocalMotion.bundled(), delay: nil, volume: 0, policy: .managed(options: [.mixWithOthers]), audioSession: fake)
        do { try managed.append([0], sampleRate: 16000) } catch { throw XCTSkip("no audio output here: \(error)") }
        XCTAssertEqual(fake.calls, ["category \(AVAudioSession.Category.playback.rawValue) \(AVAudioSession.Mode.spokenAudio.rawValue) \(AVAudioSession.CategoryOptions.mixWithOthers.rawValue)", "active true"])
        managed.interrupt()
        let fake2 = FakeAudioSession()
        let hosted = SpeechSession(motion: try LocalMotion.bundled(), delay: nil, volume: 0, policy: .hostManaged, audioSession: fake2)
        try hosted.append([0], sampleRate: 16000)
        XCTAssertEqual(fake2.calls, [], "hostManaged: the SDK never touches the session")
        // an engine reconfiguration drops the reply; the next sound plays again
        try hosted.append(AvatarPackTests.tone(seconds: 0.2, rate: 24000), sampleRate: 24000)
        XCTAssertTrue(hosted.isOpen)
        hosted.engineReconfigured()
        XCTAssertFalse(hosted.isOpen); XCTAssertEqual(hosted.engineRestarts, 1)
        try hosted.append(AvatarPackTests.tone(seconds: 0.2, rate: 24000), sampleRate: 24000)
        XCTAssertTrue(hosted.isOpen)
        hosted.interrupt()
    }
    #endif

    // MARK: telemetry

    #if canImport(MetalKit)
    func testTelemetryOffSendsNothing() throws {
        let p = try SessionTests.packs()
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device here") }
        let t = FakeTransport(); t.answer = { _ in SessionTests.ok }
        let v = StorkLiveView(siteKey: "pk_stork_abc"); v.debugBuild = false; v.sessionTransport = t; v.telemetryEnabled = false
        try v.load(pack: p.marked)
        try v.load(pack: p.marked)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(t.calls.count, 0, "no request at all")
        XCTAssertNil(v.noticeShown)
        // a keyless release build still shows the band, decided on the device
        let v2 = StorkLiveView(); v2.debugBuild = false; v2.sessionTransport = t; v2.telemetryEnabled = false
        try v2.load(pack: p.bare)
        XCTAssertEqual(v2.noticeShown, "key"); XCTAssertEqual(t.calls.count, 0)
        // and on: the endpoint is the one given
        let v3 = StorkLiveView(siteKey: "pk"); v3.sessionTransport = t; v3.telemetryEndpoint = URL(string: "https://example.com/count/")!
        try v3.load(pack: p.bare)
        XCTAssertEqual(t.calls.first?.url.absoluteString, "https://example.com/count/session")
    }
    #endif

    // MARK: conversation state

    func testConversationStates() throws {
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a")), idle = try IdleDriver.bundledIdle()
        func run(_ state: StorkLiveConversationState, gestures: Bool = true, frames: Int = 750) throws -> (pitch: [Double], yaw: [Double], eyes: [Float]) {
            var seed = 0.321
            let rnd = { () -> Double in seed = (seed * 9301 + 0.49297).truncatingRemainder(dividingBy: 1); return seed }
            var d = try IdleDriver(avatar: pack, idle: idle, mouthControls: 16, random: rnd); d.idle = .still; d.gesturesEnabled = gestures
            d.conversation = state
            var pitch: [Double] = [], yaw: [Double] = [], eyes: [Float] = []
            for i in 0..<frames { let f = d.tick(i, mouth: nil); pitch.append(Double(f.pose[0])); yaw.append(Double(f.pose[1])); eyes.append(f.bs[16]) }
            return (pitch, yaw, eyes)
        }
        func spread(_ x: [Double]) -> Double { (x.max() ?? 0) - (x.min() ?? 0) }
        let base = try run(.idle), listen = try run(.listening), think = try run(.thinking), off = try run(.listening, gestures: false), speak = try run(.speaking)
        XCTAssertEqual(base.pitch, speak.pitch, "speaking while silent: the idle behaviour")
        XCTAssertGreaterThan(spread(listen.pitch), spread(base.pitch) * 3, "listening: nods")
        XCTAssertEqual(spread(listen.yaw), spread(base.yaw), accuracy: 1e-6, "listening: no glances")
        XCTAssertGreaterThan(spread(think.yaw), spread(base.yaw) * 3, "thinking: a glance aside")
        XCTAssertEqual(spread(off.pitch), spread(base.pitch), accuracy: 1e-6, "gestures off (Reduce Motion): nothing extra")
        // nods are rate-limited: count the bumps
        var nods = 0, inNod = false; let mean = base.pitch.reduce(0, +) / Double(base.pitch.count), thr = (listen.pitch.max()! - mean) * 0.5
        for v in listen.pitch { if !inNod && v - mean > thr { nods += 1; inNod = true } else if inNod && v - mean < thr * 0.3 { inNod = false } }
        XCTAssertTrue((2...12).contains(nods), "a nod every 2.5 to 7 s over 30 s: \(nods)")
    }
}
