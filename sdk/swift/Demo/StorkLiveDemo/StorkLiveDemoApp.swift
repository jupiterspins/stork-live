// Stork Live demo: one free library face, full width, idling.
// Twenty seconds after the avatar appears the app writes what it measured to its Documents folder:
//   stats.json  frames drawn, frame times, processor and graphics-chip time, drawable size, device, thermal state, memory
//   frame.png   one finished picture, read back from the renderer
// (and error.txt instead, if the avatar could not be loaded). Pull them with `xcrun devicectl device copy from`.
import SwiftUI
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
                StorkLiveAvatarView(avatar: DemoModel.avatar) { model.attach($0) }
                    .aspectRatio(1, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                Text(model.status).font(.system(size: 13, design: .monospaced)).foregroundColor(.gray).multilineTextAlignment(.center).padding(.horizontal, 16)
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    }
}

final class DemoModel: ObservableObject {
    static let avatar = "a"                       // from https://cdn.jsdelivr.net/npm/stork-live-avatars@1/a (.json and .bin)
    static let measureAfter = 20.0
    @Published var status = "loading…"
    private weak var view: StorkLiveView?
    private let launched = Date()
    private var timer: Timer?

    func attach(_ v: StorkLiveView) {
        view = v
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        for f in ["stats.json", "frame.png", "error.txt"] { try? FileManager.default.removeItem(at: docs.appendingPathComponent(f)) }
        print("demo: view attached, loading \(AvatarLoader.address(DemoModel.avatar))")
        v.onError = { [weak self] e in
            print("demo: error \(e)")
            self?.status = "error: \(e)"
            try? "\(e)\n".write(to: docs.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8)
        }
        v.onReady = { [weak self, weak v] in
            guard let self = self else { return }
            let loadSeconds = Date().timeIntervalSince(self.launched)
            print("demo: avatar ready after \(loadSeconds) s; app state \(UIApplication.shared.applicationState.rawValue) (0 = active)")
            self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak v] _ in
                guard let s = v?.stats else { return }
                print("demo: \(s.framesDrawn) frames, \(s.fps) fps, app state \(UIApplication.shared.applicationState.rawValue)")
                self?.status = String(format: "%.1f fps   frame %.1f ms   cpu %.1f ms   gpu %.1f ms\n%d frames, %d skipped", s.fps, s.frameMs.mean, s.cpuMs.mean, s.gpuMs.mean, s.framesDrawn, s.framesSkipped)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + DemoModel.measureAfter) { [weak v] in
                guard let v = v else { return }
                v.snapshot { image in Evidence.write(view: v, image: image, loadSeconds: loadSeconds, to: docs) }
            }
        }
    }
}

enum Evidence {
    struct Report: Codable {
        var stats: StorkLiveStats
        var avatar: String, hasMark: Bool, gaussians: Int
        var secondsToFirstFrame: Double, measuredAfterSeconds: Double
        var deviceModel: String, system: String, gpu: String
        var thermalState: String, lowPowerMode: Bool
        var memoryFootprintMB: Double
        var screenScale: Double, maximumFramesPerSecond: Int
        var written: String
    }

    static func write(view: StorkLiveView, image: CGImage?, loadSeconds: Double, to docs: URL) {
        let thermal: String
        switch ProcessInfo.processInfo.thermalState { case .nominal: thermal = "nominal"; case .fair: thermal = "fair"; case .serious: thermal = "serious"; case .critical: thermal = "critical"; @unknown default: thermal = "unknown" }
        let r = Report(stats: view.stats, avatar: AvatarLoader.address(DemoModel.avatar), hasMark: view.renderer?.hasMark ?? false, gaussians: view.renderer?.count ?? 0,
                       secondsToFirstFrame: loadSeconds, measuredAfterSeconds: DemoModel.measureAfter,
                       deviceModel: machine(), system: UIDevice.current.systemName + " " + UIDevice.current.systemVersion, gpu: view.device?.name ?? "",
                       thermalState: thermal, lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled, memoryFootprintMB: footprint() / 1_048_576,
                       screenScale: Double(UIScreen.main.scale), maximumFramesPerSecond: UIScreen.main.maximumFramesPerSecond, written: ISO8601DateFormatter().string(from: Date()))
        if let image = image, let png = UIImage(cgImage: image).pngData() { try? png.write(to: docs.appendingPathComponent("frame.png")) }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(r) { try? data.write(to: docs.appendingPathComponent("stats.json")); print(String(data: data, encoding: .utf8) ?? "") }
    }

    static func machine() -> String {
        var u = utsname(); uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }

    /// The app's memory as iOS counts it against the app (phys_footprint).
    static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) : 0
    }
}
