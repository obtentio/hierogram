import Foundation
import Accelerate

extension Converter {
    /// Shape cost per cell per glyph (flat row-major n x glyphCount):
    /// (1 - best cosine over small shifts) / 2.
    /// Uses Accelerate BLAS sgemm so 300x200+ grids stay live-preview fast.
    static func shapeCostsFlat(stats: CellStats, dic: GlyphDictionary) -> [Float] {
        let sw = GlyphDictionary.subW, sh = GlyphDictionary.subH
        let sub = sw * sh
        let glyphCount = dic.glyphs.count
        let n = stats.means.count
        guard n > 0, glyphCount > 0, stats.inkPatches.count == n else {
            return [Float](repeating: 0, count: n * glyphCount)
        }
        // Pack dic.normed into row-major (glyphCount x sub) once.
        var gMat = [Float](repeating: 0, count: glyphCount * sub)
        for g in 0..<glyphCount {
            let gn = dic.normed[g]
            let base = g * sub
            for k in 0..<sub { gMat[base + k] = gn[k] }
        }
        let shifts = [(0, 0), (0, 1), (0, -1), (2, 0), (-2, 0)]
        var best = [Float](repeating: -1, count: n * glyphCount)
        var pMat = [Float](repeating: 0, count: n * sub)
        var dots = [Float](repeating: 0, count: n * glyphCount)
        var zeroRow = [Bool](repeating: false, count: n)
        for (dy, dx) in shifts {
            pMat.withUnsafeMutableBufferPointer { packed in
            zeroRow.withUnsafeMutableBufferPointer { zeros in
            RowWork.bands(n) { range in for i in range {
                let patch = stats.inkPatches[i]
                let rowBase = i * sub
                var sum: Float = 0
                for y in 0..<sh {
                    let srcY = ((y - dy) % sh + sh) % sh
                    for x in 0..<sw {
                        let srcX = ((x - dx) % sw + sw) % sw
                        let v = patch[srcY * sw + srcX]
                        packed[rowBase + y * sw + x] = v
                        sum += v
                    }
                }
                let mean = sum / Float(sub)
                var normSq: Float = 0
                for k in 0..<sub {
                    let d = packed[rowBase + k] - mean
                    packed[rowBase + k] = d
                    normSq += d * d
                }
                let norm = sqrt(normSq)
                if norm < 1e-9 {
                    zeros[i] = true
                    for k in 0..<sub { packed[rowBase + k] = 0 }
                } else {
                    zeros[i] = false
                    let inv = 1 / norm
                    for k in 0..<sub { packed[rowBase + k] *= inv }
                }
            }
            }}}
            // dots (n x glyphCount) = pMat (n x sub) * gMat^T (sub x glyphCount)
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans,
                        Int32(n), Int32(glyphCount), Int32(sub),
                        1.0, pMat, Int32(sub),
                        gMat, Int32(sub),
                        0.0, &dots, Int32(glyphCount))
            best.withUnsafeMutableBufferPointer { output in
                RowWork.bands(n) { range in for i in range where !zeroRow[i] {
                    let base=i*glyphCount
                    for g in 0..<glyphCount {let d=dots[base+g];if d>output[base+g] {output[base+g]=d}}
                }}
            }
        }
        best = RowWork.map(best.count) {(1-best[$0])*0.5}
        return best
    }

    /// Shape cost per cell per glyph: (1 - best cosine over small shifts) / 2.
    static func shapeCosts(stats: CellStats, dic: GlyphDictionary) -> [[Float]] {
        let flat = shapeCostsFlat(stats: stats, dic: dic)
        let glyphCount = dic.glyphs.count
        let n = stats.means.count
        return (0..<n).map { i in Array(flat[(i * glyphCount)..<((i + 1) * glyphCount)]) }
    }

    /// Evenly spaced indices across the target's luminance order - the
    /// monotone ladder the fill channel restricts smooth regions to.
    static func rampLadder(target: [Float], count: Int = 16) -> [Int] {
        let order = target.enumerated().sorted { $0.element < $1.element }.map { $0.offset }
        guard order.count > count else { return order }
        return (0..<count).map { order[$0 * (order.count - 1) / (count - 1)] }
    }
}
