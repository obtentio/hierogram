import CoreGraphics
import CoreText
import Foundation

/// A measured glyph dictionary: every glyph rasterized in the real font,
/// on a fixed subgrid (subW x subH per cell). A glyph's tone and shape are
/// never assumed - both are measured from its rasterized bitmap.
/// The achievable luminance gamut of a mono font is narrow (the darkest
/// glyph still renders bright), so callers must tone-map into it.
/// Which measured alphabet a dictionary carries.
/// - ascii: printable ASCII (the bench's reference dictionary).
/// - unified: ASCII + the full block set U+2580..U+259F, measured the
///   same way - blocks break the letters-only luminance floor (full
///   block is ~100% ink), colour partition and .ans scenes gain the
///   masters' medium inside the glyph engine.
/// - braille: U+2800..U+28FF measured from the font CoreText actually
///   substitutes for braille (SF Mono has none) - the honest render
///   dictionary for scoring braille as delivered.
public enum DictKind: String, CaseIterable {
    case ascii, unified, braille
    public var glyphs: [Character] {
        switch self {
        case .ascii:
            return (32...126).map { Character(UnicodeScalar($0)) }
        case .unified:
            return (32...126).map { Character(UnicodeScalar($0)) }
                + (0x2580...0x259F).map { Character(UnicodeScalar($0)!) }
        case .braille:
            return (0x2800...0x28FF).map { Character(UnicodeScalar($0)!) }
        }
    }
}

public struct GlyphDictionary {
    public static let subW = 10
    public static let subH = 20

    /// The measured alphabet (instance-level: kinds differ).
    public let glyphs: [Character]

    public let fontName: String
    /// The font this dictionary was measured from (pass to Render).
    public let font: CTFont
    /// Ink coverage per glyph, row-major subH x subW, values 0...1.
    public let bitmaps: [[Float]]
    /// Measured ink fraction per glyph.
    public let ink: [Float]
    /// Rendered luminance per glyph (1 - ink).
    public let lum: [Float]
    /// Perceived luminance after the Yule-Nielsen-style transfer
    /// correction: (1 - ink)^exponent. A glyph grid is not perceived at
    /// its area-average tone (light scatters, the eye partially
    /// integrates); the exponent is FIT BY CAMERA MEASUREMENT (see the
    /// calibration kit), never guessed. Default 1.0 = uncorrected, which
    /// reproduces every bench number published so far.
    public let transferExponent: Double
    public let perceivedLum: [Float]
    /// Zero-mean, unit-norm ink bitmaps for shape correlation.
    public let normed: [[Float]]
    /// Cell height / cell width of the font.
    public let aspect: Double

    public init(font: CTFont, glyphs: [Character] = DictKind.ascii.glyphs, transferExponent: Double = 1.0) {
        self.font = font
        self.glyphs = glyphs
        self.transferExponent = transferExponent
        fontName = CTFontCopyPostScriptName(font) as String
        let raster: CGFloat = 100
        let f = CTFontCreateCopyWithAttributes(font, raster, nil, nil)

        var glyphM: CGGlyph = 0
        var advance = CGSize.zero
        CTFontGetGlyphsForCharacters(f, [UniChar(UnicodeScalar("M").value)], &glyphM, 1)
        CTFontGetAdvancesForGlyphs(f, .default, &glyphM, &advance, 1)
        let lineH = CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f)
        aspect = Double(lineH / advance.width)

        let cellW = Int(ceil(advance.width))
        let cellH = Int(ceil(lineH))
        let colorSpace = CGColorSpaceCreateDeviceGray()

        var bitmaps: [[Float]] = []
        for ch in glyphs {
            var buf = [UInt8](repeating: 255, count: cellW * cellH)
            let ctx = CGContext(data: &buf, width: cellW, height: cellH,
                                bitsPerComponent: 8, bytesPerRow: cellW,
                                space: colorSpace,
                                bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: cellW, height: cellH))
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.setShouldAntialias(true)
            var gc = CGGlyph(0)
            var chars = Array(String(ch).utf16)
            CTFontGetGlyphsForCharacters(f, &chars, &gc, 1)
            var pos = CGPoint(x: 0, y: CTFontGetDescent(f) + CTFontGetLeading(f) / 2)
            CTFontDrawGlyphs(f, &gc, &pos, 1, ctx)
            // Box-downsample cell -> subgrid ink coverage.
            var sub = [Float](repeating: 0, count: Self.subW * Self.subH)
            for sy in 0..<Self.subH {
                let y0 = sy * cellH / Self.subH
                let y1 = max(y0 + 1, (sy + 1) * cellH / Self.subH)
                for sx in 0..<Self.subW {
                    let x0 = sx * cellW / Self.subW
                    let x1 = max(x0 + 1, (sx + 1) * cellW / Self.subW)
                    var sum: Float = 0
                    var cnt: Float = 0
                    for y in y0..<y1 {
                        // CGContext buffer row 0 is the TOP of the cell
                        // when drawn with a flipped default? CoreText draws
                        // bottom-up; buffer row 0 = bottom. Flip so row 0
                        // of the subgrid is the visual top.
                        let by = cellH - 1 - y
                        for x in x0..<x1 {
                            sum += 1 - Float(buf[by * cellW + x]) / 255
                            cnt += 1
                        }
                    }
                    sub[sy * Self.subW + sx] = sum / cnt
                }
            }
            bitmaps.append(sub)
        }
        self.bitmaps = bitmaps
        ink = bitmaps.map { $0.reduce(0, +) / Float($0.count) }
        lum = ink.map { 1 - $0 }
        perceivedLum = transferExponent == 1.0
            ? lum
            : ink.map { Float(pow(Double(1 - $0), transferExponent)) }
        normed = bitmaps.map { b in
            let mean = b.reduce(0, +) / Float(b.count)
            let centered = b.map { $0 - mean }
            let norm = sqrt(centered.reduce(0) { $0 + $1 * $1 })
            return centered.map { $0 / max(norm, 1e-9) }
        }
    }

    /// SF Mono by file: on current macOS the face lives in
    /// /System/Library/Fonts/SFNSMono.ttf but is not registered under a
    /// public PostScript name, so name lookup silently falls back to a
    /// proportional font. Load descriptors from the file; fall back to
    /// Menlo (also an Apple mono) if the file ever moves.
    public static func sfMonoFont() -> CTFont {
        let url = URL(fileURLWithPath: "/System/Library/Fonts/SFNSMono.ttf")
        if let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] {
            // The file carries six weights; measure Regular - the face a
            // text editor would render at default weight.
            let regular = descriptors.first {
                (CTFontCopyPostScriptName(CTFontCreateWithFontDescriptor($0, 12, nil)) as String).hasSuffix("-Regular")
            }
            if let descriptor = regular ?? descriptors.first {
                return CTFontCreateWithFontDescriptor(descriptor, 12, nil)
            }
        }
        return CTFontCreateWithName("Menlo-Regular" as CFString, 12, nil)
    }

    public static func sfMono(transferExponent: Double = 1.0, kind: DictKind = .ascii) -> GlyphDictionary {
        GlyphDictionary(font: sfMonoFont(), glyphs: kind.glyphs, transferExponent: transferExponent)
    }

    /// The braille dictionary: SF Mono has no braille, so ask CoreText
    /// which font it substitutes for a braille string, and measure
    /// THAT font. This is the dictionary braille is actually delivered
    /// in - the one the bench should score against.
    public static func brailleFallback(transferExponent: Double = 1.0) -> GlyphDictionary {
        let base = sfMonoFont()
        let probe = "⣿" as CFString
        let resolved = CTFontCreateForString(base, probe, CFRange(location: 0, length: 1))
        return GlyphDictionary(font: resolved, glyphs: DictKind.braille.glyphs, transferExponent: transferExponent)
    }
}
