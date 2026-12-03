// The mark a free avatar carries: a "Powered by stork.ai" lockup, bottom right, and Stork's bird, which flies in over the picture,
// lands on the lockup's orange disc, and every so often takes off and comes back. Both images come from the avatar file.
// A port of `setWatermark` and `_wmDraw` in src/gpu.js, drawn with CoreGraphics where the web client uses a 2D canvas.
// One round is 26 s: fly in and land (1.7 s), rest, take off at 22 s, away until the next round.
import Foundation
import CoreGraphics
import ImageIO

final class Watermark {
    /// Where the mark on a free avatar leads.
    static let link = URL(string: "https://www.stork.ai/live?ref=live-mark")!

    enum State: String { case fly, rest, away }

    let size: Int
    /// The lockup's rectangle in picture pixels, measured from the top left (the part of the picture that is a link).
    let linkRect: CGRect
    private let pill: [CGImage], bird: [CGImage]      // each image with its chain of half-size copies
    private let birdW: Double, birdH: Double
    private let px: Double, py: Double, pw: Double, ph: Double, LX: Double, LY: Double, k: Double, bcx: Double, bcy: Double
    private let ctx: CGContext
    /// The band across the top (Notice.swift), drawn on this layer over the lockup and under the bird, as `_wmDraw` does. nil: none.
    var notice: NoticeBand? = nil

    /// nil when the avatar file carries no mark (a licensed avatar). A file that carries one that cannot be read is an error, never "no mark".
    init?(pack A: AvatarPack, size S: Int) throws {
        guard A.has("wm_pill_png") else { return nil }
        let meta = try A.floats("wm_meta")
        guard meta.count >= 8 else { throw AvatarPack.LoadError.badManifest("wm_meta has fewer than 8 numbers") }
        func image(_ key: String) throws -> CGImage {
            let data = Data(try A.bytes(key)) as CFData
            guard let src = CGImageSourceCreateWithData(data, nil), let im = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw AvatarPack.LoadError.badManifest("\(key) is not a readable image") }
            return im
        }
        let fullBird = try image("wm_bird_png")
        pill = Watermark.halves(try image("wm_pill_png")); bird = Watermark.halves(fullBird); birdW = Double(fullBird.width); birdH = Double(fullBird.height)
        size = S
        let m = meta.map { Double($0) }   // [pw, ph, dx, dy, dr, bcx, bcy, br]
        pw = m[0]; ph = m[1]; px = Double(S) - pw - 12; py = Double(S) - ph - 12
        LX = px + m[2]; LY = py + m[3]; k = m[4] / m[7]; bcx = m[5]; bcy = m[6]
        linkRect = CGRect(x: px, y: py, width: pw, height: ph)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: S * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw AvatarPack.LoadError.badManifest("no memory for the mark") }
        ctx = c
        ctx.translateBy(x: 0, y: CGFloat(S)); ctx.scaleBy(x: 1, y: -1)     // y runs down, as on a canvas
        ctx.interpolationQuality = .low
    }

    /// What `_wmDraw` calls the state: the web client (and this one) redraws only while flying or when the state changes.
    static func state(_ t: Double) -> State {
        let p = t.truncatingRemainder(dividingBy: 26)
        return p < 1.7 || (p >= 22 && p < 23.3) ? .fly : p < 22 ? (t < 2.4 ? .fly : .rest) : .away
    }

    /// Draws the mark as it looks `t` seconds after it appeared. The result is `size` x `size` RGBA, alpha premultiplied, top row first.
    func draw(_ t: Double, into body: (UnsafeRawPointer, _ bytesPerRow: Int) -> Void) {
        let S = Double(size), p = t.truncatingRemainder(dividingBy: 26)
        func io(_ e: Double) -> Double { e < 0.5 ? 2 * e * e : 1 - 2 * (1 - e) * (1 - e) }
        func cl(_ v: Double) -> Double { max(0, min(1, v)) }
        typealias P2 = (Double, Double)
        func bez(_ a: P2, _ b: P2, _ c: P2, _ d: P2, _ e: Double) -> P2 {
            let m = 1 - e
            return (m * m * m * a.0 + 3 * m * m * e * b.0 + 3 * m * e * e * c.0 + e * e * e * d.0, m * m * m * a.1 + 3 * m * m * e * b.1 + 3 * m * e * e * c.1 + e * e * e * d.1)
        }
        // A browser shrinks a large image in two steps: to the nearest half-size copy that is still at least as large as needed, then smoothly from there.
        // Doing the same keeps the bird (drawn at a tenth of its size) as soft as it is on the web; one-step scaling makes it thinner and sharper.
        func drawImage(_ chain: [CGImage], _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            var im = chain[0]
            for c in chain.dropFirst() where Double(c.width) >= abs(w) && Double(c.height) >= abs(h) { im = c }
            ctx.saveGState(); ctx.translateBy(x: CGFloat(x), y: CGFloat(y + h)); ctx.scaleBy(x: 1, y: -1)     // CoreGraphics draws images bottom-up
            ctx.draw(im, in: CGRect(x: 0, y: 0, width: w, height: h)); ctx.restoreGState()
        }
        ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))
        ctx.setAlpha(CGFloat(cl(t / 0.5))); drawImage(pill, px, py, pw, ph); ctx.setAlpha(1)
        notice?.draw(in: ctx, size: size)
        var pos: P2? = nil, sc = 1.0, rot = 0.0, flap = 1.0, al = 1.0
        let L: P2 = (LX, LY)
        if p < 1.7 {              // in from the upper left, across the picture, down onto the disc
            let e = io(p / 1.7) * 0.9 + (p / 1.7) * 0.1
            let P: (P2, P2, P2, P2) = ((-0.1 * S, 0.22 * S), (0.34 * S, 0.16 * S), (0.42 * S, 0.8 * S), L)
            let at = bez(P.0, P.1, P.2, P.3, e), n = bez(P.0, P.1, P.2, P.3, min(1, e + 0.02))
            pos = at; rot = atan2(n.1 - at.1, n.0 - at.0) * 0.4 * (1 - e); sc = 2.6 - 1.6 * e; flap = 1 + sin(p * 22) * 0.07 * (1 - e * e); al = cl(p / 0.15)
        } else if p < 22 { pos = L }
        else if p < 23.3 {        // up and out to the right
            let e = io((p - 22) / 1.3)
            pos = bez(L, (0.74 * S, 0.84 * S), (0.86 * S, 0.62 * S), (1.12 * S, 0.44 * S), e); rot = -0.3 * e; sc = 1 + 1.4 * e; flap = 1 + sin(p * 22) * 0.07 * e; al = 1 - cl((p - 23.1) / 0.2)
        }
        if let pos = pos {
            let k = self.k * sc
            ctx.saveGState(); ctx.setAlpha(CGFloat(al)); ctx.translateBy(x: CGFloat(pos.0), y: CGFloat(pos.1)); ctx.rotate(by: CGFloat(rot)); ctx.scaleBy(x: 1, y: CGFloat(flap))
            if sc > 1.02 {        // canvas: shadowColor rgba(0,0,0,0.45), shadowBlur 6, shadowOffsetY 2 (down; the bitmap's own y runs up)
                ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 6, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
            }
            drawImage(bird, -bcx * k, -bcy * k, birdW * k, birdH * k); ctx.restoreGState()
        }
        if let data = ctx.data { body(UnsafeRawPointer(data), ctx.bytesPerRow) }
    }

    /// The image followed by copies of half, a quarter, ... of its size.
    private static func halves(_ image: CGImage) -> [CGImage] {
        var chain = [image], w = image.width, h = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c0 = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return chain }
        c0.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let W = w, H = h
        let src = [UInt8](UnsafeBufferPointer(start: c0.data!.bindMemory(to: UInt8.self, capacity: w * h * 4), count: w * h * 4))
        while w > 1 || h > 1 {
            w = max(1, w / 2); h = max(1, h / 2)
            // each pixel of the copy is the average of the part of the full image it covers (whole and part pixels)
            var np = [UInt8](repeating: 0, count: w * h * 4)
            let fx = Double(W) / Double(w), fy = Double(H) / Double(h)
            for y in 0..<h { for x in 0..<w {
                let xa = Double(x) * fx, xb = Double(x + 1) * fx, ya = Double(y) * fy, yb = Double(y + 1) * fy
                var acc = [0.0, 0.0, 0.0, 0.0], area = 0.0
                var sy = Int(ya); while Double(sy) < yb && sy < H { let wy = min(Double(sy + 1), yb) - max(Double(sy), ya)
                    var sx = Int(xa); while Double(sx) < xb && sx < W { let wgt = wy * (min(Double(sx + 1), xb) - max(Double(sx), xa))
                        if wgt > 0 { for ch in 0..<4 { acc[ch] += wgt * Double(src[(sy * W + sx) * 4 + ch]) }; area += wgt }
                        sx += 1 }
                    sy += 1 }
                for ch in 0..<4 { np[(y * w + x) * 4 + ch] = UInt8(max(0, min(255, (acc[ch] / max(area, 1e-9)).rounded()))) }
            } }
            guard let provider = CGDataProvider(data: Data(np) as CFData),
                  let im = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { break }
            chain.append(im)
        }
        return chain
    }
}
