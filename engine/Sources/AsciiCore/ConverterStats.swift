import Foundation

extension Converter {
    static func cellStats(rawMeans: [Float], inkPatches: [[Float]], rows: Int, cols: Int, dic: GlyphDictionary,
                          toneRange: (lo: Float, hi: Float)? = nil, dark: Bool = false,
                          toneMap: ToneMap = .stretch) -> CellStats {
        let n = rows * cols
        var means = rawMeans
        let sorted = means.sorted()
        let loP = toneMap == .clip ? 0.10 : 0.02
        let hiP = toneMap == .clip ? 0.90 : 0.995
        let lo = toneRange?.lo ?? sorted[Int(loP * Double(n - 1))]
        let hi = toneRange?.hi ?? sorted[Int(hiP * Double(n - 1))]
        let span = max(hi - lo, 1e-6)
        let lumMin = dic.perceivedLum.min() ?? 0
        let inkMax = dic.ink.max() ?? 1
        means = RowWork.map(n) { i in
            if toneMap == .linear {
                return dark ? rawMeans[i] * inkMax : rawMeans[i]
            }
            var t = min(max((rawMeans[i] - lo) / span, 0), 1)
            if toneMap == .scurve { t = t * t * (3 - 2 * t) }
            return dark ? t * inkMax : lumMin + t * (1 - lumMin)
        }
        let gradients: [(Float,Float,Float)] = RowWork.map(n) { i in
                let r=i/cols,c=i%cols
                let gx = means[r * cols + min(c + 1, cols - 1)] - means[r * cols + max(c - 1, 0)]
                let gy = means[min(r + 1, rows - 1) * cols + c] - means[max(r - 1, 0) * cols + c]
                return (gx,gy,sqrt(gx*gx+gy*gy))
        }
        let gradX=gradients.map {$0.0},gradY=gradients.map {$0.1},mags=gradients.map {$0.2}
        let magSorted = mags.sorted()
        let magScale = magSorted[Int(0.95 * Double(n - 1))] + 1e-9
        let edges = RowWork.map(n) {min(mags[$0] / magScale, 1)}
        return CellStats(means: means, rawMeans: rawMeans, toneLo: lo, toneHi: hi,
                         inkPatches: inkPatches, edges: edges, gradX: gradX, gradY: gradY, rows: rows)
    }

    static func cellStats(grid: [Float], rows: Int, cols: Int, dic: GlyphDictionary,
                          toneRange: (lo: Float, hi: Float)? = nil, dark: Bool = false,
                          toneMap: ToneMap = .stretch) -> CellStats {
        let (rawMeans,inkPatches)=sampleCells(grid:grid,rows:rows,cols:cols,dark:dark)
        return cellStats(rawMeans: rawMeans, inkPatches: inkPatches, rows: rows, cols: cols, dic: dic,
                         toneRange: toneRange, dark: dark, toneMap: toneMap)
    }

    static func sampleCells(grid:[Float],rows:Int,cols:Int,dark:Bool, includePatches:Bool = true) -> ([Float],[[Float]]) {
        let sw = GlyphDictionary.subW, sh = GlyphDictionary.subH
        let gw = cols * sw
        let n = rows * cols
        let sub = sw * sh
        let cells: [(Float,[Float])] = RowWork.map(n) { i in
                let r=i/cols,c=i%cols
                var patch=[Float](repeating:0,count:includePatches ? sub : 0)
                var sum: Float = 0
                for sy in 0..<sh {
                    let base = (r * sh + sy) * gw + c * sw
                    for sx in 0..<sw {
                        let lum = grid[base + sx]
                        // On paper, ink is where the image is dark. On a
                        // dark substrate, the glyph's ink EMITS light:
                        // the shape pattern is where the image is bright.
                        if includePatches { patch[sy * sw + sx] = dark ? lum : 1 - lum }
                        sum += lum
                    }
                }
                return (sum/Float(sub),patch)
        }
        return (cells.map { $0.0 },cells.map { $0.1 })
    }
}
