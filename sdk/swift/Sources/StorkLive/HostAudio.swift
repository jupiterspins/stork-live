// Host audio: the app plays the sound itself (a WebRTC call, its own player) and shows the avatar what it played.
//
//   view.audioMode = .host                                    // the SDK never touches AVAudioSession or an audio engine
//   view.pushPlayedAudio(buffer)                              // from the audio thread, every buffer the app renders (AVAudioPCMBuffer)
//   view.pushPlayedAudio(samples, sampleRate: 48000, channels: 2)   // or raw Float / Int16 samples, interleaved
//   view.lipLatency                                           // how far the lips trail what was pushed: delay your playout by this much
//   view.flush()                                              // barge-in: queued lip frames are dropped, the mouth eases shut
//
// The audio thread only copies (and downmixes) into a lock-free single-producer ring: no allocation, no lock, no Objective-C dispatch
// beyond reading the buffer's format. A consumer queue drains the ring every 10 ms, resamples to the lip model's 16 kHz, runs the model
// and keeps the frames, each stamped with the moment its sound was pushed; the view shows frame F `lipLatency` after its sound arrived.
#if canImport(AVFoundation)
import Foundation
import AVFoundation
import QuartzCore
import CStorkLiveAtomics

/// Who plays the avatar's voice.
public enum StorkLiveAudioMode: String, Sendable, CaseIterable {
    /// The SDK plays it (`speak`, `appendAudio`) through its own audio engine. The default, and the behaviour before 0.3.
    case managed
    /// The app plays it and hands the played samples to `pushPlayedAudio`. The SDK never touches AVAudioSession or an audio engine.
    case host
}

// MARK: - the ring

/// A lock-free ring of mono samples for exactly one producer thread and one consumer thread at a time.
/// Positions are running totals (never wrapped), so "how many were ever written" doubles as a sample clock.
final class AudioRing: @unchecked Sendable {
    let capacity: Int
    private let mask: Int
    private let buf: UnsafeMutablePointer<Float>
    private let idx: UnsafeMutablePointer<Int64>      // [0] written total, [1] read total, [2] dropped total (producer only)

    /// `capacity` is rounded up to a power of two.
    init(capacity: Int) {
        var c = 1; while c < max(2, capacity) { c <<= 1 }
        self.capacity = c; mask = c - 1
        buf = .allocate(capacity: c); buf.initialize(repeating: 0, count: c)
        idx = .allocate(capacity: 3); idx.initialize(repeating: 0, count: 3)
    }
    deinit { buf.deallocate(); idx.deallocate() }

    var writtenTotal: Int64 { stork_atomic_load_acquire(idx) }
    var readTotal: Int64 { stork_atomic_load_acquire(idx + 1) }
    /// Samples the producer had to drop because the consumer was too far behind.
    var droppedTotal: Int64 { stork_atomic_load_relaxed(idx + 2) }
    var available: Int { Int(writtenTotal - readTotal) }

    /// Producer side: writes up to `n` samples, sample `i` given by `sample(i)`; what does not fit is dropped and counted. Returns the count written.
    @inline(__always) @discardableResult
    func produce(_ n: Int, _ sample: (Int) -> Float) -> Int {
        guard n > 0 else { return 0 }
        let w = stork_atomic_load_relaxed(idx), r = stork_atomic_load_acquire(idx + 1)
        let room = capacity - Int(w - r), k = min(n, room)
        var p = Int(w) & mask
        for i in 0..<k { buf[p] = sample(i); p = (p + 1) & mask }
        if k < n { stork_atomic_store_relaxed(idx + 2, stork_atomic_load_relaxed(idx + 2) + Int64(n - k)) }
        stork_atomic_store_release(idx, w + Int64(k))
        return k
    }

    /// Consumer side: copies up to `max` samples into `out`. Returns the count.
    func read(into out: UnsafeMutablePointer<Float>, max m: Int) -> Int {
        let r = stork_atomic_load_relaxed(idx + 1), w = stork_atomic_load_acquire(idx)
        let k = min(m, Int(w - r)); guard k > 0 else { return 0 }
        let start = Int(r) & mask, first = min(k, capacity - start)
        out.update(from: buf + start, count: first)
        if k > first { (out + first).update(from: buf, count: k - first) }
        stork_atomic_store_release(idx + 1, r + Int64(k))
        return k
    }

    /// Consumer side: drops everything written before running total `total` (or everything, when it is past the writer).
    func skip(to total: Int64) {
        let r = stork_atomic_load_relaxed(idx + 1), w = stork_atomic_load_acquire(idx)
        let t = min(max(total, r), w)
        if t > r { stork_atomic_store_release(idx + 1, t) }
    }
}

// MARK: - downmix and resampling

/// Downmixing on the producer side: every layout an AVAudioPCMBuffer or a raw pointer can have, to mono, straight into the ring.
enum Downmix {
    /// Interleaved frames of `channels` samples (L R L R …).
    @inline(__always)
    static func interleaved<T>(_ p: UnsafePointer<T>, frames: Int, channels: Int, into ring: AudioRing, _ f: (T) -> Float) -> Int {
        let c = max(1, channels), k = 1 / Float(c)
        if c == 1 { return ring.produce(frames) { f(p[$0]) } }
        return ring.produce(frames) { i in var s: Float = 0; let o = i * c; for ch in 0..<c { s += f(p[o + ch]) }; return s * k }
    }
    /// One buffer per channel.
    @inline(__always)
    static func planar<T>(_ p: UnsafePointer<UnsafeMutablePointer<T>>, frames: Int, channels: Int, into ring: AudioRing, _ f: (T) -> Float) -> Int {
        let c = max(1, channels), k = 1 / Float(c)
        if c == 1 { let q = p[0]; return ring.produce(frames) { f(q[$0]) } }
        return ring.produce(frames) { i in var s: Float = 0; for ch in 0..<c { s += f(p[ch][i]) }; return s * k }
    }
    @inline(__always) static func float(_ v: Float) -> Float { v }
    @inline(__always) static func int16(_ v: Int16) -> Float { Float(v) * (1 / 32768) }
    @inline(__always) static func int32(_ v: Int32) -> Float { Float(Double(v) * (1 / 2147483648.0)) }
}

/// A streaming resampler to a fixed output rate: an 8th-order Butterworth low-pass below the lower Nyquist frequency (when shrinking),
/// then linear interpolation. Its state carries across calls, so a stream cut into pieces of any size comes out the same.
final class StreamResampler {
    let inRate: Double, outRate: Double
    private let step: Double
    private var pos = 0.0                      // position of the next output sample, in input samples, relative to `last` (index 0)
    private var last: Float = 0, primed = false
    // four biquads (direct form I state)
    private var b: [(b0: Float, b1: Float, b2: Float, a1: Float, a2: Float)] = []
    private var z = [Float](repeating: 0, count: 16)

    init(from inRate: Double, to outRate: Double) {
        self.inRate = inRate; self.outRate = outRate; step = inRate / outRate
        if inRate > outRate * 1.0001 {
            let fc = 0.42 * outRate, w = 2 * Double.pi * fc / inRate, cw = cos(w), sw = sin(w)
            for q in [0.50979558, 0.60134489, 0.89997622, 2.56291545] {               // Butterworth, 8th order
                let alpha = sw / (2 * q), a0 = 1 + alpha
                let b0 = (1 - cw) / 2 / a0, b1 = (1 - cw) / a0, a1 = -2 * cw / a0, a2 = (1 - alpha) / a0
                b.append((Float(b0), Float(b1), Float(b0), Float(a1), Float(a2)))
            }
        }
    }

    func reset() { pos = 0; last = 0; primed = false; for i in z.indices { z[i] = 0 } }

    /// Resamples `n` input samples, appending the output to `out`.
    func process(_ input: UnsafePointer<Float>, count n: Int, into out: inout [Float]) {
        guard n > 0 else { return }
        if inRate == outRate { out.append(contentsOf: UnsafeBufferPointer(start: input, count: n)); return }
        var x = [Float](UnsafeBufferPointer(start: input, count: n))
        for s in 0..<b.count {                                                          // the low-pass, in place
            let c = b[s]; var x1 = z[s * 4], x2 = z[s * 4 + 1], y1 = z[s * 4 + 2], y2 = z[s * 4 + 3]
            for i in 0..<n { let v = x[i]; let y = c.b0 * v + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2; x2 = x1; x1 = v; y2 = y1; y1 = y; x[i] = y }
            z[s * 4] = x1; z[s * 4 + 1] = x2; z[s * 4 + 2] = y1; z[s * 4 + 3] = y2
        }
        if !primed { last = x[0]; primed = true; pos = 1 }                             // the very first output sample is input sample 0
        // sample j of the virtual stream: j == 0 is `last`, j >= 1 is x[j - 1]
        out.reserveCapacity(out.count + Int(Double(n) / step) + 2)
        while pos <= Double(n) {
            let j = Int(pos), f = Float(pos - Double(j))
            let a = j == 0 ? last : x[j - 1], c = j >= n ? a : x[j]
            out.append(a + (c - a) * f)
            pos += step
        }
        pos -= Double(n); last = x[n - 1]
    }
}

// MARK: - the pipeline

/// Everything host-audio mode needs: the ring the audio thread writes into, and the queue that turns it into lip frames.
/// The producer methods may be called from any one thread at a time (normally the app's audio render thread); everything else is internal.
final class HostAudioPipeline: @unchecked Sendable {
    static let fps = 25.0
    static let samplesPerFrame = 640                       // 40 ms at 16 kHz
    /// How often the consumer drains the ring.
    static let interval = 0.01
    /// A stream with no new sound for this long ends: its frames and time line are dropped, and the next sound starts afresh.
    static let streamGap = 0.5
    /// After this long below the silence threshold the model rests (the mouth is already shut); sound wakes it with this much sound before it.
    static let modelRestAfter = 1.0, preroll = 0.24

    let ring = AudioRing(capacity: 1 << 17)                // about 2.7 s at 48 kHz
    // seqlock-protected stamp of the newest push: [0] seq, [1] written total after it, [2] host time (Double bits), [3] sample rate (Double bits)
    private let stamp = UnsafeMutablePointer<Int64>.allocate(capacity: 4)
    // flush requests from any thread: [0] generation, [1] written total when it was asked for
    private let flushReq = UnsafeMutablePointer<Int64>.allocate(capacity: 2)

    private let queue = DispatchQueue(label: "ai.stork.live.host-lips", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    /// The clock the stamps are on (CACurrentMediaTime); tests put their own in its place.
    var clock: () -> Double = { CACurrentMediaTime() }

    // ---- consumer state (queue only)
    private var motion: LocalMotion?
    private var resampler: StreamResampler?
    private var scratch = [Float](repeating: 0, count: 4096)
    private var flushSeen: Int64 = 0
    private var open = false, rate = 0.0
    private var streamStartTotal: Int64 = 0                // ring running total of the stream's first sample
    private var pos16 = 0                                  // 16 kHz samples produced in this stream
    private var lastPushTime = 0.0
    private var modelOn = false, modelBase = 0, quietRun = 0
    private var history: [Float] = []                      // the newest `preroll` seconds of 16 kHz sound, to wake the model with
    private var levelAcc: [Float] = [], levelBase = 0

    // ---- shared with the main thread (lock)
    private let lock = NSLock()
    private var frames: [Int: [Float]] = [:]
    private var levels: [Int: Float] = [:]                 // loudness per 40 ms frame
    private var anchor: Double? = nil                      // host time at which the stream's 16 kHz sample 0 was pushed
    private var epoch = 0
    private var _gain: Float = 1, _threshold = 0.012
    private var _latency: Double? = nil
    private var heardUntil = -Double.infinity, heardEpoch = -1
    private var _produced = 0, _shown = 0
    /// Lip frames the model has produced, and frames shown, since the pipeline was made.
    var framesProduced: Int { lock.lock(); defer { lock.unlock() }; return _produced }
    var framesShown: Int { lock.lock(); defer { lock.unlock() }; return _shown }

    init() {
        stamp.initialize(repeating: 0, count: 4); flushReq.initialize(repeating: 0, count: 2)
    }
    deinit { timer?.cancel(); stamp.deallocate(); flushReq.deallocate() }

    // MARK: settings (any thread but the audio thread)

    /// Multiplies the sound before the lip model and the silence gate see it (tapped call audio can be quiet). The app's playout is not changed.
    var gain: Float { get { lock.lock(); defer { lock.unlock() }; return _gain } set { lock.lock(); _gain = max(0, newValue); lock.unlock() } }
    /// Loudness (RMS, after `gain`) above which sound counts as speech, for the mouth and for the head.
    var threshold: Double {
        get { lock.lock(); defer { lock.unlock() }; return _threshold }
        set { lock.lock(); _threshold = max(0, newValue); lock.unlock(); queue.async { [weak self] in self?.motion?.silenceThreshold = max(0, newValue) } }
    }

    /// Seconds between a sample being pushed and its lip frame being shown: the model's look-ahead and working time (0.215 s), one drain
    /// (0.01 s) and one video frame (0.04 s): 0.265 s. Frame f, the mouth for stream time f / 25, is needed from `lipLatency` + (f - 1) / 25
    /// after the stream's first sample was pushed (the blend towards it starts then) and is shown unblended at `lipLatency` + f / 25.
    var lipLatency: Double {
        lock.lock(); if let l = _latency { lock.unlock(); return l }; lock.unlock()
        let d = (try? loadMotion().delay) ?? 0.215
        let l = d + HostAudioPipeline.interval + 0.04
        lock.lock(); _latency = l; lock.unlock()
        return l
    }

    private let motionLock = NSLock()
    private var loadedMotion: LocalMotion?
    private func loadMotion() throws -> LocalMotion {
        motionLock.lock(); defer { motionLock.unlock() }
        if let m = loadedMotion { return m }
        let m = try LocalMotion.bundled(); loadedMotion = m; return m
    }

    // MARK: running

    var isRunning: Bool { timer != nil }

    /// Starts draining (call on the main thread). The model is loaded on the consumer queue.
    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + HostAudioPipeline.interval, repeating: HostAudioPipeline.interval, leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.drain() }
        timer = t; t.resume()
        queue.async { [weak self] in _ = self?.prepareMotion() }
    }

    /// Stops draining and drops everything queued.
    func stop() {
        timer?.cancel(); timer = nil
        flush()
        queue.async { [weak self] in self?.drain() }
    }

    // MARK: producer (the audio thread)

    /// Mono or interleaved Float samples.
    func push(_ p: UnsafePointer<Float>, frames: Int, sampleRate: Double, channels: Int) {
        guard frames > 0, sampleRate > 0 else { return }
        _ = Downmix.interleaved(p, frames: frames, channels: channels, into: ring, Downmix.float)
        stampPush(sampleRate)
    }
    /// Mono or interleaved Int16 samples.
    func push(_ p: UnsafePointer<Int16>, frames: Int, sampleRate: Double, channels: Int) {
        guard frames > 0, sampleRate > 0 else { return }
        _ = Downmix.interleaved(p, frames: frames, channels: channels, into: ring, Downmix.int16)
        stampPush(sampleRate)
    }
    /// Any PCM buffer: Float32, Int16 or Int32, interleaved or not, any channel count.
    func push(_ b: AVAudioPCMBuffer) {
        let fmt = b.format, n = Int(b.frameLength), c = Int(fmt.channelCount), rate = fmt.sampleRate
        guard n > 0, c > 0, rate > 0 else { return }
        switch fmt.commonFormat {
        case .pcmFormatFloat32:
            guard let d = b.floatChannelData else { return }
            _ = fmt.isInterleaved ? Downmix.interleaved(d[0], frames: n, channels: c, into: ring, Downmix.float) : Downmix.planar(d, frames: n, channels: c, into: ring, Downmix.float)
        case .pcmFormatInt16:
            guard let d = b.int16ChannelData else { return }
            _ = fmt.isInterleaved ? Downmix.interleaved(d[0], frames: n, channels: c, into: ring, Downmix.int16) : Downmix.planar(d, frames: n, channels: c, into: ring, Downmix.int16)
        case .pcmFormatInt32:
            guard let d = b.int32ChannelData else { return }
            _ = fmt.isInterleaved ? Downmix.interleaved(d[0], frames: n, channels: c, into: ring, Downmix.int32) : Downmix.planar(d, frames: n, channels: c, into: ring, Downmix.int32)
        default:
            return                                                                      // Float64 and others: not a format any player renders in
        }
        stampPush(rate)
    }

    @inline(__always) private func stampPush(_ rate: Double) {
        let s = stork_atomic_load_relaxed(stamp)
        stork_atomic_store_relaxed(stamp, s + 1)                                        // odd: being written
        stork_atomic_fence_release()
        stork_atomic_store_relaxed(stamp + 1, ring.writtenTotal)
        stork_atomic_store_relaxed(stamp + 2, Int64(bitPattern: clock().bitPattern))
        stork_atomic_store_relaxed(stamp + 3, Int64(bitPattern: rate.bitPattern))
        stork_atomic_store_release(stamp, s + 2)
    }

    /// Barge-in, from any thread: everything pushed so far is dropped and no more frames are shown for it.
    func flush() {
        let w = ring.writtenTotal
        stork_atomic_store_relaxed(flushReq + 1, w)
        _ = stork_atomic_fetch_add(flushReq, 1)
        lock.lock(); frames = [:]; levels = [:]; anchor = nil; epoch += 1; lock.unlock()
    }

    // MARK: consumer

    private func readStamp() -> (total: Int64, time: Double, rate: Double)? {
        for _ in 0..<64 {
            let s1 = stork_atomic_load_acquire(stamp); if s1 & 1 != 0 { continue }
            let t = stork_atomic_load_relaxed(stamp + 1), h = stork_atomic_load_relaxed(stamp + 2), r = stork_atomic_load_relaxed(stamp + 3)
            stork_atomic_fence_acquire()
            if stork_atomic_load_relaxed(stamp) == s1 { return s1 == 0 ? nil : (t, Double(bitPattern: UInt64(bitPattern: h)), Double(bitPattern: UInt64(bitPattern: r))) }
        }
        return nil
    }

    private func prepareMotion() -> LocalMotion? {
        if let m = motion { return m }
        guard let m = try? loadMotion() else { return nil }
        lock.lock(); let th = _threshold; lock.unlock()
        m.silenceThreshold = th; motion = m
        return m
    }

    /// One drain (normally every 10 ms on the consumer queue). Internal for tests, which call it directly.
    func drain() {
        dispatchPrecondition(condition: .onQueue(queue))
        drainNow()
    }

    /// Drains synchronously on the consumer queue (tests).
    func drainSync() { queue.sync { drainNow() } }

    private func drainNow() {
        let fg = stork_atomic_load_acquire(flushReq)
        if fg != flushSeen { flushSeen = fg; ring.skip(to: stork_atomic_load_relaxed(flushReq + 1)); closeStream() }
        let now = clock()
        guard ring.available > 0, let st = readStamp() else {
            if open, now - lastPushTime > HostAudioPipeline.streamGap { closeStream() }
            return
        }
        if open && st.rate != rate { closeStream() }
        if !open {
            open = true; rate = st.rate; streamStartTotal = ring.readTotal; pos16 = 0; modelOn = false; quietRun = 0; history = []; levelAcc = []; levelBase = 0
            resampler = StreamResampler(from: rate, to: LipModel.sampleRate)
            lock.lock(); anchor = nil; epoch += 1; frames = [:]; levels = [:]; lock.unlock()
        }
        lastPushTime = st.time
        // when sample 0 of the stream was pushed, from the newest stamp; smoothed, as pushes come in bursts
        let srcSincePush = Double(st.total - streamStartTotal) / rate
        let estimate = st.time - srcSincePush
        lock.lock()
        if let a = anchor { anchor = a + max(-0.001, min(0.001, (estimate - a) * 0.05)) } else { anchor = estimate }
        let gain = _gain, threshold = _threshold
        lock.unlock()
        guard let m = prepareMotion(), let rs = resampler else { ring.skip(to: st.total); return }
        var p16: [Float] = []
        while true {
            let n = scratch.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, max: $0.count) }
            if n == 0 { break }
            if gain != 1 { for i in 0..<n { scratch[i] *= gain } }
            scratch.withUnsafeBufferPointer { rs.process($0.baseAddress!, count: n, into: &p16) }
        }
        guard !p16.isEmpty else { return }
        let start16 = pos16; pos16 += p16.count
        // loudness per 40 ms frame of the stream (for the head, and to wake or rest the model)
        levelAcc.append(contentsOf: p16)
        var newLevels: [(Int, Float)] = [], loudest: Float = 0
        while levelAcc.count >= HostAudioPipeline.samplesPerFrame {
            var s: Float = 0; for i in 0..<HostAudioPipeline.samplesPerFrame { s += levelAcc[i] * levelAcc[i] }
            let r = (s / Float(HostAudioPipeline.samplesPerFrame)).squareRoot(); newLevels.append((levelBase, r)); loudest = max(loudest, r)
            levelBase += 1; levelAcc.removeFirst(HostAudioPipeline.samplesPerFrame)
        }
        var loudNow = Double(loudest) > threshold
        if newLevels.isEmpty { var s: Float = 0; for v in p16 { s += v * v }; loudNow = Double((s / Float(p16.count)).squareRoot()) > threshold }
        var out: (firstFrame: Int, controls: [Float])? = nil
        if !modelOn {
            if loudNow {
                // wake the model with the sound just before this, starting on a frame boundary
                var pre = history; let startAt = start16 - pre.count, aligned = ((startAt + HostAudioPipeline.samplesPerFrame - 1) / HostAudioPipeline.samplesPerFrame) * HostAudioPipeline.samplesPerFrame
                pre.removeFirst(min(pre.count, max(0, aligned - startAt)))
                modelBase = aligned / HostAudioPipeline.samplesPerFrame; m.open(); modelOn = true; quietRun = 0
                out = m.push(pre + p16)
            }
        } else {
            out = m.push(p16)
            quietRun = loudNow ? 0 : quietRun + p16.count
            if Double(quietRun) > HostAudioPipeline.modelRestAfter * LipModel.sampleRate { modelOn = false }
        }
        history.append(contentsOf: p16)
        let keep = Int(HostAudioPipeline.preroll * LipModel.sampleRate); if history.count > keep { history.removeFirst(history.count - keep) }
        lock.lock()
        for (f, r) in newLevels { levels[f] = r }
        if let o = out {
            let n = o.controls.count / LipModel.mouthControls
            for i in 0..<n { frames[modelBase + o.firstFrame + i] = Array(o.controls[(i * LipModel.mouthControls)..<((i + 1) * LipModel.mouthControls)]) }
            _produced += n
        }
        // nobody may be drawing (background): keep the newest few seconds only
        if frames.count > 400, let top = frames.keys.max() { for k in frames.keys where k < top - 250 { frames[k] = nil } }
        if levels.count > 400 { let top = levelBase; for k in levels.keys where k < top - 250 { levels[k] = nil } }
        lock.unlock()
    }

    private func closeStream() {
        guard open else { return }
        open = false; modelOn = false; resampler = nil
        lock.lock(); anchor = nil; epoch += 1; frames = [:]; levels = [:]; lock.unlock()
    }

    // MARK: the view (main thread)

    /// The video frame due at `now` on the stream's time line, or nil when there is no stream.
    private func frameIndex(at now: Double, latency: Double) -> Int? {
        guard let a = anchor else { return nil }
        let f = Int(((now - a - latency) * HostAudioPipeline.fps).rounded(.down)) + 1   // as SpeechSession: frame f is due at (f - 1) / 25
        return f >= 0 ? f : nil
    }

    /// When the stream's first sample was pushed (nil: no stream). For tests.
    var streamAnchor: Double? { lock.lock(); defer { lock.unlock() }; return anchor }

    /// The lip frame due at `now`, if it has been produced: 16 controls in the first presenter's space. `steps`: video frames this call
    /// stands for (more than 1 when steps passed without a call); each one's own frame is counted in `framesShown` if it was made.
    func mouth(at now: Double, steps: Int = 1) -> [Float]? {
        let latency = lipLatency
        lock.lock(); defer { lock.unlock() }
        guard let f = frameIndex(at: now, latency: latency) else { return nil }
        let m = frames[f]
        for k in max(0, f - max(1, min(25, steps)) + 1)...f where frames[k] != nil { _shown += 1 }
        for k in frames.keys where k < f - 2 { frames[k] = nil }
        return m
    }

    /// The mouth at `now` for a frame drawn between video frames (up to 60 a second), smoothed and blended exactly as
    /// `SpeechSession.smoothMouth`: each lip frame is mixed with its neighbours ([w, 1 - 2w, w]) and the two either side of `now` are
    /// blended by where it falls. Frame f is shown unblended `lipLatency` after stream time f / 25 was pushed. Counts nothing:
    /// `mouth(at:)` is called once per video frame for that. The anchor moves by at most 1 ms per 10 ms drain, so the mouth never runs
    /// backwards within a stream.
    func smoothMouth(at now: Double, w: Double) -> [Float]? {
        let latency = lipLatency
        lock.lock(); defer { lock.unlock() }
        guard let a0 = anchor else { return nil }
        let x = (now - a0 - latency) * HostAudioPipeline.fps, a = Int(x.rounded(.down)), u = Float(x - Double(a))
        guard a >= 0 else { return nil }
        let wf = Float(max(0, min(0.25, w)))
        func s(_ f: Int) -> [Float]? {
            guard let c = frames[f] else { return nil }
            if wf == 0 { return c }
            let p = frames[f - 1] ?? c, n = frames[f + 1] ?? c
            return (0..<c.count).map { wf * p[$0] + (1 - 2 * wf) * c[$0] + wf * n[$0] }
        }
        let A = s(a), B = s(a + 1)
        if let A = A, let B = B { return (0..<A.count).map { A[$0] + u * (B[$0] - A[$0]) } }
        return A ?? B
    }

    /// Whether speech is being heard at `now` (a 40 ms frame above the threshold less than 0.6 s ago), on the lips' time line.
    func heard(at now: Double) -> Bool {
        let latency = lipLatency
        lock.lock(); defer { lock.unlock() }
        if heardEpoch != epoch { heardEpoch = epoch; heardUntil = -Double.infinity }
        if let f = frameIndex(at: now, latency: latency), let r = levels[f - 1], Double(r) > _threshold { heardUntil = now + SpeechSession.speechHold }
        return now < heardUntil
    }
}
#endif
