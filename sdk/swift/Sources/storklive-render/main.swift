// storklive-render: draws Stork Live avatar frames offscreen and writes them as PNG files.
//
//   storklive-render --avatar ~/repos/stork-live-avatars/a --frames frames.json --out outdir [--bench 200] [--no-exactz]
//
// frames.json is a list of { "bs": [...], "pose": [...] } (an optional "name" becomes the file name; otherwise frame-000.png, ...).
// The watermark of free avatars is not drawn (that is milestone 2).
import Foundation
import CoreGraphics
import ImageIO
import StorkLive

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

var avatar: String? = nil, framesPath: String? = nil, outDir: String? = nil, bench = 0, exactZ = true
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let a = args.removeFirst()
    func value() -> String { if args.isEmpty { fail("\(a) needs a value") }; return args.removeFirst() }
    switch a {
    case "--avatar": avatar = value()
    case "--frames": framesPath = value()
    case "--out": outDir = value()
    case "--bench": bench = Int(value()) ?? 0
    case "--no-exactz": exactZ = false
    case "-h", "--help":
        print("usage: storklive-render --avatar <pack without extension> --frames <frames.json> --out <dir> [--bench <n>] [--no-exactz]")
        exit(0)
    default: fail("unknown option \(a)")
    }
}
guard let avatar = avatar, let framesPath = framesPath, let outDir = outDir else { fail("usage: storklive-render --avatar <pack without extension> --frames <frames.json> --out <dir> [--bench <n>] [--no-exactz]") }

func writePNG(_ image: CGImage, _ path: String) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

do {
    let t0 = Date()
    let pack = try AvatarPack(base: avatar)
    var options = AvatarRenderer.Options(); options.exactZ = exactZ
    let renderer = try AvatarRenderer(pack: pack, options: options)
    let loadMs = Date().timeIntervalSince(t0) * 1000

    let raw = try Data(contentsOf: URL(fileURLWithPath: (framesPath as NSString).expandingTildeInPath))
    guard let list = try JSONSerialization.jsonObject(with: raw) as? [[String: Any]], !list.isEmpty else { fail("frames file must be a non-empty list of { bs, pose }") }
    let out = (outDir as NSString).expandingTildeInPath
    try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

    var frames: [(name: String, bs: [Float], pose: [Float])] = []
    for (i, f) in list.enumerated() {
        guard let bs = (f["bs"] as? [NSNumber])?.map({ $0.floatValue }), let pose = (f["pose"] as? [NSNumber])?.map({ $0.floatValue }) else { fail("frame \(i) lacks bs or pose") }
        guard bs.count >= renderer.controls, pose.count >= 7 else { fail("frame \(i): needs \(renderer.controls) controls and 7 pose numbers, has \(bs.count) and \(pose.count)") }
        frames.append((f["name"] as? String ?? String(format: "frame-%03d", i), bs, pose))
    }

    var report: [[String: Any]] = []
    for f in frames {
        try renderer.frame(bs: f.bs, pose: f.pose)
        guard let image = renderer.makeCGImage(), writePNG(image, out + "/" + f.name + ".png") else { fail("could not write \(f.name).png") }
        report.append(["name": f.name, "cpu_ms": renderer.lastTimings.cpu, "gpu_ms": renderer.lastTimings.gpu])
    }
    var summary: [String: Any] = ["device": renderer.device.name, "gaussians": renderer.count, "size": renderer.size, "load_ms": loadMs, "frames": report]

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
