import XCTest
import Foundation
@_spi(Testing) @testable import StorkLive

final class FakeFetcher: AssetFetcher, @unchecked Sendable {
    private let lock = NSLock()
    var files: [String: Data] = [:]                          // by last path component
    private var _fetched: [String] = []
    var fetched: [String] { lock.lock(); defer { lock.unlock() }; return _fetched }
    func fetch(_ url: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> Data {
        let d: Data? = lock.withLock { _fetched.append(url.lastPathComponent); return files[url.lastPathComponent] }
        guard let d = d else { throw StorkLiveError.network(url: url.absoluteString, status: 404, message: "") }
        progress?(Int64(d.count), Int64(d.count))
        return d
    }
}

final class AssetCacheTests: XCTestCase {
    var saved: (URL, AssetFetcher, TimeInterval?, Bool)!
    var dir: URL!
    let address = "https://cdn.example.com/faces/a"

    override func setUp() {
        saved = (StorkLiveAssets.cacheDirectory, StorkLiveAssets.fetcher, StorkLiveAssets.maxCacheAge, StorkLiveAssets.cacheEnabled)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("storklive-cache-\(UUID().uuidString)")
        StorkLiveAssets.cacheDirectory = dir; StorkLiveAssets.cacheEnabled = true; StorkLiveAssets.maxCacheAge = nil
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        (StorkLiveAssets.cacheDirectory, StorkLiveAssets.fetcher, StorkLiveAssets.maxCacheAge, StorkLiveAssets.cacheEnabled) = saved
    }

    func fixture() throws -> (FakeFetcher, json: Data, bin: Data, sha: String) {
        let base = try AvatarPackTests.avatarBase("a")
        let json = try Data(contentsOf: URL(fileURLWithPath: base + ".json")), bin = try Data(contentsOf: URL(fileURLWithPath: base + ".bin"))
        let f = FakeFetcher(); f.files = ["a.json": json, "a.bin": bin]; StorkLiveAssets.fetcher = f
        return (f, json, bin, StorkLiveAssets.sha256(json: json, bin: bin))
    }

    func testPrefetchThenLoadFromTheCache() async throws {
        let (f, _, _, sha) = try fixture()
        let seen = Box()
        try await StorkLiveAssets.prefetch(address, sha256: sha.uppercased()) { seen.add($0) }
        XCTAssertEqual(f.fetched, ["a.json", "a.bin"]); XCTAssertEqual(seen.values.last, 1)
        XCTAssertTrue(StorkLiveAssets.isCached(address))
        let entry = StorkLiveAssets.entry(for: address)
        XCTAssertEqual(try entry.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let pack = try await StorkLiveAssets.load(address, sha256: sha)
        XCTAssertTrue(pack.has("rig_mean"))
        XCTAssertEqual(f.fetched.count, 2, "the second load is from the cache")
    }

    func testDownloadWithTheWrongHashIsRefusedAndNotStored() async throws {
        let (f, _, _, _) = try fixture()
        let wrong = String(repeating: "0", count: 64)
        do { try await StorkLiveAssets.prefetch(address, sha256: wrong); XCTFail("must throw") }
        catch let e as StorkLiveError { guard case .integrity(_, let exp, _) = e else { return XCTFail("\(e)") }; XCTAssertEqual(exp, wrong) }
        XCTAssertFalse(StorkLiveAssets.isCached(address)); XCTAssertEqual(f.fetched.count, 2)
    }

    func testDamagedOrUnexpectedCacheEntryIsDeleted() async throws {
        let (f, _, bin, sha) = try fixture()
        try await StorkLiveAssets.prefetch(address)
        let entry = StorkLiveAssets.entry(for: address)
        // damage the cached .bin: it no longer matches what was stored, so it is deleted and fetched again
        var bad = bin; bad[bad.count / 2] ^= 0xFF; try bad.write(to: entry.appendingPathComponent("pack.bin"))
        _ = try await StorkLiveAssets.load(address, sha256: sha)
        XCTAssertEqual(f.fetched.count, 4, "fetched again")
        XCTAssertEqual(try Data(contentsOf: entry.appendingPathComponent("pack.bin")), bin, "and the good copy stored")
        // a valid entry that is not the file the app now expects: deleted; the server still serves the old one, so it is refused
        let other = String(repeating: "a", count: 64)
        do { _ = try await StorkLiveAssets.load(address, sha256: other); XCTFail("must throw") }
        catch let e as StorkLiveError { guard case .integrity = e else { return XCTFail("\(e)") } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: entry.path), "hash mismatch deletes the cached copy")
    }

    func testOfflineUsesAStaleCopyAndErrorsAreTyped() async throws {
        let (f, json, bin, _) = try fixture()
        try await StorkLiveAssets.prefetch(address)
        StorkLiveAssets.maxCacheAge = -1                                        // everything is stale
        f.files = [:]                                                           // and the network is gone
        _ = try await StorkLiveAssets.load(address)
        XCTAssertTrue(StorkLiveAssets.isCached(address))
        do { _ = try await StorkLiveAssets.load("https://cdn.example.com/faces/zz"); XCTFail("must throw") }
        catch let e as StorkLiveError { guard case .network(_, let status, _) = e else { return XCTFail("\(e)") }; XCTAssertEqual(status, 404) }
        // a local pack is read in place, checked, and never deleted
        let local = dir.appendingPathComponent("local"); try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try json.write(to: local.appendingPathComponent("anna.json")); try bin.write(to: local.appendingPathComponent("anna.bin"))
        _ = try await StorkLiveAssets.load(local.appendingPathComponent("anna").path, sha256: StorkLiveAssets.sha256(json: json, bin: bin))
        do { _ = try await StorkLiveAssets.load(local.appendingPathComponent("anna").path, sha256: String(repeating: "1", count: 64)); XCTFail("must throw") }
        catch let e as StorkLiveError { guard case .integrity = e else { return XCTFail("\(e)") } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.appendingPathComponent("anna.bin").path))
        do { _ = try await StorkLiveAssets.load(local.appendingPathComponent("nobody").path); XCTFail("must throw") }
        catch let e as StorkLiveError { guard case .format = e else { return XCTFail("\(e)") } }
    }

    func testLibraryBaseURLCanBeSelfHosted() {
        let saved = AvatarLoader.libraryBaseURL; defer { AvatarLoader.libraryBaseURL = saved }
        XCTAssertEqual(AvatarLoader.address("a"), "https://cdn.jsdelivr.net/npm/stork-live-avatars@1/a")
        AvatarLoader.libraryBaseURL = "https://faces.example.com/v3/"
        XCTAssertEqual(AvatarLoader.address("b"), "https://faces.example.com/v3/b")
        XCTAssertEqual(AvatarLoader.address("https://x.example.com/c"), "https://x.example.com/c")
    }
}

final class Box: @unchecked Sendable {
    private let lock = NSLock(); private var v: [Double] = []
    func add(_ x: Double) { lock.lock(); v.append(x); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return v }
}
