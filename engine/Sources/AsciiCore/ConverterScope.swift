import Foundation

extension Converter {
    /// Stage x-rays: what the engine saw, as PNG data. Takes the SAME
    /// controls as conversion - an x-ray of different settings than the
    /// result beside it would be a lie (the stale-cache lesson).
    public static func stages(url: URL, cols: Int, mode: ConvertMode, dic: GlyphDictionary,
                              dither: Dither? = nil,
                              weights: (r: Double, g: Double, b: Double) = (0.2126, 0.7152, 0.0722),
                              paper: Double = 0, unsharp: Float = 0, dark: Bool = false,
                              toneMap: ToneMap = .stretch, invert: Bool = false,
                              fill: Bool = false, budget: Int = 0, aspectOverride: Double? = nil)
        -> (toneField: Data, edgeMap: Data, glyphMap: Data)? {
        guard let (grid, rows) = loadLinearGrid(url: url, cols: cols, aspect: aspectOverride ?? dic.aspect,
                                                weights: weights, paper: paper, unsharp: unsharp,
                                                invert: invert) else { return nil }
        let stats = cellStats(grid: grid, rows: rows, cols: cols, dic: dic, dark: dark, toneMap: toneMap)
        let result = convert(stats: stats, cols: cols, mode: mode, dic: dic, dither: dither,
                             dark: dark, fill: fill, budget: budget)
        let sw = GlyphDictionary.subW, sh = GlyphDictionary.subH
        let w = cols * sw, h = rows * sh
        var tone = [Float](repeating: 0, count: w * h)
        var edge = [Float](repeating: 0, count: w * h)
        var glyph = [Float](repeating: 0, count: w * h)
        for r in 0..<rows {
            for c in 0..<cols {
                let i = r * cols + c
                let bm = dic.bitmaps[result.chosen[i]]
                for sy in 0..<sh {
                    for sx in 0..<sw {
                        let p = (r * sh + sy) * w + c * sw + sx
                        tone[p] = stats.means[i]
                        edge[p] = stats.edges[i]
                        glyph[p] = 1 - bm[sy * sw + sx]
                    }
                }
            }
        }
        guard let t = Render.grayPNG(luminance: tone, width: w, height: h),
              let e = Render.grayPNG(luminance: edge, width: w, height: h),
              let g = Render.grayPNG(luminance: glyph, width: w, height: h) else { return nil }
        return (t, e, g)
    }

    /// C2 Scope: three per-cell defect layers, computed from the same
    /// stats conversion used. Witnesses, not judges - they localize where
    /// a control could change the picture; the court still decides.
    /// - clipping: raw tone outside the stretch window (physics fighting).
    /// - banding: a run of >= 6 identical glyphs through a smooth region
    ///   (edge < 0.15) - contouring the dither failed to break.
    /// - peaking: edge strength > 0.85 - structure finer than this grid
    ///   and dialect can carry; raise columns or sharpen.
    public static func scope(stats: CellStats, chosen: [Int], cols: Int,
                             toneMap: ToneMap = .stretch) -> (clipping: [Float], banding: [Float], peaking: [Float]) {
        let n = stats.means.count
        let rows = stats.rows
        var clipping = [Float](repeating: 0, count: n)
        var banding = [Float](repeating: 0, count: n)
        var peaking = [Float](repeating: 0, count: n)
        if toneMap != .linear {
            for i in 0..<n where stats.rawMeans[i] < stats.toneLo || stats.rawMeans[i] > stats.toneHi {
                clipping[i] = 1
            }
        }
        for r in 0..<rows {
            var c = 0
            while c < cols {
                var end = c
                while end + 1 < cols, chosen[r * cols + end + 1] == chosen[r * cols + c] { end += 1 }
                let run = end - c + 1
                if run >= 6 {
                    var smooth = true
                    for k in c...end where stats.edges[r * cols + k] >= 0.15 { smooth = false }
                    if smooth {
                        for k in c...end { banding[r * cols + k] = 1 }
                    }
                }
                c = end + 1
            }
        }
        for i in 0..<n where stats.edges[i] > 0.85 { peaking[i] = 1 }
        return (clipping, banding, peaking)
    }
}
