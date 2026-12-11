import CoreGraphics
import Foundation

/// Conversion is halftoning with glyph-shaped dots: measure the font,
/// tone-map the image into the dictionary's achievable gamut, choose each
/// cell's glyph by tone + shape cost, diffuse the tone residual.
public enum Converter {
    static let rampString = "$@B%8&WM#*oahkbdpqwmZO0QLCJUYXzcvunxrjft/\\|()1{}[]?-_+~<>i!lI;:,\"^`'. "

    public static func convert(url: URL, cols: Int, mode: ConvertMode, dic: GlyphDictionary,
                               dither: Dither? = nil,
                               weights: (r: Double, g: Double, b: Double) = (0.2126, 0.7152, 0.0722),
                               paper: Double = 0,
                               unsharp: Float = 0,
                               toneRange: (lo: Float, hi: Float)? = nil,
                               dark: Bool = false,
                               toneMap: ToneMap = .stretch,
                               invert: Bool = false,
                               fill: Bool = false,
                               budget: Int = 0,
                               aspectOverride: Double? = nil) -> AsciiResult? {
        convertDetailed(url: url, cols: cols, mode: mode, dic: dic, dither: dither, weights: weights,
                        paper: paper, unsharp: unsharp, toneRange: toneRange, dark: dark,
                        toneMap: toneMap, invert: invert, fill: fill, budget: budget,
                        aspectOverride: aspectOverride)?.result
    }

    /// Conversion plus the exact stats it used - the workbench popover
    /// and the Scope overlay read these, never a re-derivation.
    /// fill: smooth regions (edge < 0.25) draw only from a monotone
    /// luminance ladder of the dictionary; detail keeps the full set.
    /// budget: hard per-glyph repetition cap (craft inventories); 0 = off.
    /// When the inventory runs dry the constraint relaxes for the
    /// remaining cells - a partial picture beats an empty one, and the
    /// census shows what was spent.
    public static func convertDetailed(url: URL, cols: Int, mode: ConvertMode, dic: GlyphDictionary,
                                       dither: Dither? = nil,
                                       weights: (r: Double, g: Double, b: Double) = (0.2126, 0.7152, 0.0722),
                                       paper: Double = 0,
                                       unsharp: Float = 0,
                                       toneRange: (lo: Float, hi: Float)? = nil,
                                       dark: Bool = false,
                                       toneMap: ToneMap = .stretch,
                                       invert: Bool = false,
                                       fill: Bool = false,
                                       budget: Int = 0,
                                       aspectOverride: Double? = nil, art: ArtRecipe? = nil) -> (result: AsciiResult, stats: CellStats)? {
        guard let img = loadOrientedImage(url: url) else { return nil }
        return convertDetailed(image: img, cols: cols, mode: mode, dic: dic, dither: dither, weights: weights,
                               paper: paper, unsharp: unsharp, toneRange: toneRange, dark: dark,
                               toneMap: toneMap, invert: invert, fill: fill, budget: budget,
                               aspectOverride: aspectOverride, art: art)
    }

    /// Detailed conversion from a cached in-memory CGImage (SourceNode).
    /// High-res tone-only grids (>15k cells, unsharp == 0) sample directly
    /// at cell resolution instead of allocating a 10x20 subgrid.
    public static func convertDetailed(image img: CGImage, cols: Int, mode: ConvertMode, dic: GlyphDictionary,
                                       dither: Dither? = nil,
                                       weights: (r: Double, g: Double, b: Double) = (0.2126, 0.7152, 0.0722),
                                       paper: Double = 0,
                                       unsharp: Float = 0,
                                       toneRange: (lo: Float, hi: Float)? = nil,
                                       dark: Bool = false,
                                       toneMap: ToneMap = .stretch,
                                       invert: Bool = false,
                                       fill: Bool = false,
                                       budget: Int = 0,
                                       aspectOverride: Double? = nil, art: ArtRecipe? = nil) -> (result: AsciiResult, stats: CellStats)? {
        let aspect = aspectOverride ?? dic.aspect
        let estRows = max(1, Int((Double(cols) * (Double(img.height) / Double(img.width)) / aspect).rounded()))
        let needsPatches = mode == .full || mode == .polish || unsharp > 0
        var stats: CellStats
        if !needsPatches && cols * estRows > 15_000 {
            guard let (rawMeans, rows) = loadCellMeans(image: img, cols: cols, aspect: aspect,
                                                       weights: weights, paper: paper, invert: invert) else { return nil }
            stats = cellStats(rawMeans: rawMeans, inkPatches: [], rows: rows, cols: cols, dic: dic,
                              toneRange: toneRange, dark: dark, toneMap: toneMap)
        } else {
            let key=SamplingCache.Key(img,"patches",[Double(cols),aspect,weights.r,weights.g,weights.b,paper,Double(unsharp),invert ? 1 : 0,dark ? 1 : 0])
            let sampled: ([Float],[[Float]])
            if let cached:([Float],[[Float]])=SamplingCache.shared.value(for:key) {sampled=cached}
            else {
                guard let (grid,rows)=loadLinearGrid(image:img,cols:cols,aspect:aspect,weights:weights,paper:paper,unsharp:unsharp,invert:invert) else {return nil}
                sampled=sampleCells(grid:grid,rows:rows,cols:cols,dark:dark)
                SamplingCache.shared.insert(sampled,image:img,key:key,cost:sampled.0.count*(4+GlyphDictionary.subW*GlyphDictionary.subH*4+32))
            }
            stats=cellStats(rawMeans:sampled.0,inkPatches:sampled.1,rows:estRows,cols:cols,dic:dic,toneRange:toneRange,dark:dark,toneMap:toneMap)
        }
        if let art {
            stats = CellStats(means: RowWork.map(stats.means.count) { Float(art.tone(Double(stats.means[$0]),dark:dark)) }, rawMeans: stats.rawMeans,
                              toneLo: stats.toneLo, toneHi: stats.toneHi, inkPatches: stats.inkPatches,
                              edges: stats.edges, gradX: stats.gradX, gradY: stats.gradY, rows: stats.rows)
        }
        let result = convert(stats: stats, cols: cols, mode: mode, dic: dic, dither: dither,
                             dark: dark, fill: fill, budget: budget)
        return (result, stats)
    }

    /// Convert an in-memory image (GIF frames ride this path).
    public static func convert(image: CGImage, cols: Int, mode: ConvertMode, dic: GlyphDictionary,
                               toneRange: (lo: Float, hi: Float)? = nil,
                               toneMap: ToneMap = .stretch, invert: Bool = false) -> AsciiResult? {
        guard let (grid, rows) = loadLinearGrid(image: image, cols: cols, aspect: dic.aspect,
                                                invert: invert) else { return nil }
        let stats = cellStats(grid: grid, rows: rows, cols: cols, dic: dic, toneRange: toneRange, toneMap: toneMap)
        return convert(stats: stats, cols: cols, mode: mode, dic: dic)
    }

    /// Percentile tone range of an image (for pinning a shared range,
    /// e.g. across GIF frames).
    public static func toneRange(url: URL, cols: Int, dic: GlyphDictionary) -> (lo: Float, hi: Float)? {
        guard let (grid, rows) = loadLinearGrid(url: url, cols: cols, aspect: dic.aspect) else { return nil }
        // Percentiles of the raw (unstretched) cell means.
        let (raw, _) = sampleCells(grid: grid, rows: rows, cols: cols, dark: false, includePatches: false)
        let sorted = raw.sorted()
        return (sorted[Int(0.02 * Double(raw.count - 1))], sorted[Int(0.995 * Double(raw.count - 1))])
    }

}
