import XCTest
import CoreGraphics
import ImageIO
@testable import AsciiCore

final class EngineTests: XCTestCase {
    func testDictionaryGamutIsNarrowAndMeasured() {
        let dic = GlyphDictionary.sfMono()
        XCTAssertEqual(dic.bitmaps.count, 95)
        XCTAssertEqual(dic.ink.count, 95)
        // The darkest glyph in a mono font still renders bright:
        // this is the measurement the whole design turns on.
        let minLum = dic.lum.min()!
        XCTAssertGreaterThan(minLum, 0.5)
        XCTAssertLessThan(minLum, 0.9)
        XCTAssertEqual(dic.lum[dic.glyphs.firstIndex(of: " ")!], 1.0, accuracy: 0.001)
        XCTAssertGreaterThan(dic.aspect, 1.0)
    }

    func testBlueNoiseRanksCoverFullRange() {
        XCTAssertEqual(BlueNoise.values.count, 4096)
        XCTAssertEqual(BlueNoise.mask.count, 64)
        let sorted = BlueNoise.values.sorted()
        XCTAssertEqual(sorted.first!, 0.0, accuracy: 0.001)
        XCTAssertEqual(sorted.last!, 4095.0 / 4096.0, accuracy: 0.001)
    }

    func testRenderPolarityCarriesBothInkAndPaper() {
        // Regression: CTLineDraw draws black without an explicit foreground
        // color, so dark-substrate renders were black-on-black (all zero).
        let dic = GlyphDictionary.sfMono()
        for dark in [false, true] {
            let data = Render.png(lines: ["@#Mw", "@#Mw"], font: dic.font, dark: dark)!
            let src = CGImageSourceCreateWithData(data as CFData, nil)!
            let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)!
            let w = cg.width, h = cg.height
            var buf = [UInt8](repeating: 0, count: w * h)
            let ctx = grayContext(&buf, w, h)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            XCTAssertLessThan(buf.min()!, 32, "dark=\(dark): paper missing")
            XCTAssertGreaterThan(buf.max()!, 223, "dark=\(dark): glyph ink missing")
        }
    }

    func testBrailleMidtoneIsNotASlab() {
        // Regression: Otsu on an unstretched grid turned mid-gray photos
        // into near-solid ⣿ slabs (777/1120 cells in the worst case).
        // FS after percentile stretch must spread the dot density instead.
        let size = 128
        var px = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size { px[y * size + x] = UInt8(38 + x * 180 / size) }
        }
        let ctx = grayContext(&px, size, size)
        let cg = ctx.makeImage()!
        let url = writeTempPNG(cg, "gp-slab-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let lines = SubCell.convert(url: url, cols: 40, kind: .braille,
                                    binarize: .floydSteinberg, aspect: 2.0)!
        let chars = lines.joined()
        let full = chars.filter { $0 == "⣿" }.count
        XCTAssertLessThan(Double(full) / Double(chars.count), 0.5,
                          "mid-gray collapsed into a ⣿ slab: \(full)/\(chars.count)")
        XCTAssertGreaterThan(Set(chars).count, 3, "no mask diversity")
    }

    func testToneKernelIsALiveControl() {
        // Regression: --kernel on tone mode was silently ignored (a dead
        // control). With an explicit diffusion kernel, tone must run the
        // shape-free scan path - identical to diffuse, different from tone.
        let size = 128
        var px = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size { px[y * size + x] = UInt8(38 + x * 180 / size) }
        }
        let ctx = grayContext(&px, size, size)
        let url = writeTempPNG(ctx.makeImage()!, "gp-kernel-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let dic = GlyphDictionary.sfMono()
        let plain = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic)!
        let dithered = Converter.convert(url: url, cols: 60, mode: .tone, dic: dic,
                                         dither: .diffusion(kernel: .floydSteinberg, amount: 1, serpentine: true))!
        let diffuse = Converter.convert(url: url, cols: 60, mode: .diffuse, dic: dic)!
        XCTAssertNotEqual(plain.lines, dithered.lines, "kernel ignored on tone")
        XCTAssertEqual(dithered.lines, diffuse.lines, "tone+kernel != shape-free scan")
    }

    func testHighResBLASFullAndFastTone() {
        // Verifies Accelerate cblas_sgemm shape matching + high-res fast tone path.
        let w = 400, h = 260
        var px = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let stripe = ((x / 16) + (y / 16)) % 2 == 0 ? 40 : 210
                px[y * w + x] = UInt8(min(255, max(0, stripe + (x * 40 / w) - 20)))
            }
        }
        let ctx = grayContext(&px, w, h)
        let cg = ctx.makeImage()!
        let dic = GlyphDictionary.sfMono(kind: .unified)
        let t0 = Date()
        let full = Converter.convertDetailed(image: cg, cols: 240, mode: .full, dic: dic)
        let dtFull = Date().timeIntervalSince(t0)
        XCTAssertNotNil(full)
        XCTAssertEqual(full?.result.cols, 240)
        XCTAssertLessThan(dtFull, 2.0, "BLAS full at 240 cols too slow: \(dtFull)s")

        let tone = Converter.convertDetailed(image: cg, cols: 300, mode: .tone, dic: dic)
        XCTAssertNotNil(tone)
        XCTAssertEqual(tone?.result.cols, 300)
        XCTAssertGreaterThan(Set(tone!.result.lines.joined()).count, 2)
    }

    func testSVGExportsValidEscapedMarkup() {
        let dic = GlyphDictionary.sfMono()
        let svg = Render.svg(lines: ["A&B", "<C>"], font: dic.font, dark: true)
        XCTAssertTrue(svg.hasPrefix("<svg "))
        XCTAssertTrue(svg.contains("A&amp;B"))
        XCTAssertTrue(svg.contains("&lt;C&gt;"))
        XCTAssertTrue(svg.contains("#0D0D0D"))

        let cells: [[ColourCell]] = [[
            ColourCell(glyph: "&", fg: (255, 0, 0), bg: (0, 0, 0)),
            ColourCell(glyph: "<", fg: (255, 0, 0), bg: (0, 0, 0)),
        ]]
        let csvg = Render.svgColour(cells: cells, font: dic.font)
        XCTAssertTrue(csvg.contains("&amp;&lt;"))
        XCTAssertTrue(csvg.contains("#FF0000"))
    }

    func testSoftMaskCompositeLightAndDark() {
        let size = 32
        var srcPx = [UInt8](repeating: 120, count: size * size * 4)
        for i in 0..<(size * size) { srcPx[i * 4 + 3] = 255 }
        let srcCtx = CGContext(data: &srcPx, width: size, height: size, bitsPerComponent: 8,
                               bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        var maskPx = [UInt8](repeating: 0, count: size * size)
        for y in 8..<24 { for x in 8..<24 { maskPx[y * size + x] = 255 } }
        let maskCtx = grayContext(&maskPx, size, size)
        let out = SubjectIsolate.composite(image: srcCtx.makeImage()!, mask: maskCtx.makeImage()!,
                                           backgroundGray: 1.0, choke: 0.5, feather: 1.5)
        XCTAssertNotNil(out)
        XCTAssertEqual(out?.width, size)
        let faded = SubjectIsolate.composite(image: srcCtx.makeImage()!, mask: maskCtx.makeImage()!,
                                             backgroundGray: 0.0, bgOpacity: 0.22, choke: -0.3, feather: 0.5)
        XCTAssertNotNil(faded)
        XCTAssertEqual(faded?.height, size)

        // Manual Keep + Erase mask strokes
        let strokes = [
            SubjectIsolate.MaskStroke(points: [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.9, y: 0.1)], radius: 0.1, erase: false),
            SubjectIsolate.MaskStroke(points: [CGPoint(x: 0.5, y: 0.5)], radius: 0.15, erase: true),
        ]
        let painted = SubjectIsolate.applyStrokes(strokes, to: maskCtx.makeImage()!, width: size, height: size)
        XCTAssertNotNil(painted)
        XCTAssertNotNil(SubjectIsolate.maskBounds(painted!))

        // Standalone transparent RGBA cutout
        let tr = SubjectIsolate.transparentCutout(image: srcCtx.makeImage()!, mask: maskCtx.makeImage()!)
        XCTAssertNotNil(tr)
        XCTAssertGreaterThan(tr!.pngData.count, 32)
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        let rCtx = CGContext(data: &rgba, width: size, height: size, bitsPerComponent: 8,
                             bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        rCtx.draw(tr!.cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
        XCTAssertEqual(rgba[3], 0, "corner outside mask should be fully transparent")
        XCTAssertGreaterThan(rgba[(16 * size + 16) * 4 + 3], 200, "center inside mask should be opaque")
    }

    func testMatteEnhanceLowLightAndDecontamination() {
        let s = 64
        // Very dark image -> must trigger Shadow-Sight and lift luminance.
        var darkPx = [UInt8](repeating: 20, count: s * s * 4)
        for i in 0..<(s * s) { darkPx[i * 4 + 3] = 255 }
        let dCtx = CGContext(data: &darkPx, width: s, height: s, bitsPerComponent: 8,
                             bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let darkCG = dCtx.makeImage()!
        let hDark = MatteEnhance.analyzeHealth(image: darkCG)
        XCTAssertTrue(hDark.isLowLight)
        XCTAssertTrue(hDark.needsShadowSight)
        let lifted = MatteEnhance.shadowSightImage(from: darkCG, health: hDark)
        let hLifted = MatteEnhance.analyzeHealth(image: lifted)
        XCTAssertGreaterThan(hLifted.meanLum, hDark.meanLum)

        // Green-screen spill decontamination on a semi-transparent edge pixel:
        // solid red foreground (left) + bright green background (right) + 50% alpha edge at center.
        var spillPx = [UInt8](repeating: 0, count: s * s * 4)
        var maskPx = [UInt8](repeating: 0, count: s * s)
        for y in 0..<s {
            for x in 0..<s {
                let i = y * s + x
                if x < 30 {
                    spillPx[i * 4..<i * 4 + 4] = [220, 20, 20, 255]
                    maskPx[i] = 255
                } else if x < 34 {
                    // 50% blended edge: red + green spill
                    spillPx[i * 4..<i * 4 + 4] = [110, 130, 10, 255]
                    maskPx[i] = 128
                } else {
                    spillPx[i * 4..<i * 4 + 4] = [0, 240, 0, 255]
                    maskPx[i] = 0
                }
            }
        }
        let sCtx = CGContext(data: &spillPx, width: s, height: s, bitsPerComponent: 8,
                             bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let mCtx = grayContext(&maskPx, s, s)
        let cleanCG = MatteEnhance.decontaminateForeground(image: sCtx.makeImage()!, mask: mCtx.makeImage()!, radius: 8)!
        var outPx = [UInt8](repeating: 0, count: s * s * 4)
        let oCtx = CGContext(data: &outPx, width: s, height: s, bitsPerComponent: 8,
                             bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        oCtx.draw(cleanCG, in: CGRect(x: 0, y: 0, width: s, height: s))
        let edgeIdx = (32 * s + 32) * 4
        // Green spill must drop and red foreground color must rise on the semi-transparent edge!
        XCTAssertLessThan(outPx[edgeIdx + 1], 110, "green spill was not reduced on edge pixel")
        XCTAssertGreaterThan(outPx[edgeIdx], 130, "foreground red was not recovered on edge pixel")

        // Guided filter refinement sanity check
        let refined = MatteEnhance.guidedRefine(mask: mCtx.makeImage()!, guide: sCtx.makeImage()!)
        XCTAssertNotNil(refined)
    }

    func testBacklitBimodalDetection() {
        // 512x512 bimodal image: 65% bright sky (245) + 35% dark silhouette (12).
        // Not low-light, not low-contrast, not low-res -> must trigger isBacklit & needsShadowSight.
        let s = 512
        var px = [UInt8](repeating: 0, count: s * s * 4)
        let splitRow = Int(Double(s) * 0.65)
        for y in 0..<s {
            let v: UInt8 = y < splitRow ? 245 : 12
            for x in 0..<s {
                let i = (y * s + x) * 4
                px[i..<i + 4] = [v, v, v, 255]
            }
        }
        let ctx = CGContext(data: &px, width: s, height: s, bitsPerComponent: 8,
                            bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let health = MatteEnhance.analyzeHealth(image: ctx.makeImage()!)
        XCTAssertFalse(health.isLowLight)
        XCTAssertFalse(health.isLowContrast)
        XCTAssertFalse(health.isLowRes)
        XCTAssertLessThan(health.p25, 0.16)
        XCTAssertGreaterThan(health.p95, 0.85)
        XCTAssertTrue(health.isBacklit)
        XCTAssertTrue(health.needsShadowSight)
    }

    func testRemoveSmallIslandsDropsCornerSpeck() {
        let s = 128
        var maskPx = [UInt8](repeating: 0, count: s * s)
        // Main subject: 64x64 center block + 1px soft fringe.
        for y in 31..<97 {
            for x in 31..<97 {
                let isCore = (32..<96).contains(x) && (32..<96).contains(y)
                maskPx[y * s + x] = isCore ? 255 : 100
            }
        }
        // Detached 3x3 dust speck in top-left corner (9 px < 0.5% of 4096 = 20 px).
        for y in 2..<5 {
            for x in 2..<5 { maskPx[y * s + x] = 255 }
        }
        let ctx = grayContext(&maskPx, s, s)
        let cleaned = MatteEnhance.removeSmallIslands(mask: ctx.makeImage()!)!
        var out = [UInt8](repeating: 0, count: s * s)
        let oCtx = grayContext(&out, s, s)
        oCtx.draw(cleaned, in: CGRect(x: 0, y: 0, width: s, height: s))
        XCTAssertEqual(out[3 * s + 3], 0, "detached corner speck should be removed")
        XCTAssertEqual(out[64 * s + 64], 255, "main subject interior should remain intact")
        XCTAssertGreaterThan(out[64 * s + 31], 50, "soft edge fringe of kept subject should survive")
    }

    func testSmartSnapStrokesDropShadowAndDualLayerComposite() {
        let s = 64
        // High-contrast vertical edge guide (left dark, right bright).
        var guidePx = [UInt8](repeating: 0, count: s * s * 4)
        for y in 0..<s {
            for x in 0..<s {
                let v: UInt8 = x < s / 2 ? 20 : 235
                let i = (y * s + x) * 4
                guidePx[i..<i + 4] = [v, v, v, 255]
            }
        }
        let gCtx = CGContext(data: &guidePx, width: s, height: s, bitsPerComponent: 8,
                             bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let guideCG = gCtx.makeImage()!
        let stroke = SubjectIsolate.MaskStroke(
            points: [CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.55, y: 0.5)],
            radius: 0.12, erase: false
        )
        let snapped = SubjectIsolate.applyStrokes([stroke], to: nil, width: s, height: s, smartSnapGuide: guideCG)
        XCTAssertNotNil(snapped)
        XCTAssertNotNil(SubjectIsolate.maskBounds(snapped!))

        // Drop shadow on transparent cutout: centered square mask.
        var sqMask = [UInt8](repeating: 0, count: s * s)
        for y in 16..<40 { for x in 20..<44 { sqMask[y * s + x] = 255 } }
        let sqCtx = grayContext(&sqMask, s, s)
        let shadowed = SubjectIsolate.transparentCutout(image: guideCG, mask: sqCtx.makeImage()!, dropShadow: 0.8)
        XCTAssertNotNil(shadowed)
        var shPx = [UInt8](repeating: 0, count: s * s * 4)
        let shCtx = CGContext(data: &shPx, width: s, height: s, bitsPerComponent: 8,
                              bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        shCtx.draw(shadowed!.cgImage, in: CGRect(x: 0, y: 0, width: s, height: s))
        XCTAssertEqual(shPx[3], 0, "top-left corner far from subject should remain transparent")
        XCTAssertGreaterThan(shPx[(43 * s + 32) * 4 + 3], 0, "downward-offset shadow should appear below subject")

        // Dual-layer composite: red photo (64x64), blue ascii (32x32), left-half mask (64x64).
        var photoPx = [UInt8](repeating: 0, count: s * s * 4)
        var halfMask = [UInt8](repeating: 0, count: s * s)
        for y in 0..<s {
            for x in 0..<s {
                let i = (y * s + x) * 4
                photoPx[i..<i + 4] = [240, 20, 20, 255]
                halfMask[y * s + x] = x < s / 2 ? 255 : 0
            }
        }
        let aSide = 32
        var asciiPx = [UInt8](repeating: 0, count: aSide * aSide * 4)
        for i in 0..<(aSide * aSide) {
            asciiPx[i * 4..<i * 4 + 4] = [20, 20, 240, 255]
        }
        let pCtx = CGContext(data: &photoPx, width: s, height: s, bitsPerComponent: 8,
                             bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let aCtx = CGContext(data: &asciiPx, width: aSide, height: aSide, bitsPerComponent: 8,
                             bytesPerRow: aSide * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let hmCtx = grayContext(&halfMask, s, s)
        let photoCG = pCtx.makeImage()!, asciiCG = aCtx.makeImage()!, hmCG = hmCtx.makeImage()!

        let onSubj = SubjectIsolate.dualLayerComposite(photo: photoCG, ascii: asciiCG, mask: hmCG, asciiOnSubject: true)!
        var out1 = [UInt8](repeating: 0, count: s * s * 4)
        let o1Ctx = CGContext(data: &out1, width: s, height: s, bitsPerComponent: 8,
                              bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        o1Ctx.draw(onSubj, in: CGRect(x: 0, y: 0, width: s, height: s))
        XCTAssertGreaterThan(out1[(32 * s + 10) * 4 + 2], 180, "subject should be blue ASCII")
        XCTAssertGreaterThan(out1[(32 * s + 54) * 4], 180, "background should be red photo")

        let onBg = SubjectIsolate.dualLayerComposite(photo: photoCG, ascii: asciiCG, mask: hmCG, asciiOnSubject: false)!
        var out2 = [UInt8](repeating: 0, count: s * s * 4)
        let o2Ctx = CGContext(data: &out2, width: s, height: s, bitsPerComponent: 8,
                              bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        o2Ctx.draw(onBg, in: CGRect(x: 0, y: 0, width: s, height: s))
        XCTAssertGreaterThan(out2[(32 * s + 10) * 4], 180, "subject should be red photo")
        XCTAssertGreaterThan(out2[(32 * s + 54) * 4 + 2], 180, "background should be blue ASCII")
    }

    func testDetailBrushExtractsThinTwigFromCloudySky() {
        let w = 128, h = 128
        var skyPx = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let cloud = UInt8(215 - (x * 75 / w))
                let isTwig = (x == 64 || x == 65) && y > 20 && y < 108
                let v: UInt8 = isTwig ? 20 : cloud
                skyPx[i * 4..<i * 4 + 4] = [v, v, v, 255]
            }
        }
        let sCtx = CGContext(data: &skyPx, width: w, height: h, bitsPerComponent: 8,
                             bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let skyCG = sCtx.makeImage()!
        let stroke = SubjectIsolate.MaskStroke(points: [CGPoint(x: 0.5, y: 0.25), CGPoint(x: 0.5, y: 0.75)],
                                               radius: 0.2, kind: .detailDark)
        let mask = SubjectIsolate.applyStrokes([stroke], to: nil, width: w, height: h, detailSource: skyCG)!
        var mBuf = [UInt8](repeating: 0, count: w * h)
        let mCtx = grayContext(&mBuf, w, h)
        mCtx.draw(mask, in: CGRect(x: 0, y: 0, width: w, height: h))
        XCTAssertGreaterThan(mBuf[64 * w + 64], 180, "2px dark twig must be extracted cleanly")
        XCTAssertLessThan(mBuf[64 * w + 54], 30, "cloudy sky 10px away from twig must stay transparent")
    }

    func testOctantSubCellRoundTrip() {
        XCTAssertEqual(SubCellKind.octant.subW, 2)
        XCTAssertEqual(SubCellKind.octant.subH, 4)
        XCTAssertEqual(SubCell.character(kind: .octant, mask: 0), " ")
        XCTAssertEqual(SubCell.character(kind: .octant, mask: 255), "█")
        for m in 0..<256 {
            let ch = SubCell.character(kind: .octant, mask: m)
            XCTAssertEqual(SubCell.mask(of: ch, kind: .octant), m, "octant mask \(m) failed round-trip")
        }

        let s = 64
        var px = [UInt8](repeating: 0, count: s * s)
        for y in 0..<s {
            for x in 0..<s { px[y * s + x] = UInt8((x * 255) / (s - 1)) }
        }
        let ctx = grayContext(&px, s, s)
        let lines = SubCell.convert(image: ctx.makeImage()!, cols: 20, kind: .octant,
                                    binarize: .floydSteinberg, aspect: 2.0)!
        XCTAssertFalse(lines.isEmpty)
        XCTAssertNotNil(Render.subcellPNG(lines: lines, kind: .octant, dot: 4))

        let proxy = SubCell.proxyPNG(lines: lines, kind: .octant, dot: 4)!
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("gp-octant-proxy.png")
        try? proxy.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let reimported = SubCell.fromProxy(url: url, kind: .octant, cols: lines[0].count, rows: lines.count)
        XCTAssertEqual(reimported, lines)
    }

    func testLiveCoreMLMattingBiRefNetLite() throws {
        let fallbackURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AsciiCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // engine
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("app/Models/BiRefNetLite-1024-FP16Compute-FP32IO.mlmodelc")
        let modelPath = ProcessInfo.processInfo.environment["HIEROGRAM_BIREFNET_MODEL"] ?? fallbackURL.path
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw XCTSkip("BiRefNetLite model not found at \(modelPath)")
        }
        let matting = try CoreMLMatting(compiledURL: URL(fileURLWithPath: modelPath))

        // Build a 256x256 synthetic studio portrait silhouette (dark figure on bright backdrop).
        let s = 256
        var px = [UInt8](repeating: 235, count: s * s * 4)
        for y in 0..<s {
            for x in 0..<s {
                let dx = Double(x - s / 2), dyHead = Double(y - 76), dyBody = Double(y - 185)
                let inHead = (dx * dx + dyHead * dyHead) < 38 * 38
                let inBody = (dx * dx) / (68 * 68) + (dyBody * dyBody) / (78 * 78) < 1.0
                let i = (y * s + x) * 4
                if inHead || inBody {
                    px[i..<i + 4] = [35, 45, 70, 255]
                } else {
                    px[i + 3] = 255
                }
            }
        }
        let ctx = CGContext(data: &px, width: s, height: s, bitsPerComponent: 8,
                            bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let mask = matting.predictMask(for: ctx.makeImage()!)
        XCTAssertNotNil(mask, "CoreMLMatting.predictMask returned nil")
        let mw = mask!.width, mh = mask!.height
        var buf = [UInt8](repeating: 0, count: mw * mh)
        let mCtx = grayContext(&buf, mw, mh)
        mCtx.draw(mask!, in: CGRect(x: 0, y: 0, width: mw, height: mh))
        let fgCount = buf.filter { $0 > 127 }.count
        let fgRatio = Double(fgCount) / Double(buf.count)
        print("Live BiRefNetLite mask: \(mw)x\(mh), fgRatio=\(String(format: "%.3f", fgRatio))")
        XCTAssertGreaterThan(fgRatio, 0.01, "mask is unexpectedly empty")
        XCTAssertLessThan(fgRatio, 0.99, "mask is unexpectedly all-white")
    }

    private func grayContext(_ px: inout [UInt8], _ w: Int, _ h: Int) -> CGContext {
        CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    }

    private func writeTempPNG(_ image: CGImage, _ name: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }
}
