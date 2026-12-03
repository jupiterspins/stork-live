// Stork Live demo: one free library face, full width. She idles, then says the web example's sample sentence twice.
// The app measures itself and leaves the evidence in its Documents folder (pull it with `xcrun devicectl device copy from`):
//   launch.txt  written at once: when the app started and whether it was in the foreground
//   frame.png   one finished picture while idling, read back from the renderer
//   speak.mp4   the second sentence: every finished picture (512 x 512, 25 a second) with the sound where the listener heard it
//   stats.json  frame counts and times while idling, while speaking (first sentence, nothing recorded) and while recording;
//               lip frames drawn and late, lip-model time per second of speech, memory, thermal state, device
//   error.txt   instead, if something failed
// Launched with the argument -agent (or the environment variable STORK_DEMO_MODE=agent) it runs AgentDemo instead: a real voice agent speaks through her (stats.json, agent.mp4).
import SwiftUI
import AVFoundation
import StorkLive

@main
struct StorkLiveDemoApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var model = DemoModel()
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                StorkLiveAvatarView(avatar: DemoModel.avatar, siteKey: DemoModel.siteKey) { model.attach($0) }
                    .aspectRatio(1, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                Text(model.status).font(.system(size: 13, design: .monospaced)).foregroundColor(.gray).multilineTextAlignment(.center).padding(.horizontal, 16)
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    }
}

@MainActor
final class DemoModel: ObservableObject {
    static let avatar = "a"                       // from https://cdn.jsdelivr.net/npm/stork-live-avatars@1/a (.json and .bin)
    /// The free site key (https://www.stork.ai/dashboard/live), from the environment variable STORK_SITE_KEY. A debug build needs none; a release build without one shows the band.
    static let siteKey = ProcessInfo.processInfo.environment["STORK_SITE_KEY"]
    static let idleSeconds = 5.0
    @Published var status = "loading…"
    private weak var view: StorkLiveView?
    private let launched = Date()
    private var phase = "loading"
    private let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    func attach(_ v: StorkLiveView) {
        view = v
        for f in ["stats.json", "frame.png", "speak.mp4", "agent.mp4", "error.txt", "launch.txt"] { try? FileManager.default.removeItem(at: docs.appendingPathComponent(f)) }
        let state = UIApplication.shared.applicationState.rawValue
        try? "launched \(ISO8601DateFormatter().string(from: launched)); view attached; application state \(state) (0 active, 1 inactive, 2 background)\n".write(to: docs.appendingPathComponent("launch.txt"), atomically: true, encoding: .utf8)
        print("demo: view attached, application state \(state), loading \(AvatarLoader.address(DemoModel.avatar))")
        v.onError = { [weak self] e in self?.fail("\(e)") }
        v.onReady = { [weak self] in
            guard let self = self else { return }
            let seconds = Date().timeIntervalSince(self.launched)
            print("demo: avatar on screen after \(seconds) s, application state \(UIApplication.shared.applicationState.rawValue)")
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak v] _ in
                Task { @MainActor in
                    guard let self = self, let s = v?.stats else { return }
                    self.status = String(format: "%@\n%.1f fps   cpu %.1f ms   gpu %.1f ms\nlips %d drawn, %d late", self.phase, s.fps, s.cpuMs.mean, s.gpuMs.mean, s.lipFramesDrawn, s.lipFramesLate)
                    print("demo: \(self.phase): \(s.framesDrawn) frames, \(String(format: "%.2f", s.fps)) fps, lips \(s.lipFramesDrawn)/\(s.lipFramesLate) late, state \(UIApplication.shared.applicationState.rawValue)")
                }
            }
            Task { @MainActor in
                if ProcessInfo.processInfo.arguments.contains("-agent") || ProcessInfo.processInfo.environment["STORK_DEMO_MODE"] == "agent" {
                    print("demo: agent mode")
                    await self.pause(2)
                    do { try await AgentDemo.run(v, docs: self.docs) { self.phase = $0 } } catch { self.fail("\(error)") }
                } else { await self.run(v, secondsToFirstFrame: seconds) }
            }
        }
    }

    private func fail(_ text: String) {
        // an error's text can quote the address it failed on; a token must never reach a log or a file
        let message = text.replacingOccurrences(of: #"access_token=[^\s&"']+"#, with: "access_token=…", options: .regularExpression)
                          .replacingOccurrences(of: #"auth_tokens(/|%2F)[^\s&"']+"#, with: "auth_tokens/…", options: .regularExpression)
        print("demo: error \(message)"); status = "error: \(message)"
        try? (message + "\n").write(to: docs.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8)
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    private func run(_ v: StorkLiveView, secondsToFirstFrame: Double) async {
        do {
            var report = Evidence.Report(avatar: AvatarLoader.address(DemoModel.avatar), hasMark: v.renderer?.hasMark ?? false, gaussians: v.renderer?.count ?? 0, secondsToFirstFrame: secondsToFirstFrame)
            // ---- 1. idle
            phase = "idling"; v.resetStats()
            await pause(DemoModel.idleSeconds)
            report.idle = v.stats; report.memoryAfterIdleMB = Evidence.footprintMB()
            let image: CGImage? = await withCheckedContinuation { c in v.snapshot { c.resume(returning: $0) } }
            if let image = image, let png = UIImage(cgImage: image).pngData() { try png.write(to: docs.appendingPathComponent("frame.png")) }

            // ---- 2. the sentence, measured (nothing is recorded, so the frame times are the app's own)
            guard let wav = Bundle.main.url(forResource: "sample", withExtension: "wav") else { throw NSError(domain: "demo", code: 1, userInfo: [NSLocalizedDescriptionKey: "sample.wav is not in the app"]) }
            let sound = try Evidence.readMono(wav)
            report.speechSeconds = Double(sound.pcm.count) / sound.sampleRate
            phase = "speaking"; v.resetStats()
            try await v.speak(pcm: sound.pcm, sampleRate: sound.sampleRate)
            report.speaking = v.stats; report.memoryAfterSpeakingMB = Evidence.footprintMB()
            await pause(1)

            // ---- 3. the sentence again, recorded as a movie
            phase = "speaking (recording)"; v.resetStats()
            let recorder = try MovieRecorder(url: docs.appendingPathComponent("speak.mp4"), size: v.renderer?.size ?? 512)
            v.onFrame = { image, time in recorder.add(image, at: time) }
            async let spoken: Void = v.speak(pcm: sound.pcm, sampleRate: sound.sampleRate)
            var heardAt: Double? = nil
            while heardAt == nil { await pause(0.02); heardAt = v.speechStartTime }                 // known as soon as the first sound has been handed over
            try await spoken
            await pause(0.3)
            v.onFrame = nil
            report.recording = v.stats
            let movieStart = recorder.startTime ?? heardAt!
            let movieError: Error? = await withCheckedContinuation { c in recorder.finish(pcm: sound.pcm, sampleRate: sound.sampleRate, heardAt: heardAt!) { c.resume(returning: $0) } }
            if let e = movieError { throw e }
            report.movieFrames = recorder.framesWritten; report.movieFramesDropped = recorder.framesDropped; report.movieSoundStartsAtSeconds = heardAt! - movieStart

            // ---- 4. the report
            phase = "done"
            report.finish()
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(report)
            try data.write(to: docs.appendingPathComponent("stats.json"))
            print(String(data: data, encoding: .utf8) ?? "")
            print("demo: evidence written")
        } catch { fail("\(error)") }
    }
}

enum Evidence {
    struct Report: Codable {
        var avatar: String, hasMark: Bool, gaussians: Int, secondsToFirstFrame: Double
        var idle = StorkLiveStats(), speaking = StorkLiveStats(), recording = StorkLiveStats()
        var speechSeconds = 0.0
        var memoryAfterIdleMB = 0.0, memoryAfterSpeakingMB = 0.0, memoryAtEndMB = 0.0
        var movieFrames = 0, movieFramesDropped = 0, movieSoundStartsAtSeconds = 0.0
        var deviceModel = "", system = "", thermalState = "", lowPowerMode = false, screenScale = 0.0, maximumFramesPerSecond = 0, written = ""

        mutating func finish() {
            switch ProcessInfo.processInfo.thermalState { case .nominal: thermalState = "nominal"; case .fair: thermalState = "fair"; case .serious: thermalState = "serious"; case .critical: thermalState = "critical"; @unknown default: thermalState = "unknown" }
            var u = utsname(); uname(&u)
            deviceModel = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            system = UIDevice.current.systemName + " " + UIDevice.current.systemVersion
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled; memoryAtEndMB = Evidence.footprintMB()
            screenScale = Double(UIScreen.main.scale); maximumFramesPerSecond = UIScreen.main.maximumFramesPerSecond; written = ISO8601DateFormatter().string(from: Date())
        }
    }

    struct Device: Codable {
        var model = "", system = "", thermalState = "", lowPowerMode = false, memoryMB = 0.0, written = ""
        @MainActor static func now() -> Device {
            var d = Device()
            switch ProcessInfo.processInfo.thermalState { case .nominal: d.thermalState = "nominal"; case .fair: d.thermalState = "fair"; case .serious: d.thermalState = "serious"; case .critical: d.thermalState = "critical"; @unknown default: d.thermalState = "unknown" }
            var u = utsname(); uname(&u)
            d.model = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            d.system = UIDevice.current.systemName + " " + UIDevice.current.systemVersion
            d.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled; d.memoryMB = Evidence.footprintMB(); d.written = ISO8601DateFormatter().string(from: Date())
            return d
        }
    }

    /// The app's memory as iOS counts it against the app (phys_footprint), in MB.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// An audio file as mono floats at its own sample rate (the same samples go to the avatar and into the movie).
    static func readMono(_ url: URL) throws -> (pcm: [Float], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url), format = file.processingFormat
        guard file.length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else { throw NSError(domain: "demo", code: 2, userInfo: [NSLocalizedDescriptionKey: "empty audio file"]) }
        try file.read(into: buffer)
        let n = Int(buffer.frameLength), channels = Int(format.channelCount)
        var mono = [Float](repeating: 0, count: n)
        for c in 0..<channels { let p = buffer.floatChannelData![c]; for i in 0..<n { mono[i] += p[i] / Float(channels) } }
        return (mono, format.sampleRate)
    }
}
