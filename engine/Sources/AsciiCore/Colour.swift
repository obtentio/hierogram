import CoreGraphics
import Foundation
import ImageIO

/// Colour conversion, F1 in REA-FEATURES.md.
///
/// The method, re-derived: choose each cell's glyph by tone+shape as
/// the mono engine does; then solve the cell's two colours from the
/// glyph's own measured bitmap - the pixels the glyph inks vote for
/// the foreground, the rest for the background (median, for
/// robustness). Colour error, where modes need it (palette snap), is
/// measured in OKLab, the perceptual space of this stack.
public struct ColourCell {
    public let glyph: Character
    public func replacingGlyph(_ glyph: Character) -> ColourCell { ColourCell(glyph:glyph,fg:fg,bg:bg) }
    public let fg: (r: UInt8, g: UInt8, b: UInt8)
    public let bg: (r: UInt8, g: UInt8, b: UInt8)
}

public enum ColourMode: String, CaseIterable {
    case source      // per-cell fg/bg from the partition
    case ansi16      // fg/bg snapped to the ANSI 16 palette
    case ansi256     // fg/bg snapped to the xterm 256 palette
    case duotone     // fg/bg interpolated between two chosen colours by tone
    case palette     // fg/bg snapped to a user-supplied palette
}

public enum ColourStyle: String, CaseIterable {
    case glyphInk    // glyph carries structure; ink/background partition colours
    case cellFill    // whole cell = mean colour; glyph picked for contrast
}

public enum OKLab {
    public static func fromSRGB(_ r: Double, _ g: Double, _ b: Double) -> (l: Double, a: Double, b: Double) {
        func lin(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        let R = lin(r), G = lin(g), B = lin(b)
        let l = 0.4122214708 * R + 0.5363325363 * G + 0.0514459929 * B
        let m = 0.2119034982 * R + 0.6806995451 * G + 0.1073969566 * B
        let s = 0.0883024619 * R + 0.2817188376 * G + 0.6299787005 * B
        let l3 = cbrt(l), m3 = cbrt(m), s3 = cbrt(s)
        return (0.2104542553 * l3 + 0.7936177850 * m3 - 0.0040720468 * s3,
                1.9779984951 * l3 - 2.4285922050 * m3 + 0.4505937099 * s3,
                0.0259040371 * l3 + 0.7827717662 * m3 - 0.8086757660 * s3)
    }
    public static func distance2(_ x: (l: Double, a: Double, b: Double),
                                 _ y: (l: Double, a: Double, b: Double)) -> Double {
        let dl = x.l - y.l, da = x.a - y.a, db = x.b - y.b
        return dl * dl + da * da + db * db
    }
}

public enum Palettes {
    public static let ansi16: [(r: UInt8, g: UInt8, b: UInt8)] = [
        (0, 0, 0), (170, 0, 0), (0, 170, 0), (170, 85, 0),
        (0, 0, 170), (170, 0, 170), (0, 170, 170), (170, 170, 170),
        (85, 85, 85), (255, 85, 85), (85, 255, 85), (255, 255, 85),
        (85, 85, 255), (255, 85, 255), (85, 255, 255), (255, 255, 255),
    ]
    public static let ansi256: [(r: UInt8, g: UInt8, b: UInt8)] = {
        var out = ansi16
        let steps: [UInt8] = [0, 95, 135, 175, 215, 255]
        for r in steps {
            for g in steps {
                for b in steps { out.append((r, g, b)) }
            }
        }
        for i in 0..<24 { let v = UInt8(8 + i * 10); out.append((v, v, v)) }
        return out
    }()
    public static func snap(_ c: (r: UInt8, g: UInt8, b: UInt8),
                            to palette: [(r: UInt8, g: UInt8, b: UInt8)]) -> (r: UInt8, g: UInt8, b: UInt8) {
        let target = OKLab.fromSRGB(Double(c.r) / 255, Double(c.g) / 255, Double(c.b) / 255)
        var best = palette[0], bestD = Double.greatestFiniteMagnitude
        for p in palette {
            let d = OKLab.distance2(target, OKLab.fromSRGB(Double(p.r) / 255, Double(p.g) / 255, Double(p.b) / 255))
            if d < bestD { bestD = d; best = p }
        }
        return best
    }

    /// "#rgb", "#rrggbb", "rrggbb" — comma/space/newline separated list.
    /// Invalid entries are skipped; an all-invalid list yields nil.
    public static func parse(hexList: String) -> [(r: UInt8, g: UInt8, b: UInt8)]? {
        var out: [(r: UInt8, g: UInt8, b: UInt8)] = []
        for token in hexList.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" || $0 == "\t" || $0 == ";" }) {
            var hex = String(token)
            if hex.hasPrefix("#") { hex.removeFirst() }
            if hex.count == 3 {
                hex = hex.map { "\($0)\($0)" }.joined()
            }
            guard hex.count == 6, let v = UInt32(hex, radix: 16) else { continue }
            out.append((UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)))
        }
        return out.isEmpty ? nil : out
    }

    /// Lospec palette JSON: {"colors": ["rrggbb", ...]} (hex without #).
    public static func parseLospec(json: Data) -> [(r: UInt8, g: UInt8, b: UInt8)]? {
        guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let colors = obj["colors"] as? [String] else { return nil }
        return parse(hexList: colors.joined(separator: ","))
    }

    /// The palette entry most readable on `bg` — max OKLab lightness gap,
    /// chroma distance as tiebreak.
    public static func contrastPick(on bg: (r: UInt8, g: UInt8, b: UInt8),
                                    from palette: [(r: UInt8, g: UInt8, b: UInt8)]) -> (r: UInt8, g: UInt8, b: UInt8) {
        let target = OKLab.fromSRGB(Double(bg.r) / 255, Double(bg.g) / 255, Double(bg.b) / 255)
        var best = palette[0], bestScore = -Double.greatestFiniteMagnitude
        for p in palette {
            let lab = OKLab.fromSRGB(Double(p.r) / 255, Double(p.g) / 255, Double(p.b) / 255)
            let score = abs(lab.l - target.l) * 2 + sqrt(OKLab.distance2(lab, target))
            if score > bestScore { bestScore = score; best = p }
        }
        return best
    }
}

public enum ColourConverter {
    /// Load the image as sRGB channel grids on the hi-res sampling grid.
    static func loadRGB(url: URL, cols: Int, aspect: Double)
        -> (r: [Float], g: [Float], b: [Float], rows: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let img = Converter.oriented(raw, orientation: Converter.exifOrientation(src))
        return loadRGB(image: img, cols: cols, aspect: aspect)
    }

    static func loadRGB(image img: CGImage, cols: Int, aspect: Double)
        -> (r: [Float], g: [Float], b: [Float], rows: Int)? {
        let w = img.width, h = img.height
        let rows = max(1, Int((Double(cols) * (Double(h) / Double(w)) / aspect).rounded()))
        let gw = cols * GlyphDictionary.subW, gh = rows * GlyphDictionary.subH
        let key=SamplingCache.Key(img,"rgb",[Double(cols),aspect])
        if let cached:([Float],[Float],[Float])=SamplingCache.shared.value(for:key) {return(cached.0,cached.1,cached.2,rows)}
        guard let px = RowWork.rgba(img, gw, gh) else { return nil }
        var R = [Float](repeating: 0, count: gw * gh)
        var G = [Float](repeating: 0, count: gw * gh)
        var B = [Float](repeating: 0, count: gw * gh)
        for i in 0..<(gw * gh) {
            R[i] = Float(px[i * 4]) / 255
            G[i] = Float(px[i * 4 + 1]) / 255
            B[i] = Float(px[i * 4 + 2]) / 255
        }
        SamplingCache.shared.insert((R,G,B),image:img,key:key,cost:gw*gh*12)
        return (R, G, B, rows)
    }

    static func median(_ xs: [Float]) -> Float {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted()
        return s[s.count / 2]
    }

    /// Convert with colour. Glyph choice reuses the mono engine's tone
    /// path (proven by the bench); colour is then solved per cell.
    /// Duotone colours are sRGB pairs (dark, light).
    public static func convert(url: URL, cols: Int, dic: GlyphDictionary,
                               mode: ColourMode,
                               duotone: ((r: UInt8, g: UInt8, b: UInt8), (r: UInt8, g: UInt8, b: UInt8))? = nil,
                               palette: [(r: UInt8, g: UInt8, b: UInt8)]? = nil,
                               style: ColourStyle = .glyphInk,
                               aspectOverride: Double? = nil)
        -> (cells: [[ColourCell]], rows: Int)? {
        guard let mono = Converter.convert(url: url, cols: cols, mode: .tone, dic: dic,
                                           aspectOverride: aspectOverride) else { return nil }
        return convert(url: url, cols: cols, dic: dic, mode: mode, duotone: duotone, palette: palette, style: style,
                       aspectOverride: aspectOverride, mono: mono)
    }

    /// Colour for one in-memory image (live preview / GIF frames) with a ready mono.
    public static func convert(image: CGImage, cols: Int, dic: GlyphDictionary,
                               mode: ColourMode,
                               duotone: ((r: UInt8, g: UInt8, b: UInt8), (r: UInt8, g: UInt8, b: UInt8))? = nil,
                               palette: [(r: UInt8, g: UInt8, b: UInt8)]? = nil,
                               style: ColourStyle = .glyphInk,
                               aspectOverride: Double? = nil,
                               mono: AsciiResult)
        -> (cells: [[ColourCell]], rows: Int)? {
        guard let (R, G, B, rows) = loadRGB(image: image, cols: cols, aspect: aspectOverride ?? dic.aspect) else { return nil }
        return solve(R: R, G: G, B: B, rows: rows, cols: cols, dic: dic, mode: mode, duotone: duotone, palette: palette, style: style, mono: mono)
    }

    /// Colour for a glyph choice the caller already made (same mode,
    /// dither and prep as the mono result it will be shown beside).
    public static func convert(url: URL, cols: Int, dic: GlyphDictionary,
                               mode: ColourMode,
                               duotone: ((r: UInt8, g: UInt8, b: UInt8), (r: UInt8, g: UInt8, b: UInt8))? = nil,
                               palette: [(r: UInt8, g: UInt8, b: UInt8)]? = nil,
                               style: ColourStyle = .glyphInk,
                               aspectOverride: Double? = nil,
                               mono: AsciiResult)
        -> (cells: [[ColourCell]], rows: Int)? {
        guard let (R, G, B, rows) = loadRGB(url: url, cols: cols, aspect: aspectOverride ?? dic.aspect) else { return nil }
        return solve(R: R, G: G, B: B, rows: rows, cols: cols, dic: dic, mode: mode, duotone: duotone, palette: palette, style: style, mono: mono)
    }

    static func solve(R: [Float], G: [Float], B: [Float], rows: Int, cols: Int, dic: GlyphDictionary,
                      mode: ColourMode,
                      duotone: ((r: UInt8, g: UInt8, b: UInt8), (r: UInt8, g: UInt8, b: UInt8))?,
                      palette: [(r: UInt8, g: UInt8, b: UInt8)]?,
                      style: ColourStyle,
                      mono: AsciiResult)
        -> (cells: [[ColourCell]], rows: Int)? {
        let sw = GlyphDictionary.subW, sh = GlyphDictionary.subH, gw = cols * sw
        let activePalette: [(r: UInt8, g: UInt8, b: UInt8)]? = {
            switch mode {
            case .ansi16: return Palettes.ansi16
            case .ansi256: return Palettes.ansi256
            case .palette: return palette
            case .source, .duotone: return nil
            }
        }()
        if mode == .palette && (palette == nil || palette!.isEmpty) { return nil }
        let out:[[ColourCell]]=RowWork.map(rows) { r in
            var line: [ColourCell] = []
            for c in 0..<cols {
                let gi = mono.chosen[r * cols + c]
                let bm = dic.bitmaps[gi]
                var fgR: [Float] = [], fgG: [Float] = [], fgB: [Float] = []
                var bgR: [Float] = [], bgG: [Float] = [], bgB: [Float] = []
                for sy in 0..<sh {
                    let base = (r * sh + sy) * gw + c * sw
                    for sx in 0..<sw {
                        let p = base + sx
                        if bm[sy * sw + sx] > 0.5 {
                            fgR.append(R[p]); fgG.append(G[p]); fgB.append(B[p])
                        } else {
                            bgR.append(R[p]); bgG.append(G[p]); bgB.append(B[p])
                        }
                    }
                }
                func u8(_ x: Float) -> UInt8 { UInt8(min(max(x, 0), 1) * 255) }
                var fg = (r: u8(median(fgR)), g: u8(median(fgG)), b: u8(median(fgB)))
                var bg = (r: u8(median(bgR)), g: u8(median(bgG)), b: u8(median(bgB)))
                if fgR.isEmpty { fg = bg }   // space: no ink, one colour
                if bgR.isEmpty { bg = fg }
                if style == .cellFill {
                    let allR = fgR + bgR, allG = fgG + bgG, allB = fgB + bgB
                    var mean = (r: u8(allR.reduce(0, +) / Float(max(allR.count, 1))),
                                g: u8(allG.reduce(0, +) / Float(max(allG.count, 1))),
                                b: u8(allB.reduce(0, +) / Float(max(allB.count, 1))))
                    if let pal = activePalette { mean = Palettes.snap(mean, to: pal) }
                    bg = mean
                    fg = Palettes.contrastPick(on: mean, from: activePalette ?? [(0, 0, 0), (255, 255, 255)])
                    line.append(ColourCell(glyph: dic.glyphs[gi], fg: fg, bg: bg))
                    continue
                }
                switch mode {
                case .source:
                    break
                case .ansi16, .ansi256, .palette:
                    if let pal = activePalette {
                        fg = Palettes.snap(fg, to: pal)
                        bg = Palettes.snap(bg, to: pal)
                    }
                case .duotone:
                    if let (dark, light) = duotone {
                        // Tone of the cell picks its place on the ramp;
                        // fg takes the cell's dark-side colour, bg its light.
                        let lum = dic.perceivedLum[gi]
                        func mix(_ a: UInt8, _ b: UInt8, _ t: Double) -> UInt8 {
                            UInt8(Double(a) + (Double(b) - Double(a)) * t)
                        }
                        let t = Double(1 - lum)
                        fg = (mix(light.r, dark.r, t), mix(light.g, dark.g, t), mix(light.b, dark.b, t))
                        bg = light
                    }
                }
                line.append(ColourCell(glyph: dic.glyphs[gi], fg: fg, bg: bg))
            }
            return line
        }
        return (out, rows)
    }
}
