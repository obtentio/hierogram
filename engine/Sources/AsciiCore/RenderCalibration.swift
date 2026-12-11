import AppKit
import CoreGraphics
import CoreText
import Foundation

extension Render {
    /// The calibration sheet: rows per point size, each row a ladder of
    /// patches filled with a single glyph of known measured ink, flanked
    /// by solid black / white anchors. Photograph it on screen and the
    /// fitter (bench/calibration/fit.py) solves the transfer exponent
    /// per size. Returns the PNG and a JSON spec of every patch rect.
    public static func calibrationSheet(dic: GlyphDictionary) -> (png: Data, spec: String)? {
        let sizes: [CGFloat] = [10, 12, 14, 18, 24]
        let scale: CGFloat = 2
        // Ladder: space + nine glyphs evenly across measured ink + darkest.
        let byInk = dic.ink.enumerated().sorted { $0.element < $1.element }.map { $0.offset }
        var ladder: [Int] = [byInk.first!]
        for q in 1...8 { ladder.append(byInk[q * (byInk.count - 1) / 9]) }
        ladder.append(byInk.last!)
        struct Patch { var size: CGFloat; var glyph: Character?; var ink: Double; var rect: CGRect }
        var patches: [Patch] = []
        var rowsH: [CGFloat] = []
        for size in sizes {
            let side = size * 7
            rowsH.append(side)
            var x: CGFloat = 40
            let yBase: CGFloat = 40 + rowsH.dropLast().reduce(0, +) + CGFloat(rowsH.count - 1) * 30
            func addPatch(glyph: Character?, ink: Double) {
                patches.append(Patch(size: size, glyph: glyph, ink: ink,
                                     rect: CGRect(x: x, y: yBase, width: side, height: side)))
                x += side + 16
            }
            addPatch(glyph: nil, ink: 1.0)            // solid black anchor
            for g in ladder { addPatch(glyph: dic.glyphs[g], ink: Double(dic.ink[g])) }
            addPatch(glyph: nil, ink: 0.0)            // solid white anchor
            _ = x
        }
        let contentW = patches.map { $0.rect.maxX }.max() ?? 0
        let contentH = patches.map { $0.rect.maxY }.max() ?? 0
        let W = Int((contentW + 40) * scale), H = Int((contentH + 40) * scale)
        let ctx = grayCanvas(W, H, paper: 1)
        ctx.scaleBy(x: scale, y: scale)
        // Frame for the fitter's bounding box.
        ctx.setStrokeColor(gray: 0, alpha: 1)
        ctx.setLineWidth(6)
        ctx.stroke(CGRect(x: 12, y: 12, width: CGFloat(W) / scale - 24, height: CGFloat(H) / scale - 24))
        for p in patches {
            // CG y is bottom-up; patches were laid out top-down.
            let flipped = CGRect(x: p.rect.minX, y: CGFloat(H) / scale - p.rect.maxY,
                                 width: p.rect.width, height: p.rect.height)
            if let glyph = p.glyph {
                let f = CTFontCreateCopyWithAttributes(dic.font, p.size, nil, nil)
                let (adv, lineH) = fontMetrics(f)
                let cols = Int(p.rect.width / adv.width)
                let rows = Int(p.rect.height / lineH)
                let line = String(repeating: String(glyph), count: cols)
                let attrs: [NSAttributedString.Key: Any] = [.font: f]
                ctx.saveGState()
                ctx.clip(to: flipped)
                ctx.setFillColor(gray: 0, alpha: 1)
                for r in 0..<rows {
                    let attr = NSAttributedString(string: line, attributes: attrs)
                    let ctLine = CTLineCreateWithAttributedString(attr)
                    ctx.textPosition = CGPoint(x: flipped.minX, y: flipped.maxY - lineH * CGFloat(r + 1) + CTFontGetDescent(f))
                    CTLineDraw(ctLine, ctx)
                }
                ctx.restoreGState()
            } else if p.ink > 0.5 {
                ctx.setFillColor(gray: 0, alpha: 1)
                ctx.fill(flipped)
            }
            ctx.setStrokeColor(gray: 0.6, alpha: 1)
            ctx.setLineWidth(1)
            ctx.stroke(flipped)
        }
        guard let image = ctx.makeImage() else { return nil }
        guard let png = encodePNG(image) else { return nil }
        var spec = "{\"sheet_px\":[\(W),\(H)],\"patches\":["
        spec += patches.map { p in
            "{\"size\":\(p.size),\"code\":\(p.glyph.map { Int(String($0).unicodeScalars.first!.value) } ?? -1),\"ink\":\(String(format: "%.4f", p.ink)),\"rect\":[\(Int(p.rect.minX * scale)),\(Int(p.rect.minY * scale)),\(Int(p.rect.width * scale)),\(Int(p.rect.height * scale))]}"
        }.joined(separator: ",")
        spec += "]}"
        return (png, spec)
    }
}
