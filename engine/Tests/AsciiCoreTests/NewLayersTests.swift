import XCTest
import CoreGraphics
import ImageIO
@testable import AsciiCore

final class NewLayersTests: XCTestCase {
    static func gradientURL(name: String, low: Int = 38, high: Int = 218) -> URL {
        let size = 128
        var px = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size { px[y * size + x] = UInt8(low + x * (high - low) / size) }
        }
        let ctx = CGContext(data: &px, width: size, height: size, bitsPerComponent: 8,
                            bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    func testInvertIsExactInkSwapForBinaryDialects() {
        let url = Self.gradientURL(name: "gp-invert-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        for kind in SubCellKind.allCases {
            let plain = SubCell.convert(url: url, cols: 30, kind: kind, binarize: .fixed(0.5), aspect: 2.0)!
            let inv = SubCell.convert(url: url, cols: 30, kind: kind, binarize: .fixed(0.5), aspect: 2.0, invert: true)!
            XCTAssertEqual(plain.count, inv.count)
            let full = (1 << (kind.subW * kind.subH)) - 1
            for (lp, li) in zip(plain, inv) {
                for (a, b) in zip(lp, li) {
                    let ma = SubCell.mask(of: a, kind: kind)!
                    let mb = SubCell.mask(of: b, kind: kind)!
                    XCTAssertEqual(mb, full ^ ma, "\(kind.rawValue): invert is not a complement at \(a)/\(b)")
                }
            }
        }
    }

    func testProxyRoundTripAllKinds() {
        let url = Self.gradientURL(name: "gp-proxy-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        for kind in SubCellKind.allCases {
            let lines = SubCell.convert(url: url, cols: 24, kind: kind, binarize: .floydSteinberg, aspect: 2.0)!
            let png = SubCell.proxyPNG(lines: lines, kind: kind)
            XCTAssertNotNil(png, "\(kind.rawValue): proxy render failed")
            let purl = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("gp-proxy-\(kind.rawValue).png")
            try! png!.write(to: purl)
            defer { try? FileManager.default.removeItem(at: purl) }
            let back = SubCell.fromProxy(url: purl, kind: kind, cols: 24, rows: lines.count)!
            XCTAssertEqual(back, lines, "\(kind.rawValue): proxy round-trip changed the art")
        }
    }

    func testSextantTableIsTheUnicodeChart() {
        XCTAssertEqual(SubCell.sextantTable.count, 64)
        XCTAssertEqual(SubCell.sextantTable[0], " ")
        XCTAssertEqual(SubCell.sextantTable[21], "▌")
        XCTAssertEqual(SubCell.sextantTable[42], "▐")
        XCTAssertEqual(SubCell.sextantTable[63], "█")
        XCTAssertEqual(Set(SubCell.sextantTable).count, 64)
        for mask in 0..<64 {
            let ch = SubCell.character(kind: .sextant, mask: mask)
            XCTAssertEqual(SubCell.mask(of: ch, kind: .sextant), mask)
        }
        // Chart geometry: SEXTANT-1 (U+1FB00) inks top-left only.
        XCTAssertTrue(SubCell.inked(kind: .sextant, mask: 1, sx: 0, sy: 0))
        XCTAssertFalse(SubCell.inked(kind: .sextant, mask: 1, sx: 1, sy: 0))
        XCTAssertFalse(SubCell.inked(kind: .sextant, mask: 1, sx: 0, sy: 2))
    }

    func testBudgetIsDeterministicAndCapped() {
        // Flat mid-gray: every cell wants the same glyph, so the cap binds.
        let url = Self.gradientURL(name: "gp-budget-test.png", low: 128, high: 128)
        defer { try? FileManager.default.removeItem(at: url) }
        let dic = GlyphDictionary.sfMono()
        let a = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic, budget: 400)!
        let b = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic, budget: 400)!
        XCTAssertEqual(a.lines, b.lines, "budget path is not deterministic")
        var hist: [Int: Int] = [:]
        for g in a.chosen { hist[g, default: 0] += 1 }
        // 400 per glyph over ~1700 cells can never run dry, so the cap is hard.
        XCTAssertLessThanOrEqual(hist.values.max()!, 400)
        let free = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic)!
        XCTAssertNotEqual(a.lines, free.lines, "budget is a dead control")
    }

    func testFillRestrictsSmoothRegionsToLadder() {
        let url = Self.gradientURL(name: "gp-fill-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let dic = GlyphDictionary.sfMono()
        let (res, stats) = Converter.convertDetailed(url: url, cols: 60, mode: .full, dic: dic, fill: true)!
        let ladder = Set(Converter.rampLadder(target: dic.perceivedLum))
        for i in 0..<res.chosen.count where stats.edges[i] < 0.25 {
            XCTAssertTrue(ladder.contains(res.chosen[i]),
                          "smooth cell \(i) used non-ladder glyph \(dic.glyphs[res.chosen[i]])")
        }
    }

    func testToneMapsAreLiveAndScopeWitnessesClip() {
        let url = Self.gradientURL(name: "gp-tone-test.png", low: 0, high: 255)
        defer { try? FileManager.default.removeItem(at: url) }
        let dic = GlyphDictionary.sfMono()
        var outputs: [[String]] = []
        for tm in ToneMap.allCases {
            let (res, stats) = Converter.convertDetailed(url: url, cols: 60, mode: .tone, dic: dic, toneMap: tm)!
            outputs.append(res.lines)
            let w = Converter.scope(stats: stats, chosen: res.chosen, cols: 60, toneMap: tm)
            if tm == .clip {
                XCTAssertGreaterThan(w.clipping.filter { $0 > 0 }.count, 0, "clip window sees no clipping on a full-range ramp")
            }
            if tm == .linear {
                XCTAssertEqual(w.clipping.filter { $0 > 0 }.count, 0, "linear must not report window clipping")
            }
        }
        XCTAssertEqual(Set(outputs.map { $0.joined() }).count, ToneMap.allCases.count, "tone maps collapse to the same output")
    }

    func testGreenNoiseIsSeededAndDistinct() {
        let url = Self.gradientURL(name: "gp-green-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let dic = GlyphDictionary.sfMono()
        let a = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic, dither: .greenNoise(amount: 0.5, seed: 7))!
        let b = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic, dither: .greenNoise(amount: 0.5, seed: 7))!
        let blue = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic, dither: .blueNoise(amount: 0.5, seed: 7))!
        XCTAssertEqual(a.lines, b.lines, "green noise is not seeded-deterministic")
        XCTAssertNotEqual(a.lines, blue.lines, "green noise is just blue noise")
    }

    func testStuckiRunsInBothEngines() {
        let url = Self.gradientURL(name: "gp-stucki-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let dic = GlyphDictionary.sfMono()
        let stu = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic,
                                    dither: .diffusion(kernel: .stucki, amount: 1, serpentine: true))!
        let atk = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic,
                                    dither: .diffusion(kernel: .atkinson, amount: 1, serpentine: true))!
        XCTAssertNotEqual(stu.lines, atk.lines)
        let sub = SubCell.convert(url: url, cols: 30, kind: .braille, binarize: .stucki, aspect: 2.0)!
        XCTAssertGreaterThan(Set(sub.joined()).count, 3)
    }

    func testDiscordExportShapeAndCap() {
        let url = Self.gradientURL(name: "gp-discord-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let dic = GlyphDictionary.sfMono()
        let result = ColourConverter.convert(url: url, cols: 120, dic: dic, mode: .source)!
        let fit = DiscordExport.fit(cells: result.cells, cols: 120)
        XCTAssertEqual(fit.count, fit.text.count)
        XCTAssertEqual(fit.fits, fit.count <= 2000)
        XCTAssertTrue(fit.text.hasPrefix("```ansi\n"))
        XCTAssertTrue(fit.text.hasSuffix("```"))
        XCTAssertFalse(fit.text.contains("38;2;"), "truecolor leaked into Discord block")
        XCTAssertFalse(fit.text.contains("48;2;"), "truecolor leaked into Discord block")
        if !fit.fits {
            XCTAssertNotNil(fit.suggestedCols)
            XCTAssertLessThan(fit.suggestedCols!, 120)
        }
        let small = ColourConverter.convert(url: url, cols: 20, dic: dic, mode: .source)!
        XCTAssertTrue(DiscordExport.fit(cells: small.cells, cols: 20).fits)
    }

    func testHygieneOptions() {
        let lines = ["ab  ", "c", ""]
        XCTAssertEqual(TextHygiene.apply(lines: lines), "ab\nc\n")
        XCTAssertEqual(TextHygiene.apply(lines: lines, options: .init(trimTrailingSpaces: false)), "ab  \nc\n")
        XCTAssertEqual(TextHygiene.apply(lines: ["ab"], options: .init(lineEnding: .crlf)), "ab")
        XCTAssertEqual(TextHygiene.apply(lines: ["abcdef"], options: .init(wrapWidth: 4)), "abcd\nef")
        let padded = TextHygiene.apply(lines: ["a b"], options: .init(padBrailleBlank: true))
        XCTAssertEqual(padded, "a\u{2800}b")
        XCTAssertEqual(TextHygiene.sanitize(word: "a\u{200D}b\u{FE0F}c\u{0301}"), "abc")
        XCTAssertEqual(TextHygiene.ambiguousWidthCount("░▒▓─"), 4)
        XCTAssertEqual(TextHygiene.ambiguousWidthCount("abc"), 0)
    }

    func testSauceFlagsAndDimensions() {
        let cells = [[ColourCell(glyph: "█", fg: (255, 255, 255), bg: (0, 0, 0)),
                      ColourCell(glyph: " ", fg: (0, 0, 0), bg: (255, 255, 255))]]
        let data = SceneExport.ansFile(cells: cells, title: "t", author: "a", group: "g")
        let sauceStart = data.count - 128
        XCTAssertEqual(data[sauceStart + 105], 0x09, "iCE + square-pixel flags missing")
        XCTAssertEqual(data[sauceStart + 96], 2, "TInfo1 width wrong")
        XCTAssertEqual(data[sauceStart + 98], 1, "TInfo2 rows wrong")
        let legacy = SceneExport.ansFile(cells: cells, title: "t", author: "a", group: "g",
                                         squarePixels: false, iceColors: false)
        XCTAssertEqual(legacy[legacy.count - 128 + 105], 0x00)
        XCTAssertEqual(data[sauceStart - 1], 0x1A, "Ctrl-Z EOF missing")
    }

    func testPaletteParseAndCellFill() {
        let pal = Palettes.parse(hexList: "#000,#ffffff, 123456, garbage")!
        XCTAssertEqual(pal.count, 3)
        XCTAssertEqual(pal[0].r, 0)
        XCTAssertEqual(pal[1].r, 255)
        XCTAssertNil(Palettes.parse(hexList: "garbage"))
        let lospec = "{\"colors\":[\"000000\",\"ffffff\"]}".data(using: .utf8)!
        XCTAssertEqual(Palettes.parseLospec(json: lospec)!.count, 2)
        let url = Self.gradientURL(name: "gp-palette-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let dic = GlyphDictionary.sfMono()
        let result = ColourConverter.convert(url: url, cols: 30, dic: dic, mode: .palette,
                                             palette: pal, style: .cellFill)!
        for line in result.cells {
            for cell in line {
                XCTAssertTrue(pal.contains { $0 == cell.bg }, "cellFill bg outside palette")
                XCTAssertTrue(pal.contains { $0 == cell.fg }, "cellFill fg outside palette")
            }
        }
    }

    func testAnsiDepthAndRtfShape() {
        let cells = [[ColourCell(glyph: "@", fg: (200, 30, 30), bg: (20, 20, 200))]]
        let tc = Render.ansi(cells: cells, depth: .truecolor)
        XCTAssertTrue(tc.contains("38;2;200;30;30"))
        let c256 = Render.ansi(cells: cells, depth: .ansi256)
        XCTAssertTrue(c256.contains("38;5;"))
        XCTAssertFalse(c256.contains(";2;"))
        let c16 = Render.ansi(cells: cells, depth: .ansi16)
        XCTAssertFalse(c16.contains("38;"))
        let rtf = Render.rtf(cells: cells)
        XCTAssertTrue(rtf.hasPrefix("{\\rtf1"))
        XCTAssertTrue(rtf.contains("\\colortbl;"))
        XCTAssertTrue(rtf.contains("\\cf"))
        XCTAssertTrue(rtf.hasSuffix("}"))
    }

    func testConvertDeterminismGolden() {
        let url = Self.gradientURL(name: "gp-golden-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let dic = GlyphDictionary.sfMono()
        let a = Converter.convert(url: url, cols: 80, mode: .full, dic: dic)!
        let b = Converter.convert(url: url, cols: 80, mode: .full, dic: dic)!
        XCTAssertEqual(a.lines, b.lines, "same image + same recipe must be byte-identical")
    }
}