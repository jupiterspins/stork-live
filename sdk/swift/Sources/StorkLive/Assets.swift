// Avatar files: fetched once, kept on the device, checked before use.
//
//   try await StorkLiveAssets.prefetch("a", sha256: "…", progress: { print($0) })   // at install or on a settings screen
//   view.load(avatar: "a", sha256: "…")                                            // later: from the cache, no download
//   view.load(contentsOf: Bundle.main.url(forResource: "anna", withExtension: "json")!)   // or a pack shipped in the app
//   AvatarLoader.libraryBaseURL = "https://cdn.example.com/avatars/"               // or the free library on your own server
//
// The cache lives in Application Support (excluded from iCloud and iTunes backup) and is keyed by the full address of the pack, so a pinned
// version (…/stork-live-avatars@1.0.3/a) is a different entry from a moving tag (…@1/a). An entry older than `maxCacheAge` is fetched again
// when the network allows; until then, and whenever the network fails, the cached copy is used.
//
// Integrity: `sha256` is the SHA-256 of the pack's .json bytes followed by its .bin bytes, in lowercase hex:
//   cat a.json a.bin | shasum -a 256
// A download that does not match is never stored; a cached copy that does not match (or no longer matches what was stored) is deleted.
import Foundation
import CryptoKit

/// What can go wrong when an avatar is loaded or driven.
public enum StorkLiveError: Error, CustomStringConvertible, Equatable, Sendable {
    /// The avatar could not be downloaded: `status` is the HTTP status when there was one.
    case network(url: String, status: Int?, message: String)
    /// The bytes do not have the SHA-256 they were expected to have.
    case integrity(url: String, expected: String, actual: String)
    /// The file is not an avatar this client can read.
    case format(String)
    /// The graphics chip refused (no Metal device, out of memory).
    case gpu(String)
    /// The sound could not be used or played.
    case audio(String)
    /// The avatar is not on screen yet.
    case notReady
    /// The call does not fit the view's `audioMode` (for example `speak` in `.host` mode).
    case wrongAudioMode(String)

    public var description: String {
        switch self {
        case .network(let u, let s, let m): return "could not fetch \(u)" + (s.map { ": HTTP \($0)" } ?? "") + (m.isEmpty ? "" : " (\(m))")
        case .integrity(let u, let e, let a): return "\(u) is not the expected file: SHA-256 \(a), expected \(e)"
        case .format(let m): return "not a readable avatar: \(m)"
        case .gpu(let m): return "graphics: \(m)"
        case .audio(let m): return "audio: \(m)"
        case .notReady: return "the avatar is not on screen yet"
        case .wrongAudioMode(let m): return m
        }
    }

    /// Any error the SDK meets, sorted into these kinds.
    public static func wrap(_ error: Error) -> StorkLiveError {
        if let e = error as? StorkLiveError { return e }
        if let e = error as? AvatarLoader.FetchError { if case .http(let u, let c) = e { return .network(url: u, status: c == 0 ? nil : c, message: "") } }
        if let e = error as? AvatarPack.LoadError { return .format(e.description) }
        if let e = error as? AvatarRenderer.RenderError { return .gpu(e.description) }
        if let e = error as? SpeechError { if case .notReady = e { return .notReady }; return .audio(e.description) }
        if let e = error as? URLError { return .network(url: e.failingURL?.absoluteString ?? "", status: nil, message: e.localizedDescription) }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain || ns.domain == NSPOSIXErrorDomain { return .format(ns.localizedDescription) }
        return .format(String(describing: error))
    }
}

/// Fetches the bytes at an address. The cache uses `URLSessionAssetFetcher`; tests put their own in its place.
@_spi(Testing) public protocol AssetFetcher: Sendable {
    /// `progress` gets (bytes so far, expected total or -1).
    func fetch(_ url: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> Data
}

@_spi(Testing) public final class URLSessionAssetFetcher: NSObject, AssetFetcher, URLSessionDataDelegate, @unchecked Sendable {
    public static let shared = URLSessionAssetFetcher()
    private struct Job { var data = Data(); var status = 0; let progress: (@Sendable (Int64, Int64) -> Void)?; let done: CheckedContinuation<Data, Error>; var expected: Int64 = -1 }
    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = nil; c.requestCachePolicy = .reloadIgnoringLocalCacheData          // the avatar cache is ours
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    public func fetch(_ url: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> Data {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Data, Error>) in
            let task = session.dataTask(with: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60))
            lock.lock(); jobs[task.taskIdentifier] = Job(progress: progress, done: k); lock.unlock()
            task.resume()
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        jobs[dataTask.taskIdentifier]?.status = (response as? HTTPURLResponse)?.statusCode ?? 200
        jobs[dataTask.taskIdentifier]?.expected = response.expectedContentLength
        if response.expectedContentLength > 0 { jobs[dataTask.taskIdentifier]?.data.reserveCapacity(Int(response.expectedContentLength)) }
        lock.unlock()
        completionHandler(.allow)
    }
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); jobs[dataTask.taskIdentifier]?.data.append(data); let j = jobs[dataTask.taskIdentifier]; lock.unlock()
        if let j = j { j.progress?(Int64(j.data.count), j.expected) }
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let j = jobs.removeValue(forKey: task.taskIdentifier); lock.unlock()
        guard let j = j else { return }
        let u = task.originalRequest?.url?.absoluteString ?? ""
        if let e = error { j.done.resume(throwing: StorkLiveError.network(url: u, status: nil, message: e.localizedDescription)) }
        else if j.status != 200 { j.done.resume(throwing: StorkLiveError.network(url: u, status: j.status, message: "")) }
        else { j.done.resume(returning: j.data) }
    }
}

/// The on-device avatar cache, prefetching and integrity checks.
public enum StorkLiveAssets {
    /// Where cached packs are kept: Application Support/ai.stork.live/avatars by default (excluded from backup).
    public static var cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("ai.stork.live/avatars", isDirectory: true)
    }()
    /// false: every load downloads, nothing is written (the behaviour before 0.3).
    public static var cacheEnabled = true
    /// A cached pack older than this is fetched again when the network allows (the cached copy is used if it does not). nil: never.
    public static var maxCacheAge: TimeInterval? = 30 * 24 * 3600
    @_spi(Testing) public static var fetcher: AssetFetcher = URLSessionAssetFetcher.shared

    /// Downloads a pack into the cache (if it is not there and valid already). `avatar`: a library name, an address without extension.
    /// `progress` is called with 0…1 on an arbitrary thread.
    public static func prefetch(_ avatar: String, sha256: String? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        _ = try await data(avatar, sha256: sha256, progress: progress)
    }

    /// Downloads the pack at `url` (an address without extension: `…/a` for `…/a.json` + `…/a.bin`) into the cache.
    public static func prefetch(url: URL, sha256: String? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await prefetch(url.absoluteString, sha256: sha256, progress: progress)
    }

    /// The pack, from the cache, a local file or the network, checked against `sha256` when it is given. Errors are `StorkLiveError`.
    public static func load(_ avatar: String, sha256: String? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws -> AvatarPack {
        let d = try await data(avatar, sha256: sha256, progress: progress)
        do { return try AvatarPack(manifest: d.json, blob: d.bin) }
        catch {
            if d.fromCache { try? removeEntry(for: AvatarLoader.address(avatar)) }      // a cached copy that cannot be read is no use
            throw StorkLiveError.wrap(error)
        }
    }

    /// Whether the pack is in the cache (not checked).
    public static func isCached(_ avatar: String) -> Bool {
        let e = entry(for: AvatarLoader.address(avatar))
        return FileManager.default.fileExists(atPath: e.appendingPathComponent("pack.bin").path)
    }

    /// Removes every cached pack.
    public static func clearCache() throws {
        if FileManager.default.fileExists(atPath: cacheDirectory.path) { try FileManager.default.removeItem(at: cacheDirectory) }
    }

    /// The SHA-256 (lowercase hex) of a pack's .json bytes followed by its .bin bytes: the `sha256` the loaders expect.
    public static func sha256(json: Data, bin: Data) -> String {
        var h = SHA256(); h.update(data: json); h.update(data: bin)
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The address (without extension) of a pack shipped in a bundle as `name.json` + `name.bin`, for `load(avatar:)`; nil when it is not there.
    public static func bundled(_ name: String, in bundle: Bundle = .main) -> String? {
        guard let j = bundle.url(forResource: name, withExtension: "json"), bundle.url(forResource: name, withExtension: "bin") != nil else { return nil }
        return j.deletingPathExtension().path
    }

    // MARK: internals

    static func entry(for address: String) -> URL {
        let key = SHA256.hash(data: Data(address.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent(key, isDirectory: true)
    }

    static func removeEntry(for address: String) throws {
        let e = entry(for: address)
        if FileManager.default.fileExists(atPath: e.path) { try FileManager.default.removeItem(at: e) }
    }

    private struct Info: Codable { var address: String; var sha256: String; var fetched: Double }

    static func data(_ avatar: String, sha256 expected: String?, progress: (@Sendable (Double) -> Void)?) async throws -> (json: Data, bin: Data, fromCache: Bool) {
        let base = AvatarLoader.address(avatar), want = expected?.lowercased().trimmingCharacters(in: .whitespaces)
        let remote = base.hasPrefix("http://") || base.hasPrefix("https://")
        if !remote {                                                                    // a file of the app's own: checked, never deleted
            let path = base.hasPrefix("file://") ? (URL(string: base)?.path ?? base) : base
            let json: Data, bin: Data
            do { json = try Data(contentsOf: URL(fileURLWithPath: path + ".json")); bin = try Data(contentsOf: URL(fileURLWithPath: path + ".bin")) }
            catch { throw StorkLiveError.format("cannot read \(path).json / .bin: \(error.localizedDescription)") }
            if let w = want { let got = sha256(json: json, bin: bin); if got != w { throw StorkLiveError.integrity(url: path, expected: w, actual: got) } }
            progress?(1)
            return (json, bin, false)
        }
        let dir = entry(for: base), fm = FileManager.default
        var stale: (json: Data, bin: Data)? = nil
        if cacheEnabled, let info = try? JSONDecoder().decode(Info.self, from: Data(contentsOf: dir.appendingPathComponent("info.json"))),
           let json = try? Data(contentsOf: dir.appendingPathComponent("pack.json")), let bin = try? Data(contentsOf: dir.appendingPathComponent("pack.bin")) {
            let got = sha256(json: json, bin: bin)
            if got != info.sha256 || (want != nil && got != want) { try? fm.removeItem(at: dir) }   // damaged, or not the file the app expects
            else if let age = maxCacheAge, Date().timeIntervalSince1970 - info.fetched > age { stale = (json, bin) }
            else { progress?(1); return (json, bin, true) }
        }
        let json: Data, bin: Data
        do {
            guard let ju = URL(string: base + ".json"), let bu = URL(string: base + ".bin") else { throw StorkLiveError.network(url: base, status: nil, message: "not an address") }
            json = try await fetcher.fetch(ju, progress: nil)
            progress?(0.01)
            bin = try await fetcher.fetch(bu) { got, total in if total > 0 { progress?(0.01 + 0.99 * min(1, Double(got) / Double(total))) } }
        } catch {
            if let s = stale { progress?(1); return (s.json, s.bin, true) }             // offline: the old copy is still a good avatar
            throw StorkLiveError.wrap(error)
        }
        let got = sha256(json: json, bin: bin)
        if let w = want, got != w { throw StorkLiveError.integrity(url: base, expected: w, actual: got) }
        if cacheEnabled { try? store(dir, base: base, json: json, bin: bin, sha: got) }
        progress?(1)
        return (json, bin, false)
    }

    private static func store(_ dir: URL, base: String, json: Data, bin: Data, sha: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        var root = cacheDirectory; var rv = URLResourceValues(); rv.isExcludedFromBackup = true
        try? root.setResourceValues(rv)
        // written beside the entry, then moved into place, so a half-written entry is never read
        let tmp = cacheDirectory.appendingPathComponent(".tmp-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        do {
            try json.write(to: tmp.appendingPathComponent("pack.json"), options: .atomic)
            try bin.write(to: tmp.appendingPathComponent("pack.bin"), options: .atomic)
            try JSONEncoder().encode(Info(address: base, sha256: sha, fetched: Date().timeIntervalSince1970)).write(to: tmp.appendingPathComponent("info.json"), options: .atomic)
            if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
            try fm.moveItem(at: tmp, to: dir)
            var d = dir; try? d.setResourceValues(rv)
        } catch { try? fm.removeItem(at: tmp); throw error }
    }
}
