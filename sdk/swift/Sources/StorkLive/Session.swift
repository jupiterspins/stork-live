// Stork Live is free for any number of sessions, and every session is counted. A port of src/session.js.
//
// When an avatar has loaded this tells Stork that it happened: the site key, which face, this client's name and version, and the app's
// bundle identifier. While the avatar speaks it reports for how long. Nothing about the person using the app is sent: no device or
// advertising identifier, no cookie, no audio. The avatar never waits for these calls and works the same if they fail.
//
// `StorkLiveView.telemetryEnabled = false` turns all of this off: no call is made at all (the avatar file itself is still downloaded, unless
// it is cached or bundled). `telemetryEndpoint` sends the calls to a server of your own instead.
//
// A site key is free: https://www.stork.ai/dashboard/live. In a debug build none is needed. A release build without one shows a small
// "free key" band across the top of the picture (Notice.swift).
import Foundation

/// How the host app was built. A Swift package is compiled from source in the app's own configuration, so DEBUG is set here exactly
/// when the app is a debug build (Xcode and SwiftPM both pass -DDEBUG to packages in a debug configuration, and not in a release one).
enum Build {
    static let isDebug: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()
}

/// Sends one small request. The view uses `URLSessionTransport`; tests put their own in its place.
@_spi(Testing) public protocol SessionTransport: AnyObject {
    /// POSTs `body` as text/plain and hands back the reply's body, or nil for any failure. `done` may be called on any thread, once.
    func post(_ url: URL, body: Data, timeout: TimeInterval, done: @escaping (Data?) -> Void)
}

@_spi(Testing) public final class URLSessionTransport: SessionTransport {
    public static let shared = URLSessionTransport()
    private let session: URLSession

    public init() {
        let c = URLSessionConfiguration.ephemeral        // nothing kept on disk: no cookies, no cache, no credentials
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false; c.httpCookieAcceptPolicy = .never
        c.urlCache = nil; c.urlCredentialStorage = nil; c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.waitsForConnectivity = false
        // the app's name, its version and the user's languages stay at home: the request body says all the server is told
        c.httpAdditionalHeaders = ["User-Agent": "stork-live-swift/" + Session.version, "Accept-Language": "en"]
        session = URLSession(configuration: c)
    }

    public func post(_ url: URL, body: Data, timeout: TimeInterval, done: @escaping (Data?) -> Void) {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        r.httpMethod = "POST"; r.httpBody = body; r.httpShouldHandleCookies = false
        r.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        let task = session.dataTask(with: r) { data, _, error in done(error == nil ? data : nil) }
        task.resume()
        // the request's own timeout only counts silence; this bounds the whole call
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak task] in if let t = task, t.state == .running { t.cancel() } }
    }
}

/// One counted session: one avatar, loaded once.
final class Session {
    static let version = "0.2.1"
    static let api = URL(string: "https://www.stork.ai/live/v1/")!
    /// Where the band leads.
    static let keyLink = URL(string: "https://www.stork.ai/dashboard/live?ref=live-key")!
    static let timeout: TimeInterval = 8
    static var platform: String {
        #if os(macOS)
        return "macos"
        #else
        return "ios"
        #endif
    }

    /// Why the band is shown.
    enum Notice: String {
        case key, site
        var text: String { self == .site ? "This Stork Live key belongs to another site" : "Stork Live: add your free site key" }
        static let link = "stork.ai/live"
    }

    struct Options {
        var siteKey: String?
        var face: String
        var app: String? = Bundle.main.bundleIdentifier
        var debug: Bool = Build.isDebug
        var platform: String = Session.platform
        var api: URL = Session.api

        /// A key that is empty or only spaces is no key.
        var key: String? {
            guard let k = siteKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else { return nil }
            return k
        }
    }

    let options: Options
    private let transport: SessionTransport
    private let onNotice: (Session, Notice) -> Void
    private let lock = NSLock()
    private var id: String?, sent = 0

    /// `onNotice` is called on the main thread when the server says the band should be shown. It is never called in a debug build.
    init(_ options: Options, transport: SessionTransport, onNotice: @escaping (Session, Notice) -> Void) {
        self.options = options; self.transport = transport; self.onNotice = onNotice
    }

    /// The server's name for this session once it has answered; nil before that, and when it gave none.
    var sessionID: String? { lock.lock(); defer { lock.unlock() }; return id }

    /// What is reported as the face: a library letter as it is, "own" for any address or path (which may say something about the app's user).
    static func face(_ avatar: String) -> String { avatar.contains("/") || avatar.contains(":") ? "own" : avatar }

    /// A release build without a key says so at once, without waiting for the server.
    static func noticeAtOnce(_ o: Options) -> Notice? { o.key == nil && !o.debug ? .key : nil }
    var noticeAtOnce: Notice? { Session.noticeAtOnce(options) }

    /// What the server's answer says about the band. Never in a debug build.
    static func notice(inReply j: [String: Any], _ o: Options) -> Notice? {
        o.debug ? nil : (j["notice"] as? String).flatMap { Notice(rawValue: $0) }
    }

    static func sessionBody(_ o: Options) -> Data {
        var j: [String: Any] = ["face": o.face, "client": o.platform, "version": version, "platform": o.platform]
        if let k = o.key { j["siteKey"] = k }
        if let a = o.app { j["app"] = a }
        if o.debug { j["debug"] = true }
        return (try? JSONSerialization.data(withJSONObject: j, options: [.sortedKeys])) ?? Data()
    }

    static func usageBody(session: String, spokenMs: Int) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["session": session, "spokenMs": spokenMs], options: [.sortedKeys])) ?? Data()
    }

    /// Tells Stork the avatar has loaded. Returns at once; any failure is silent and changes nothing.
    func start() {
        let o = options
        transport.post(o.api.appendingPathComponent("session"), body: Session.sessionBody(o), timeout: Session.timeout) { [weak self] data in
            guard let self = self, let data = data, let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            self.lock.lock(); self.id = j["session"] as? String; self.lock.unlock()
            if let n = Session.notice(inReply: j, o) { DispatchQueue.main.async { self.onNotice(self, n) } }
        }
    }

    /// The avatar has spoken `ms` in total during this session. Sent only when the server gave a session and the total has grown.
    /// `done` is called (on any thread) when the request has ended, or at once when there was nothing to send.
    func report(_ ms: Double, done: (() -> Void)? = nil) {
        let total = ms.isFinite ? Int(ms.rounded()) : 0
        lock.lock()
        guard let id = id, total > sent else { lock.unlock(); done?(); return }
        sent = total
        lock.unlock()
        transport.post(options.api.appendingPathComponent("usage"), body: Session.usageBody(session: id, spokenMs: total), timeout: Session.timeout) { _ in done?() }
    }
}
