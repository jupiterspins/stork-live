// The view manager of 'StorkLiveNativeView': a classic RCTViewManager, so it serves the old architecture directly and the new one
// through React Native's interop layer for legacy views. Its props, events and commands are declared to React Native in
// StorkLiveNativeViewManager.m.
import Foundation
import React
import UIKit

@objc(StorkLiveNativeViewManager)
public final class StorkLiveNativeViewManager: RCTViewManager {
    public override static func requiresMainQueueSetup() -> Bool { true }
    public override func view() -> UIView! { StorkLiveNativeView() }

    /// Runs `body` on the main thread with the view that has this React tag, after the views of the current batch have been created.
    private func withView(_ tag: NSNumber, _ body: @escaping (StorkLiveNativeView) -> Void) {
        if let ui = bridge?.uiManager {
            ui.addUIBlock { _, views in
                if let v = (views?[tag] as? StorkLiveNativeView) ?? StorkLiveNativeView.withTag(tag) { body(v) }
            }
        } else {
            DispatchQueue.main.async { if let v = StorkLiveNativeView.withTag(tag) { body(v) } }
        }
    }

    @objc func speakUrl(_ reactTag: NSNumber, url: NSString?) {
        let address = (url ?? "") as String
        withView(reactTag) { $0.speak(address: address) }
    }

    /// `base64`: 16-bit little-endian mono PCM. Decoded here, off the main thread; the samples are handed over on the main thread, in order.
    @objc func pushAudio(_ reactTag: NSNumber, base64: NSString?, sampleRate: NSNumber?) {
        let rate = sampleRate?.doubleValue ?? 24000
        guard let text = base64 as String?, let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters) else {
            return withView(reactTag) { $0.fail(message: "pushAudio: the audio is not base64") }
        }
        var samples = [Float](repeating: 0, count: data.count / 2)
        data.withUnsafeBytes { raw in
            for i in 0..<samples.count { samples[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 }
        }
        guard !samples.isEmpty else { return }
        withView(reactTag) { $0.push(samples, sampleRate: rate) }
    }

    @objc func stop(_ reactTag: NSNumber) {
        withView(reactTag) { $0.stop() }
    }
}
