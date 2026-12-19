// StorkLiveController: the avatar for SwiftUI, without reaching for the view.
//
//   @StateObject var avatar = StorkLiveController(audioMode: .host)
//   StorkLiveAvatarView(avatar: "a", controller: avatar)
//   if case .failed = avatar.phase { MyFallbackFace() }
//   avatar.conversationState = .listening
//   avatar.pushPlayedAudio(buffer)                 // from the audio thread
#if canImport(MetalKit) && canImport(SwiftUI) && canImport(Combine)
import Foundation
import Combine
import AVFoundation

@MainActor
public final class StorkLiveController: ObservableObject {
    public enum Phase: Equatable {
        /// No view yet, or nothing asked to load.
        case idle
        /// Downloading or unpacking, with download progress 0…1.
        case loading(Double)
        /// On screen.
        case ready
        /// Could not load (see `error`).
        case failed(StorkLiveError)
    }

    @Published public private(set) var phase: Phase = .idle
    /// The newest error from loading.
    @Published public private(set) var error: StorkLiveError?
    /// She is being heard (speech above the silence threshold).
    @Published public private(set) var isSpeaking = false
    /// The view runs degraded (hot device or Low Power Mode): a lower frame rate. Show your own UI instead if you prefer.
    @Published public private(set) var isDegraded = false
    public var isReady: Bool { phase == .ready }

    /// See `StorkLiveView.conversationState`.
    @Published public var conversationState: StorkLiveConversationState = .idle { didSet { view?.conversationState = conversationState } }
    /// See `StorkLiveView.audioMode`. Set it in `init` when you can, so it is in force before the view exists.
    public var audioMode: StorkLiveAudioMode { didSet { view?.audioMode = audioMode } }
    /// See `StorkLiveView.sessionPolicy`.
    public var sessionPolicy: StorkLiveAudioSessionPolicy = .managed { didSet { view?.sessionPolicy = sessionPolicy } }
    /// See `StorkLiveView.telemetryEnabled`. Applies to the next avatar that loads.
    public var telemetryEnabled: Bool { didSet { view?.telemetryEnabled = telemetryEnabled } }
    /// See `StorkLiveView.lipInputGain` and `lipSilenceThreshold`.
    public var lipInputGain: Float = 1 { didSet { view?.lipInputGain = lipInputGain } }
    public var lipSilenceThreshold: Double = SpeechSession.speechLevel { didSet { view?.lipSilenceThreshold = lipSilenceThreshold } }
    /// See `StorkLiveView.watermarkTapsEnabled`.
    public var watermarkTapsEnabled = true { didSet { view?.watermarkTapsEnabled = watermarkTapsEnabled } }
    /// See `StorkLiveView.smooth` and `maxFramesPerSecond`.
    public var smooth: Double = 0.8 { didSet { view?.smooth = smooth } }
    public var maxFramesPerSecond: Int = 60 { didSet { view?.maxFramesPerSecond = maxFramesPerSecond } }

    /// The view, once SwiftUI has made it.
    public private(set) weak var view: StorkLiveView?
    let hostAudio = HostAudioPipeline()

    public init(audioMode: StorkLiveAudioMode = .managed, telemetryEnabled: Bool = true) {
        self.audioMode = audioMode; self.telemetryEnabled = telemetryEnabled
    }

    func attach(_ v: StorkLiveView) {
        view = v
        v.audioMode = audioMode; v.sessionPolicy = sessionPolicy; v.telemetryEnabled = telemetryEnabled; v.conversationState = conversationState
        v.lipInputGain = lipInputGain; v.lipSilenceThreshold = lipSilenceThreshold; v.watermarkTapsEnabled = watermarkTapsEnabled
        v.smooth = smooth; v.maxFramesPerSecond = maxFramesPerSecond
        v.onReady = { [weak self] in self?.phase = .ready; self?.error = nil }
        v.onError = { [weak self] e in let w = StorkLiveError.wrap(e); self?.error = w; self?.phase = .failed(w) }
        v.onLoadProgress = { [weak self] p in if case .loading = self?.phase { self?.phase = .loading(p) } }
        v.onSpeakingChange = { [weak self] s in self?.isSpeaking = s }
        v.onDegradedChange = { [weak self] d, _ in self?.isDegraded = d }
        isDegraded = v.isDegraded
        loadingStarted()
    }
    func loadingStarted() { phase = .loading(0) }

    // MARK: host audio (any thread)

    /// See `StorkLiveView.pushPlayedAudio`. Real-time safe; call it from the audio thread.
    public nonisolated func pushPlayedAudio(_ buffer: AVAudioPCMBuffer) { hostAudio.push(buffer) }
    public nonisolated func pushPlayedAudio(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double, channels: Int = 1) {
        guard let b = samples.baseAddress else { return }
        hostAudio.push(b, frames: samples.count / max(1, channels), sampleRate: sampleRate, channels: channels)
    }
    public nonisolated func pushPlayedAudio(_ samples: UnsafeBufferPointer<Int16>, sampleRate: Double, channels: Int = 1) {
        guard let b = samples.baseAddress else { return }
        hostAudio.push(b, frames: samples.count / max(1, channels), sampleRate: sampleRate, channels: channels)
    }
    /// See `StorkLiveView.lipLatency` (host mode: how long to delay your playout).
    public nonisolated var lipLatency: TimeInterval { hostAudio.lipLatency }

    // MARK: driving it

    public func flush() { if let v = view { v.flush() } else { hostAudio.flush() } }
    public func nod() { view?.nod() }
    public func speak(url: URL) async throws { guard let v = view else { throw StorkLiveError.notReady }; try await v.speak(url: url) }
    public func speak(pcm: [Float], sampleRate: Double) async throws { guard let v = view else { throw StorkLiveError.notReady }; try await v.speak(pcm: pcm, sampleRate: sampleRate) }
    public func appendAudio(_ pcm: [Float], sampleRate: Double) throws { guard let v = view else { throw StorkLiveError.notReady }; try v.appendAudio(pcm, sampleRate: sampleRate) }
    public func stop() { view?.stop() }
}
#endif
