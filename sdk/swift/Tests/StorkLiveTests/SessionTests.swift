import XCTest
import Foundation
import Metal
import CoreGraphics
import QuartzCore
@_spi(Testing) @testable import StorkLive

/// Stands in for the network: keeps what was posted and answers with what the test gives it.
final class FakeTransport: SessionTransport {
    struct Call { let url: URL, body: [String: Any], timeout: TimeInterval }
    private let lock = NSLock()
    private var _calls: [Call] = []
    /// The answer for a call, by the last part of its address ("session", "usage"); nil is a failure.
    var answer: (String) -> Data? = { _ in nil }
    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
    func calls(_ name: String) -> [Call] { calls.filter { $0.url.lastPathComponent == name } }

    func post(_ url: URL, body: Data, timeout: TimeInterval, done: @escaping (Data?) -> Void) {
        let j = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? [:]
        lock.lock(); _calls.append(Call(url: url, body: j, timeout: timeout)); lock.unlock()
        let reply = answer(url.lastPathComponent)
        DispatchQueue.global().async { done(reply) }                    // as the network does: later, on another thread
    }
}

final class SessionTests: XCTestCase {
    static let ok = Data(#"{"session":"s_123","site":"ok","notice":null}"#.utf8)
    static func reply(session: String?, site: String, notice: String?) -> Data {
        try! JSONSerialization.data(withJSONObject: ["session": session ?? NSNull(), "site": site, "notice": notice ?? NSNull()] as [String: Any])
    }
    func json(_ d: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:] }
    /// Lets the main queue run until `done` is true or `seconds` have passed.
    func spin(_ seconds: Double = 2, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: what is sent

    func testSessionBody() {
        // a release build with a key
        var o = Session.Options(siteKey: "pk_stork_abc", face: "a", app: "ai.stork.livetest", debug: false, platform: "ios")
        var j = json(Session.sessionBody(o))
        XCTAssertEqual(j["siteKey"] as? String, "pk_stork_abc"); XCTAssertEqual(j["face"] as? String, "a"); XCTAssertEqual(j["client"] as? String, "ios")
        XCTAssertEqual(j["version"] as? String, "0.2.1"); XCTAssertEqual(j["platform"] as? String, "ios"); XCTAssertEqual(j["app"] as? String, "ai.stork.livetest")
        XCTAssertNil(j["debug"], "debug is sent only by a debug build")
        XCTAssertEqual(Set(j.keys), ["siteKey", "face", "client", "version", "platform", "app"], "nothing else is sent")
        // a debug build without one, in a program without a bundle identifier
        o = Session.Options(siteKey: nil, face: "own", app: nil, debug: true, platform: "macos")
        j = json(Session.sessionBody(o))
        XCTAssertEqual(j["debug"] as? Bool, true); XCTAssertEqual(j["platform"] as? String, "macos"); XCTAssertEqual(j["face"] as? String, "own")
        XCTAssertEqual(Set(j.keys), ["face", "client", "version", "platform", "debug"])
        // an empty key is no key
        o.siteKey = "  "; XCTAssertNil(json(Session.sessionBody(o))["siteKey"])
        o.siteKey = " pk_x\n"; XCTAssertEqual(json(Session.sessionBody(o))["siteKey"] as? String, "pk_x")

        j = json(Session.usageBody(session: "s_1", spokenMs: 4321))
        XCTAssertEqual(j["session"] as? String, "s_1"); XCTAssertEqual(j["spokenMs"] as? Int, 4321); XCTAssertEqual(j.count, 2)
    }

    func testFaceIsALibraryLetterOrOwn() {
        XCTAssertEqual(Session.face("a"), "a"); XCTAssertEqual(Session.face("h"), "h")
        XCTAssertEqual(Session.face("https://cdn.example.com/faces/anna"), "own")
        XCTAssertEqual(Session.face("/Users/someone/faces/anna"), "own"); XCTAssertEqual(Session.face("file:///x/anna"), "own"); XCTAssertEqual(Session.face("faces/anna"), "own")
    }

    func testPlatformAndDefaults() {
        #if os(macOS)
        XCTAssertEqual(Session.platform, "macos")
        #else
        XCTAssertEqual(Session.platform, "ios")
        #endif
        let o = Session.Options(siteKey: nil, face: "a")
        XCTAssertEqual(o.api.absoluteString, "https://www.stork.ai/live/v1/"); XCTAssertEqual(o.app, Bundle.main.bundleIdentifier); XCTAssertEqual(o.debug, Build.isDebug)
        XCTAssertEqual(Session.keyLink.absoluteString, "https://www.stork.ai/dashboard/live?ref=live-key")
        XCTAssertEqual(Session.timeout, 8)
    }

    /// The package is compiled in the configuration of whatever uses it, and so is this test: both see the same DEBUG.
    func testDebugFollowsTheBuildConfiguration() {
        #if DEBUG
        XCTAssertTrue(Build.isDebug, "swift test (debug): the library was compiled with DEBUG")
        #else
        XCTAssertFalse(Build.isDebug, "swift test -c release: the library was compiled without DEBUG")
        #endif
    }

    // MARK: the band

    func testBandDecision() {
        func o(_ key: String?, debug: Bool) -> Session.Options { Session.Options(siteKey: key, face: "a", app: "x", debug: debug) }
        // at once, without the server
        XCTAssertEqual(Session.noticeAtOnce(o(nil, debug: false)), .key, "a release build without a key")
        XCTAssertEqual(Session.noticeAtOnce(o("", debug: false)), .key)
        XCTAssertNil(Session.noticeAtOnce(o("pk_stork_abc", debug: false)), "with a key the server decides")
        XCTAssertNil(Session.noticeAtOnce(o(nil, debug: true)), "never in a debug build"); XCTAssertNil(Session.noticeAtOnce(o("pk", debug: true)))
        // from the server's answer
        let rel = o("pk", debug: false), dbg = o("pk", debug: true)
        XCTAssertEqual(Session.notice(inReply: ["notice": "key"], rel), .key); XCTAssertEqual(Session.notice(inReply: ["notice": "site"], rel), .site)
        XCTAssertNil(Session.notice(inReply: ["notice": NSNull()], rel)); XCTAssertNil(Session.notice(inReply: [:], rel))
        XCTAssertNil(Session.notice(inReply: ["notice": "something-new"], rel)); XCTAssertNil(Session.notice(inReply: ["notice": 1], rel))
        XCTAssertNil(Session.notice(inReply: ["notice": "key"], dbg), "never in a debug build"); XCTAssertNil(Session.notice(inReply: ["notice": "site"], dbg))
        XCTAssertEqual(Session.Notice.key.text, "Stork Live: add your free site key"); XCTAssertEqual(Session.Notice.site.text, "This Stork Live key belongs to another site")
        XCTAssertEqual(NoticeBand.height, 40)
    }

    // MARK: the calls

    func testStartPostsOnceAndKeepsTheSession() {
        let t = FakeTransport(); t.answer = { $0 == "session" ? SessionTests.reply(session: "s_9", site: "other-site", notice: "site") : Data("{}".utf8) }
        var noticed: [Session.Notice] = [], onMain = false
        let s = Session(Session.Options(siteKey: "pk", face: "b", app: "ai.stork.livetest", debug: false, platform: "ios"), transport: t) { _, n in noticed.append(n); onMain = Thread.isMainThread }
        XCTAssertNil(s.noticeAtOnce)
        s.start()
        spin { !noticed.isEmpty }
        XCTAssertEqual(noticed, [.site]); XCTAssertTrue(onMain); XCTAssertEqual(s.sessionID, "s_9")
        XCTAssertEqual(t.calls.count, 1)
        XCTAssertEqual(t.calls[0].url.absoluteString, "https://www.stork.ai/live/v1/session"); XCTAssertEqual(t.calls[0].timeout, 8)
        XCTAssertEqual(t.calls[0].body["face"] as? String, "b"); XCTAssertEqual(t.calls[0].body["siteKey"] as? String, "pk")
    }

    func testAFailedCallIsSilentAndChangesNothing() {
        for bad in [nil, Data(), Data("<html>502</html>".utf8), Data("[1,2]".utf8), Data(#"{"session":17,"notice":{}}"#.utf8), Data(#"{"session":null,"site":"unregistered","notice":null}"#.utf8)] as [Data?] {
            let t = FakeTransport(); t.answer = { _ in bad }
            var noticed = 0
            let s = Session(Session.Options(siteKey: "pk", face: "a", app: "x", debug: false), transport: t) { _, _ in noticed += 1 }
            s.start()
            spin(0.1) { false }
            XCTAssertNil(s.sessionID); XCTAssertEqual(noticed, 0)
            var done = false
            s.report(5000) { done = true }
            XCTAssertTrue(done, "nothing to send: done at once")
            XCTAssertEqual(t.calls("usage").count, 0, "no session, no usage call")
        }
    }

    func testUsageTotalOnlyGrows() {
        let t = FakeTransport(); t.answer = { $0 == "session" ? SessionTests.ok : Data("{}".utf8) }
        let s = Session(Session.Options(siteKey: "pk", face: "a", app: "x", debug: false), transport: t) { _, _ in }
        s.report(1000); XCTAssertEqual(t.calls("usage").count, 0, "before the server has answered there is no session to report to")
        s.start(); spin { s.sessionID != nil }
        s.report(0); XCTAssertEqual(t.calls("usage").count, 0, "nothing spoken, nothing sent")
        s.report(1000.4); s.report(1000); s.report(999); s.report(1000.4)                      // only the first of these is news
        s.report(Double.nan); s.report(-5)
        s.report(2500.6)
        s.report(2000)
        let sent = t.calls("usage")
        XCTAssertEqual(sent.map { $0.body["spokenMs"] as? Int }, [1000, 2501])
        XCTAssertEqual(sent.map { $0.body["session"] as? String }, ["s_123", "s_123"])
        XCTAssertEqual(sent.first?.url.absoluteString, "https://www.stork.ai/live/v1/usage")
    }

    // MARK: with a real avatar

    static func packs() throws -> (marked: AvatarPack, bare: AvatarPack) {
        let base = try AvatarPackTests.avatarBase("a")
        let manifest = try Data(contentsOf: URL(fileURLWithPath: base + ".json")), blob = try Data(contentsOf: URL(fileURLWithPath: base + ".bin"))
        var j = try JSONSerialization.jsonObject(with: manifest) as! [String: Any]
        for k in ["wm_pill_png", "wm_bird_png", "wm_meta"] { j[k] = nil }                      // a licensed avatar file: the same face without the mark
        return (try AvatarPack(manifest: manifest, blob: blob), try AvatarPack(manifest: try JSONSerialization.data(withJSONObject: j), blob: blob))
    }

    func testBandIsDrawnWithAndWithoutTheMark() throws {
        let p = try SessionTests.packs()
        for (pack, marked) in [(p.marked, true), (p.bare, false)] {
            let r: AvatarRenderer
            do { r = try AvatarRenderer(pack: pack) } catch AvatarRenderer.RenderError.noDevice { throw XCTSkip("no Metal device here") }
            XCTAssertEqual(r.hasMark, marked)
            let zeros = [Float](repeating: 0, count: r.controls), pose = [Float](repeating: 0, count: 7)
            func px(_ x: Int, _ y: Int, _ b: [UInt8]) -> (Int, Int, Int) { let i = (y * 512 + x) * 4; return (Int(b[i]), Int(b[i + 1]), Int(b[i + 2])) }
            r.markTimeOverride = 10
            try r.frame(bs: zeros, pose: pose)
            let plain = r.readRGBA()
            XCTAssertEqual(r.noticeHeight, 0)

            r.setNotice(Session.Notice.key.text)
            XCTAssertEqual(r.noticeHeight, 40)
            for _ in 0..<4 { try r.frame(bs: zeros, pose: pose) }                               // every slot of the ring
            let band = r.readRGBA()
            // the band's ground: 88 % of rgb(12,12,20) over the picture
            for (x, y) in [(3, 3), (5, 36), (300, 2), (508, 38)] {
                let a = px(x, y, plain), b = px(x, y, band)
                XCTAssertEqual(Double(b.0), Double(a.0) * 0.12 + 12 * 0.88, accuracy: 2, "\(marked) \(x),\(y)"); XCTAssertEqual(Double(b.2), Double(a.2) * 0.12 + 20 * 0.88, accuracy: 2)
            }
            // nothing below it has changed
            for y in stride(from: 40, to: 512, by: 7) { for x in stride(from: 0, to: 512, by: 5) { let a = px(x, y, plain), b = px(x, y, band); XCTAssertEqual(a.0, b.0); XCTAssertEqual(a.1, b.1); XCTAssertEqual(a.2, b.2) } }
            // cream text on the left from 14 px in, orange on the right up to 14 px from the edge
            var cream = (min: 999, max: -1), orange = (min: 999, max: -1)
            for y in 0..<40 { for x in 0..<512 { let c = px(x, y, band)
                if c.0 > 225 && c.1 > 220 && c.2 > 215 { cream = (min(cream.min, x), max(cream.max, x)) }
                if c.0 > 215 && c.1 > 60 && c.1 < 120 && c.2 < 80 { orange = (min(orange.min, x), max(orange.max, x)) } } }
            XCTAssertTrue((14...17).contains(cream.min), "the text starts 14 px from the left: \(cream)"); XCTAssertLessThan(cream.max, 512 - 150 + 14 + 1)
            XCTAssertTrue((494...498).contains(orange.max), "the link ends 14 px from the right: \(orange)"); XCTAssertGreaterThan(orange.min, cream.max)

            // the longer line still fits its room
            r.setNotice(Session.Notice.site.text)
            for _ in 0..<4 { try r.frame(bs: zeros, pose: pose) }
            let other = r.readRGBA(); var right = -1
            for y in 0..<40 { for x in 0..<512 { let c = px(x, y, other); if c.0 > 225 && c.1 > 220 && c.2 > 215 { right = max(right, x) } } }
            XCTAssertGreaterThan(right, 300); XCTAssertLessThanOrEqual(right, 512 - 150 + 14)

            r.setNotice(nil)
            XCTAssertEqual(r.noticeHeight, 0)
            for _ in 0..<4 { try r.frame(bs: zeros, pose: pose) }
            XCTAssertEqual(r.readRGBA(), plain, "without the band the picture is what it was")
        }
    }

    #if canImport(MetalKit)
    func testViewCountsEachLoadAndShowsTheBand() throws {
        let p = try SessionTests.packs()
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device here") }

        // a release build without a key: the band at once, before any answer; then the server's word
        var t = FakeTransport(); t.answer = { _ in nil }
        var v = StorkLiveView(); v.debugBuild = false; v.sessionTransport = t
        try v.load(pack: p.bare)
        XCTAssertEqual(v.noticeShown, "key"); XCTAssertEqual(v.renderer?.noticeHeight, 40)
        XCTAssertEqual(t.calls.count, 1, "one call per load")
        XCTAssertEqual(t.calls[0].body["face"] as? String, "own"); XCTAssertNil(t.calls[0].body["siteKey"]); XCTAssertNil(t.calls[0].body["debug"])
        XCTAssertEqual(t.calls[0].body["client"] as? String, Session.platform); XCTAssertEqual(t.calls[0].body["version"] as? String, "0.2.1")
        spin(0.2) { false }
        XCTAssertEqual(v.noticeShown, "key", "a failed call changes nothing")

        // a release build with a key the server knows: no band; a second load is a second session
        t = FakeTransport(); t.answer = { _ in SessionTests.ok }
        v = StorkLiveView(siteKey: "pk_stork_abc"); v.debugBuild = false; v.sessionTransport = t
        try v.load(pack: p.marked)
        XCTAssertNil(v.noticeShown); XCTAssertEqual(v.renderer?.noticeHeight, 0)
        XCTAssertEqual(t.calls[0].body["siteKey"] as? String, "pk_stork_abc")
        spin(0.2) { false }
        XCTAssertNil(v.noticeShown)
        try v.load(pack: p.marked)
        XCTAssertEqual(t.calls("session").count, 2); XCTAssertEqual(t.calls("usage").count, 0, "she has not spoken")

        // a key that belongs to another site: the server says so
        t = FakeTransport(); t.answer = { _ in SessionTests.reply(session: nil, site: "other-site", notice: "site") }
        v = StorkLiveView(siteKey: "pk_stork_abc"); v.debugBuild = false; v.sessionTransport = t
        try v.load(pack: p.marked)
        XCTAssertNil(v.noticeShown)
        spin { v.noticeShown != nil }
        XCTAssertEqual(v.noticeShown, "site"); XCTAssertEqual(v.renderer?.noticeHeight, 40)

        // a debug build: debug is sent, and no band whatever the server says
        t = FakeTransport(); t.answer = { _ in SessionTests.reply(session: nil, site: "unregistered", notice: "key") }
        v = StorkLiveView(); v.debugBuild = true; v.sessionTransport = t
        try v.load(pack: p.marked)
        XCTAssertEqual(t.calls[0].body["debug"] as? Bool, true)
        spin(0.3) { false }
        XCTAssertNil(v.noticeShown); XCTAssertEqual(v.renderer?.noticeHeight, 0)

        // by default the view follows the build
        XCTAssertEqual(StorkLiveView().debugBuild, Build.isDebug)
    }
    #endif

    /// Spoken time is counted in video frames while a reply is being heard, and never goes down. Muted; runs in real time and needs an audio output.
    func testSpokenFramesOnlyGrow() throws {
        let sp = SpeechSession(motion: try LocalMotion.bundled(), delay: nil, volume: 0)
        do { try sp.append([0], sampleRate: 16000) } catch { throw XCTSkip("no audio output here: \(error)") }
        sp.interrupt()
        let before = sp.spokenFrames
        try sp.append(AvatarPackTests.tone(seconds: 1.0, rate: 24000), sampleRate: 24000)
        var seen: [Int] = [before]
        AvatarPackTests.tick(sp, seconds: 1.7) { seen.append(sp.spokenFrames); return false }
        XCTAssertEqual(seen, seen.sorted())
        let first = sp.spokenFrames - before
        XCTAssertTrue((22...40).contains(first), "about 25 frames for a second of sound, and a little after it: \(first)")
        sp.interrupt()
        AvatarPackTests.tick(sp, seconds: 0.3)
        XCTAssertEqual(sp.spokenFrames - before, first, "silence is not speech")
        try sp.append(AvatarPackTests.tone(seconds: 0.4, rate: 24000), sampleRate: 24000)       // the next reply adds to the same total
        AvatarPackTests.tick(sp, seconds: 0.9)
        XCTAssertGreaterThan(sp.spokenFrames - before, first)
    }
}
