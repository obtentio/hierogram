import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO

public enum Render {
    static func encodePNG(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    static func fontMetrics(_ font: CTFont) -> (advance: CGSize, lineHeight: CGFloat) {
        var glyph: CGGlyph = 0
        var advance = CGSize.zero
        CTFontGetGlyphsForCharacters(font, [UniChar(UnicodeScalar("M").value)], &glyph, 1)
        CTFontGetAdvancesForGlyphs(font, .default, &glyph, &advance, 1)
        return (advance, CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))
    }


    /// A blank DeviceGray canvas filled with `paper` (0 black ... 1 white).
    static func grayCanvas(_ w: Int, _ h: Int, paper: CGFloat) -> CGContext {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: paper, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx
    }
    /// Rasterize ASCII lines back into an image with the real font -
    /// the rendered text is what a viewer actually sees, so this is
    /// what the benchmark scores.
    public static func png(lines: [String], font: CTFont, pointSize: CGFloat = 14, dark: Bool = false) -> Data? {
        let f = CTFontCreateCopyWithAttributes(font, pointSize, nil, nil)
        let (advance, lineH) = fontMetrics(f)
        let cols = lines.map(\.count).max() ?? 0
        let w = Int(ceil(advance.width * CGFloat(cols)))
        let h = Int(ceil(lineH * CGFloat(lines.count)))
        guard w > 0, h > 0 else { return nil }
        // Dark substrate renders as a terminal shows it: light on black.
        let ctx = grayCanvas(w, h, paper: dark ? 0 : 1)
        ctx.setFillColor(gray: dark ? 1 : 0, alpha: 1)
        // CTLineDraw ignores the context fill color and draws black unless
        // the string carries an explicit foreground color - without this,
        // dark-substrate renders are black glyphs on a black background.
        let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: CGColor(gray: dark ? 1 : 0, alpha: 1)]
        for (i, line) in lines.enumerated() {
            let attr = NSAttributedString(string: line, attributes: attrs)
            let ctLine = CTLineCreateWithAttributedString(attr)
            let y = CGFloat(h) - lineH * CGFloat(i + 1) + CTFontGetDescent(f)
            ctx.textPosition = CGPoint(x: 0, y: y)
            CTLineDraw(ctLine, ctx)
        }
        guard let image = ctx.makeImage() else { return nil }
        return encodePNG(image)
    }

    /// Vector PDF: the solved text drawn as real text (CTLine into a
    /// PDF context), so a poster prints at full sharpness at any size.
    /// Font size is solved from the page: cols x advance and rows x
    /// line height must both fit the printable area. Page sizes in
    /// points; Letter is the default (A4 = 595 x 842).
    public static func pdf(lines: [String], font: CTFont, page: CGSize = CGSize(width: 612, height: 792),
                           margin: CGFloat = 36, dark: Bool = false) -> Data? {
        let cols = lines.map(\.count).max() ?? 0
        guard cols > 0, !lines.isEmpty else { return nil }
        let unit = CTFontCreateCopyWithAttributes(font, 1, nil, nil)
        let (adv1, lineH1) = fontMetrics(unit)
        guard adv1.width > 0, lineH1 > 0 else { return nil }
        let size = min((page.width - 2 * margin) / (CGFloat(cols) * adv1.width),
                       (page.height - 2 * margin) / (CGFloat(lines.count) * lineH1))
        let f = CTFontCreateCopyWithAttributes(font, size, nil, nil)
        let lineH = lineH1 * size
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: page)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return nil }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(gray: dark ? 0 : 1, alpha: 1)
        ctx.fill(mediaBox)
        ctx.setFillColor(gray: dark ? 1 : 0, alpha: 1)
        let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: CGColor(gray: dark ? 1 : 0, alpha: 1)]
        for (i, line) in lines.enumerated() {
            let ct = CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: attrs))
            let y = page.height - margin - lineH * CGFloat(i + 1) + CTFontGetDescent(f)
            ctx.textPosition = CGPoint(x: margin, y: y)
            CTLineDraw(ct, ctx)
        }
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    /// Encode raw luminance floats (0...1) as a grayscale PNG.
    public static func grayPNG(luminance: [Float], width: Int, height: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            buf[i] = UInt8(min(max(luminance[i], 0), 1) * 255)
        }
        guard let ctx = CGContext(data: &buf, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let image = ctx.makeImage() else { return nil }
        return encodePNG(image)
    }

    /// Geometric sub-cell render: draw each cell's dots as rectangles
    /// instead of font glyphs. Sextants (U+1FB00) are missing from most
    /// mono fonts, so the preview must not depend on font coverage.
    public static func subcellPNG(lines: [String], kind: SubCellKind,
                                  dot: Int = 8, dark: Bool = false) -> Data? {
        let cols = lines.map(\.count).max() ?? 0
        guard cols > 0, !lines.isEmpty else { return nil }
        let sw = kind.subW
        let sh = kind.subH
        let W = cols * sw * dot, H = lines.count * sh * dot
        let ctx = grayCanvas(W, H, paper: dark ? 0 : 1)
        ctx.setFillColor(gray: dark ? 1 : 0, alpha: 1)
        for (r, line) in lines.enumerated() {
            for (c, ch) in line.enumerated() {
                guard let mask = SubCell.mask(of: ch, kind: kind) else { continue }
                for sy in 0..<sh {
                    for sx in 0..<sw {
                        guard SubCell.inked(kind: kind, mask: mask, sx: sx, sy: sy) else { continue }
                        let x = CGFloat((c * sw + sx) * dot)
                        let y = CGFloat(H - ((r * sh + sy) + 1) * dot)
                        ctx.fill(CGRect(x: x, y: y, width: CGFloat(dot), height: CGFloat(dot)))
                    }
                }
            }
        }
        guard let image = ctx.makeImage() else { return nil }
        return encodePNG(image)
    }

    /// Render colour cells to PNG: bg rect per cell, glyph in fg.
    public static func pngColour(cells: [[ColourCell]], font: CTFont, pointSize: CGFloat = 12) -> Data? {
        guard let first = cells.first, !first.isEmpty else { return nil }
        let f = CTFontCreateCopyWithAttributes(font, pointSize, nil, nil)
        let (adv, lineH) = fontMetrics(f)
        let rows = cells.count, cols = first.count
        let W = Int((adv.width * CGFloat(cols)).rounded())
        let H = Int((lineH * CGFloat(rows)).rounded())
        let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for r in 0..<rows {
            let yTop = CGFloat(H) - lineH * CGFloat(r + 1)
            for c in 0..<cols {
                let cell = cells[r][c]
                ctx.setFillColor(red: CGFloat(cell.bg.r) / 255, green: CGFloat(cell.bg.g) / 255,
                                 blue: CGFloat(cell.bg.b) / 255, alpha: 1)
                ctx.fill(CGRect(x: adv.width * CGFloat(c), y: yTop, width: adv.width, height: lineH))
            }
            var chars: [UniChar] = cells[r].map { UniChar(String($0.glyph).utf16.first ?? 32) }
            var glyphs = [CGGlyph](repeating: 0, count: cols)
            CTFontGetGlyphsForCharacters(f, &chars, &glyphs, cols)
            let positions = (0..<cols).map { CGPoint(x: adv.width * CGFloat($0), y: yTop + CTFontGetDescent(f)) }
            // Draw per-run of equal fg to set colours.
            var i = 0
            while i < cols {
                var j = i
                while j < cols, cells[r][j].fg == cells[r][i].fg { j += 1 }
                let fg = cells[r][i].fg
                ctx.setFillColor(red: CGFloat(fg.r) / 255, green: CGFloat(fg.g) / 255, blue: CGFloat(fg.b) / 255, alpha: 1)
                CTFontDrawGlyphs(f, Array(glyphs[i..<j]), Array(positions[i..<j]), j - i, ctx)
                i = j
            }
        }
        guard let image = ctx.makeImage() else { return nil }
        return encodePNG(image)
    }

}
