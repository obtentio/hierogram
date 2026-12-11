import AppKit
import AsciiCore
import CoreImage

extension Model {
    struct ConvertOutput {
        var lines: [String] = []
        var chosen: [Int] = []
        var rows = 0
        var stats: CellStats?
        var artMask: [Float]?
        var colourCells: [[ColourCell]] = []
        var ledger: [LedgerRow] = []
        var waveform: [Float] = []
        var scopeCounts: (clipping: Int, banding: Int, peaking: Int) = (0, 0, 0)
        var confettiCount = 0
        var ok = false

        mutating func applyFade(alpha: CGImage) {
            lines = DepthEffects.fade(lines: lines, alpha: alpha)
            let fadedLines = lines
            colourCells = colourCells.enumerated().map { y, row in
                let chars = y < fadedLines.count ? Array(fadedLines[y]) : []
                return row.enumerated().map { x, cell in cell.replacingGlyph(x < chars.count ? chars[x] : " ") }
            }
        }
    }

    nonisolated static func runPipeline(url: URL, image: CGImage? = nil, s: Settings, dic: GlyphDictionary,
                                        aspect: Double?) -> ConvertOutput {
        var out = ConvertOutput()
        let img = image ?? Converter.loadOrientedImage(url: url)
        guard let img else { return out }
        let dither = s.ditherChoice.dither(amount: Float(s.ditherAmount), seed: s.seed)
        if s.dialect == .word && s.art.second == nil || s.dialect.kind != nil {
            let lines: [String]?
            if let kind = s.dialect.kind {
                lines = SubCell.convert(image: img, cols: s.cols, kind: kind,
                                        binarize: s.binChoice.binarize(threshold: Float(s.threshold)),
                                        aspect: aspect ?? dic.aspect,
                                        delivery: kind == .braille ? s.delivery.ratio : 1.0,
                                        invert: s.invert, art: s.art, toneMap: s.toneMap)
            } else {
                lines = WordMode.convert(image: img, cols: s.cols, word: s.word, dic: dic, aspectOverride: aspect)
            }
            guard let lines else { return out }
            out.lines = lines
            out.rows = lines.count
            out.stats = Converter.convertDetailed(image: img, cols: s.cols, mode: .tone, dic: dic,
                                                  weights: s.channel.weights, paper: s.paper, unsharp: Float(s.unsharp),
                                                  dark: s.dark, toneMap: s.toneMap, invert: s.invert,
                                                  aspectOverride: aspect, art: s.art)?.stats
            out.ok = true
            return out
        }
        guard let (mono, stats) = Converter.convertDetailed(image: img, cols: s.cols, mode: s.mode, dic: dic,
                                                            dither: dither, weights: s.channel.weights,
                                                            paper: s.paper, unsharp: Float(s.unsharp),
                                                            dark: s.dark, toneMap: s.toneMap, invert: s.invert,
                                                            fill: s.fill, budget: s.budget,
                                                            aspectOverride: aspect, art: s.art) else { return out }
        out.lines = mono.lines
        if s.art.ink != "Type" || s.art.second != nil {
            out.lines = ArtInk.lines(stats:stats,cols:s.cols,recipe:s.art,text:s.word,dark:s.dark,curve:s.toneMap)
        }
        out.chosen = mono.chosen
        out.rows = mono.rows
        out.stats = stats
        out.ok = true
        if let cmode = s.colour.mode {
            let palette = Palettes.parse(hexList: s.paletteHex)
            if let colour = ColourConverter.convert(image: img, cols: s.cols, dic: dic, mode: cmode,
                                                    duotone: ((35, 32, 30), (245, 242, 235)),
                                                    palette: palette, style: s.colourStyle,
                                                    aspectOverride: aspect, mono: mono) {
                out.colourCells = colour.cells
            }
        }
        measureInstruments(&out, stats: stats, settings: s, dic: dic)
        return out
    }

    private nonisolated static func measureInstruments(_ out: inout ConvertOutput, stats: CellStats,
                                                       settings s: Settings, dic: GlyphDictionary) {
        // Instruments computed off @MainActor so 300x200+ stays responsive.
        let cols = s.cols, rows = out.rows, chosen = out.chosen
        let w = Converter.scope(stats: stats, chosen: chosen, cols: cols, toneMap: s.toneMap)
        out.scopeCounts = (w.clipping.filter { $0 > 0 }.count,
                           w.banding.filter { $0 > 0 }.count,
                           w.peaking.filter { $0 > 0 }.count)
        out.confettiCount = (0..<(rows * cols)).reduce(0) {
            $0 + (isIsolatedCell($1, chosen: chosen, cols: cols, rows: rows) ? 1 : 0)
        }
        var colsSum = [Float](repeating: 0, count: cols)
        var colsN = [Int](repeating: 0, count: cols)
        for i in 0..<(rows * cols) {
            let c = i % cols
            colsSum[c] += stats.rawMeans[i]
            colsN[c] += 1
        }
        out.waveform = zip(colsSum, colsN).map { $0 / Float(max($1, 1)) }
        let bands: [(String, ClosedRange<Float>)] = [
            ("Shadows 0.0–0.33", 0...0.33), ("Midtones 0.33–0.66", 0.33...0.66), ("Highlights 0.66–1.0", 0.66...1),
        ]
        var rowsOut: [LedgerRow] = []
        let n = Float(chosen.count)
        for (name, range) in bands {
            var count = 0, intended: Float = 0, delivered: Float = 0
            for i in 0..<chosen.count {
                let t = stats.rawMeans[i]
                guard range.contains(t) else { continue }
                count += 1
                intended += t
                delivered += dic.perceivedLum[chosen[i]]
            }
            guard count > 0 else { continue }
            rowsOut.append(LedgerRow(id: name, band: name, count: count, share: Double(count) / Double(n),
                                     intended: Double(intended / Float(count)),
                                     delivered: Double(delivered / Float(count))))
        }
        out.ledger = rowsOut
    }

    nonisolated static func glyphBackdrop(_ image: CGImage, settings: Settings, dic: GlyphDictionary) -> CGImage? {
        guard let result = Converter.convert(image: image, cols: min(110, settings.cols), mode: .tone, dic: dic),
              let data = Render.png(lines: result.lines, font: dic.font, pointSize: 12, dark: true),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    nonisolated static func pixelRect(_ rect: CGRect, in image: CGImage) -> CGRect {
        CGRect(x: rect.minX * CGFloat(image.width), y: rect.minY * CGFloat(image.height),
               width: rect.width * CGFloat(image.width), height: rect.height * CGFloat(image.height)).integral
    }

    private nonisolated static func isIsolatedCell(_ i: Int, chosen: [Int], cols: Int, rows: Int) -> Bool {
        let r = i / cols, c = i % cols
        var neighbors = 0
        for dr in -1...1 {
            for dc in -1...1 {
                if dr == 0 && dc == 0 { continue }
                let rr = r + dr, cc = c + dc
                guard rr >= 0, rr < rows, cc >= 0, cc < cols else { continue }
                neighbors += 1
                if chosen[rr * cols + cc] == chosen[i] { return false }
            }
        }
        return neighbors > 0
    }

}
