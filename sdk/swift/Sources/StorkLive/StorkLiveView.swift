// StorkLiveView: the avatar, alive, in a view. It idles on its own (blinks, head movement, resting mouth) exactly as the web client does,
// and takes mouth controls from outside through `setMouth` (the hook for the lip model, which is not ported yet).
//
//   let view = StorkLiveView(avatar: "a", siteKey: "pk_stork_…")   // a free library face, or an address without extension, or a file path
//   StorkLiveAvatarView(avatar: "a", siteKey: "pk_stork_…")        // the same in SwiftUI
//   try await view.speak(url: fileURL)                             // her lips follow the sound; the sound is played in step with them
//   try view.appendAudio(samples, sampleRate: 24000)               // or live sound, piece by piece (a voice agent's stream); view.stop() ends it
//
// Nothing here waits on the main thread: the avatar is fetched and unpacked in the background, each frame's data goes into a ring of buffers,
// the back-to-front sort runs on its own queue (a frame is drawn with the newest order that has arrived), and the frame is handed to the display
// without waiting for the graphics chip.
#if canImport(MetalKit)
import Foundation
import Metal
import MetalKit
import QuartzCore
import CoreGraphics
import AVFoundation
#if os(iOS)
import os
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// What the view has measured since it started drawing (the newest 2,000 frames for the spreads).
///
/// Two clocks: pictures ("frames": `framesDrawn`, `fps`, `intervalMs` and the times) are drawn up to `maxFramesPerSecond` a second
/// (60 by default), with the motion blended between steps; the avatar's motion ("steps": `stepsShown`, `stepsSkipped`) moves on 25 times
/// a second, and everything counted per video frame (the lip counters, the spoken time) goes by steps.
public struct StorkLiveStats: Codable {
    public struct Spread: Codable { public var mean = 0.0, p95 = 0.0; public init() {}; init(mean: Double, p95: Double) { self.mean = mean; self.p95 = p95 } }
    public init() {}
    /// Pictures handed to the display, and pictures not drawn because three were already waiting for the graphics chip.
    public var framesDrawn = 0, framesSkipped = 0
    /// Seconds between the first and the newest picture, and pictures per second over that time (up to `maxFramesPerSecond`, not 25).
    public var seconds = 0.0, fps = 0.0
    /// 25-a-second steps with at least one picture drawn, and steps that passed without one (a rate below 25 on purpose, or a hitch).
    /// Their sum grows by 25 a second while the view is drawing.
    public var stepsShown = 0, stepsSkipped = 0
    /// From the start of a picture's work until the graphics chip has finished it, in milliseconds.
    public var frameMs = Spread()
    /// Milliseconds between one picture and the next.
    public var intervalMs = Spread()
    /// On the main thread: controls, mesh, blend weights, the mark, encoding.
    public var cpuMs = Spread()
    /// The graphics chip's own time per frame.
    public var gpuMs = Spread()
    /// The background sort, and how many frames old the draw order was when used.
    public var sortMs = Spread()
    public var orderLagFrames = 0.0
    public var drawableWidth = 0, drawableHeight = 0
    /// Speech (the newest `speak` or audio stream), counted as the web client counts `stats.drawn` and `stats.late`:
    /// frames drawn with the lip model's mouth, and frames that were due before the model had produced them.
    public var lipFramesDrawn = 0, lipFramesLate = 0
    /// Lip-model work per second of speech, and the head start it is given (how long the sound is held back).
    public var modelMsPerSecondOfSpeech = 0.0, speechDelaySeconds = 0.0
    /// The newest reply: seconds of sound received, and seconds from its first piece arriving to its first lip frame on screen. `replies` counts them.
    public var speechAudioSeconds = 0.0, firstLipFrameAfterSeconds = 0.0
    public var replies = 0
    public var speaking = false
}

final class StatsCollector {
    private let lock = NSLock()
    private var drawn = 0, skipped = 0, first = 0.0, last = 0.0, lagSum = 0, stepsShown = 0, stepsSkipped = 0
    private var frame: [Double] = [], interval: [Double] = [], cpu: [Double] = [], gpu: [Double] = [], sort: [Double] = []
    private var w = 0, h = 0

    func add(_ r: AvatarRenderer.LiveReport, started: Double, width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        if drawn == 0 { first = started } else { push(&interval, (started - last) * 1000) }
        last = started; drawn += 1; lagSum += r.orderLag; w = width; h = height
        push(&frame, r.frameMs); push(&cpu, r.cpuMs); push(&gpu, r.gpuMs); if r.sortMs > 0 { push(&sort, r.sortMs) }
    }
    func skip() { lock.lock(); skipped += 1; lock.unlock() }
    /// Steps passed: `shown` with a picture, `missed` without one.
    func steps(shown: Int, missed: Int) { lock.lock(); stepsShown += shown; stepsSkipped += missed; lock.unlock() }
    private func push(_ a: inout [Double], _ v: Double) { if a.count >= 2000 { a.removeFirst(a.count - 1999) }; a.append(v) }

    var stats: StorkLiveStats {
        lock.lock(); defer { lock.unlock() }
        func spread(_ v: [Double]) -> StorkLiveStats.Spread {
            guard !v.isEmpty else { return .init() }
            let s = v.sorted(); return .init(mean: v.reduce(0, +) / Double(v.count), p95: s[min(s.count - 1, Int(Double(s.count) * 0.95))])
        }
        var o = StorkLiveStats()
        o.framesDrawn = drawn; o.framesSkipped = skipped; o.stepsShown = stepsShown; o.stepsSkipped = stepsSkipped; o.seconds = last - first; o.fps = drawn > 1 && last > first ? Double(drawn - 1) / (last - first) : 0
        o.frameMs = spread(frame); o.intervalMs = spread(interval); o.cpuMs = spread(cpu); o.gpuMs = spread(gpu); o.sortMs = spread(sort)
        o.orderLagFrames = drawn > 0 ? Double(lagSum) / Double(drawn) : 0; o.drawableWidth = w; o.drawableHeight = h
        return o
    }
}

/// Fetches an avatar file. A bare name ('a', 'b', …) is a face from Stork's free library; anything with a slash or a colon is an address or a path of your own.
public enum AvatarLoader {
    /// Stork's free library: the npm package stork-live-avatars, served by jsDelivr. The `@1` tag follows the newest 1.x release.
    public static let library = "https://cdn.jsdelivr.net/npm/stork-live-avatars@1/"
    /// Where bare names ('a', 'b', …) are fetched from: `library` by default. Point it at your own server (ending in "/") to self-host the
    /// faces, or at a pinned release (".../stork-live-avatars@1.0.3/") so a face never changes under a cached copy.
    public static var libraryBaseURL: String = library

    public enum FetchError: Error, CustomStringConvertible {
        case http(String, Int)
        public var description: String { switch self { case .http(let u, let c): return "could not fetch \(u): HTTP \(c)" } }
    }

    /// The address of the pack without extension.
    public static func address(_ avatar: String) -> String {
        avatar.contains("/") || avatar.contains(":") ? avatar : libraryBaseURL + avatar
    }

    public static func load(_ avatar: String) async throws -> AvatarPack {
        let base = address(avatar)
        if base.hasPrefix("http://") || base.hasPrefix("https://") {
            @Sendable func get(_ ext: String) async throws -> Data {
                guard let url = URL(string: base + ext) else { throw FetchError.http(base + ext, 0) }
                let (data, response) = try await URLSession.shared.data(from: url)
                if let h = response as? HTTPURLResponse, h.statusCode != 200 { throw FetchError.http(url.absoluteString, h.statusCode) }
                return data
            }
            async let json = get(".json"), bin = get(".bin")
            return try AvatarPack(manifest: try await json, blob: try await bin)
        }
        return try AvatarPack(base: base.hasPrefix("file://") ? (URL(string: base)?.path ?? base) : base)
    }
}

public final class StorkLiveView: MTKView {
    /// Called on the main thread when the avatar is on screen, or with what went wrong.
    public var onReady: (() -> Void)?
    public var onError: ((Error) -> Void)?
    public private(set) var renderer: AvatarRenderer?
    public var isReady: Bool { renderer != nil }

    private var driver: IdleDriver?
    var clock = FrameClock()                               // steps 25 a second, pictures at the target rate (FramePacing.swift)
    private var pendingMouth: [Float]?, stepMouth: [Float]?
    private var lastDraw = -1.0
    private var pictureStep = -1, pictureStepDrawn = false // for stepsShown / stepsSkipped
    var pacing = FramePacing()                             // the missed-step fallback and the heat cap (FramePacing.swift)
    private var mouthGivenUntil = -Double.infinity       // setMouth counts as speech for the head, held as long as heard sound is
    /// How the head moves while she is silent: `.natural` (default, a slow small sway), `.still` (only breathing and blinks) or `.track`
    /// (the speaking movement all the time, as before 0.2.1). While sound is heard she moves like a speaker in every mode. Can be changed at any time.
    public var idle: StorkLiveIdle = .natural { didSet { applyMotionSettings() } }
    /// How much the lips are smoothed between the lip model's 40 ms frames, from 0 (as the model gives them) to 1. Default 0.8: no flicker, no added delay.
    /// Applies to every source of lip frames: `speak`, `appendAudio` and `pushPlayedAudio`.
    public var smooth: Double = 0.8
    /// Most frames drawn per second (default 60). Motion is worked out 25 times a second and blended in between; a device that falls behind
    /// draws 30, then one frame per step. While the device is hot or in Low Power Mode `degradedFramesPerSecond` caps it. The display link
    /// itself runs at 60 (or this, when higher) whatever the rate, so that every step is visited and counted; the rate is kept in code.
    public var maxFramesPerSecond: Int = 60 { didSet { applyFrameRate() } }
    private var collector = StatsCollector()
    private var snapshots: [(CGImage?) -> Void] = []
    private var speech: SpeechSession?
    /// Loudness of the avatar's voice, 0 to 1.
    public var volume: Float = 1 { didSet { speech?.volume = volume } }
    /// Seconds a piece of sound is held back so the lips can keep up; nil uses the web client's head start (the lip model's 0.215 s + 0.064 s) plus one video frame: 0.319 s.
    /// Set it before the first speech.
    public var speechDelay: Double? = nil
    /// Called (off the main thread) with one picture per 25-a-second step and the moment of its video frame on the clock of
    /// CACurrentMediaTime(): the picture shows exactly that moment (the step's start), whatever the drawing rate. For recording. While it
    /// is set the view draws at least once per step, also below 25 a second.
    public var onFrame: ((CGImage, Double) -> Void)?
    /// When the first sample of the reply now being spoken is heard, on the same clock; nil while she is not speaking.
    public var speechStartTime: Double? { speech.flatMap { $0.isOpen ? $0.tPlay : nil } }
    /// When the last sound queued so far will have been heard, on the same clock; nil while she is not speaking.
    public var speechEndTime: Double? { speech.flatMap { $0.isOpen ? $0.heardEnd : nil } }
    private var loading: Task<Void, Never>?

    // MARK: 0.3 settings

    /// Who plays her voice. `.managed` (default): `speak` and `appendAudio` play it through the SDK's own audio engine. `.host`: the app plays
    /// it and passes what it played to `pushPlayedAudio`; the SDK then never touches AVAudioSession or an audio engine. Changing it stops
    /// whatever is being spoken.
    public var audioMode: StorkLiveAudioMode = .managed { didSet { if audioMode != oldValue { audioModeChanged() } } }
    /// What the SDK does with the app's audio session when it plays (`.managed` audio mode only). Default `.managed`: `.playback` /
    /// `.spokenAudio`, activated on the first sound, as before 0.3. `.hostManaged`: the app sets the session up; the SDK only plays into it.
    public var sessionPolicy: StorkLiveAudioSessionPolicy = .managed { didSet { speech?.policy = sessionPolicy } }
    /// Where the conversation is: changes her silent behaviour (listening nods, a thinking glance). Sound that is heard always moves her like a speaker.
    public var conversationState: StorkLiveConversationState = .idle { didSet { driver?.conversation = conversationState } }
    /// Multiplies the sound the lip model hears (never what is played): raise it for quiet sound, such as audio tapped from a call. 1 by default.
    public var lipInputGain: Float = 1 { didSet { hostAudio.gain = lipInputGain; speech?.modelGain = lipInputGain } }
    /// Loudness (RMS, after `lipInputGain`) below which the mouth stays shut and the head treats the sound as silence. 0.012 by default.
    public var lipSilenceThreshold: Double = SpeechSession.speechLevel { didSet { hostAudio.threshold = lipSilenceThreshold; speech?.modelThreshold = lipSilenceThreshold } }
    /// false: no counting calls at all (no session, no usage reports). The avatar file is still downloaded unless it is cached or bundled.
    /// Set it before the avatar loads. The "free key" band of a release build without a key is decided on the device and still shown.
    public var telemetryEnabled = true
    /// Where the counting calls go (default https://www.stork.ai/live/v1/).
    public var telemetryEndpoint: URL { get { sessionAPI } set { sessionAPI = newValue } }
    /// Taps on the mark and on the band open their links in the browser. false: taps on the view do nothing.
    public var watermarkTapsEnabled = true
    /// With Reduce Motion on, she holds her head still (idle `.still`, no nods or glances) and the mark's bird does not fly. Default true.
    public var respectsReduceMotion = true { didSet { applyMotionSettings() } }
    /// Frames per second asked of the display normally: the same setting as `maxFramesPerSecond` (default 60; motion is blended between
    /// the avatar's 25 steps a second).
    public var normalFramesPerSecond: Int { get { maxFramesPerSecond } set { maxFramesPerSecond = newValue } }
    /// Frames per second while the device is hot (thermal state serious or critical) or in Low Power Mode. Default 20; mouth, blinks and
    /// head are still blended between steps, and every 25 fps step is still counted.
    public var degradedFramesPerSecond = 20 { didSet { applyFrameRate() } }
    /// Follow thermal state and Low Power Mode (lower the frame rate). Default true.
    public var degradesUnderPressure = true { didSet { updateDegraded() } }
    /// Whether the view is running degraded now (hot device or Low Power Mode). Watch `onDegradedChange` to fall back to your own UI.
    public private(set) var isDegraded = false
    /// Called on the main thread when `isDegraded` changes, with the thermal state at that moment.
    public var onDegradedChange: ((Bool, ProcessInfo.ThermalState) -> Void)?
    /// Called on the main thread while an avatar downloads, with 0…1.
    public var onLoadProgress: ((Double) -> Void)?
    /// Called on the main thread when she starts or stops being heard (speech above the silence threshold, held 0.6 s over pauses).
    public var onSpeakingChange: ((Bool) -> Void)?
    /// Whether she is being heard now (see `onSpeakingChange`).
    public private(set) var isSpeaking = false
    /// Host audio: the ring the audio thread writes into and the queue that makes lip frames from it.
    let hostAudio: HostAudioPipeline
    private var inBackground = false
    private var reduceMotion = false
    private var hostHeard = false

    /// Your free site key, from https://www.stork.ai/dashboard/live (add your app's bundle identifier there). Not needed in a debug build.
    /// A release build without one works the same and shows a small band asking for it. It is read when an avatar has loaded, so set it
    /// before that (the initialiser does).
    ///
    /// Stork Live is free for any number of sessions, and each is counted: when an avatar has loaded, the key, which face, this client's
    /// version and the app's bundle identifier are sent to Stork; while she speaks, for how long. Nothing about the person using the app
    /// is sent, the avatar never waits for these calls, and it works the same if they fail (Session.swift).
    public var siteKey: String?
    /// Where the counting calls go and what sends them. For tests.
    @_spi(Testing) public var sessionAPI: URL = Session.api
    @_spi(Testing) public var sessionTransport: SessionTransport = URLSessionTransport.shared
    /// Why the band is on the picture now: "key", "site", or nil when it is not.
    @_spi(Testing) public private(set) var noticeShown: String?
    /// Milliseconds she has spoken during the session of the avatar now on screen (what the usage calls report).
    @_spi(Testing) public var spokenMs: Double { Double(spokenFrames - spokenBase) / SpeechSession.fps * 1000 }
    /// Video frames during which she was heard, over the view's life: the SDK's own speech, and host audio.
    private var spokenFrames: Int { (speech?.spokenFrames ?? 0) + hostSpokenFrames }
    private var hostSpokenFrames = 0
    var debugBuild = Build.isDebug
    private var counted: Session?
    private var spokenBase = 0                       // the speech counter's reading when this avatar's session began
    private var usageTimer: Timer?

    /// `avatar`: a library name ("a"), an address without extension ("https://…/a"), or a file path without extension. nil: call `load` later.
    /// `siteKey`: your free site key (see `siteKey`); not needed in a debug build.
    public convenience init(avatar: String? = nil, siteKey: String? = nil, device: MTLDevice? = nil) {
        self.init(avatar: avatar, siteKey: siteKey, device: device, hostAudio: HostAudioPipeline())
    }
    init(avatar: String?, siteKey: String?, device: MTLDevice?, hostAudio: HostAudioPipeline) {
        self.hostAudio = hostAudio
        super.init(frame: .zero, device: device ?? MTLCreateSystemDefaultDevice())
        self.siteKey = siteKey
        setUp()
        if let a = avatar { load(avatar: a) }
    }
    public required init(coder: NSCoder) {
        hostAudio = HostAudioPipeline()
        super.init(coder: coder)
        if device == nil { device = MTLCreateSystemDefaultDevice() }
        setUp()
    }

    private func setUp() {
        colorPixelFormat = .bgra8Unorm           // the picture's numbers go to the screen as they are, as on a web canvas
        framebufferOnly = true
        clearColor = MTLClearColorMake(0, 0, 0, 1)
        enableSetNeedsDisplay = false
        preferredFramesPerSecond = maxFramesPerSecond   // the avatar's own clock is 25 a second; frames between its steps are blended
        isPaused = true
        let nc = NotificationCenter.default
        #if canImport(UIKit)
        isOpaque = true; backgroundColor = .black
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        isAccessibilityElement = true; accessibilityLabel = "AI avatar"; accessibilityTraits = .image
        nc.addObserver(self, selector: #selector(goingAway), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(comingBack), name: UIApplication.willEnterForegroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(motionSettingChanged), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        inBackground = UIApplication.shared.applicationState == .background
        #elseif canImport(AppKit)
        setAccessibilityElement(true); setAccessibilityLabel("AI avatar"); setAccessibilityRole(.image)
        nc.addObserver(self, selector: #selector(goingAway), name: NSApplication.willTerminateNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(motionSettingChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        #endif
        nc.addObserver(self, selector: #selector(pressureChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(pressureChanged), name: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil)
        readReduceMotion(); updateDegraded()
    }

    deinit {
        usageTimer?.invalidate()
        counted?.report(spokenMs)
        hostAudio.stop()
        #if canImport(AppKit) && !canImport(UIKit)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        #endif
    }

    /// Whether this device can draw the avatar: a Metal device, and enough memory (at least 2 GB in the device, and on iOS at least
    /// 150 MB still available to the app). Check it before showing the view, and show your own picture when it is false.
    public static func canRender() -> Bool {
        guard MTLCreateSystemDefaultDevice() != nil else { return false }
        if ProcessInfo.processInfo.physicalMemory < 2 * 1024 * 1024 * 1024 { return false }
        #if os(iOS) && !targetEnvironment(simulator)
        if os_proc_available_memory() > 0 && os_proc_available_memory() < 150 * 1024 * 1024 { return false }
        #endif
        return true
    }

    // MARK: loading

    public func load(avatar: String) { load(avatar: avatar, sha256: nil) }

    /// Loads an avatar: from the cache when it is there and valid (`StorkLiveAssets`), else from the network or the file it names.
    /// `sha256`: the expected SHA-256 of the pack's .json + .bin bytes (see Assets.swift); a pack that does not match is refused with
    /// `StorkLiveError.integrity`. Errors reach `onError` as `StorkLiveError`.
    public func load(avatar: String, sha256: String?) {
        loading?.cancel()
        let dev = device
        let progress: @Sendable (Double) -> Void = { [weak self] p in DispatchQueue.main.async { self?.onLoadProgress?(p) } }
        guard dev != nil else { onError?(StorkLiveError.gpu("no Metal device")); return }
        loading = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let pack = try await StorkLiveAssets.load(avatar, sha256: sha256, progress: progress)
                if Task.isCancelled { return }
                let r: AvatarRenderer
                do { r = try AvatarRenderer(pack: pack, device: dev) } catch { throw StorkLiveError.wrap(error) }
                if Task.isCancelled { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    do { try self.start(r, pack, face: Session.face(avatar)) } catch { self.onError?(StorkLiveError.wrap(error)) }
                }
            } catch {
                if Task.isCancelled { return }
                DispatchQueue.main.async { [weak self] in self?.onError?(StorkLiveError.wrap(error)) }
            }
        }
    }

    /// Loads a pack from a local file: `url` is its .json (or the address without extension); the .bin must sit beside it.
    /// Use it for a face shipped in the app bundle: `load(contentsOf: Bundle.main.url(forResource: "anna", withExtension: "json")!)`.
    public func load(contentsOf url: URL, sha256: String? = nil) {
        let base = url.pathExtension == "json" || url.pathExtension == "bin" ? url.deletingPathExtension() : url
        load(avatar: base.path, sha256: sha256)
    }

    /// Shows an avatar that is already unpacked. Unpacking and uploading take a few hundred milliseconds; `load(avatar:)` does them off the main thread.
    public func load(pack: AvatarPack) throws {
        loading?.cancel()
        try start(try AvatarRenderer(pack: pack, device: device), pack, face: "own")
    }

    private func start(_ r: AvatarRenderer, _ pack: AvatarPack, face: String) throws {
        var d = try IdleDriver(avatar: pack, idle: try IdleDriver.bundledIdle(), mouthControls: r.mouthControls); d.idle = idle
        d.conversation = conversationState
        sayUsage(last: true)                             // the avatar that was on screen until now
        renderer = r; driver = d; collector = StatsCollector()
        let t0 = CACurrentMediaTime()
        clock.restart(t0); pendingMouth = nil; stepMouth = nil; lastDraw = -1; pictureStep = -1; pacing.reset(t0)   // a new avatar: misses start from zero
        applyFrameRate()
        applyMotionSettings()
        updatePaused()
        count(face)
        onReady?()
    }

    // MARK: counted sessions (Session.swift)

    /// Tells Stork this avatar has loaded, then how long it speaks. Nothing here is waited for; a failure changes nothing.
    private func count(_ face: String) {
        spokenBase = spokenFrames
        noticeShown = nil
        guard telemetryEnabled else {                    // no calls at all; the band of a keyless release build is decided here, on the device
            counted = nil; usageTimer?.invalidate(); usageTimer = nil
            if let why = Session.noticeAtOnce(Session.Options(siteKey: siteKey, face: face, debug: debugBuild)) { show(why) }
            return
        }
        let s = Session(Session.Options(siteKey: siteKey, face: face, debug: debugBuild, api: sessionAPI), transport: sessionTransport) { [weak self] s, why in
            guard let self = self, self.counted === s else { return }
            self.show(why)
        }
        counted = s
        if let why = s.noticeAtOnce { show(why) }
        s.start()
        if usageTimer == nil {
            let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.sayUsage(last: false) }
            RunLoop.main.add(t, forMode: .common); usageTimer = t
        }
    }

    /// The band across the top: "free key" in a release build without one, or a key that belongs to another site. A tap leads to the key.
    private func show(_ why: Session.Notice) {
        noticeShown = why.rawValue
        renderer?.setNotice(why.text, link: Session.Notice.link)
    }

    /// `last`: the view is leaving its window or the app is going to the background, so ask for the time to finish the request.
    private func sayUsage(last: Bool) {
        guard let s = counted else { return }
        #if canImport(UIKit)
        if last {
            var task = UIBackgroundTaskIdentifier.invalid
            let end = { DispatchQueue.main.async { if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid } } }
            task = UIApplication.shared.beginBackgroundTask(withName: "ai.stork.live.usage", expirationHandler: end)
            s.report(spokenMs, done: end)
            return
        }
        #endif
        s.report(spokenMs)
    }

    /// The app goes to the background: drawing stops, and in `.managed` audio mode the speech ends (in `.host` mode the app owns the sound).
    @objc private func goingAway() {
        sayUsage(last: true)
        #if canImport(UIKit)
        inBackground = true
        if audioMode == .managed { speech?.interrupt() }
        updatePaused()
        #endif
    }
    @objc private func comingBack() { inBackground = false; resumed(); updatePaused() }

    private func updatePaused() {
        let pause = renderer == nil || inBackground || window == nil
        if isPaused != pause { isPaused = pause; if !pause { resumed() } }
    }
    /// Drawing again after a pause: misses start from zero and are ignored for a moment (hitches are not slowness), and the pause itself
    /// is not a gap between steps.
    private func resumed() { pacing.reset(CACurrentMediaTime()); clock.resync(); lastDraw = -1; pictureStep = -1; applyFrameRate() }

    #if canImport(UIKit)
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { sayUsage(last: true) }
        updatePaused()
    }
    #elseif canImport(AppKit)
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { sayUsage(last: true) }
        updatePaused()
    }
    #endif

    // MARK: motion, thermal state and frame rate

    @objc private func motionSettingChanged() { DispatchQueue.main.async { [weak self] in self?.readReduceMotion() } }
    private func readReduceMotion() {
        #if canImport(UIKit)
        reduceMotion = UIAccessibility.isReduceMotionEnabled
        #elseif canImport(AppKit)
        reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
        applyMotionSettings()
    }
    /// Whether she moves less now (Reduce Motion is on and respected).
    public var isReducingMotion: Bool { respectsReduceMotion && reduceMotion }
    private func applyMotionSettings() {
        let still = isReducingMotion
        driver?.idle = still ? .still : idle
        driver?.gesturesEnabled = !still
        renderer?.markAnimated = !still
    }

    @objc private func pressureChanged() { DispatchQueue.main.async { [weak self] in self?.updateDegraded() } }
    private func updateDegraded() {
        let p = ProcessInfo.processInfo, thermal = p.thermalState
        let now = degradesUnderPressure && (thermal == .serious || thermal == .critical || p.isLowPowerModeEnabled)
        if now != isDegraded {
            isDegraded = now
            if !now { pacing.startGrace(CACurrentMediaTime()) }                       // cooled down: back to the full rate, misses ignored for a moment
            applyFrameRate(); onDegradedChange?(now, thermal)
        } else { applyFrameRate() }
    }
    /// The rate pictures are drawn at: `maxFramesPerSecond` (25…120); 30 once the device has missed steps twice or the graphics chip fell
    /// behind, one frame per step (25) after six misses; and at most `degradedFramesPerSecond` while hot or in Low Power Mode.
    /// Misses are ignored for 3 s after a load, a return from the background or a cool-down, and forgotten one per 10 s without one.
    var targetFramesPerSecond: Int { pacing.target(maxFPS: maxFramesPerSecond, degraded: isDegraded, degradedFPS: degradedFramesPerSecond) }
    /// The display link runs at `FrameClock.displayRate` (60, or `maxFramesPerSecond` when higher) and `draw` keeps the target rate in code.
    private func applyFrameRate() {
        let fps = FrameClock.displayRate(maxFPS: maxFramesPerSecond)
        if preferredFramesPerSecond != fps { preferredFramesPerSecond = fps }
    }

    // MARK: host audio

    private func audioModeChanged() {
        speech?.interrupt()
        if audioMode == .host { hostAudio.gain = lipInputGain; hostAudio.threshold = lipSilenceThreshold; hostAudio.start() } else { hostAudio.stop() }
    }

    /// `.host` audio mode: the samples the app has just played (or is about to play), from any thread, normally the audio render thread.
    /// Mono or interleaved (`channels` samples per frame), -1…1, any sample rate. Real-time safe: copies into a lock-free ring, nothing else.
    /// Call it from one thread at a time, as the sound is played (in real time, not ahead of it). Ignored in `.managed` mode.
    public nonisolated func pushPlayedAudio(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double, channels: Int = 1) {
        guard let b = samples.baseAddress else { return }
        hostAudio.push(b, frames: samples.count / max(1, channels), sampleRate: sampleRate, channels: channels)
    }
    /// The same with 16-bit samples.
    public nonisolated func pushPlayedAudio(_ samples: UnsafeBufferPointer<Int16>, sampleRate: Double, channels: Int = 1) {
        guard let b = samples.baseAddress else { return }
        hostAudio.push(b, frames: samples.count / max(1, channels), sampleRate: sampleRate, channels: channels)
    }
    /// The same with a buffer as an audio renderer delivers it (LiveKit's AudioRenderer, an AVAudioEngine tap): Float32, Int16 or Int32,
    /// interleaved or not, any channel count and sample rate.
    public nonisolated func pushPlayedAudio(_ buffer: AVAudioPCMBuffer) { hostAudio.push(buffer) }

    /// Barge-in: drops every lip frame not yet shown (`.host` mode) or the queued speech (`.managed` mode, as `stop()`); the mouth eases shut.
    public func flush() {
        if audioMode == .host { hostAudio.flush() } else { speech?.interrupt() }
    }

    /// Seconds by which the lips trail the sound: in `.host` mode, the time from `pushPlayedAudio` to the matching lip frame on screen
    /// (the model's look-ahead and working time 0.215 s, one 10 ms drain and one video frame: 0.265 s; the mouth for stream time t is
    /// shown unblended at push time + 0.265 s). Delay your playout by this much so voice and lips meet; the sound should never lead the
    /// lips by more than about 45 ms. In `.managed` mode the SDK delays its own sound by `speechDelay` (0.319 s by default) and the lips
    /// meet the sound as it is heard.
    public var lipLatency: TimeInterval {
        audioMode == .host ? hostAudio.lipLatency : (speechDelay ?? (hostAudio.lipLatency - HostAudioPipeline.interval - 0.04 + SpeechSession.callbackLead + SpeechSession.tickLead))
    }

    /// One small nod at the next moment it fits (while she is silent), for example when the person finishes a sentence. Rate-limited.
    public func nod() { driver?.nod() }

    // MARK: driving it

    /// The mouth for the next video frame: 16 controls in the first presenter's space (what the lip model produces; they are translated for other faces).
    /// Call it once per frame, 25 times a second, while there is speech. When no call arrives for a frame, the mouth eases back to rest.
    public func setMouth(_ controls: [Float]) { pendingMouth = controls }

    public var stats: StorkLiveStats {
        var s = collector.stats
        if audioMode == .host {
            s.lipFramesDrawn = hostAudio.framesShown; s.speaking = hostHeard; s.speechDelaySeconds = hostAudio.lipLatency
        } else if let sp = speech {
            s.lipFramesDrawn = sp.drawn; s.lipFramesLate = sp.late; s.modelMsPerSecondOfSpeech = sp.modelMsPerSecond; s.speechDelaySeconds = sp.delay; s.speaking = sp.isOpen
            s.speechAudioSeconds = sp.audioSeconds; s.firstLipFrameAfterSeconds = sp.firstLipSeconds ?? 0; s.replies = sp.replies
        }
        return s
    }
    /// Start measuring afresh (frame counts and times; the speech counters restart with each reply).
    public func resetStats() { collector = StatsCollector() }

    // MARK: speaking

    /// Speaks an audio file (anything AVFoundation reads). Returns when she has finished, or at once after `stop()`.
    public func speak(url: URL) async throws {
        let audio = try readAudioFile(url)
        try await speak(pcm: audio.pcm, sampleRate: audio.sampleRate)
    }

    /// Speaks mono samples (-1 to 1) at any sample rate. Returns when she has finished.
    public func speak(pcm: [Float], sampleRate: Double) async throws {
        guard audioMode == .managed else { throw StorkLiveError.wrongAudioMode("speak plays sound itself; in .host audio mode use pushPlayedAudio") }
        let sp = try session()
        sp.interrupt()
        try sp.append(pcm, sampleRate: sampleRate)
        let reply = sp.replies, end = sp.heardEnd + 0.4                                // as the web client: 0.4 s after the last sound is heard
        while sp.isOpen, sp.replies == reply, CACurrentMediaTime() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        if sp.isOpen, sp.replies == reply { sp.interrupt() }
    }

    /// Live sound, piece by piece (a voice agent's reply, a microphone): mono samples (-1 to 1) at any sample rate, as they arrive. Call it on the main thread.
    ///
    /// Pieces may come in bursts, faster than real time: they are queued and played without gaps, each one `speechDelay` after it arrived at the
    /// earliest, and the lips follow what is heard. A short pause in the stream becomes silence; after a pause of more than a second the next
    /// piece starts a new reply. `stop()` drops what is queued (an interruption).
    public func appendAudio(_ pcm: [Float], sampleRate: Double) throws {
        guard audioMode == .managed else { throw StorkLiveError.wrongAudioMode("appendAudio plays sound itself; in .host audio mode use pushPlayedAudio") }
        try session().append(pcm, sampleRate: sampleRate)
    }

    /// Ends the speech at once: queued sound is dropped and the mouth eases back to rest.
    public func stop() { speech?.interrupt() }

    private func session() throws -> SpeechSession {
        guard isReady else { throw SpeechError.notReady }
        if let sp = speech { return sp }
        let sp = SpeechSession(motion: try LocalMotion.bundled(), delay: speechDelay, volume: volume, policy: sessionPolicy)
        if lipInputGain != 1 { sp.modelGain = lipInputGain }
        if lipSilenceThreshold != SpeechSession.speechLevel { sp.modelThreshold = lipSilenceThreshold }
        speech = sp
        return sp
    }

    /// Whether the SDK has made its own audio output (never in `.host` audio mode).
    var hasSpeechSession: Bool { speech != nil }

    /// The next finished picture (512 x 512, with the mark if the avatar carries one), delivered on the main thread.
    public func snapshot(_ done: @escaping (CGImage?) -> Void) { snapshots.append(done) }

    public override func draw(_ rect: CGRect) {
        guard let r = renderer, driver != nil else { return }
        let now = CACurrentMediaTime()
        let fps = targetFramesPerSecond
        // every display-link callback (60 a second): the step bookkeeping, drawn or not (FrameClock)
        let tk = clock.tick(now: now, fps: fps, everyStep: onFrame != nil)
        let host = audioMode == .host, i = tk.i
        if tk.newStep {
            // once per 40 ms: the speech frame is counted, blinks, head and gestures move on (the counts stay per video frame, 25 a second)
            // steps this device could not visit in time (a longer gap is a pause, not slowness): 30 a second, then one frame per step.
            // Not counted while the rate is below 25 on purpose (hot device, Low Power Mode).
            if tk.gap >= 1, pacing.stepped(gap: tk.gap, now: now, counting: fps >= 25) { applyFrameRate() }
            if pictureStep >= 0 { collector.steps(shown: pictureStepDrawn ? 1 : 0, missed: (pictureStepDrawn ? 0 : 1) + max(0, i - pictureStep - 1)) }
            pictureStep = i; pictureStepDrawn = false
            let steps = tk.steps                                                         // the steps passed without a callback are counted too
            let spoken = host ? hostAudio.mouth(at: now, steps: steps) : speech?.mouth(at: now, steps: steps)
            stepMouth = pendingMouth; pendingMouth = nil
            if spoken == nil, stepMouth != nil { mouthGivenUntil = now + SpeechSession.speechHold }
            let heard = (host ? hostAudio.heard(at: now) : (speech?.heard(at: now) ?? false)) || now < mouthGivenUntil
            hostHeard = host && heard
            if hostHeard { hostSpokenFrames += steps }
            if heard != isSpeaking { isSpeaking = heard; onSpeakingChange?(heard) }
            // steps passed without a callback are still stepped through, so head, blinks and gestures keep their timing
            if steps > 1 { for k in (i - steps + 1)..<i { driver!.step(k, heard: heard) } }
            driver!.step(i, heard: heard)
        }
        guard tk.draw else { return }
        guard let drawable = currentDrawable else { return }
        // a recording's picture shows its step's own moment (fr = 0) and is stamped with it; other pictures show this very moment
        let tap = tk.firstOfStep ? onFrame : nil
        let at = tap != nil ? clock.t0 + Double(i) / FrameClock.fps : now, fr = tap != nil ? 0 : tk.fr
        let dt = lastDraw < 0 ? 40 : min(100, (now - lastDraw) * 1000); lastDraw = now
        // every drawn frame (up to 60 a second): the smoothed mouth for this moment, from the SDK's own speech or from host audio
        // (else whatever setMouth gave), blended blinks, head and gestures
        let sw = smooth / 4
        let smoothed = host ? hostAudio.smoothMouth(at: at, w: sw) : speech?.smoothMouth(at: at, w: sw)
        let f = driver!.frame(i, fr, mouth: smoothed ?? stepMouth, dt: dt)
        let takers = snapshots; snapshots = []
        let c = collector, w = drawable.texture.width, h = drawable.texture.height
        let shot: ((CGImage?) -> Void)? = takers.isEmpty && tap == nil ? nil : { im in
            if let tap = tap, let im = im { tap(im, at) }
            if !takers.isEmpty { DispatchQueue.main.async { takers.forEach { $0(im) } } }
        }
        let ok = r.drawLive(bs: f.bs, pose: f.pose, target: drawable.texture, present: drawable, snapshot: shot) { report in
            if !report.failed { c.add(report, started: now, width: w, height: h) }
        }
        if ok { clock.drew(now); pictureStepDrawn = true } else {
            c.skip(); snapshots = takers + snapshots
            // the graphics chip cannot keep up with this many frames: draw 30 a second (still blended)
            if pacing.refused(now: now) { applyFrameRate() }
        }
    }

    // MARK: the mark and the band are links

    private func isOnNotice(_ p: CGPoint) -> Bool {
        guard let r = renderer, r.noticeHeight > 0, bounds.width > 0, bounds.height > 0 else { return false }
        let side = min(bounds.width, bounds.height), k = CGFloat(r.size) / side
        let x = (p.x - (bounds.width - side) / 2) * k, y = (p.y - (bounds.height - side) / 2) * k
        return x >= 0 && x <= CGFloat(r.size) && y >= 0 && y <= CGFloat(r.noticeHeight)
    }

    private func isOnMark(_ p: CGPoint) -> Bool {
        guard let r = renderer, let rect = r.markLinkRect, bounds.width > 0, bounds.height > 0 else { return false }
        let side = min(bounds.width, bounds.height), k = CGFloat(r.size) / side
        return rect.contains(CGPoint(x: (p.x - (bounds.width - side) / 2) * k, y: (p.y - (bounds.height - side) / 2) * k))
    }

    #if canImport(UIKit)
    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard watermarkTapsEnabled else { return }
        let p = g.location(in: self)
        if isOnNotice(p) { UIApplication.shared.open(Session.keyLink) }
        else if isOnMark(p) { UIApplication.shared.open(AvatarRenderer.markLink) }
    }
    #elseif canImport(AppKit)
    public override func mouseUp(with event: NSEvent) {
        guard watermarkTapsEnabled else { super.mouseUp(with: event); return }
        var p = convert(event.locationInWindow, from: nil)
        if !isFlipped { p.y = bounds.height - p.y }
        if isOnNotice(p) { NSWorkspace.shared.open(Session.keyLink) }
        else if isOnMark(p) { NSWorkspace.shared.open(AvatarRenderer.markLink) } else { super.mouseUp(with: event) }
    }
    #endif
}

#if canImport(SwiftUI)
import SwiftUI

/// The avatar in SwiftUI. `siteKey`: your free site key from https://www.stork.ai/dashboard/live; not needed in a debug build.
/// Pass a `StorkLiveController` to drive it and observe it from SwiftUI (state, errors, speaking, host audio); or use `onView`, which hands
/// you the view once, for `speak`, `appendAudio`, `stats` and `snapshot`.
public struct StorkLiveAvatarView {
    public let avatar: String
    public var siteKey: String?
    /// How the head moves while she is silent (see `StorkLiveView.idle`).
    public var idle: StorkLiveIdle
    public var onView: ((StorkLiveView) -> Void)?
    /// Drives the view (optional): its settings are applied before the avatar loads, and it publishes what the view does.
    public var controller: StorkLiveController?
    /// Expected SHA-256 of the pack (see `StorkLiveAssets`).
    public var sha256: String?
    public init(avatar: String, siteKey: String? = nil, idle: StorkLiveIdle = .natural, onView: ((StorkLiveView) -> Void)? = nil) { self.avatar = avatar; self.siteKey = siteKey; self.idle = idle; self.onView = onView }
    public init(avatar: String, siteKey: String? = nil, idle: StorkLiveIdle = .natural, sha256: String? = nil, controller: StorkLiveController, onView: ((StorkLiveView) -> Void)? = nil) {
        self.avatar = avatar; self.siteKey = siteKey; self.idle = idle; self.sha256 = sha256; self.controller = controller; self.onView = onView
    }

    public final class Coordinator { var avatar = "" }
    public func makeCoordinator() -> Coordinator { Coordinator() }
    @MainActor private func make(_ c: Coordinator) -> StorkLiveView {
        c.avatar = avatar
        let v = StorkLiveView(avatar: nil, siteKey: siteKey, device: nil, hostAudio: controller?.hostAudio ?? HostAudioPipeline())
        v.idle = idle
        controller?.attach(v)
        onView?(v)
        v.load(avatar: avatar, sha256: sha256)
        return v
    }
    @MainActor private func update(_ v: StorkLiveView, _ c: Coordinator) {
        v.siteKey = siteKey                              // used by the next avatar that loads
        if v.idle != idle { v.idle = idle }
        if c.avatar != avatar { c.avatar = avatar; controller?.loadingStarted(); v.load(avatar: avatar, sha256: sha256) }
    }
}
#if canImport(UIKit)
extension StorkLiveAvatarView: UIViewRepresentable {
    public func makeUIView(context: Context) -> StorkLiveView { make(context.coordinator) }
    public func updateUIView(_ v: StorkLiveView, context: Context) { update(v, context.coordinator) }
}
#elseif canImport(AppKit)
extension StorkLiveAvatarView: NSViewRepresentable {
    public func makeNSView(context: Context) -> StorkLiveView { make(context.coordinator) }
    public func updateNSView(_ v: StorkLiveView, context: Context) { update(v, context.coordinator) }
}
#endif
#endif
#endif
