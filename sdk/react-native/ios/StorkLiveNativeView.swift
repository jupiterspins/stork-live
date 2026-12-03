// The native form of the avatar on iOS: StorkLiveView from the Swift SDK (Metal), as the React Native view 'StorkLiveNativeView'.
// The contract with the JavaScript side is in the header of src/native.js.
//
//   props     avatar, siteKey
//   events    onStorkReady { avatar, loadMs }, onStorkSpeaking { speaking, lipFramesDrawn?, lipFramesLate? }, onStorkError { message }
//   commands  speakUrl(url), pushAudio(base64Pcm16, sampleRate), stop()      (StorkLiveNativeViewManager.swift)
//
// "Speaking" follows the SDK's own notion of a reply. speaking=true is sent when the first sample of a reply is heard
// (the SDK holds sound back about 0.32 s so the lips can keep up). speaking=false, with the reply's lip-frame counts, is sent
// when the SDK closes the reply: 0.4 s after the last sample of a file is heard, after one second without new sound in a live
// stream, or at once on stop(). The view looks 50 times a second while there is anything to wait for, and not at all otherwise.
import AVFoundation
import React
import StorkLive
import UIKit

@objc(StorkLiveNativeView)
public final class StorkLiveNativeView: UIView {
    // every view that is alive, so a command can find its view by React tag in either architecture
    private static let alive = NSHashTable<StorkLiveNativeView>.weakObjects()
    static func withTag(_ tag: NSNumber) -> StorkLiveNativeView? { alive.allObjects.first { $0.reactTag == tag } }

    @objc public var onStorkReady: RCTDirectEventBlock?
    @objc public var onStorkSpeaking: RCTDirectEventBlock?
    @objc public var onStorkError: RCTDirectEventBlock?
    /// A library face ('a' to 'h'), or the https address of an avatar file without its extension.
    @objc public var avatar: NSString? { didSet { if avatar != oldValue { wantsLoad = true } } }
    /// The app's free site key (https://www.stork.ai/dashboard/live). Read when an avatar loads, so it is applied before the load below.
    @objc public var siteKey: NSString? { didSet { face.siteKey = siteKey as String? } }
    private var wantsLoad = false
    /// React Native has now set every prop of this update: load once, with the key already in place whatever order they came in.
    public override func didSetProps(_ changedProps: [String]!) {
        super.didSetProps(changedProps)
        if wantsLoad { wantsLoad = false; load() }
    }

    private let face = StorkLiveView(avatar: nil)
    private var loadStarted = 0.0
    private var announced = false          // speaking=true has been sent for the reply now open
    private var waiting = 0                // files being fetched
    private var turn = 0                   // goes up with every speakUrl and stop: a fetch from an older turn is dropped
    private var liveRate = 0.0
    private var timer: Timer?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        addSubview(face)
        face.onReady = { [weak self] in
            guard let self = self else { return }
            self.onStorkReady?(["avatar": self.avatar ?? "", "loadMs": ((CACurrentMediaTime() - self.loadStarted) * 1000).rounded()])
        }
        face.onError = { [weak self] in self?.fail($0) }
        StorkLiveNativeView.alive.add(self)
    }
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    deinit { timer?.invalidate() }

    // the picture is square: fitted inside the box and centred
    public override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        face.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
    }

    // off screen (unmounted, or its screen was taken away): she stops talking
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() }
    }

    private func load() {
        guard let name = avatar as String?, !name.isEmpty else { return }
        stop()
        loadStarted = CACurrentMediaTime()
        face.load(avatar: name)
    }

    // MARK: commands (main thread)

    /// An audio file by address: fetched to a temporary file if it is not on the device, then spoken.
    func speak(address: String) {
        turn += 1
        let mine = turn
        guard let url = address.hasPrefix("/") ? URL(fileURLWithPath: address) : URL(string: address), url.scheme != nil else {
            return fail(message: "speak: not an address: \(address)")
        }
        waiting += 1
        Task { @MainActor [weak self] in
            var fetched: URL?
            defer { if let f = fetched { try? FileManager.default.removeItem(at: f) } }
            var failure: Error?
            if !url.isFileURL { do { fetched = try await StorkLiveNativeView.fetch(url) } catch { failure = error } }
            guard let self = self else { return }
            self.waiting -= 1
            defer { self.look() }
            guard self.turn == mine else { return }                     // stopped, or asked to say something else, meanwhile
            if let e = failure { return self.fail(e) }
            self.endReply()                                             // speak() cuts whatever she was saying
            self.startLooking()
            do { try await self.face.speak(url: fetched ?? url) }       // returns when she has finished, or at once after stop()
            catch { self.fail(error) }
        }
    }

    /// A piece of live sound: mono samples, -1 to 1.
    func push(_ samples: [Float], sampleRate: Double) {
        look()                                                         // a reply the SDK has closed is reported before the next begins
        if sampleRate != liveRate { endReply(); liveRate = sampleRate } // the SDK starts a new reply when the rate changes
        do { try face.appendAudio(samples, sampleRate: sampleRate); startLooking() } catch { fail(error) }
    }

    func stop() {
        turn += 1
        face.stop()
        look()
    }

    // MARK: speaking events

    private func startLooking() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in self?.look() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func look() {
        let start = face.speechStartTime                                // nil while no reply is open
        if announced {
            if start == nil { endReply() }
        } else if let s = start, CACurrentMediaTime() >= s {
            announced = true
            onStorkSpeaking?(["speaking": true])
        }
        if start == nil, waiting == 0 { timer?.invalidate(); timer = nil }
    }

    /// Sends speaking=false with the counts of the reply that was being spoken, if speaking=true was sent for it.
    private func endReply() {
        guard announced else { return }
        announced = false
        let s = face.stats
        onStorkSpeaking?(["speaking": false, "lipFramesDrawn": s.lipFramesDrawn, "lipFramesLate": s.lipFramesLate])
    }

    func fail(_ error: Error) {
        let text: String
        if let e = error as? LocalizedError, let d = e.errorDescription { text = d }
        else if type(of: error) is AnyClass || error is URLError || error is CocoaError { text = error.localizedDescription }
        else { text = String(describing: error) }
        fail(message: text)
    }
    func fail(message: String) { onStorkError?(["message": message]) }

    // MARK: fetching a file

    private struct FetchFailed: Error, CustomStringConvertible { let description: String }

    /// Downloads to a temporary file that keeps the kind of the original (AVFoundation goes by the extension first).
    private static func fetch(_ url: URL) async throws -> URL {
        let (temp, response) = try await URLSession.shared.download(from: url)
        if let h = response as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            try? FileManager.default.removeItem(at: temp)
            throw FetchFailed(description: "could not fetch \(url.absoluteString): HTTP \(h.statusCode)")
        }
        let kinds = ["audio/mpeg": "mp3", "audio/mp3": "mp3", "audio/wav": "wav", "audio/x-wav": "wav", "audio/wave": "wav", "audio/mp4": "m4a",
                     "audio/x-m4a": "m4a", "audio/aac": "aac", "audio/flac": "flac", "audio/x-flac": "flac", "audio/aiff": "aiff", "audio/x-aiff": "aiff", "audio/x-caf": "caf"]
        var ext = url.pathExtension.lowercased()
        if ext.isEmpty || ext.count > 5 { ext = response.mimeType.flatMap { kinds[$0.lowercased()] } ?? (response.suggestedFilename.map { ($0 as NSString).pathExtension.lowercased() } ?? "") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("stork-live-\(UUID().uuidString)" + (ext.isEmpty ? "" : "." + ext))
        try FileManager.default.moveItem(at: temp, to: file)
        return file
    }
}
