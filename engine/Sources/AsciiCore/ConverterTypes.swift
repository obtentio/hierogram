import Foundation

public enum ConvertMode: String, CaseIterable {
    case ramp, tone, noise, diffuse, full, lines, polish
}

/// F2 - the dither shelf. Every method takes an amount; diffusion takes
/// a kernel. Defaults reproduce the pre-shelf behaviour exactly, so the
/// published bench numbers stand until the bench re-arbitrates.
public enum DiffusionKernel: String, CaseIterable {
    case floydSteinberg, atkinson, sierra, jarvisJudiceNinke, stucki
    /// Taps in forward-relative coordinates (dc multiplied by scan direction).
    var taps: [(dr: Int, dc: Int, w: Float)] {
        switch self {
        case .floydSteinberg:
            return [(0, 1, 7 / 16), (1, -1, 3 / 16), (1, 0, 5 / 16), (1, 1, 1 / 16)]
        case .atkinson:  // diffuses only 6/8 by design - the rest is discarded
            return [(0, 1, 1 / 8), (0, 2, 1 / 8), (1, -1, 1 / 8), (1, 0, 1 / 8), (1, 1, 1 / 8), (2, 0, 1 / 8)]
        case .sierra:
            return [(0, 1, 5 / 32), (0, 2, 3 / 32), (1, -2, 2 / 32), (1, -1, 4 / 32), (1, 0, 5 / 32),
                    (1, 1, 4 / 32), (1, 2, 2 / 32), (2, -1, 2 / 32), (2, 0, 3 / 32), (2, 1, 2 / 32)]
        case .jarvisJudiceNinke:
            return [(0, 1, 7 / 48), (0, 2, 5 / 48), (1, -2, 3 / 48), (1, -1, 5 / 48), (1, 0, 7 / 48),
                    (1, 1, 5 / 48), (1, 2, 3 / 48), (2, -2, 1 / 48), (2, -1, 3 / 48), (2, 0, 5 / 48),
                    (2, 1, 3 / 48), (2, 2, 1 / 48)]
        case .stucki:
            return [(0, 1, 8 / 42), (0, 2, 4 / 42), (1, -2, 2 / 42), (1, -1, 4 / 42), (1, 0, 8 / 42),
                    (1, 1, 4 / 42), (1, 2, 2 / 42), (2, -2, 1 / 42), (2, -1, 2 / 42), (2, 0, 4 / 42),
                    (2, 1, 2 / 42), (2, 2, 1 / 42)]
        }
    }
}

public enum Dither {
    case none
    case riemersma(amount: Float)
    case diffusion(kernel: DiffusionKernel, amount: Float, serpentine: Bool)
    case ordered(size: Int, amount: Float)      // Bayer 2, 4 or 8
    case blueNoise(amount: Float, seed: Int)
    case greenNoise(amount: Float, seed: Int)
}

/// Green-noise threshold mask: the void-and-cluster blue-noise mask with
/// its high-frequency component removed (wrap-around Gaussian low-pass,
/// sigma 2) and re-ranked to thresholds. Mid-frequency clustered grain is
/// the green-noise character (Lau, Arce & Gallagher 2000) - dots cluster,
/// which survives lossy chat recompression better than isolated blue dots.
/// Derived, not measured: the bench arbitrates whether it earns a default.
public enum GreenNoise {
    public static let side = BlueNoise.side
    public static let mask: [[Float]] = {
        let src = BlueNoise.mask
        let sigma: Float = 2
        var k = [Float]()
        var ksum: Float = 0
        for d in -6...6 {
            let w = exp(-Float(d * d) / (2 * sigma * sigma))
            k.append(w); ksum += w
        }
        var blur = [Float](repeating: 0, count: side * side)
        for y in 0..<side {
            for x in 0..<side {
                var acc: Float = 0
                for dy in -6...6 {
                    for dx in -6...6 {
                        acc += src[(y + dy + side * 2) % side][(x + dx + side * 2) % side] * k[dy + 6] * k[dx + 6]
                    }
                }
                blur[y * side + x] = acc / (ksum * ksum)
            }
        }
        let order = blur.enumerated().sorted { $0.element < $1.element }.map { $0.offset }
        var ranks = [Float](repeating: 0, count: side * side)
        for (r, idx) in order.enumerated() { ranks[idx] = (Float(r) + 0.5) / Float(side * side) }
        return (0..<side).map { r in Array(ranks[(r * side)..<((r + 1) * side)]) }
    }()
}

/// How raw cell tone is mapped into the dictionary's gamut.
/// - stretch: the shipped law, percentile window 2%...99.5%.
/// - scurve: stretch, then smoothstep (3t^2-2t^3) - midtone contrast up,
///   tails compressed; the perceptual-intent variant.
/// - clip: a tighter window (10%...90%) so tails crush - punch for chat.
/// - linear: no window at all; the raw gamut problem shown honestly.
public enum ToneMap: String, CaseIterable {
    case stretch, scurve, clip, linear
}

enum Bayer {
    static func matrix(_ size: Int) -> [[Float]] {
        // Recursive Bayer: B2 = [[0,2],[3,1]]; B2n from Bn.
        var m = [[0, 2], [3, 1]]
        var n = 2
        while n < size {
            var big = [[Int]](repeating: [Int](repeating: 0, count: n * 2), count: n * 2)
            for y in 0..<n {
                for x in 0..<n {
                    let v = m[y][x] * 4
                    big[y][x] = v
                    big[y][x + n] = v + 2
                    big[y + n][x] = v + 3
                    big[y + n][x + n] = v + 1
                }
            }
            m = big
            n *= 2
        }
        let denom = Float(size * size)
        return m.map { row in row.map { (Float($0) + 0.5) / denom } }
    }
}

public struct AsciiResult {
    public let lines: [String]
    public let chosen: [Int]
    public let rows: Int
    public let cols: Int
}

/// The front half of the pipeline, shared by conversion and the stage
/// x-rays: hi-res linear sampling, per-cell patches, gamut-mapped means,
/// edge strengths and gradient directions. One computation, two
/// consumers - the x-ray can never drift from what conversion saw.
/// Public so the workbench, the Scope overlay and the waveform dock read
/// the SAME numbers conversion used - instruments, not re-derivations.
public struct CellStats {
    public let means: [Float]           // gamut-mapped cell luminance
    public let rawMeans: [Float]        // cell luminance before tone mapping
    public let toneLo: Float            // the stretch window actually used
    public let toneHi: Float
    public let inkPatches: [[Float]]    // per-cell ink bitmaps (subgrid)
    public let edges: [Float]           // per-cell edge strength 0...1
    public let gradX: [Float]
    public let gradY: [Float]
    public let rows: Int
}
