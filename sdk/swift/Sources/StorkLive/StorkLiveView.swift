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
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// What the view has measured since it started drawing (the newest 2,000 frames for the spreads).
public struct StorkLiveStats: Codable {
    public struct Spread: Codable { public var mean = 0.0, p95 = 0.0; public init() {}; init(mean: Double, p95: Double) { self.mean = mean; self.p95 = p95 } }
    public init() {}
    /// Frames handed to the display, and frames skipped because three were already waiting for the graphics chip.
    public var framesDrawn = 0, framesSkipped = 0
    /// Seconds between the first and the newest frame, and frames per second over that time (the avatar's clock runs at 25).
    public var seconds = 0.0, fps = 0.0
    /// From the start of a frame's work until the graphics chip has finished it, in milliseconds.
    public var frameMs = Spread()
    /// Milliseconds between one frame and the next.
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
    private var drawn = 0, skipped = 0, first = 0.0, last = 0.0, lagSum = 0
    private var frame: [Double] = [], interval: [Double] = [], cpu: [Double] = [], gpu: [Double] = [], sort: [Double] = []
    private var w = 0, h = 0

    func add(_ r: AvatarRenderer.LiveReport, started: Double, width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        if drawn == 0 { first = started } else { push(&interval, (started - last) * 1000) }
        last = started; drawn += 1; lagSum += r.orderLag; w = width; h = height
        push(&frame, r.frameMs); push(&cpu, r.cpuMs); push(&gpu, r.gpuMs); if r.sortMs > 0 { push(&sort, r.sortMs) }
    }
    func skip() { lock.lock(); skipped += 1; lock.unlock() }
    private func push(_ a: inout [Double], _ v: Double) { if a.count >= 2000 { a.removeFirst(a.count - 1999) }; a.append(v) }

    var stats: StorkLiveStats {
        lock.lock(); defer { lock.unlock() }
        func spread(_ v: [Double]) -> StorkLiveStats.Spread {
            guard !v.isEmpty else { return .init() }
            let s = v.sorted(); return .init(mean: v.reduce(0, +) / Double(v.count), p95: s[min(s.count - 1, Int(Double(s.count) * 0.95))])
        }
        var o = StorkLiveStats()
        o.framesDrawn = drawn; o.framesSkipped = skipped; o.seconds = last - first; o.fps = drawn > 1 && last > first ? Double(drawn - 1) / (last - first) : 0
        o.frameMs = spread(frame); o.intervalMs = spread(interval); o.cpuMs = spread(cpu); o.gpuMs = spread(gpu); o.sortMs = spread(sort)
        o.orderLagFrames = drawn > 0 ? Double(lagSum) / Double(drawn) : 0; o.drawableWidth = w; o.drawableHeight = h
        return o
    }
}

/// Fetches an avatar file. A bare name ('a', 'b', …) is a face from Stork's free library; anything with a slash or a colon is an address or a path of your own.
public enum AvatarLoader {
    /// Stork's free library: the npm package stork-live-avatars, served by jsDelivr.
    public static let library = "https://cdn.jsdelivr.net/npm/stork-live-avatars@1/"

    public enum FetchError: Error, CustomStringConvertible {
        case http(String, Int)
        public var description: String { switch self { case .http(let u, let c): return "could not fetch \(u): HTTP \(c)" } }
    }

    /// The address of the pack without extension.
    public static func address(_ avatar: String) -> String {
        avatar.contains("/") || avatar.contains(":") ? avatar : library + avatar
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
    private var t0 = 0.0, shown = -1
    private var pendingMouth: [Float]?, stepMouth: [Float]?
    private var lastDraw = -1.0, behind = 0, missed = 0
    private var mouthGivenUntil = -Double.infinity       // setMouth counts as speech for the head, held as long as heard sound is
    /// How the head moves while she is silent: `.natural` (default, a slow small sway), `.still` (only breathing and blinks) or `.track`
    /// (the speaking movement all the time, as before 0.2.1). While sound is heard she moves like a speaker in every mode. Can be changed at any time.
    public var idle: StorkLiveIdle = .natural { didSet { driver?.idle = idle } }
    /// How much the lips are smoothed between the lip model's 40 ms frames, from 0 (as the model gives them) to 1. Default 0.8: no flicker, no added delay.
    public var smooth: Double = 0.8
    /// Most frames drawn per second (default 60). Motion is worked out 25 times a second and blended in between; a device that falls behind draws 30.
    public var maxFramesPerSecond: Int = 60 { didSet { preferredFramesPerSecond = max(25, min(120, maxFramesPerSecond)) } }
    private var collector = StatsCollector()
    private var snapshots: [(CGImage?) -> Void] = []
    private var speech: SpeechSession?
    /// Loudness of the avatar's voice, 0 to 1.
    public var volume: Float = 1 { didSet { speech?.volume = volume } }
    /// Seconds a piece of sound is held back so the lips can keep up; nil uses the web client's head start (the lip model's 0.215 s + 0.064 s) plus one video frame: 0.319 s.
    /// Set it before the first speech.
    public var speechDelay: Double? = nil
    /// Called (off the main thread) with every finished picture and the moment of its video frame on the clock of CACurrentMediaTime(). For recording.
    public var onFrame: ((CGImage, Double) -> Void)?
    /// When the first sample of the reply now being spoken is heard, on the same clock; nil while she is not speaking.
    public var speechStartTime: Double? { speech.flatMap { $0.isOpen ? $0.tPlay : nil } }
    /// When the last sound queued so far will have been heard, on the same clock; nil while she is not speaking.
    public var speechEndTime: Double? { speech.flatMap { $0.isOpen ? $0.heardEnd : nil } }
    private var loading: Task<Void, Never>?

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
    @_spi(Testing) public var spokenMs: Double { Double((speech?.spokenFrames ?? 0) - spokenBase) / SpeechSession.fps * 1000 }
    var debugBuild = Build.isDebug
    private var counted: Session?
    private var spokenBase = 0                       // the speech counter's reading when this avatar's session began
    private var usageTimer: Timer?

    /// `avatar`: a library name ("a"), an address without extension ("https://…/a"), or a file path without extension. nil: call `load` later.
    /// `siteKey`: your free site key (see `siteKey`); not needed in a debug build.
    public init(avatar: String? = nil, siteKey: String? = nil, device: MTLDevice? = nil) {
        super.init(frame: .zero, device: device ?? MTLCreateSystemDefaultDevice())
        self.siteKey = siteKey
        setUp()
        if let a = avatar { load(avatar: a) }
    }
    public required init(coder: NSCoder) {
        super.init(coder: coder)
        if device == nil { device = MTLCreateSystemDefaultDevice() }
        setUp()
    }

    private func setUp() {
        colorPixelFormat = .bgra8Unorm           // the picture's numbers go to the screen as they are, as on a web canvas
        framebufferOnly = true
        clearColor = MTLClearColorMake(0, 0, 0, 1)
        enableSetNeedsDisplay = false
        preferredFramesPerSecond = 60            // the avatar's own clock is 25 a second; the display's ticks only decide when a new frame is shown
        isPaused = true
        #if canImport(UIKit)
        isOpaque = true; backgroundColor = .black
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        NotificationCenter.default.addObserver(self, selector: #selector(goingAway), name: UIApplication.didEnterBackgroundNotification, object: nil)
        #elseif canImport(AppKit)
        NotificationCenter.default.addObserver(self, selector: #selector(goingAway), name: NSApplication.willTerminateNotification, object: nil)
        #endif
    }

    deinit {
        usageTimer?.invalidate()
        counted?.report(spokenMs)
    }

    // MARK: loading

    public func load(avatar: String) {
        loading?.cancel()
        let dev = device
        loading = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let pack = try await AvatarLoader.load(avatar)
                let r = try AvatarRenderer(pack: pack, device: dev)
                if Task.isCancelled { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    do { try self.start(r, pack, face: Session.face(avatar)) } catch { self.onError?(error) }
                }
            } catch {
                if Task.isCancelled { return }
                DispatchQueue.main.async { [weak self] in self?.onError?(error) }
            }
        }
    }

    /// Shows an avatar that is already unpacked. Unpacking and uploading take a few hundred milliseconds; `load(avatar:)` does them off the main thread.
    public func load(pack: AvatarPack) throws {
        loading?.cancel()
        try start(try AvatarRenderer(pack: pack, device: device), pack, face: "own")
    }

    private func start(_ r: AvatarRenderer, _ pack: AvatarPack, face: String) throws {
        var d = try IdleDriver(avatar: pack, idle: try IdleDriver.bundledIdle(), mouthControls: r.mouthControls); d.idle = idle
        sayUsage(last: true)                             // the avatar that was on screen until now
        renderer = r; driver = d; collector = StatsCollector()
        t0 = CACurrentMediaTime(); shown = -1; pendingMouth = nil; stepMouth = nil; lastDraw = -1
        isPaused = false
        count(face)
        onReady?()
    }

    // MARK: counted sessions (Session.swift)

    /// Tells Stork this avatar has loaded, then how long it speaks. Nothing here is waited for; a failure changes nothing.
    private func count(_ face: String) {
        spokenBase = speech?.spokenFrames ?? 0
        noticeShown = nil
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

    @objc private func goingAway() { sayUsage(last: true) }

    #if canImport(UIKit)
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { sayUsage(last: true) }
    }
    #elseif canImport(AppKit)
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { sayUsage(last: true) }
    }
    #endif

    // MARK: driving it

    /// The mouth for the next video frame: 16 controls in the first presenter's space (what the lip model produces; they are translated for other faces).
    /// Call it once per frame, 25 times a second, while there is speech. When no call arrives for a frame, the mouth eases back to rest.
    public func setMouth(_ controls: [Float]) { pendingMouth = controls }

    public var stats: StorkLiveStats {
        var s = collector.stats
        if let sp = speech {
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
        try session().append(pcm, sampleRate: sampleRate)
    }

    /// Ends the speech at once: queued sound is dropped and the mouth eases back to rest.
    public func stop() { speech?.interrupt() }

    private func session() throws -> SpeechSession {
        guard isReady else { throw SpeechError.notReady }
        if let sp = speech { return sp }
        let sp = SpeechSession(motion: try LocalMotion.bundled(), delay: speechDelay, volume: volume)
        speech = sp
        return sp
    }

    /// The next finished picture (512 x 512, with the mark if the avatar carries one), delivered on the main thread.
    public func snapshot(_ done: @escaping (CGImage?) -> Void) { snapshots.append(done) }

    public override func draw(_ rect: CGRect) {
        guard let r = renderer, driver != nil else { return }
        let now = CACurrentMediaTime(), x = (now - t0) * IdleDriver.fps, i = Int(x.rounded(.down)), fr = x - Double(i)
        guard let drawable = currentDrawable else { return }
        let dt = lastDraw < 0 ? 40 : min(100, (now - lastDraw) * 1000); lastDraw = now
        // once per 40 ms: the speech frame is counted, blinks and head move on (the counts stay per video frame, 25 a second)
        let isStep = i != shown
        if isStep {
            // steps this device could not draw in time (a longer gap is a pause, not slowness): 30 a second, then one frame per step
            if shown >= 0, (2...5).contains(i - shown) { missed += 1; preferredFramesPerSecond = missed >= 6 ? 25 : missed >= 2 ? min(30, preferredFramesPerSecond) : preferredFramesPerSecond }
            shown = i
            let spoken = speech?.mouth(at: now)
            stepMouth = pendingMouth; pendingMouth = nil
            if spoken == nil, stepMouth != nil { mouthGivenUntil = now + SpeechSession.speechHold }
            let heard = (speech?.heard(at: now) ?? false) || now < mouthGivenUntil
            driver!.step(i, heard: heard)
        }
        // every drawn frame (up to 60 a second): the smoothed mouth for this very moment (else whatever setMouth gave), blended poses
        let f = driver!.frame(i, fr, mouth: speech?.smoothMouth(at: now, w: smooth / 4) ?? stepMouth, dt: dt)
        let takers = snapshots; snapshots = []
        let c = collector, w = drawable.texture.width, h = drawable.texture.height
        let tap = isStep ? onFrame : nil, frameTime = t0 + Double(i) / IdleDriver.fps     // recordings still get one picture per video frame
        let shot: ((CGImage?) -> Void)? = takers.isEmpty && tap == nil ? nil : { im in
            if let tap = tap, let im = im { tap(im, frameTime) }
            if !takers.isEmpty { DispatchQueue.main.async { takers.forEach { $0(im) } } }
        }
        let ok = r.drawLive(bs: f.bs, pose: f.pose, target: drawable.texture, present: drawable, snapshot: shot) { report in
            if !report.failed { c.add(report, started: now, width: w, height: h) }
        }
        if !ok {
            c.skip(); snapshots = takers + snapshots
            // the graphics chip cannot keep up with this many frames: draw 30 a second (still blended)
            behind += 1; if behind > 30, preferredFramesPerSecond > 30 { preferredFramesPerSecond = 30 }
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
        let p = g.location(in: self)
        if isOnNotice(p) { UIApplication.shared.open(Session.keyLink) }
        else if isOnMark(p) { UIApplication.shared.open(AvatarRenderer.markLink) }
    }
    #elseif canImport(AppKit)
    public override func mouseUp(with event: NSEvent) {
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
/// `onView` hands you the view once, for `speak`, `appendAudio`, `stats` and `snapshot`.
public struct StorkLiveAvatarView {
    public let avatar: String
    public var siteKey: String?
    /// How the head moves while she is silent (see `StorkLiveView.idle`).
    public var idle: StorkLiveIdle
    public var onView: ((StorkLiveView) -> Void)?
    public init(avatar: String, siteKey: String? = nil, idle: StorkLiveIdle = .natural, onView: ((StorkLiveView) -> Void)? = nil) { self.avatar = avatar; self.siteKey = siteKey; self.idle = idle; self.onView = onView }

    public final class Coordinator { var avatar = "" }
    public func makeCoordinator() -> Coordinator { Coordinator() }
    private func make(_ c: Coordinator) -> StorkLiveView { c.avatar = avatar; let v = StorkLiveView(avatar: avatar, siteKey: siteKey); v.idle = idle; onView?(v); return v }
    private func update(_ v: StorkLiveView, _ c: Coordinator) {
        v.siteKey = siteKey                              // used by the next avatar that loads
        if v.idle != idle { v.idle = idle }
        if c.avatar != avatar { c.avatar = avatar; v.load(avatar: avatar) }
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
