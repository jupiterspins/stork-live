// storklive-render: draws Stork Live avatar frames offscreen and writes them as PNG files.
//
//   storklive-render --avatar ~/repos/stork-live-avatars/a --frames frames.json --out outdir [--bench 200] [--no-exactz]
//   storklive-render --avatar a --live 10 [--out outdir]      a window with the live view (StorkLiveView) for 10 seconds, then its statistics
//                                                             and, with --out, one finished picture (live.png). --avatar takes a library name here too.
//                                                             With --speak file.wav she says it once she is on screen (--volume 0 keeps the Mac quiet).
//                                                             --site-key pk_stork_… is your free site key (a release build without one shows the band);
//                                                             --session-log prints the counting calls and their answers; --session-api sends them elsewhere.
//   storklive-render --lip speech.wav --out track.json [--chunk 1024]
//                                                             the lip model's mouth controls for a 16 kHz WAV file, fed in pieces of --chunk samples
//
// frames.json is a list of { "bs": [...], "pose": [...] } (an optional "name" becomes the file name; otherwise frame-000.png, ...).
// A free avatar's mark is always drawn. A frame's optional "t" (seconds since the mark appeared) fixes its animation, so pictures can be
// compared with the web renderer's; without it the mark follows the clock. --notice key (or site) draws the band across the top as well.
import Foundation
import CoreGraphics
import ImageIO
@_spi(Testing) import StorkLive
#if canImport(AppKit)
import AppKit
#endif

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

var avatar: String? = nil, framesPath: String? = nil, outDir: String? = nil, bench = 0, exactZ = true, live = 0.0, lipWav: String? = nil, chunk = 1024, speakFile: String? = nil, volume: Float = 1
var noticeText: String? = nil, siteKey: String? = nil, sessionAPI: String? = nil, sessionLog = false
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let a = args.removeFirst()
    func value() -> String { if args.isEmpty { fail("\(a) needs a value") }; return args.removeFirst() }
    switch a {
    case "--avatar": avatar = value()
    case "--frames": framesPath = value()
    case "--out": outDir = value()
    case "--bench": bench = Int(value()) ?? 0
    case "--live": live = Double(value()) ?? 0
    case "--lip": lipWav = value()
    case "--speak": speakFile = value()
    case "--volume": volume = Float(value()) ?? 1
    case "--chunk": chunk = max(1, Int(value()) ?? 1024)
    case "--no-exactz": exactZ = false
    case "--notice": noticeText = value() == "site" ? "This Stork Live key belongs to another site" : "Stork Live: add your free site key"
    case "--site-key": siteKey = value()
    case "--session-api": sessionAPI = value()
    case "--session-log": sessionLog = true
    case "-h", "--help":
        print("usage: storklive-render --avatar <pack without extension> --frames <frames.json> --out <dir> [--bench <n>] [--no-exactz]")
        exit(0)
    default: fail("unknown option \(a)")
    }
}
func writePNG(_ image: CGImage, _ path: String) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

/// 16-bit PCM from a WAV file as floats (as Web Audio hands them over: value / 32768), channels averaged. The `data` chunk is looked for; it is not always at byte 44.
func readWav(_ path: String) throws -> (pcm: [Float], sampleRate: Int) {
    let d = try Data(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
    func u32(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 | Int(d[o + 2]) << 16 | Int(d[o + 3]) << 24 }
    func u16(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 }
    guard d.count >= 12, String(decoding: d[0..<4], as: UTF8.self) == "RIFF", String(decoding: d[8..<12], as: UTF8.self) == "WAVE" else { fail("not a WAV file: \(path)") }
    var p = 12, channels = 0, rate = 0, bits = 0, format = 0
    while p + 8 <= d.count {
        let id = String(decoding: d[p..<(p + 4)], as: UTF8.self), n = u32(p + 4), body = p + 8
        if id == "fmt " { format = u16(body); channels = u16(body + 2); rate = u32(body + 4); bits = u16(body + 14) }
        else if id == "data" {
            guard format == 1, bits == 16, channels >= 1 else { fail("WAV must be 16-bit PCM (format \(format), \(bits) bits)") }
            let frames = min(n, d.count - body) / (2 * channels)
            var out = [Float](repeating: 0, count: frames)
            for i in 0..<frames { var s = 0.0; for c in 0..<channels { let o = body + (i * channels + c) * 2; s += Double(Int16(bitPattern: UInt16(u16(o)))) / 32768 }; out[i] = Float(s / Double(channels)) }
            return (out, rate)
        }
        p = body + n + (n & 1)
    }
    fail("no data chunk in \(path)")
}

if let lipWav = lipWav {
    do {
        let wav = try readWav(lipWav)
        guard wav.sampleRate == 16000 else { fail("the lip model takes 16 kHz sound; \(lipWav) is \(wav.sampleRate) Hz") }
        func row(_ f: Int, _ y: ArraySlice<Float>) -> [String: Any] { ["f": f, "y": y.map { Double($0) }] }
        // the network alone
        let model = try LipModel.bundled()
        var raw: [[String: Any]] = [], ms = 0.0
        var o = 0
        while o < wav.pcm.count {
            let piece = Array(wav.pcm[o..<min(o + chunk, wav.pcm.count)]); o += chunk
            let t = DispatchTime.now().uptimeNanoseconds
            let out = model.push(piece)
            ms += Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
            for e in out { raw.append(row(e.frame, e.controls[...])) }
        }
        // with the silence gate, as the client uses it
        let motion = try LocalMotion.bundled(); motion.open()
        var gated: [[String: Any]] = []; o = 0
        while o < wav.pcm.count {
            let piece = Array(wav.pcm[o..<min(o + chunk, wav.pcm.count)]); o += chunk
            if let r = motion.push(piece) { for i in 0..<(r.controls.count / 16) { gated.append(row(r.firstFrame + i, r.controls[(i * 16)..<(i * 16 + 16)])) } }
        }
        let seconds = Double(wav.pcm.count) / 16000
        let result: [String: Any] = ["samples": wav.pcm.count, "chunk": chunk, "lookAhead": model.lookAhead, "delay": motion.delay, "raw": raw, "gated": gated, "model_ms_per_second_of_speech": ms / seconds]
        let json = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        if let out = outDir { try json.write(to: URL(fileURLWithPath: (out as NSString).expandingTildeInPath)) }
        print("lip model: \(raw.count) frames from \(String(format: "%.2f", seconds)) s of speech in pieces of \(chunk); look-ahead \(model.lookAhead) frames, delay \(motion.delay) s; \(String(format: "%.2f", ms / seconds)) ms per second of speech")
        exit(0)
    } catch { fail("storklive-render: \(error)") }
}

/// Prints each counting call and its answer, and passes both on untouched.
final class LoggingTransport: SessionTransport {
    let inner: SessionTransport = URLSessionTransport.shared
    func post(_ url: URL, body: Data, timeout: TimeInterval, done: @escaping (Data?) -> Void) {
        let t0 = Date()
        print("session: POST \(url.absoluteString) \(String(decoding: body, as: UTF8.self))")
        inner.post(url, body: body, timeout: timeout) { data in
            print("session: answer after \(String(format: "%.2f", Date().timeIntervalSince(t0))) s: \(data.map { String(decoding: $0, as: UTF8.self) } ?? "none (failed)")")
            done(data)
        }
    }
}

#if canImport(AppKit)
if live > 0, let avatar = avatar {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)                      // a window, but no Dock icon and no stolen focus
    let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 512, height: 512), styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "Stork Live"
    let view = StorkLiveView(siteKey: siteKey)
    if let a = sessionAPI, let u = URL(string: a) { view.sessionAPI = u }
    if sessionLog { view.sessionTransport = LoggingTransport() }
    view.load(avatar: avatar)
    window.contentView = view
    view.onError = { fail("storklive-render: \($0)") }
    view.volume = volume
    view.onReady = {
        if let f = speakFile {
            Task { @MainActor in
                do { try await view.speak(url: URL(fileURLWithPath: (f as NSString).expandingTildeInPath)) } catch { fail("storklive-render: \(error)") }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + live) {
            view.snapshot { image in
                if let dir = outDir.map({ ($0 as NSString).expandingTildeInPath }), let image = image {
                    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                    if !writePNG(image, dir + "/live.png") { fail("could not write live.png") }
                }
                let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(data: (try? enc.encode(view.stats)) ?? Data(), encoding: .utf8) ?? "")
                if sessionLog {
                    print("session: band \(view.noticeShown ?? "none"), spoken \(Int(view.spokenMs.rounded())) ms")
                    window.contentView = nil                 // the view leaves its window: the last usage call
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
                } else { exit(0) }
            }
        }
    }
    window.orderFrontRegardless()
    app.run()
}
#endif

guard let avatar = avatar, let framesPath = framesPath, let outDir = outDir else { fail("usage: storklive-render --avatar <pack without extension> --frames <frames.json> --out <dir> [--bench <n>] [--no-exactz]") }

do {
    let t0 = Date()
    let pack = try AvatarPack(base: avatar)
    var options = AvatarRenderer.Options(); options.exactZ = exactZ
    let renderer = try AvatarRenderer(pack: pack, options: options)
    renderer.setNotice(noticeText)
    let loadMs = Date().timeIntervalSince(t0) * 1000

    let raw = try Data(contentsOf: URL(fileURLWithPath: (framesPath as NSString).expandingTildeInPath))
    guard let list = try JSONSerialization.jsonObject(with: raw) as? [[String: Any]], !list.isEmpty else { fail("frames file must be a non-empty list of { bs, pose }") }
    let out = (outDir as NSString).expandingTildeInPath
    try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

    var frames: [(name: String, bs: [Float], pose: [Float], t: Double?)] = []
    for (i, f) in list.enumerated() {
        guard let bs = (f["bs"] as? [NSNumber])?.map({ $0.floatValue }), let pose = (f["pose"] as? [NSNumber])?.map({ $0.floatValue }) else { fail("frame \(i) lacks bs or pose") }
        guard bs.count >= renderer.controls, pose.count >= 7 else { fail("frame \(i): needs \(renderer.controls) controls and 7 pose numbers, has \(bs.count) and \(pose.count)") }
        frames.append((f["name"] as? String ?? String(format: "frame-%03d", i), bs, pose, (f["t"] as? NSNumber)?.doubleValue))
    }

    var report: [[String: Any]] = []
    for f in frames {
        renderer.markTimeOverride = f.t
        try renderer.frame(bs: f.bs, pose: f.pose)
        guard let image = renderer.makeCGImage(), writePNG(image, out + "/" + f.name + ".png") else { fail("could not write \(f.name).png") }
        report.append(["name": f.name, "cpu_ms": renderer.lastTimings.cpu, "gpu_ms": renderer.lastTimings.gpu])
    }
    renderer.markTimeOverride = nil
    var summary: [String: Any] = ["device": renderer.device.name, "mark": renderer.hasMark, "gaussians": renderer.count, "size": renderer.size, "load_ms": loadMs, "frames": report]

    if bench > 0 {   // steady-state time for one frame (mesh + sort + draw, waiting for the graphics chip each time), cycling through the given frames
        for i in 0..<10 { let f = frames[i % frames.count]; try renderer.frame(bs: f.bs, pose: f.pose) }
        var cpu: [Double] = [], gpu: [Double] = []
        for i in 0..<bench { let f = frames[i % frames.count]; try renderer.frame(bs: f.bs, pose: f.pose); cpu.append(renderer.lastTimings.cpu); gpu.append(renderer.lastTimings.gpu) }
        func stats(_ v: [Double]) -> [String: Double] { let s = v.sorted(); return ["mean": v.reduce(0, +) / Double(v.count), "median": s[s.count / 2], "p95": s[min(s.count - 1, Int(Double(s.count) * 0.95))], "max": s[s.count - 1]] }
        summary["bench"] = ["frames": bench, "cpu_ms": stats(cpu), "gpu_ms": stats(gpu), "total_ms": stats(zip(cpu, gpu).map { $0 + $1 })]
    }
    let json = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
    print(String(data: json, encoding: .utf8)!)
} catch {
    fail("storklive-render: \(error)")
}
