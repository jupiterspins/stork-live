// The demo's second mode (launch argument -agent): a real voice agent speaks through the avatar.
// Google's Gemini Live API over a plain URLSessionWebSocketTask; the agent's audio (24 kHz, 16-bit, mono, in bursts) goes to
// StorkLiveView.appendAudio as it arrives. No microphone: the two user turns are text.
//   reply 1  is played to its end and recorded as agent.mp4
//   reply 2  comes after a pause, and is interrupted with stop() about 1.5 s after it starts
// The single-use token comes from Stork's backend; each call counts against a small daily allowance, and the token is never logged.
import Foundation
import QuartzCore
import StorkLive

@MainActor
final class GeminiLive {
    struct Failure: Error, CustomStringConvertible { let description: String }

    var onAudio: (([Float]) -> Void)?
    private(set) var setupComplete = false, turnsCompleted = 0, interruptions = 0
    private(set) var closed: String? = nil
    private(set) var model = "", sessionSeconds = 0, tokenStatus = 0
    private var socket: URLSessionWebSocketTask?

    func connect(face: String) async throws {
        // ---- a single-use token
        var req = URLRequest(url: URL(string: "https://expert-egret-407.convex.cloud/api/action")!)
        req.httpMethod = "POST"; req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["path": "liveTalk:start", "args": ["face": face], "format": "json"])
        let (data, response) = try await URLSession.shared.data(for: req)
        tokenStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard tokenStatus == 200, reply?["status"] as? String == "success", let value = reply?["value"] as? [String: Any], let token = value["token"] as? String, let m = value["model"] as? String else {
            // say what came back, but never a token
            let said = (reply?["errorMessage"] as? String) ?? (reply?["status"] as? String) ?? String(decoding: data.prefix(200), as: UTF8.self)
            throw Failure(description: "token call: HTTP \(tokenStatus), \(said.replacingOccurrences(of: #"auth_tokens/\S+"#, with: "auth_tokens/…", options: .regularExpression))")
        }
        model = m; sessionSeconds = (value["seconds"] as? NSNumber)?.intValue ?? 0
        // ---- the socket
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        guard let escaped = token.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained?access_token=" + escaped)
        else { throw Failure(description: "could not form the socket address") }
        let s = URLSession.shared.webSocketTask(with: url); socket = s
        s.maximumMessageSize = 16 * 1024 * 1024
        s.resume()
        Task { await self.receive(s) }
        try await send(["setup": ["model": "models/" + m]])
        let deadline = CACurrentMediaTime() + 15
        while !setupComplete {
            if let c = closed { throw Failure(description: "socket closed before setup completed: \(c)") }
            if CACurrentMediaTime() > deadline { throw Failure(description: "no setupComplete within 15 s") }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func say(_ text: String) async throws {
        try await send(["clientContent": ["turns": [["role": "user", "parts": [["text": text]]]], "turnComplete": true]])
    }

    func close() { socket?.cancel(with: .normalClosure, reason: nil); if closed == nil { closed = "closed by the app (1000)" } }

    private func send(_ object: [String: Any]) async throws {
        guard let s = socket else { throw Failure(description: "no socket") }
        try await s.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)))
    }

    private func receive(_ s: URLSessionWebSocketTask) async {
        while true {
            do {
                let message = try await s.receive()
                let data: Data
                switch message { case .data(let d): data = d; case .string(let t): data = Data(t.utf8); @unknown default: continue }   // JSON text may arrive in binary frames
                guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                if m["setupComplete"] != nil || m["setup_complete"] != nil { setupComplete = true }
                guard let sc = (m["serverContent"] ?? m["server_content"]) as? [String: Any] else { continue }
                if let turn = (sc["modelTurn"] ?? sc["model_turn"]) as? [String: Any], let parts = turn["parts"] as? [[String: Any]] {
                    for p in parts {
                        guard let inline = (p["inlineData"] ?? p["inline_data"]) as? [String: Any], let b64 = inline["data"] as? String, let raw = Data(base64Encoded: b64) else { continue }
                        var pcm = [Float](repeating: 0, count: raw.count / 2)                // 16-bit little-endian mono, 24 kHz
                        raw.withUnsafeBytes { b in for i in 0..<pcm.count { pcm[i] = Float(Int16(littleEndian: b.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 } }
                        if !pcm.isEmpty { onAudio?(pcm) }
                    }
                }
                if (sc["interrupted"] as? Bool) == true { interruptions += 1 }
                if ((sc["turnComplete"] ?? sc["turn_complete"]) as? Bool) == true { turnsCompleted += 1 }
            } catch {
                if closed == nil {
                    let reason = s.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    closed = "close code \(s.closeCode.rawValue)\(reason.isEmpty ? "" : " (\(reason))"); \((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)"
                }
                return
            }
        }
    }
}

struct AgentReply: Codable {
    var prompt = ""
    var pieces = 0, audioSecondsReceived = 0.0
    var secondsFromPromptToFirstPiece = 0.0, secondsFirstToLastPiece = 0.0
    var secondsFromFirstPieceToFirstLipFrame = 0.0
    var lipFramesDrawn = 0, lipFramesLate = 0
    var framesDrawn = 0, framesSkipped = 0, framesPerSecond = 0.0
    var cpuMsMean = 0.0, gpuMsMean = 0.0, gpuMsP95 = 0.0
    var silenceInsertedSeconds = 0.0          // pauses in the stream that had to be filled; 0 means the reply played without a gap
    var turnCompleted = false, interruptedByServer = false
    var stoppedSecondsAfterSoundBegan: Double? = nil
    var audioSecondsDroppedByStop: Double? = nil, lipFramesInTheHalfSecondAfterStop: Int? = nil, piecesIgnoredAfterStop: Int? = nil
    var memoryMB = 0.0
}

struct AgentReport: Codable {
    var tokenHTTPStatus = 0, model = "", sessionSecondsAllowed = 0
    var secondsToConnectAndSetUp = 0.0
    var replies: [AgentReply] = []
    var socketEnd = ""
    var movieFrames = 0, movieFramesDropped = 0, movieSoundStartsAtSeconds = 0.0
    var speechDelaySeconds = 0.0, modelMsPerSecondOfSound = 0.0
    var device = Evidence.Device()
}

@MainActor
enum AgentDemo {
    static func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    static func run(_ v: StorkLiveView, docs: URL, phase: @escaping (String) -> Void) async throws {
        var report = AgentReport()
        let live = GeminiLive()
        phase("agent: connecting")
        let c0 = CACurrentMediaTime()
        do { try await live.connect(face: "a") } catch { report.tokenHTTPStatus = live.tokenStatus; throw error }
        report.tokenHTTPStatus = live.tokenStatus; report.model = live.model; report.sessionSecondsAllowed = live.sessionSeconds
        report.secondsToConnectAndSetUp = CACurrentMediaTime() - c0
        print("demo: agent connected, model \(live.model), \(live.sessionSeconds) s allowed, set up in \(String(format: "%.2f", report.secondsToConnectAndSetUp)) s")

        // what arrives, per reply
        var pieces = 0, seconds = 0.0, firstPiece = 0.0, lastPiece = 0.0, heardAt: Double? = nil, ignoring = false, ignored = 0
        var sound: [Float] = []
        live.onAudio = { pcm in
            if ignoring { ignored += 1; return }
            let now = CACurrentMediaTime()
            if pieces == 0 { firstPiece = now }
            pieces += 1; seconds += Double(pcm.count) / 24000; lastPiece = now; sound += pcm
            do { try v.appendAudio(pcm, sampleRate: 24000) } catch { print("demo: appendAudio failed: \(error)") }
            if heardAt == nil { heardAt = v.speechStartTime }
        }
        func begin(_ prompt: String) async throws -> (AgentReply, Double) {
            pieces = 0; seconds = 0; heardAt = nil; sound = []; ignoring = false; ignored = 0
            v.resetStats()
            var r = AgentReply(); r.prompt = prompt
            let sent = CACurrentMediaTime()
            try await live.say(prompt)
            let deadline = sent + 20
            while pieces == 0 {
                if let c = live.closed { throw GeminiLive.Failure(description: "socket closed while waiting for the reply: \(c)") }
                if CACurrentMediaTime() > deadline { throw GeminiLive.Failure(description: "no audio within 20 s of the prompt") }
                await pause(0.01)
            }
            r.secondsFromPromptToFirstPiece = firstPiece - sent
            return (r, sent)
        }
        func finish(_ r: inout AgentReply, turns: Int, interruptions: Int) {
            let s = v.stats
            r.pieces = pieces; r.audioSecondsReceived = seconds; r.secondsFirstToLastPiece = lastPiece - firstPiece
            r.secondsFromFirstPieceToFirstLipFrame = s.firstLipFrameAfterSeconds
            r.lipFramesDrawn = s.lipFramesDrawn; r.lipFramesLate = s.lipFramesLate
            r.framesDrawn = s.framesDrawn; r.framesSkipped = s.framesSkipped; r.framesPerSecond = s.fps
            r.cpuMsMean = s.cpuMs.mean; r.gpuMsMean = s.gpuMs.mean; r.gpuMsP95 = s.gpuMs.p95
            r.turnCompleted = live.turnsCompleted > turns; r.interruptedByServer = live.interruptions > interruptions
            r.memoryMB = Evidence.footprintMB()
        }

        // ---- reply 1: played to its end, and recorded
        phase("agent: reply 1")
        let recorder = try MovieRecorder(url: docs.appendingPathComponent("agent.mp4"), size: v.renderer?.size ?? 512)
        v.onFrame = { image, time in recorder.add(image, at: time) }
        var (r1, _) = try await begin("Greet me in one short sentence, then explain in two sentences what a talking avatar is.")
        var end = 0.0
        let limit1 = CACurrentMediaTime() + 45
        while CACurrentMediaTime() < limit1 {                                       // until the turn is complete and its sound has been heard
            if let e = v.speechEndTime { end = e }
            if live.turnsCompleted >= 1, !v.stats.speaking { break }
            if live.closed != nil, !v.stats.speaking { break }
            await pause(0.02)
        }
        finish(&r1, turns: 0, interruptions: 0)
        if let h = heardAt, end > 0 { r1.silenceInsertedSeconds = max(0, (end - h) - seconds) }
        v.onFrame = nil
        report.replies.append(r1)
        print("demo: reply 1: \(pieces) pieces, \(String(format: "%.2f", seconds)) s of sound in \(String(format: "%.2f", r1.secondsFirstToLastPiece)) s; lips \(r1.lipFramesDrawn) drawn, \(r1.lipFramesLate) late; turn complete \(r1.turnCompleted)")
        let movieStart = recorder.startTime ?? heardAt ?? 0, firstSound = sound
        let movieError: Error? = await withCheckedContinuation { c in recorder.finish(pcm: firstSound, sampleRate: 24000, heardAt: heardAt ?? movieStart) { c.resume(returning: $0) } }
        if let e = movieError { print("demo: movie failed: \(e)") }
        report.movieFrames = recorder.framesWritten; report.movieFramesDropped = recorder.framesDropped; report.movieSoundStartsAtSeconds = (heardAt ?? movieStart) - movieStart
        if let c = live.closed { throw GeminiLive.Failure(description: "socket closed after reply 1: \(c)") }

        // ---- reply 2, after the pause: interrupted about 1.5 s after its sound begins
        phase("agent: reply 2")
        let turns = live.turnsCompleted, ints = live.interruptions
        var (r2, _) = try await begin("Now say one more sentence about lip sync.")
        while heardAt == nil { await pause(0.005) }
        while CACurrentMediaTime() < heardAt! + 1.5 { await pause(0.005) }
        let queuedEnd = v.speechEndTime ?? CACurrentMediaTime(), stopAt = CACurrentMediaTime(), lipsAtStop = v.stats.lipFramesDrawn
        ignoring = true                                                             // what the agent still sends for this turn must not start a new reply
        v.stop()
        r2.stoppedSecondsAfterSoundBegan = stopAt - heardAt!
        r2.audioSecondsDroppedByStop = max(0, queuedEnd - stopAt)
        await pause(0.5)
        finish(&r2, turns: turns, interruptions: ints)
        r2.lipFramesInTheHalfSecondAfterStop = v.stats.lipFramesDrawn - lipsAtStop; r2.piecesIgnoredAfterStop = ignored
        report.replies.append(r2)
        print("demo: reply 2: stopped \(String(format: "%.2f", r2.stoppedSecondsAfterSoundBegan!)) s in; \(String(format: "%.2f", r2.audioSecondsDroppedByStop!)) s of queued sound dropped; speaking now: \(v.stats.speaking)")
        live.close()
        report.socketEnd = live.closed ?? ""

        report.speechDelaySeconds = v.stats.speechDelaySeconds; report.modelMsPerSecondOfSound = v.stats.modelMsPerSecondOfSpeech
        report.device = Evidence.Device.now()
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(report)
        try data.write(to: docs.appendingPathComponent("stats.json"))
        print(String(data: data, encoding: .utf8) ?? "")
        phase("agent: done")
        print("demo: evidence written")
    }
}
