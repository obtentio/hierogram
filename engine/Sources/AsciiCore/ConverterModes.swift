import Foundation

extension Converter {
    static func convert(stats: CellStats, cols: Int, mode: ConvertMode, dic: GlyphDictionary,
                        dither: Dither? = nil, dark: Bool = false,
                        fill: Bool = false, budget: Int = 0) -> AsciiResult {
        let rows = stats.rows
        let n = rows * cols
        let glyphCount = dic.glyphs.count
        let means = stats.means
        let edges = stats.edges
        let target = dark ? dic.ink : dic.perceivedLum
        let gamut = max((target.max() ?? 1) - (target.min() ?? 0), 0.0001)

        // A1 fill channel: in smooth regions only a monotone luminance
        // ladder may speak (chafa's --fill lesson: gradient regions want
        // ordered tone, not shape noise); detail keeps the full alphabet.
        let ladder: Set<Int>? = fill ? Set(rampLadder(target: target)) : nil
        func allowed(_ i: Int, _ g: Int) -> Bool {
            guard let ladder, edges[i] < 0.25 else { return true }
            return ladder.contains(g)
        }
        // A2 inventory: hard per-glyph cap. Exhaustion relaxes the cap
        // (see convertDetailed) - deterministic, scan order decides.
        var remaining = [Int](repeating: budget, count: glyphCount)
        func inStock(_ g: Int) -> Bool { budget <= 0 || remaining[g] > 0 }
        func spend(_ g: Int) { if budget > 0 { remaining[g] -= 1 } }
        func chooseAll(_ select: (Int) -> Int) -> [Int] {
            if budget <= 0 { return RowWork.map(n, select) }
            return (0..<n).map { i in let g = select(i); spend(g); return g }
        }

        // The effective dither for this conversion (nil = legacy default).
        let effDither: Dither
        if let dither {
            effDither = dither
        } else if mode == .diffuse || mode == .full || mode == .polish {
            effDither = .diffusion(kernel: .floydSteinberg, amount: 1, serpentine: true)
        } else if mode == .noise {
            effDither = .blueNoise(amount: 0.5, seed: 0)
        } else {
            effDither = .none
        }

        let orderedMatrix: [[Float]]
        if case .ordered(let size, _) = effDither { orderedMatrix=Bayer.matrix(size) } else {orderedMatrix=[]}
        // Per-cell tone perturbation for ordered / blue-noise dithers.
        func perturbation(_ i: Int) -> Float {
            let r = i / cols, c = i % cols
            switch effDither {
            case .ordered(let size, let amount):
                let m = orderedMatrix
                return (m[r % size][c % size] - 0.5) * amount * gamut / Float(glyphCount - 1) * 4
            case .blueNoise(let amount, let seed):
                let oy = ((seed * 37) % 64 + 64) % 64, ox = ((seed * 91) % 64 + 64) % 64
                return (BlueNoise.mask[(r + oy) % 64][(c + ox) % 64] - 0.5) * amount * 0.1
            case .greenNoise(let amount, let seed):
                let oy = ((seed * 37) % 64 + 64) % 64, ox = ((seed * 91) % 64 + 64) % 64
                return (GreenNoise.mask[(r + oy) % 64][(c + ox) % 64] - 0.5) * amount * 0.1
            default:
                return 0
            }
        }

        // An explicit diffusion kernel on tone/noise is a live control:
        // it runs the scan path without the shape term (the banding
        // break), instead of being silently ignored.
        let isDiffusion: Bool
        if case .diffusion = effDither { isDiffusion = true } else { isDiffusion = false }

        // Selection helpers: every path obeys the fill ladder and the
        // inventory cap; a dry inventory relaxes the cap, never the ladder.
        func pick(_ i: Int, cost: (Int) -> Float) -> Int {
            var bestG = -1, bestCost = Float.greatestFiniteMagnitude
            for stocked in [true, false] {
                for g in 0..<glyphCount where allowed(i, g) && (!stocked || inStock(g)) {
                    let value = cost(g)
                    if value < bestCost { bestCost = value; bestG = g }
                }
                if bestG >= 0 { break }
            }
            return bestG
        }
        func pickTone(_ i: Int, _ v: Float) -> Int {
            pick(i) { abs(v - target[$0]) }
        }
        func pickBlended(_ i: Int, _ adj: Float, _ s: Float, _ shapeFlat: [Float]) -> Int {
            let base = i * glyphCount
            return pick(i) { g in (1 - s) * abs(adj - target[g]) / gamut + s * shapeFlat[base + g] }
        }

        var chosen = [Int](repeating: 0, count: n)
        var cachedShapeFlat: [Float]?
        if case .riemersma(let amount) = effDither {
            var side = 1
            while side < max(cols,rows) { side *= 2 }
            let weights = (0..<16).map { pow(Float(1.0/16),Float($0)/15) }
            let total = weights.reduce(0,+)
            var errors = [Float](repeating:0,count:16), head = 0
            for distance in 0..<(side*side) {
                var x = 0, y = 0, t = distance, scale = 1
                while scale < side {
                    let rx = (t/2)&1, ry = (t^rx)&1
                    if ry == 0 { if rx == 1 { x = scale-1-x; y = scale-1-y }; swap(&x,&y) }
                    x += scale*rx; y += scale*ry; t /= 4; scale *= 2
                }
                guard x < cols,y < rows else { continue }
                var correction:Float = 0
                for age in 0..<16 { correction += errors[(head+15-age)%16]*weights[age] }
                let i = y*cols+x, v = means[i]+correction/total*amount
                let g = pickTone(i,v); chosen[i] = g; spend(g)
                errors[head] = v-target[g]; head = (head+1)%16
            }
        } else { switch mode {
        case .ramp:
            let rampIdx = Self.rampString.map { ch in dic.glyphs.firstIndex(of: ch) ?? 0 }
            chosen = chooseAll { i in
                let gamma = linearToSrgb(Double(means[i]))
                let idx = min(max(Int((1 - gamma) * Double(rampIdx.count)), 0), rampIdx.count - 1)
                let g = rampIdx[idx]
                return inStock(g) ? g : pickTone(i, means[i])
            }
        case .tone where !isDiffusion, .noise where !isDiffusion:
            chosen = chooseAll { pickTone($0, means[$0] + perturbation($0)) }
        case .lines:
            // F4 - structure lines: tone everywhere, except at strong
            // edges where the gradient's tangent picks an orientation
            // glyph (| / \ -) if its tone error stays within tolerance.
            let lineGlyphs: [Character] = ["-", "|", "/", "\\"]
            let lineIdx = lineGlyphs.map { dic.glyphs.firstIndex(of: $0) ?? 0 }
            func selectLine(_ i:Int) -> Int {
                let bestG = pickTone(i, means[i])
                var picked = bestG
                if edges[i] > 0.55 {
                    // Tangent = gradient rotated 90 degrees.
                    let angle = atan2(Double(-stats.gradX[i]), Double(stats.gradY[i]))  // tangent direction
                    let deg = (angle * 180 / .pi + 180).truncatingRemainder(dividingBy: 180)
                    let sector = Int((deg + 22.5) / 45) % 4
                    // sectors: 0 horizontal '-', 1 diag '/', 2 vertical '|', 3 diag '\'
                    let cand = lineIdx[[0, 3, 1, 2][sector]]
                    let bestCost = abs(means[i] - target[bestG])
                    if allowed(i, cand), inStock(cand),
                       abs(means[i] - target[cand]) < bestCost + 0.35 * gamut {
                        picked = cand
                    }
                }
                return picked
            }
            chosen = chooseAll(selectLine)
        case .full, .diffuse, .polish, .tone, .noise:
            // .diffuse is the ablation: everything .full does with the
            // shape term switched off, so the bench can price diffusion.
            // .polish seeds from .full, then hill-climbs below.
            let shapeFlat: [Float]
            if mode == .full || mode == .polish {
                let computed = Self.shapeCostsFlat(stats: stats, dic: dic)
                cachedShapeFlat = computed
                shapeFlat = computed
            } else {
                shapeFlat = [Float](repeating: 0, count: n * glyphCount)
            }
            // Normalize tone cost by the gamut width (bench-found law).
            var err = [Float](repeating: 0, count: n)
            guard case .diffusion(let kernel, let amount, let serpentine) = effDither else {
                // Non-diffusion dither with a scan mode: perturb, no error carry.
                func select(_ i:Int) -> Int {
                    let adj=means[i]+perturbation(i)
                    let s:Float=(mode == .full || mode == .polish) ? min(0.85,edges[i]*0.9) : 0
                    return pickBlended(i,adj,s,shapeFlat)
                }
                chosen = chooseAll(select)
                break
            }
            for r in 0..<rows {
                let ltr = serpentine ? (r % 2 == 0) : true
                let colRange: [Int] = ltr ? Array(0..<cols) : Array((0..<cols).reversed())
                for c in colRange {
                    let i = r * cols + c
                    let adj = means[i] + err[i]
                    let s = (mode == .full || mode == .polish) ? min(0.85, edges[i] * 0.9) : 0
                    let bestG = pickBlended(i, adj, s, shapeFlat)
                    chosen[i] = bestG
                    spend(bestG)
                    let residual = (adj - target[bestG]) * (1 - 0.65 * edges[i]) * amount
                    let fwd = ltr ? 1 : -1
                    for tap in kernel.taps {
                        let rr = r + tap.dr, cc = c + tap.dc * fwd
                        if rr >= 0, rr < rows, cc >= 0, cc < cols {
                            err[rr * cols + cc] += residual * tap.w
                        }
                    }
                }
            }
        }

        }
        if mode == .polish {
            // F9 - hill-climb the conversion's own objective, cell by
            // cell: reuse the already-computed shape table (no duplicate pass).
            let shapeFlat = cachedShapeFlat ?? Self.shapeCostsFlat(stats: stats, dic: dic)
            polish(chosen: &chosen, remaining: &remaining, target: target, means: means, edges: edges,
                   gamut: gamut, shapeFlat: shapeFlat, budget: budget, glyphCount: glyphCount, allowed: allowed)
        }

        let lines = RowWork.map(rows) { r in
            String((0..<cols).map { c in dic.glyphs[chosen[r * cols + c]] })
        }
        return AsciiResult(lines: lines, chosen: chosen, rows: rows, cols: cols)
    }
}
