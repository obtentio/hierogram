import Foundation

extension Converter {
    static func polish(chosen: inout [Int], remaining: inout [Int], target: [Float], means: [Float],
                       edges: [Float], gamut: Float, shapeFlat: [Float], budget: Int, glyphCount: Int,
                       allowed: (Int, Int) -> Bool) {
        let n = chosen.count
        let rankOfLum = target.enumerated().sorted { $0.element < $1.element }.map { $0.offset }
        var rankPos = [Int](repeating: 0, count: glyphCount)
        for (pos, g) in rankOfLum.enumerated() { rankPos[g] = pos }
        func cellCost(_ i: Int, _ g: Int) -> Float {
            let s = min(0.85, edges[i] * 0.9)
            return (1 - s) * abs(means[i] - target[g]) / gamut + s * shapeFlat[i * glyphCount + g]
        }
        func neighbour(_ i: Int) -> Int {
            let cur = chosen[i], pos = rankPos[cur]
            var bestG = cur, bestCost = cellCost(i, cur)
            for dp in -3...3 where dp != 0 {
                let np = pos + dp
                if np < 0 || np >= glyphCount { continue }
                let g = rankOfLum[np]
                guard allowed(i, g), (budget <= 0 || remaining[g] > 0) else { continue }
                let cost = cellCost(i, g)
                if cost < bestCost - 1e-6 { bestCost = cost; bestG = g }
            }
            return bestG
        }
        for _ in 0..<2 {
            if budget<=0 {
                let next = RowWork.map(n, neighbour)
                if next==chosen {break}
                chosen=next
                continue
            }
            var improved = false
            for i in 0..<n {
                let cur = chosen[i], bestG = neighbour(i)
                if bestG != cur {
                    chosen[i] = bestG
                    if budget > 0 { remaining[cur] += 1; remaining[bestG] -= 1 }
                    improved = true
                }
            }
            if !improved { break }
        }
    }
}
