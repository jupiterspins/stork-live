// Speaking: sound goes to the lip model at once and to the loudspeaker a moment later, so the lips and the voice line up.
// A port of `speak` in src/stork-live.js, with AVAudioEngine where the web client uses Web Audio.
//
// The rule is the web client's: the model needs `delay` seconds of head start (its look-ahead plus its working time), so sample 0 of the
// stream is heard at tPlay = (when it arrived) + delay, and video frame f is due at tPlay + (f - 1) / 25.
#if canImport(AVFoundation)
import Foundation
import AVFoundation
import QuartzCore

/// One audio output and one lip model for a view. Sound arrives in pieces (a whole file at once, or a live stream in bursts); each run of
/// pieces that plays without a long pause is a "reply" with its own time line:
///   - stream position s (seconds) leaves for the loudspeaker at tStart + s and is heard at tPlay + s, tPlay = tStart + output latency;
///   - a piece that arrives at time a is placed at the end of what is queued (bursts play without gaps), unless the stream has fallen behind:
///     then it is placed at a + delay, the model's head start, and the pause before it is filled with silence, for the loudspeaker and for
///     the model alike, so the reply keeps one unbroken time line; after a pause longer than `idleClose` the next piece starts a new reply,
///     with the model reset;
///   - a lip frame needs `modelNeed` seconds of sound from its future. When the stream has not delivered that much, the model is given
///     silence in its place, as a live audio graph would give it, so the last frames of a reply are produced without anyone having to say
///     that the reply is over.
/// All calls except `mouth(at:)`'s frame lookup are expected on one thread (the view's); the model itself runs on its own queue.
final class SpeechSession {
    static let fps = 25.0
    /// The web client's audio callback runs 64 ms ahead of what is heard; its lips get that much head start on top of the model's own delay. So do these.
    static let callbackLead = 0.064
    /// This client looks a lip frame up once, when its video frame is drawn (the web client looks 60 times a second), so a frame must be ready
    /// one video frame earlier; the head start is longer by that much.
    static let tickLead = 0.04
    /// How far ahead of "now" the model must have heard for the next video frame's lips to be ready: the frame after this one (0.04 s), its own
    /// length (0.04 s) and the model's reach into the future (0.195 s: 2 frames of look-ahead + its windows), rounded up.
    static let modelNeed = 0.28
    /// A piece that arrives up to this late is still joined to the queue without a gap.
    static let jitter = 0.03
    /// A pause longer than this ends the reply.
    static let idleClose = 1.0
    /// The audio engine is put to sleep after this long without a reply.
    static let engineIdle = 30.0

    private let engine = AVAudioEngine(), player = AVAudioPlayerNode()
    private let modelFormat = AVAudioFormat(standardFormatWithSampleRate: LipModel.sampleRate, channels: 1)!
    private var playFormat: AVAudioFormat? = nil
    private let motion: LocalMotion
    private let modelQueue = DispatchQueue(label: "ai.stork.live.lips", qos: .userInitiated)
    private let lock = NSLock()                       // guards everything below that the model queue or another thread also touches
    private var frames: [Int: [Float]] = [:]
    private var generation = 0                        // which reply the model is working for; work for an older one is thrown away
    private var modelMs = 0.0, modelSamples = 0
    private var converter: AVAudioConverter?, converterRate = 0.0

    // the reply in progress
    private(set) var isOpen = false
    private(set) var tStart = 0.0, tPlay = 0.0
    private var queued = 0.0                          // stream seconds scheduled for playing (sound and filled pauses)
    private var fed = 0                               // 16 kHz samples given to the model (sound and silence)
    private var firstAppend = 0.0, firstLip: Double? = nil
    private var closedAt = CACurrentMediaTime()
    // loudness of what is queued, stamped with the time the listener hears it (head movement follows real speech, not an open stream)
    private var levels: [(at: Double, rms: Double)] = [], levelsRead = 0
    private var heardUntil = -Double.infinity
    /// Loudness above which a piece of sound counts as speech, and how long that holds over a pause (the web client's numbers).
    static let speechLevel = 0.012, speechHold = 0.6
    // counters of the newest reply
    private(set) var drawn = 0, late = 0, audioSeconds = 0.0
    private(set) var replies = 0
    /// Video frames during which she was speaking, over the session's whole life (what the web client counts as `spoken`); it only grows.
    private(set) var spokenFrames = 0

    /// Seconds a piece of sound is held back before it is played.
    let delay: Double
    var volume: Float { didSet { engine.mainMixerNode.outputVolume = volume } }

    init(motion: LocalMotion, delay: Double?, volume: Float) {
        self.motion = motion
        self.delay = delay ?? (motion.delay + SpeechSession.callbackLead + SpeechSession.tickLead)
        self.volume = volume
        engine.attach(player)
    }

    deinit { player.stop(); engine.stop() }

    /// Milliseconds of model work per second of sound (silence included) since the session began.
    var modelMsPerSecond: Double { lock.lock(); defer { lock.unlock() }; return modelSamples > 0 ? modelMs / (Double(modelSamples) / LipModel.sampleRate) : 0 }
    /// Seconds from the reply's first piece arriving to its first lip frame being shown; nil until then.
    var firstLipSeconds: Double? { lock.lock(); defer { lock.unlock() }; return firstLip.map { $0 - firstAppend } }
    /// When the last queued sound of the open reply will have been heard.
    var heardEnd: Double { tPlay + queued }
    /// Lip frames waiting to be shown (bounded: old ones are dropped as frames are shown, and never more than three minutes' worth are kept).
    var framesWaiting: Int { lock.lock(); defer { lock.unlock() }; return frames.count }

    /// The next piece of sound: mono, any sample rate. It goes to the lip model now and to the loudspeaker `delay` later, or straight after what is already queued.
    func append(_ pcm: [Float], sampleRate rate: Double) throws {
        guard !pcm.isEmpty else { return }
        guard rate >= 4000, rate <= 192000 else { throw SpeechError.badAudio("sample rate \(rate)") }
        if isOpen, playFormat?.sampleRate != rate { interrupt() }                    // a stream that changes its sample rate starts a new reply
        var now = CACurrentMediaTime()
        if isOpen, now - tStart > queued + SpeechSession.idleClose { close() }      // nobody ticked the session through a long pause
        if !isOpen { try open(rate); now = CACurrentMediaTime() }
        guard let format = playFormat else { return }
        let arrival = now + delay - tStart, told = Double(fed) / LipModel.sampleRate
        // straight after what is queued, unless the stream fell behind (the model has already been told "silence" past the queue, or the piece is late)
        let joined = told <= queued + 1e-6 && arrival - queued < SpeechSession.jitter
        let at = joined ? queued : max(arrival, queued, told)
        if at > queued {                                                             // a pause inside the reply: silence for the loudspeaker…
            let n = Int(((at - queued) * rate).rounded())
            if n > 0, let quiet = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) {
                quiet.frameLength = AVAudioFrameCount(n); memset(quiet.floatChannelData![0], 0, n * MemoryLayout<Float>.size)
                player.scheduleBuffer(quiet, completionHandler: nil)
            }
        }
        feedSilence(upTo: at)                                                        // …and for the model
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(pcm.count)
        pcm.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: pcm.count) }
        player.scheduleBuffer(buffer, completionHandler: nil)
        var o = 0
        while o < pcm.count {
            let n = min(1024, pcm.count - o); var ss = 0.0
            for k in o..<(o + n) { ss += Double(pcm[k]) * Double(pcm[k]) }
            levels.append((tPlay + at + Double(o) / rate, (ss / Double(n)).squareRoot())); o += n
        }
        queued = at + Double(pcm.count) / rate
        let p16 = rate == LipModel.sampleRate ? pcm : try resample(pcm, rate)
        // the model's count follows the time line exactly, whatever the resampler holds back or lets go
        fed = Int((queued * LipModel.sampleRate).rounded()) ; feed(p16)
        lock.lock(); audioSeconds += Double(pcm.count) / rate; lock.unlock()
    }

    private func open(_ rate: Double) throws {
        if playFormat?.sampleRate != rate {
            guard let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { throw SpeechError.badAudio("sample rate \(rate)") }
            if playFormat != nil { engine.disconnectNodeOutput(player) }
            engine.connect(player, to: engine.mainMixerNode, format: f)              // played at the rate it arrives at; the mixer takes it from there
            playFormat = f; converter = nil
        }
        if !engine.isRunning {
            #if os(iOS) || os(tvOS) || os(visionOS)
            // a talking avatar is the point of the screen it is on: play like a media app (also with the silent switch on), and say so to other audio
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
            #endif
            engine.mainMixerNode.outputVolume = volume
            engine.prepare()
            try engine.start()
        }
        player.stop()                                                               // an empty queue and a new time line
        converter?.reset()
        var latency = engine.outputNode.presentationLatency
        #if os(iOS) || os(tvOS) || os(visionOS)
        latency = max(latency, AVAudioSession.sharedInstance().outputLatency)
        #endif
        let now = CACurrentMediaTime()
        tStart = now + delay; tPlay = tStart + latency; queued = 0; fed = 0; isOpen = true; replies += 1
        lock.lock(); generation += 1; let g = generation; frames = [:]; drawn = 0; late = 0; audioSeconds = 0; firstAppend = now; firstLip = nil; lock.unlock()
        modelQueue.async { [weak self] in guard let self = self else { return }; self.lock.lock(); let current = self.generation == g; self.lock.unlock(); if current { self.motion.open() } }
        player.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: tStart)))
    }

    /// Whether sound is being heard at `now`: some block above `speechLevel` was heard less than `speechHold` seconds ago. False when no reply is open.
    func heard(at now: Double) -> Bool {
        guard isOpen else { return false }
        while levelsRead < levels.count, levels[levelsRead].at <= now {
            if levels[levelsRead].rms > SpeechSession.speechLevel { heardUntil = now + SpeechSession.speechHold }
            levelsRead += 1
        }
        if levelsRead > 4096 { levels.removeFirst(levelsRead); levelsRead = 0 }
        return now < heardUntil
    }

    private func close() {
        guard isOpen else { return }
        isOpen = false; closedAt = CACurrentMediaTime(); levels = []; levelsRead = 0; heardUntil = -Double.infinity
        player.stop()                                                               // drops whatever is still queued
        lock.lock(); generation += 1; frames = [:]; lock.unlock()                    // and whatever the model was still working on
    }

    /// Interruption: what is queued is dropped, the lips get no more frames (the mouth eases back to rest over the next few video frames). The next piece starts a new reply.
    func interrupt() { close() }

    private func feedSilence(upTo position: Double) {
        let n = Int((position * LipModel.sampleRate).rounded()) - fed
        if n > 0 { fed += n; feed([Float](repeating: 0, count: n)) }
    }

    private func feed(_ p16: [Float]) {
        guard !p16.isEmpty else { return }
        lock.lock(); let g = generation; lock.unlock()
        modelQueue.async { [weak self] in
            guard let self = self else { return }
            var o = 0
            while o < p16.count {                                                    // in the pieces the web client's audio callback delivers, so frames appear as they are ready
                self.lock.lock(); let current = self.generation == g; self.lock.unlock()
                if !current { return }
                let n = min(1024, p16.count - o), t0 = CACurrentMediaTime()
                let out = self.motion.push(Array(p16[o..<(o + n)])); o += n
                let ms = (CACurrentMediaTime() - t0) * 1000
                self.lock.lock()
                self.modelMs += ms; self.modelSamples += n
                if self.generation == g, let out = out {
                    for i in 0..<(out.controls.count / 16) { self.frames[out.firstFrame + i] = Array(out.controls[(i * 16)..<(i * 16 + 16)]) }
                    if self.frames.count > 4500, let newest = self.frames.keys.max() { for k in self.frames.keys where k < newest - 4500 { self.frames[k] = nil } }   // nobody is showing them
                }
                self.lock.unlock()
            }
        }
    }

    /// Once per video frame: the speech frame due at `now`, if it has arrived. Counts frames drawn and late as the web client does
    /// (a frame is late when its sound is playing and the model has not produced it yet).
    func mouth(at now: Double) -> [Float]? {
        guard isOpen else {
            if engine.isRunning, now - closedAt > SpeechSession.engineIdle { engine.pause() }
            return nil
        }
        if now - tStart > queued + SpeechSession.idleClose { close(); return nil }
        feedSilence(upTo: now - tStart + SpeechSession.modelNeed)                     // what this frame's model input needs; a stream that is keeping up is already past it
        lock.lock(); defer { lock.unlock() }
        let f = Int(((now - tPlay) * SpeechSession.fps).rounded(.down)) + 1
        guard f >= 0 else { return nil }
        spokenFrames += 1
        let m = frames[f]
        if m != nil { drawn += 1; if firstLip == nil { firstLip = now } } else if Double(f - 1) / SpeechSession.fps < queued { late += 1 }
        for k in frames.keys where k < f - 2 { frames[k] = nil }
        return m
    }

    /// The mouth at `now` for a frame drawn between video frames: the speech frames either side, each smoothed with its neighbours
    /// ([w, 1 - 2w, w]; the model's output flickers from one 40 ms frame to the next), blended by where `now` falls. Counts nothing:
    /// call `mouth(at:)` once per video frame for that.
    func smoothMouth(at now: Double, w: Double) -> [Float]? {
        guard isOpen else { return nil }
        lock.lock(); defer { lock.unlock() }
        let x = (now - tPlay) * SpeechSession.fps + 0.5, a = Int(x.rounded(.down)), u = Float(x - Double(a))   // frame f is centred on its 40 ms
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

    private func resample(_ pcm: [Float], _ rate: Double) throws -> [Float] {
        guard let inFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { throw SpeechError.badAudio("sample rate \(rate)") }
        if converter == nil || converterRate != rate { converter = AVAudioConverter(from: inFormat, to: modelFormat); converterRate = rate }
        guard let conv = converter, let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(pcm.count)),
              let output = AVAudioPCMBuffer(pcmFormat: modelFormat, frameCapacity: AVAudioFrameCount(Double(pcm.count) * LipModel.sampleRate / rate) + 1024)
        else { throw SpeechError.badAudio("no converter from \(rate) Hz") }
        input.frameLength = AVAudioFrameCount(pcm.count)
        pcm.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: pcm.count) }
        var given = false, error: NSError?
        conv.convert(to: output, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return input
        }
        if let e = error { throw e }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }
}

public enum SpeechError: Error, CustomStringConvertible {
    case notReady
    case badAudio(String)
    public var description: String {
        switch self {
        case .notReady: return "the avatar is not on screen yet"
        case .badAudio(let m): return "cannot use this audio: \(m)"
        }
    }
}

/// Reads an audio file (any format AVFoundation reads) as mono floats at the file's own sample rate.
func readAudioFile(_ url: URL) throws -> (pcm: [Float], sampleRate: Double) {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat, n = AVAudioFrameCount(file.length)
    guard n > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n) else { throw SpeechError.badAudio("empty file") }
    try file.read(into: buffer)
    guard let data = buffer.floatChannelData else { throw SpeechError.badAudio("not readable as floats") }
    let frames = Int(buffer.frameLength), channels = Int(format.channelCount)
    var mono = [Float](repeating: 0, count: frames)
    for c in 0..<channels { let p = data[c]; for i in 0..<frames { mono[i] += p[i] } }
    if channels > 1 { let k = 1 / Float(channels); for i in 0..<frames { mono[i] *= k } }
    return (mono, format.sampleRate)
}
#endif
