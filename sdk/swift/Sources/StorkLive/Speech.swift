// Speaking: sound goes to the lip model at once and to the loudspeaker a moment later, so the lips and the voice line up.
// A port of `speak` in src/stork-live.js, with AVAudioEngine where the web client uses Web Audio.
//
// The rule is the web client's: the model needs `delay` seconds of head start (its look-ahead plus its working time), so sample 0 of the
// stream is heard at tPlay = (when it arrived) + delay, and video frame f is due at tPlay + (f - 1) / 25.
#if canImport(AVFoundation)
import Foundation
import AVFoundation
import QuartzCore

final class SpeechSession {
    static let fps = 25.0
    private let engine = AVAudioEngine(), player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: LipModel.sampleRate, channels: 1)!
    private let motion: LocalMotion
    private let modelQueue = DispatchQueue(label: "ai.stork.live.lips", qos: .userInitiated)
    private let lock = NSLock()
    private var frames: [Int: [Float]] = [:]
    private var converter: AVAudioConverter?, converterRate = 0.0
    private var sent = 0, heard = 0                  // 16 kHz samples given to the model / scheduled for playing
    private var active = true
    private var modelMs = 0.0, modelSamples = 0

    /// Seconds the sound is held back.
    let delay: Double
    /// When sample 0 of the stream is heard, on the clock of CACurrentMediaTime(); infinity until the first sound has arrived.
    private(set) var tPlay = Double.infinity
    private(set) var drawn = 0, late = 0

    init(motion: LocalMotion, delay: Double?, volume: Float) throws {
        self.motion = motion
        self.delay = delay ?? motion.delay
        motion.open()
        #if os(iOS) || os(tvOS) || os(visionOS)
        // a talking avatar is the point of the screen it is on: play like a media app (also with the silent switch on), and say so to other audio
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [])
        try session.setActive(true)
        #endif
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = volume
        engine.prepare()
        try engine.start()
    }

    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return active }
    var secondsHeard: Double { lock.lock(); defer { lock.unlock() }; return Double(heard) / LipModel.sampleRate }
    /// Milliseconds of model work per second of speech so far.
    var modelMsPerSecond: Double { lock.lock(); defer { lock.unlock() }; return modelSamples > 0 ? modelMs / (Double(modelSamples) / LipModel.sampleRate) : 0 }

    /// The next piece of the stream, any sample rate, mono. It is played `delay` later and the lip model gets it now.
    func append(_ pcm: [Float], sampleRate: Double) throws {
        guard !pcm.isEmpty, isActive else { return }
        let p16 = sampleRate == LipModel.sampleRate ? pcm : try resample(pcm, sampleRate)
        guard !p16.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(p16.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(p16.count)
        p16.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: p16.count) }
        player.scheduleBuffer(buffer, completionHandler: nil)
        lock.lock(); let first = tPlay == .infinity; heard += p16.count; lock.unlock()
        if first {
            let start = CACurrentMediaTime() + delay                                  // sample 0 leaves for the loudspeaker now + delay…
            player.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: start)))
            var latency = engine.outputNode.presentationLatency                       // …and is heard this much later still
            #if os(iOS) || os(tvOS) || os(visionOS)
            latency = max(latency, AVAudioSession.sharedInstance().outputLatency)
            #endif
            lock.lock(); tPlay = start + latency; lock.unlock()
        }
        feed(p16)
    }

    /// Sound for the model only: the web client's audio graph keeps running after a file ends, and that silence lets the model finish the last frames.
    func feed(_ p16: [Float]) {
        lock.lock(); sent += p16.count; lock.unlock()
        modelQueue.async { [weak self] in
            guard let self = self else { return }
            var o = 0
            while o < p16.count, self.isActive {                                      // in the pieces the web client's audio callback delivers, so frames appear as they are ready
                let n = min(1024, p16.count - o), t0 = CACurrentMediaTime()
                let out = self.motion.push(Array(p16[o..<(o + n)])); o += n
                let ms = (CACurrentMediaTime() - t0) * 1000
                self.lock.lock()
                self.modelMs += ms; self.modelSamples += n
                if let out = out { for i in 0..<(out.controls.count / 16) { self.frames[out.firstFrame + i] = Array(out.controls[(i * 16)..<(i * 16 + 16)]) } }
                self.lock.unlock()
            }
        }
    }

    /// The speech frame due at `now`, if it has arrived. Counts frames drawn and late as the web client does.
    func mouth(at now: Double) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        guard active, tPlay != .infinity else { return nil }
        let f = Int(((now - tPlay) * SpeechSession.fps).rounded(.down)) + 1
        guard f >= 0 else { return nil }
        let m = frames[f]
        if m != nil { drawn += 1 } else if sent > 0 { late += 1 }
        for k in frames.keys where k < f - 2 { frames[k] = nil }
        return m
    }

    func stop() {
        lock.lock(); let was = active; active = false; lock.unlock()
        guard was else { return }
        player.stop(); engine.stop()
    }

    private func resample(_ pcm: [Float], _ rate: Double) throws -> [Float] {
        guard rate > 0, let inFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { throw SpeechError.badAudio("sample rate \(rate)") }
        if converter == nil || converterRate != rate { converter = AVAudioConverter(from: inFormat, to: format); converterRate = rate }
        guard let conv = converter, let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(pcm.count)),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(pcm.count) * LipModel.sampleRate / rate) + 1024)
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
