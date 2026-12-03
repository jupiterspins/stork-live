// Loads a Stork Live data pack (a .json index + a .bin blob) and unpacks the compact number formats.
// A line-for-line counterpart of src/pack.js: the arrays that come out are the arrays the web client sees.
import Foundation

public struct AvatarPack: Sendable {
    /// The newest avatar file format this client reads. Version 1 is frozen.
    public static let formatVersion = 1

    public enum Values: Sendable {
        case float32([Float])
        case int32([Int32])
        case int8([Int8])
        case uint8([UInt8])
        case uint16([UInt16])

        public var count: Int {
            switch self {
            case .float32(let a): return a.count
            case .int32(let a): return a.count
            case .int8(let a): return a.count
            case .uint8(let a): return a.count
            case .uint16(let a): return a.count
            }
        }
    }

    public struct Entry: Sendable {
        public let values: Values
        /// The shape after unpacking (what pack.js reports in `__shape`).
        public let shape: [Int]
    }

    public struct Format: Sendable {
        public let name: String?
        public let version: Int
        public let aiGenerated: Bool?
        public let mark: Bool?
    }

    public enum LoadError: Error, CustomStringConvertible {
        case badManifest(String)
        case newerFormat(Int)
        case outOfBounds(String)
        case missing(String)
        case wrongType(String)

        public var description: String {
            switch self {
            case .badManifest(let m): return "avatar manifest is not readable: \(m)"
            case .newerFormat(let v): return "this avatar file is format version \(v); this client reads up to \(AvatarPack.formatVersion). Update stork-live."
            case .outOfBounds(let k): return "avatar array '\(k)' runs past the end of the .bin file"
            case .missing(let k): return "avatar file has no array '\(k)'"
            case .wrongType(let k): return "avatar array '\(k)' is not of the expected number type"
            }
        }
    }

    public let entries: [String: Entry]
    /// Size of the .bin blob in bytes (`__bytes` in pack.js).
    public let byteCount: Int
    public let format: Format?

    /// `base` is the address of the pack without extension, e.g. `/path/to/a` for `a.json` + `a.bin`.
    public init(base: String) throws {
        let path = (base as NSString).expandingTildeInPath
        let json = try Data(contentsOf: URL(fileURLWithPath: path + ".json"))
        let bin = try Data(contentsOf: URL(fileURLWithPath: path + ".bin"), options: .mappedIfSafe)
        try self.init(manifest: json, blob: bin)
    }

    public init(manifest: Data, blob: Data) throws {
        guard let man = try JSONSerialization.jsonObject(with: manifest) as? [String: Any] else { throw LoadError.badManifest("top level is not an object") }
        var fmt: Format? = nil
        if let f = man["__format"] as? [String: Any] {
            let version = (f["version"] as? NSNumber)?.doubleValue ?? 0
            if version > Double(AvatarPack.formatVersion) { throw LoadError.newerFormat(Int(version)) }
            fmt = Format(name: f["name"] as? String, version: Int(version), aiGenerated: f["ai_generated"] as? Bool, mark: f["mark"] as? Bool)
        }
        var out: [String: Entry] = [:]
        for (k, any) in man {
            if k.hasPrefix("__") { continue }
            guard let m = any as? [String: Any], let dtype = m["dtype"] as? String, let shapeN = m["shape"] as? [NSNumber], let offN = m["offset"] as? NSNumber
            else { throw LoadError.badManifest("entry '\(k)' lacks dtype, shape or offset") }
            var shape = shapeN.map { $0.intValue }
            let n = shape.reduce(1, *), offset = offN.intValue
            var a: Values
            switch dtype {
            case "float32": a = .float32(try AvatarPack.read(blob, offset, n, k))
            case "int32": a = .int32(try AvatarPack.read(blob, offset, n, k))
            case "int8": a = .int8(try AvatarPack.read(blob, offset, n, k))
            case "uint8": a = .uint8(try AvatarPack.read(blob, offset, n, k))
            case "uint16": a = .uint16(try AvatarPack.read(blob, offset, n, k))
            default: throw LoadError.badManifest("entry '\(k)' has unknown dtype '\(dtype)'")
            }
            if let q = m["q16"] as? [String: Any] {
                // 16-bit numbers with a per-column range -> floats. JavaScript does the sum in doubles and then stores a float; so do we.
                guard let lo = (q["lo"] as? [NSNumber])?.map({ $0.doubleValue }), let sc = (q["scale"] as? [NSNumber])?.map({ $0.doubleValue }), shape.count > 0, shape[0] > 0
                else { throw LoadError.badManifest("entry '\(k)' has a broken q16 block") }
                let cols = n / shape[0]
                guard lo.count >= cols, sc.count >= cols else { throw LoadError.badManifest("entry '\(k)': q16 range is shorter than its columns") }
                let src = AvatarPack.doubles(a)
                var f = [Float](repeating: 0, count: n)
                for i in 0..<n { let c = i % cols; f[i] = Float(lo[c] + src[i] * sc[c]) }
                a = .float32(f)
            } else if AvatarPack.truthy(m["bary2"]) {
                // two barycentric weights stored, the third is what is left
                let r = shape[0], src = AvatarPack.doubles(a)
                var f = [Float](repeating: 0, count: r * 3)
                for i in 0..<r { let u = src[i * 2] / 65535, v = src[i * 2 + 1] / 65535; f[i * 3] = Float(u); f[i * 3 + 1] = Float(v); f[i * 3 + 2] = Float(1 - u - v) }
                a = .float32(f); shape = [r, 3]
            } else if (m["as"] as? String) == "int32" {
                a = .int32(AvatarPack.doubles(a).map { Int32(truncatingIfNeeded: Int64($0)) })
            } else if let attrs = (m["attrs"] as? [NSNumber])?.map({ $0.intValue }) {
                // offsets stored for some attributes only -> the full 14 the renderer indexes, zeros elsewhere
                guard shape.count == 3, case .int8(let src) = a, attrs.count >= shape[2], attrs.allSatisfy({ $0 >= 0 && $0 < 14 }) else { throw LoadError.badManifest("entry '\(k)' has a broken attrs block") }
                let rows = shape[0] * shape[1], C = shape[2]
                var f = [Int8](repeating: 0, count: rows * 14)
                f.withUnsafeMutableBufferPointer { dst in
                    src.withUnsafeBufferPointer { s in
                        for i in 0..<rows { for c in 0..<C { dst[i * 14 + attrs[c]] = s[i * C + c] } }
                    }
                }
                a = .int8(f); shape = [shape[0], shape[1], 14]
            }
            out[k] = Entry(values: a, shape: shape)
        }
        self.entries = out
        self.byteCount = blob.count
        self.format = fmt
    }

    // MARK: typed access

    public func has(_ key: String) -> Bool { entries[key] != nil }
    public func shape(_ key: String) throws -> [Int] { guard let e = entries[key] else { throw LoadError.missing(key) }; return e.shape }
    public func floats(_ key: String) throws -> [Float] {
        guard let e = entries[key] else { throw LoadError.missing(key) }
        guard case .float32(let a) = e.values else { throw LoadError.wrongType(key) }
        return a
    }
    public func int32s(_ key: String) throws -> [Int32] {
        guard let e = entries[key] else { throw LoadError.missing(key) }
        guard case .int32(let a) = e.values else { throw LoadError.wrongType(key) }
        return a
    }
    public func int8s(_ key: String) throws -> [Int8] {
        guard let e = entries[key] else { throw LoadError.missing(key) }
        guard case .int8(let a) = e.values else { throw LoadError.wrongType(key) }
        return a
    }
    public func bytes(_ key: String) throws -> [UInt8] {
        guard let e = entries[key] else { throw LoadError.missing(key) }
        guard case .uint8(let a) = e.values else { throw LoadError.wrongType(key) }
        return a
    }

    // MARK: helpers

    private static func truthy(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.doubleValue != 0 }
        return v != nil && !(v is NSNull)
    }

    private static func read<T>(_ blob: Data, _ offset: Int, _ count: Int, _ key: String) throws -> [T] {
        let size = count * MemoryLayout<T>.stride
        guard offset >= 0, count >= 0, offset + size <= blob.count else { throw LoadError.outOfBounds(key) }
        if count == 0 { return [] }
        return [T](unsafeUninitializedCapacity: count) { dst, n in
            blob.withUnsafeBytes { src in
                UnsafeMutableRawPointer(dst.baseAddress!).copyMemory(from: src.baseAddress! + offset, byteCount: size)   // the files are little-endian, as is every Apple device
            }
            n = count
        }
    }

    private static func doubles(_ v: Values) -> [Double] {
        switch v {
        case .float32(let a): return a.map { Double($0) }
        case .int32(let a): return a.map { Double($0) }
        case .int8(let a): return a.map { Double($0) }
        case .uint8(let a): return a.map { Double($0) }
        case .uint16(let a): return a.map { Double($0) }
        }
    }
}
