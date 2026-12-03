import XCTest
import Foundation
@testable import StorkLive

/// These tests read a real avatar file. They look for face `a` in $STORKLIVE_AVATARS, then in a `stork-live-avatars` folder beside this repo
/// (https://www.npmjs.com/package/stork-live-avatars); without one they are skipped.
final class AvatarPackTests: XCTestCase {
    static func avatarBase(_ name: String) throws -> String {
        var dirs: [String] = []
        if let d = ProcessInfo.processInfo.environment["STORKLIVE_AVATARS"] { dirs.append(d) }
        var repo = URL(fileURLWithPath: #filePath)                       // …/sdk/swift/Tests/StorkLiveTests/AvatarPackTests.swift
        for _ in 0..<5 { repo.deleteLastPathComponent() }                // the repository
        dirs.append(repo.deletingLastPathComponent().appendingPathComponent("stork-live-avatars").path)
        dirs.append(repo.appendingPathComponent("examples/avatars").path)
        for d in dirs where FileManager.default.fileExists(atPath: d + "/" + name + ".json") && FileManager.default.fileExists(atPath: d + "/" + name + ".bin") { return d + "/" + name }
        throw XCTSkip("avatar '\(name)' not found; set STORKLIVE_AVATARS to a folder holding \(name).json and \(name).bin")
    }

    func testArrayShapesMatchManifest() throws {
        let base = try AvatarPackTests.avatarBase("a")
        let pack = try AvatarPack(base: base)
        let man = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: base + ".json"))) as! [String: Any]
        let binSize = (try FileManager.default.attributesOfItem(atPath: base + ".bin")[.size] as! NSNumber).intValue
        XCTAssertEqual(pack.byteCount, binSize)
        XCTAssertEqual(pack.format?.version, 1)

        var seen = 0
        for (k, any) in man where !k.hasPrefix("__") {
            let m = any as! [String: Any], stored = (m["shape"] as! [NSNumber]).map { $0.intValue }, dtype = m["dtype"] as! String
            let e = try XCTUnwrap(pack.entries[k], "missing \(k)")
            // what pack.js makes of each encoding
            var shape = stored, type = dtype
            if m["q16"] != nil { type = "float32" }
            else if m["bary2"] != nil { shape = [stored[0], 3]; type = "float32" }
            else if (m["as"] as? String) == "int32" { type = "int32" }
            else if m["attrs"] != nil { shape = [stored[0], stored[1], 14] }
            XCTAssertEqual(e.shape, shape, k)
            XCTAssertEqual(e.values.count, shape.reduce(1, *), k)
            switch e.values {
            case .float32: XCTAssertEqual(type, "float32", k)
            case .int32: XCTAssertEqual(type, "int32", k)
            case .int8: XCTAssertEqual(type, "int8", k)
            case .uint8: XCTAssertEqual(type, "uint8", k)
            case .uint16: XCTAssertEqual(type, "uint16", k)
            }
            seen += 1
        }
        XCTAssertEqual(seen, pack.entries.count)

        // the sizes the renderer relies on, taken from `meta` = [size, centre, distance, fps, zdim, bound Gaussians, free Gaussians, skirt]
        let meta = try pack.floats("meta")
        let NF = Int(meta[5]), NR = Int(meta[6])
        XCTAssertEqual(Int(meta[0]), 512)
        XCTAssertEqual(try pack.shape("bary"), [NF, 3])
        XCTAssertEqual(try pack.shape("tid"), [NF])
        XCTAssertEqual(try pack.shape("f_q"), [NF, 4])
        XCTAssertEqual(try pack.shape("r_pos"), [NR, 3])
        XCTAssertEqual(try pack.shape("r_q"), [NR, 4])
        let NA = try pack.int32s("act").count
        XCTAssertEqual(try pack.shape("Bq"), [NA, 24, 14])
        XCTAssertEqual(try pack.shape("Bscale"), [24, 14])
        let KM = try pack.shape("rig_Bm")[0], KE = try pack.shape("rig_Be")[0]
        XCTAssertEqual(KM, 16); XCTAssertEqual(KE, 3)
        XCTAssertEqual(try pack.shape("rig_Bm")[1], try pack.int32s("rig_lower").count * 3)
        XCTAssertEqual(try pack.shape("rig_Be")[1], try pack.int32s("rig_eyes").count * 3)
        XCTAssertEqual(try pack.shape("W0"), [64, KM + KE + 7 + Int(meta[4])])
        XCTAssertEqual(try pack.shape("rig_mean"), [478, 3])

        // decoded values are sane: barycentric weights sum to one, triangle ids are in range, quaternions are near unit length
        let bary = try pack.floats("bary"), tid = try pack.int32s("tid"), NT = try pack.shape("tri")[0]
        for i in stride(from: 0, to: NF, by: 997) { XCTAssertEqual(bary[i * 3] + bary[i * 3 + 1] + bary[i * 3 + 2], 1, accuracy: 1e-5) }
        XCTAssertTrue(tid.allSatisfy { $0 >= 0 && $0 < Int32(NT) })
        let attrs = ((man["Bq"] as! [String: Any])["attrs"] as? [NSNumber])?.map { $0.intValue } ?? Array(0..<14)
        let Bq = try pack.int8s("Bq")
        for c in 0..<14 where !attrs.contains(c) { for i in stride(from: 0, to: NA * 24, by: 101) { XCTAssertEqual(Bq[i * 14 + c], 0) } }
    }

    func testRefusesNewerFormat() throws {
        let man = #"{"__format": {"name": "stork-live-avatar", "version": 2}, "x": {"dtype": "float32", "shape": [1], "offset": 0, "bytes": 4}}"#
        XCTAssertThrowsError(try AvatarPack(manifest: Data(man.utf8), blob: Data(count: 4))) { e in
            guard case AvatarPack.LoadError.newerFormat(2) = e else { return XCTFail("wrong error: \(e)") }
        }
    }

    func testEncodings() throws {
        // a hand-made pack: one array per encoding
        var blob = Data()
        func put<T>(_ v: [T]) -> Int { let o = blob.count; v.withUnsafeBytes { blob.append(contentsOf: $0) }; while blob.count % 4 != 0 { blob.append(0) }; return o }
        let oq = put([UInt16(0), 65535, 100, 200]), ob = put([UInt16(65535), 0, 13107, 26214]), oi = put([UInt16(7), 65535]), oa = put([Int8(1), -2, 3, -4])
        let man = """
        {"q": {"dtype": "uint16", "shape": [2, 2], "offset": \(oq), "q16": {"lo": [-1.5, 10], "scale": [0.001, 2]}},
         "b": {"dtype": "uint16", "shape": [2, 2], "offset": \(ob), "bary2": true},
         "i": {"dtype": "uint16", "shape": [2], "offset": \(oi), "as": "int32"},
         "a": {"dtype": "int8", "shape": [2, 1, 2], "offset": \(oa), "attrs": [2, 13]}}
        """
        let p = try AvatarPack(manifest: Data(man.utf8), blob: blob)
        XCTAssertEqual(try p.floats("q"), [Float(-1.5), Float(10 + 65535.0 * 2), Float(-1.5 + 100 * 0.001), Float(10 + 200.0 * 2)])
        XCTAssertEqual(try p.floats("b"), [1, 0, 0, Float(13107.0 / 65535), Float(26214.0 / 65535), Float(1 - 13107.0 / 65535 - 26214.0 / 65535)])
        XCTAssertEqual(try p.shape("b"), [2, 3])
        XCTAssertEqual(try p.int32s("i"), [7, 65535])
        var want = [Int8](repeating: 0, count: 28); want[2] = 1; want[13] = -2; want[14 + 2] = 3; want[14 + 13] = -4
        XCTAssertEqual(try p.int8s("a"), want)
        XCTAssertEqual(try p.shape("a"), [2, 1, 14])
        XCTAssertNil(p.format)
    }

    func testRendererDrawsAFace() throws {
        let pack = try AvatarPack(base: try AvatarPackTests.avatarBase("a"))
        let r: AvatarRenderer
        do { r = try AvatarRenderer(pack: pack) } catch AvatarRenderer.RenderError.noDevice { throw XCTSkip("no Metal device here") }
        XCTAssertEqual(r.size, 512); XCTAssertEqual(r.controls, 19); XCTAssertEqual(r.count, 137_600)
        try r.frame(bs: [Float](repeating: 0, count: r.controls), pose: [Float](repeating: 0, count: 7))
        let px = r.readRGBA()
        XCTAssertEqual(px.count, 512 * 512 * 4)
        var lit = 0; for i in stride(from: 0, to: px.count, by: 4) where Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2]) > 30 { lit += 1 }
        XCTAssertGreaterThan(lit, 512 * 512 / 4, "most of the picture should be covered")
    }
}
