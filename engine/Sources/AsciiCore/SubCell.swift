import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// F3 - the sub-cell ladder. Each text cell carries several binary
/// sub-pixels: half blocks 1x2, quadrants 2x2, braille 2x4. The
/// binarisation is a control, not a constant - fixed threshold, Otsu,
/// or error diffusion at sub-pixel resolution (the AIC lesson).
public enum SubCellKind: String, CaseIterable {
    case half, quad, braille, sextant, octant
    public var subW: Int { self == .half ? 1 : 2 }
    public var subH: Int {
        switch self {
        case .half: return 2
        case .quad: return 2
        case .braille, .octant: return 4
        case .sextant: return 3
        }
    }
}

public enum Binarize {
    case fixed(Float)
    case otsu
    case floydSteinberg
    case atkinson
    case stucki
    case riemersma
    case blueNoise
}

public enum SubCell {
    static func loadGrid(url: URL, gw: Int, gh: Int, invert: Bool = false) -> [Float]? {
        guard let img = Converter.loadOrientedImage(url: url) else { return nil }
        return loadGrid(image: img, gw: gw, gh: gh, invert: invert)
    }

    static func loadGrid(image img: CGImage, gw: Int, gh: Int, invert: Bool = false) -> [Float]? {
        let key=SamplingCache.Key(img,"subcell",[Double(gw),Double(gh)])
        if let cached:[Float]=SamplingCache.shared.value(for:key) {
            return invert ? RowWork.map(cached.count) {1-cached[$0]} : cached
        }
        guard let px = RowWork.rgba(img, gw, gh) else { return nil }
        var grid = [Float](repeating: 0, count: gw * gh)
        for i in 0..<(gw * gh) {
            let r = Double(px[i * 4]) / 255, g = Double(px[i * 4 + 1]) / 255, b = Double(px[i * 4 + 2]) / 255
            // Sub-cell thresholding works in sRGB (gamma) space, like
            // every tool in the field: the bench showed Otsu on linear
            // luminance piles the threshold into the shadows and starves
            // the dots (braille 0.27, last place). Binarisation is a
            // perceptual decision, so it uses perceptual values.
            grid[i] = Float(0.2126 * r + 0.7152 * g + 0.0722 * b)
        }
        SamplingCache.shared.insert(grid,image:img,key:key,cost:grid.count*4)
        if invert { grid=RowWork.map(grid.count) {1-grid[$0]} }
        return grid
    }

    static func otsuThreshold(_ grid: [Float]) -> Float {
        var hist = [Int](repeating: 0, count: 256)
        for v in grid { hist[min(max(Int(v * 255), 0), 255)] += 1 }
        let total = Float(grid.count)
        var sum: Float = 0
        for i in 0..<256 { sum += Float(i) * Float(hist[i]) }
        var sumB: Float = 0, wB: Float = 0, best: Float = -1, threshold: Float = 0.5
        for i in 0..<256 {
            wB += Float(hist[i])
            if wB == 0 { continue }
            let wF = total - wB
            if wF == 0 { break }
            sumB += Float(i) * Float(hist[i])
            let mB = sumB / wB, mF = (sum - sumB) / wF
            let between = wB * wF * (mB - mF) * (mB - mF)
            if between > best { best = between; threshold = Float(i) / 255 }
        }
        return threshold
    }

    /// Returns ink flags (true = ink) for the whole sub-pixel grid.
    static func binarize(grid: [Float], gw: Int, gh: Int, method: Binarize) -> [Bool] {
        switch method {
        case .fixed(let t):
            return RowWork.map(grid.count) {grid[$0]<t}
        case .otsu:
            let t = otsuThreshold(grid)
            return RowWork.map(grid.count) {grid[$0]<t}
        case .blueNoise:
            return RowWork.map(grid.count) { i in
                grid[i] < BlueNoise.values[((i / gw) % 64) * 64 + (i % gw) % 64]
            }
        case .riemersma:
            guard gw > 0, gh > 0 else { return [] }
            var side = 1
            while side < max(gw, gh) { side *= 2 }
            // Newest error has weight 1; the oldest has weight 1/16.
            let weights = (0..<16).map { pow(Float(1.0 / 16.0), Float($0) / 15) }
            let total = weights.reduce(0, +)
            var errors = [Float](repeating: 0, count: 16)
            var head = 0
            var ink = [Bool](repeating: false, count: grid.count)
            for distance in 0..<(side * side) {
                var x = 0, y = 0, t = distance, scale = 1
                while scale < side {
                    let rx = (t / 2) & 1, ry = (t ^ rx) & 1
                    if ry == 0 {
                        if rx == 1 { x = scale - 1 - x; y = scale - 1 - y }
                        swap(&x, &y)
                    }
                    x += scale * rx; y += scale * ry
                    t /= 4; scale *= 2
                }
                guard x < gw, y < gh else { continue }
                var correction: Float = 0
                for age in 0..<16 { correction += errors[(head + 15 - age) % 16] * weights[age] }
                let i = y * gw + x
                let value = grid[i] + correction / total
                ink[i] = value < 0.5
                errors[head] = value - (ink[i] ? 0 : 1)
                head = (head + 1) % 16
            }
            return ink
        case .floydSteinberg, .atkinson, .stucki:
            let fsTaps: [(Int, Int, Float)] = [(0, 1, 7 / 16), (1, -1, 3 / 16), (1, 0, 5 / 16), (1, 1, 1 / 16)]
            let atkTaps: [(Int, Int, Float)] = [(0, 1, 1 / 8), (0, 2, 1 / 8), (1, -1, 1 / 8), (1, 0, 1 / 8), (1, 1, 1 / 8), (2, 0, 1 / 8)]
            let stuTaps: [(Int, Int, Float)] = [(0, 1, 8 / 42), (0, 2, 4 / 42), (1, -2, 2 / 42), (1, -1, 4 / 42),
                                                (1, 0, 8 / 42), (1, 1, 4 / 42), (1, 2, 2 / 42), (2, -2, 1 / 42),
                                                (2, -1, 2 / 42), (2, 0, 4 / 42), (2, 1, 2 / 42), (2, 2, 1 / 42)]
            let taps: [(Int, Int, Float)]
            switch method {
            case .floydSteinberg: taps = fsTaps
            case .stucki: taps = stuTaps
            default: taps = atkTaps
            }
            var work = grid
            var ink = [Bool](repeating: false, count: grid.count)
            for r in 0..<gh {
                let ltr = r % 2 == 0
                let range: [Int] = ltr ? Array(0..<gw) : Array((0..<gw).reversed())
                for c in range {
                    let i = r * gw + c
                    let v = work[i]
                    let isInk = v < 0.5
                    ink[i] = isInk
                    let err = v - (isInk ? 0 : 1)
                    let fwd = ltr ? 1 : -1
                    for (dr, dc, w) in taps {
                        let rr = r + dr, cc = c + dc * fwd
                        if rr >= 0, rr < gh, cc >= 0, cc < gw {
                            work[rr * gw + cc] += err * w
                        }
                    }
                }
            }
            return ink
        }
    }

    static let quadTable: [Character] = [
        " ", "▘", "▝", "▀", "▖", "▌", "▞", "▛",
        "▗", "▚", "▐", "▜", "▄", "▙", "▟", "█",
    ]

    /// Sextants (U+1FB00 block, Symbols for Legacy Computing): 2x3 dots,
    /// numbered row-major 1,2 / 3,4 / 5,6 - verified against the Unicode
    /// 18.0 chart glyphs and the block's annotations (SEXTANT-12 = upper
    /// one third, -34 = middle, -56 = lower). Mask bit k-1 = dot k; the
    /// enumeration is binary counting, so index = mask - 1. Four masks
    /// unify with existing characters (proposal L2/19-025): 0 = space,
    /// 21 (135) = left half, 42 (246) = right half, 63 = full block.
    /// Sprite terminals (Ghostty, kitty) draw these cell-exact, so the
    /// geometric coverage k/6 is the honest tone model there; font
    /// destinations without the block show tofu - the UI says so.
    public static let sextantTable: [Character] = (0..<64).map { mask in
        switch mask {
        case 0: return " "
        case 21: return "▌"
        case 42: return "▐"
        case 63: return "█"
        default: return Character(UnicodeScalar(0x1FB00 + mask - 1)!)
        }
    }

    /// Octants (2x4 row-major sub-cells, bit sy*2+sx): uses solid block characters
    /// for empty/full/half masks and exact 2x4 Braille fallback for all other patterns
    /// so text renders without tofu on macOS while remaining a 1-to-1 bijection for
    /// geometric `Render.subcellPNG` and proxy round-trips.
    public static let octantTable: [Character] = (0..<256).map { mask in
        switch mask {
        case 0x00: return " "
        case 0x0F: return "▀"
        case 0xF0: return "▄"
        case 0x55: return "▌"
        case 0xAA: return "▐"
        case 0xFF: return "█"
        default:
            var bm = 0
            let dots: [(Int, Int, Int)] = [(0, 0, 0), (0, 1, 1), (0, 2, 2), (1, 0, 3),
                                           (1, 1, 4), (1, 2, 5), (0, 3, 6), (1, 3, 7)]
            for (sx, sy, bit) in dots where mask & (1 << (sy * 2 + sx)) != 0 { bm |= 1 << bit }
            return Character(UnicodeScalar(0x2800 + bm)!)
        }
    }

    /// Advance of the braille fallback glyph over the primary mono advance,
    /// measured through CoreText at equal point size. Destination-dependent
    /// (the primary face sets the line height); SF Mono is the reference.
    public static func brailleAdvanceRatio() -> Double {
        let base = GlyphDictionary.sfMonoFont()
        let size: CGFloat = 100
        let b = CTFontCreateCopyWithAttributes(base, size, nil, nil)
        let fb = CTFontCreateForString(b, "⣿" as CFString, CFRange(location: 0, length: 1))
        var gm: CGGlyph = 0, gb: CGGlyph = 0
        var am = CGSize.zero, ab = CGSize.zero
        CTFontGetGlyphsForCharacters(b, [UniChar(UnicodeScalar("M").value)], &gm, 1)
        CTFontGetAdvancesForGlyphs(b, .default, &gm, &am, 1)
        CTFontGetGlyphsForCharacters(fb, Array("⣿".utf16), &gb, 1)
        CTFontGetAdvancesForGlyphs(fb, .default, &gb, &ab, 1)
        guard ab.width > 0 else { return 1 }
        return Double(am.width / ab.width)
    }

    /// Percentile stretch (2%...99.5%) of ink into 0...1, in place on a
    /// luminance grid - the sub-cell home of the letter engine's gamut map.
    static func gamutStretch(_ grid: [Float]) -> [Float] {
        let ink = RowWork.map(grid.count) {1-grid[$0]}.sorted()
        let lo = ink[max(0, Int(Float(ink.count) * 0.02))]
        let hi = ink[min(ink.count - 1, Int(Float(ink.count) * 0.995))]
        // A flat image has no distribution to stretch; mapping it through
        // a near-zero span would bleach every midtone to white.
        if hi - lo < 1e-4 { return grid }
        let span = hi - lo
        return RowWork.map(grid.count) { i in
            let v=grid[i]
            let t = min(max((1 - v - lo) / span, 0), 1)
            return 1 - t
        }
    }

    /// Where the text will be pasted decides the braille cell geometry,
    /// and the destinations disagree (measured 2026-11-16): CoreText
    /// renders (our PNG/PDF export, the bench, the court) honour the
    /// substitution font's advance; Terminal.app snaps every glyph to the
    /// primary cell grid (paste test: M row 1119 px vs braille row 1115 px
    /// at 80 cells); Ghostty honours the fallback advance (paste test:
    /// 0.749x). So delivery is a control with measured presets, not a
    /// silent constant. The ratio is primaryAdvance / brailleAdvance.
    public enum Delivery: String, CaseIterable {
        case coreText, terminal, ghostty
        public var ratio: Double {
            switch self {
            case .coreText: return SubCell.brailleAdvanceRatio()
            case .terminal: return 1.0
            case .ghostty: return 0.749
            }
        }
    }

    public static func convert(url: URL, cols: Int, kind: SubCellKind,
                               binarize method: Binarize, aspect: Double,
                               delivery: Double = 1.0, invert: Bool = false, art: ArtRecipe? = nil, toneMap: ToneMap = .stretch) -> [String]? {
        guard let img = Converter.loadOrientedImage(url: url) else { return nil }
        return convert(image: img, cols: cols, kind: kind, binarize: method,
                       aspect: aspect, delivery: delivery, invert: invert, art: art, toneMap: toneMap)
    }

    public static func convert(image img: CGImage, cols: Int, kind: SubCellKind,
                               binarize method: Binarize, aspect: Double,
                               delivery: Double = 1.0, invert: Bool = false, art: ArtRecipe? = nil, toneMap: ToneMap = .stretch) -> [String]? {
        let aspect = kind == .braille ? aspect * delivery : aspect
        let rows = max(1, Int((Double(cols) * (Double(img.height) / Double(img.width)) / aspect).rounded()))
        let gw = cols * kind.subW, gh = rows * kind.subH
        guard var grid = loadGrid(image: img, gw: gw, gh: gh, invert: invert) else { return nil }
        // Gamut mapping, the same law the letter engine obeys: stretch the
        // ink percentiles into the achievable range before binarising, so
        // a dark subject spends the whole dot gamut instead of crushing
        // onto full-ink cells (the Otsu slab). With FS the dot fraction
        // then spans the delivered gamut; Otsu is stretch-invariant and
        // stays a bilevel control.
        if toneMap == .stretch || toneMap == .scurve {grid = gamutStretch(grid)}
        else if toneMap == .clip {
            let sorted=grid.sorted(),lo=sorted[Int(Double(grid.count-1)*0.1)],hi=sorted[Int(Double(grid.count-1)*0.9)]
            grid=RowWork.map(grid.count) {min(1,max(0,(grid[$0]-lo)/max(1e-6,hi-lo)))}
        }
        if toneMap == .scurve {grid=RowWork.map(grid.count) {let v=grid[$0];return v*v*(3-2*v)}}
        if let art {grid=RowWork.map(grid.count) {Float(art.tone(Double(grid[$0])))}}
        let ink = binarize(grid: grid, gw: gw, gh: gh, method: method)
        func at(_ cx: Int, _ cy: Int, _ sx: Int, _ sy: Int) -> Bool {
            ink[(cy * kind.subH + sy) * gw + cx * kind.subW + sx]
        }
        let lines: [String] = RowWork.map(rows) { cy in
            var line = ""
            for cx in 0..<cols {
                switch kind {
                case .half:
                    let top = at(cx, cy, 0, 0), bottom = at(cx, cy, 0, 1)
                    line.append(top && bottom ? "█" : top ? "▀" : bottom ? "▄" : " ")
                case .quad:
                    var mask = 0
                    if at(cx, cy, 0, 0) { mask |= 1 }
                    if at(cx, cy, 1, 0) { mask |= 2 }
                    if at(cx, cy, 0, 1) { mask |= 4 }
                    if at(cx, cy, 1, 1) { mask |= 8 }
                    line.append(quadTable[mask])
                case .braille:
                    var mask = 0
                    // Braille dot numbering: (0,0)=1 (0,1)=2 (0,2)=3
                    // (1,0)=4 (1,1)=5 (1,2)=6 (0,3)=7 (1,3)=8.
                    let dots: [(Int, Int, Int)] = [(0, 0, 0), (0, 1, 1), (0, 2, 2), (1, 0, 3),
                                                   (1, 1, 4), (1, 2, 5), (0, 3, 6), (1, 3, 7)]
                    for (sx, sy, bit) in dots where at(cx, cy, sx, sy) {
                        mask |= 1 << bit
                    }
                    // Blank is U+2800 BRAILLE PATTERN BLANK, never a space:
                    // the grid must survive copy-paste intact.
                    line.append(Character(UnicodeScalar(0x2800 + mask)!))
                case .sextant:
                    var mask = 0
                    for sy in 0..<3 {
                        for sx in 0..<2 where at(cx, cy, sx, sy) {
                            mask |= 1 << (sy * 2 + sx)
                        }
                    }
                    line.append(sextantTable[mask])
                case .octant:
                    var mask = 0
                    for sy in 0..<4 {
                        for sx in 0..<2 where at(cx, cy, sx, sy) {
                            mask |= 1 << (sy * 2 + sx)
                        }
                    }
                    line.append(octantTable[mask])
                }
            }
            return line
        }
        return lines
    }

    /// Reverse of the emit tables: character -> sub-pixel mask, nil when
    /// the character does not belong to the dialect.
    public static func mask(of ch: Character, kind: SubCellKind) -> Int? {
        switch kind {
        case .half:
            switch ch {
            case " ": return 0
            case "▀": return 1
            case "▄": return 2
            case "█": return 3
            default: return nil
            }
        case .quad: return quadTable.firstIndex(of: ch)
        case .braille:
            guard ch.unicodeScalars.count == 1, let s = ch.unicodeScalars.first,
                  (0x2800...0x28FF).contains(s.value) else { return nil }
            return Int(s.value - 0x2800)
        case .sextant: return sextantTable.firstIndex(of: ch)
        case .octant: return octantTable.firstIndex(of: ch)
        }
    }

    public static func inked(kind: SubCellKind, mask: Int, sx: Int, sy: Int) -> Bool {
        switch kind {
        case .half, .quad, .sextant, .octant:
            return mask & (1 << (sy * kind.subW + sx)) != 0
        case .braille:
            let dots: [(Int, Int, Int)] = [(0, 0, 0), (0, 1, 1), (0, 2, 2), (1, 0, 3),
                                           (1, 1, 4), (1, 2, 5), (0, 3, 6), (1, 3, 7)]
            for (x, y, b) in dots where x == sx && y == sy { return mask & (1 << b) != 0 }
            return false
        }
    }

    public static func character(kind: SubCellKind, mask: Int) -> Character {
        switch kind {
        case .half: return mask == 3 ? "█" : mask == 1 ? "▀" : mask == 2 ? "▄" : " "
        case .quad: return quadTable[mask]
        case .braille: return Character(UnicodeScalar(0x2800 + mask)!)
        case .sextant: return sextantTable[mask]
        case .octant: return octantTable[mask]
        }
    }

    /// A6 raster proxy: one exact pixel per sub-dot (scaled by `dot`),
    /// black = ink on white. Edit it in any paint app and re-import:
    /// an unedited proxy reproduces the identical grid (test-proven).
    /// Exact only for binary dialects - letters have no pixel truth.
    public static func proxyPNG(lines: [String], kind: SubCellKind, dot: Int = 8) -> Data? {
        let cols = lines.map(\.count).max() ?? 0
        guard cols > 0, !lines.isEmpty, dot > 0 else { return nil }
        let gw = cols * kind.subW, gh = lines.count * kind.subH
        var lum = [Float](repeating: 1, count: gw * gh)
        for (r, line) in lines.enumerated() {
            for (c, ch) in line.enumerated() {
                guard let m = mask(of: ch, kind: kind) else { return nil }
                for sy in 0..<kind.subH {
                    for sx in 0..<kind.subW where inked(kind: kind, mask: m, sx: sx, sy: sy) {
                        lum[(r * kind.subH + sy) * gw + c * kind.subW + sx] = 0
                    }
                }
            }
        }
        guard let small = Render.grayPNG(luminance: lum, width: gw, height: gh),
              let src = CGImageSourceCreateWithData(small as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let W = gw * dot, H = gh * dot
        var px = [UInt8](repeating: 255, count: W * H * 4)
        guard let ctx = CGContext(data: &px, width: W, height: H, bitsPerComponent: 8,
                                  bytesPerRow: W * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        guard let out = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, out, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Re-import an edited proxy at the ORIGINAL grid dimensions.
    /// Nearest-neighbour resample to one pixel per dot, threshold at 0.5.
    public static func fromProxy(url: URL, kind: SubCellKind, cols: Int, rows: Int) -> [String]? {
        guard cols > 0, rows > 0,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let gw = cols * kind.subW, gh = rows * kind.subH
        guard let px = RowWork.rgba(img, gw, gh, white: true, smooth: false) else { return nil }
        var lines: [String] = []
        for r in 0..<rows {
            var line = ""
            for c in 0..<cols {
                var mask = 0
                for sy in 0..<kind.subH {
                    for sx in 0..<kind.subW {
                        let p = ((r * kind.subH + sy) * gw + c * kind.subW + sx) * 4
                        let lum = (Double(px[p]) + Double(px[p + 1]) + Double(px[p + 2])) / (3 * 255)
                        if lum < 0.5 { mask |= 1 << (sy * kind.subW + sx) }
                    }
                }
                // Braille masks are dot-numbered, not row-major: rebuild
                // through the same table the emitter uses.
                if kind == .braille {
                    var bm = 0
                    let dots: [(Int, Int, Int)] = [(0, 0, 0), (0, 1, 1), (0, 2, 2), (1, 0, 3),
                                                   (1, 1, 4), (1, 2, 5), (0, 3, 6), (1, 3, 7)]
                    for (sx, sy, bit) in dots where mask & (1 << (sy * 2 + sx)) != 0 { bm |= 1 << bit }
                    mask = bm
                }
                line.append(character(kind: kind, mask: mask))
            }
            lines.append(line)
        }
        return lines
    }
}
