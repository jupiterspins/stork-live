// The band across the top of the picture: a line of text on the left and "stork.ai/live →" on the right (Session.swift: a release build
// without a site key, or a key that belongs to another site). A port of `_noticeDraw` in src/gpu.js, drawn with CoreText where the web
// client uses a 2D canvas. It goes on the same layer as the mark; an avatar file without a mark gets that layer just for this.
import Foundation
import CoreGraphics
import CoreText
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct NoticeBand: Equatable {
    /// The band's height in picture pixels (the picture is 512 pixels tall).
    static let height = 40
    let text: String, link: String

    /// canvas: font '600 17px system-ui'
    private static let font: CTFont = {
        #if canImport(UIKit)
        return UIFont.systemFont(ofSize: 17, weight: .semibold) as CTFont
        #elseif canImport(AppKit)
        return NSFont.systemFont(ofSize: 17, weight: .semibold) as CTFont
        #else
        return CTFontCreateUIFontForLanguage(.emphasizedSystem, 17, nil) ?? CTFontCreateWithName("Helvetica-Bold" as CFString, 17, nil)
        #endif
    }()

    /// Draws the band into a context whose y runs down from the top left, as a canvas's does (the mark's context is set up that way).
    func draw(in ctx: CGContext, size S: Int) {
        let S = CGFloat(S), H = CGFloat(NoticeBand.height)
        func line(_ s: String, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CTLine {
            let attrs: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): NoticeBand.font,
                                                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1)]
            return CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        }
        func width(_ l: CTLine) -> CGFloat { CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil)) }
        ctx.saveGState()
        ctx.setAlpha(1); ctx.setShadow(offset: .zero, blur: 0, color: nil); ctx.setBlendMode(.normal)
        ctx.setFillColor(CGColor(srgbRed: 12 / 255, green: 12 / 255, blue: 20 / 255, alpha: 0.88)); ctx.fill(CGRect(x: 0, y: 0, width: S, height: H))
        // canvas: textBaseline 'middle' at H / 2 + 1, the middle of the font's ascent and descent
        let baseline = H / 2 + 1 + (CTFontGetAscent(NoticeBand.font) - CTFontGetDescent(NoticeBand.font)) / 2
        func put(_ l: CTLine, x: CGFloat, squeeze: CGFloat) {
            ctx.saveGState(); ctx.translateBy(x: x, y: baseline); ctx.scaleBy(x: squeeze, y: -1)     // CoreText draws with y up
            ctx.textMatrix = .identity; ctx.textPosition = .zero; CTLineDraw(l, ctx); ctx.restoreGState()
        }
        let left = line(text, 0xFA, 0xF8, 0xF4), lw = width(left), room = S - 150                   // canvas: fillText(text, 14, y, S - 150) narrows a line that is too long
        put(left, x: 14, squeeze: lw > room && lw > 0 ? room / lw : 1)
        let right = line(link + " \u{2192}", 0xF1, 0x5A, 0x29)
        put(right, x: S - 14 - width(right), squeeze: 1)
        ctx.restoreGState()
    }

    /// The band alone on an otherwise clear layer: `size` x `size` RGBA, alpha premultiplied, top row first. For an avatar file without a mark.
    func layer(size S: Int, into body: (UnsafeRawPointer, _ bytesPerRow: Int) -> Void) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: S * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.translateBy(x: 0, y: CGFloat(S)); ctx.scaleBy(x: 1, y: -1)
        draw(in: ctx, size: S)
        if let data = ctx.data { body(UnsafeRawPointer(data), ctx.bytesPerRow) }
    }
}
