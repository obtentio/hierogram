import AppKit
import AsciiCore
import CoreImage

extension Model {
    nonisolated static func renderDisplay(
        cols: Int, rows: Int, dic: GlyphDictionary, settings: Settings,
        displayLines: [String], colourCells: [[ColourCell]], scopeLayers: Set<ScopeLayer>,
        stats: CellStats?, artMask: [Float]?, chosen: [Int], bandSolo: Band?, spotlight: Int?,
        goldenDiffSet: Set<Int>?, overrides: [Int: Character], squint: Bool, inkMatch: Bool,
        compareAMeanInk: Double?, dualLayer: DualLayerMode, depthMode: ArtDepth,
        transparentPaper: Bool, photoCG: CGImage?, maskEngine: MaskEngine, coreMask: CGImage?,
        analysis: SubjectIsolate.Analysis?, visionMask: CGImage?, selected: Set<Int>,
        strokes: [SubjectIsolate.MaskStroke], smartSnap: Bool
    ) async -> (CGImage?, CGFloat, CGFloat, Double, Int, Int, MetalPreviewFrame?)? {
        let pointSize: CGFloat = 12
        let f = CTFontCreateCopyWithAttributes(dic.font, pointSize, nil, nil)
        var glyphM: CGGlyph = 0
        var adv = CGSize.zero
        CTFontGetGlyphsForCharacters(f, [UniChar(UnicodeScalar("M").value)], &glyphM, 1)
        CTFontGetAdvancesForGlyphs(f, .default, &glyphM, &adv, 1)
        let lineH = CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f)
        let descent = CTFontGetDescent(f)
        let W = Int(ceil(adv.width * CGFloat(cols)))
        let H = Int(ceil(lineH * CGFloat(rows)))
        guard W > 0, H > 0 else { return nil }
        let usesArtDrawing=settings.art.ink != "Type" || settings.art.second != nil || settings.art.paper != "Auto" || settings.art.clearPaper || !settings.art.inkHex.isEmpty || !settings.art.cellHex.isEmpty
        // Keep composite/filter-dependent displays on the exact CPU path.
        // Pixel consumers request a lazy readback; the stage presents
        // the completed texture without copying it to the CPU.
        if dualLayer == .off, !squint, !inkMatch,
           let stats,
           usesArtDrawing, depthMode == .off, scopeLayers.isEmpty, bandSolo == nil, spotlight == nil, goldenDiffSet == nil,
           MetalPreview.stageEligible(settings.art,cols:cols),
           let frame=await MetalPreview.shared.renderAsync(stats:stats,cols:cols,recipe:settings.art,text:settings.word,dark:settings.dark,cell:adv.width,lines:displayLines,mask:artMask,overrides:overrides,colours:colourCells,curve:settings.toneMap) {
            let inkVal=chosen.isEmpty ? 1.0 : chosen.reduce(0.0) {$0+Double(dic.perceivedLum[$1])}/Double(max(rows*cols,1))
            return (nil,adv.width,lineH,inkVal,W,H,frame)
        }
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let paperGray: CGFloat = settings.dark ? 0.05 : 1
        if transparentPaper {
            ctx.clear(CGRect(x: 0, y: 0, width: W, height: H))
        } else {
            ctx.setFillColor(gray: paperGray, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        }
        // Shared cell boundaries tile the bitmap with no antialias seams.
        func blockRect(c: Int, r: Int, sx: Int, sy: Int, kind: SubCellKind) -> CGRect {
            let x0 = (adv.width * (CGFloat(c) + CGFloat(sx) / CGFloat(kind.subW)))
            let x1 = (adv.width * (CGFloat(c) + CGFloat(sx + 1) / CGFloat(kind.subW)))
            let y0 = (CGFloat(H) - lineH * (CGFloat(r) + CGFloat(sy + 1) / CGFloat(kind.subH)))
            let y1 = (CGFloat(H) - lineH * (CGFloat(r) + CGFloat(sy) / CGFloat(kind.subH)))
            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }

        let scope: (clip: [Float], band: [Float], peak: [Float])? = {
            guard !scopeLayers.isEmpty, let stats, !chosen.isEmpty else { return nil }
            let w = Converter.scope(stats: stats, chosen: chosen, cols: cols, toneMap: settings.toneMap)
            return (w.clipping, w.banding, w.peaking)
        }()

        var colorCache: [UInt32: CGColor] = [:]
        func cgColor(_ rgba: UInt32) -> CGColor {
            if let c = colorCache[rgba] { return c }
            let c = CGColor(srgbRed: CGFloat((rgba >> 24) & 0xFF) / 255,
                            green: CGFloat((rgba >> 16) & 0xFF) / 255,
                            blue: CGFloat((rgba >> 8) & 0xFF) / 255,
                            alpha: CGFloat(rgba & 0xFF) / 255)
            colorCache[rgba] = c
            return c
        }
        var fallbackCache: [CellKey: CTLine] = [:]
        func fallbackLine(_ ch: Character, rgba: UInt32) -> CTLine {
            let key = CellKey(ch: ch, rgba: rgba)
            if let line = fallbackCache[key] { return line }
            let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: cgColor(rgba)]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(ch), attributes: attrs))
            fallbackCache[key] = line
            return line
        }
        var inkSum: Double = 0

        for r in 0..<rows {
            if Task.isCancelled { return nil }
            let yTop = CGFloat(H) - lineH * CGFloat(r + 1)
            let chars = Array(displayLines[r])
            let count = min(cols, chars.count)
            var rowFg = [UInt32](repeating: settings.dark ? 0xFFFF_FFFF : 0x0000_00FF, count: count)
            var rowGlyphs = [CGGlyph](repeating: 0, count: count)
            var rowPositions = [CGPoint](repeating: .zero, count: count)

            for c in 0..<count {
                let i = r * cols + c
                let ch = chars[c]
                var fgRGBA: UInt32 = settings.dark ? 0xFFFF_FFFF : 0x0000_00FF
                var bgRGBA: UInt32?
                if !transparentPaper, !colourCells.isEmpty, r < colourCells.count, c < colourCells[r].count {
                    let cell = colourCells[r][c]
                    fgRGBA = UInt32(cell.fg.r) << 24 | UInt32(cell.fg.g) << 16 | UInt32(cell.fg.b) << 8 | 0xFF
                    bgRGBA = UInt32(cell.bg.r) << 24 | UInt32(cell.bg.g) << 16 | UInt32(cell.bg.b) << 8 | 0xFF
                }
                if let scope {
                    if scopeLayers.contains(.clipping), scope.clip[i] > 0 { bgRGBA = 0xD933_268C }
                    else if scopeLayers.contains(.banding), scope.band[i] > 0 { bgRGBA = 0xF2A6_1A80 }
                    else if scopeLayers.contains(.peaking), scope.peak[i] > 0 { bgRGBA = 0x3373_F280 }
                }
                let dimBand = bandSolo.map { solo in
                    stats.map { !chosen.isEmpty && !solo.contains($0.rawMeans[i]) } ?? false
                } ?? false
                let dimSpot = spotlight.map { !chosen.isEmpty && chosen[i] != $0 } ?? false
                if dimBand || dimSpot {
                    fgRGBA = (fgRGBA & 0xFFFF_FF00) | 38
                    if let b = bgRGBA { bgRGBA = (b & 0xFFFF_FF00) | 38 }
                }
                if let spot = spotlight, !chosen.isEmpty, chosen[i] == spot { bgRGBA = 0x3399_4D59 }
                if let diff = goldenDiffSet, diff.contains(i) { bgRGBA = 0xB333_CC80 }
                if overrides[i] != nil { bgRGBA = 0x1A80_E64D }
                if let b = bgRGBA {
                    ctx.setFillColor(cgColor(b))
                    ctx.fill(CGRect(x: adv.width * CGFloat(c), y: yTop, width: adv.width, height: lineH))
                }
                if !chosen.isEmpty {
                    inkSum += Double(dic.perceivedLum[chosen[i]])
                } else if let kind = settings.dialect.kind, let mask = SubCell.mask(of: ch, kind: kind) {
                    let dots = kind.subW * kind.subH
                    inkSum += 1 - Double(mask.nonzeroBitCount) / Double(dots)
                }
                if let kind = settings.dialect.kind, kind != .braille,
                   let mask = SubCell.mask(of: ch, kind: kind) {
                    ctx.setFillColor(cgColor(fgRGBA))
                    ctx.setShouldAntialias(false)
                    for sy in 0..<kind.subH {
                        for sx in 0..<kind.subW where SubCell.inked(kind: kind, mask: mask, sx: sx, sy: sy) {
                            ctx.fill(blockRect(c: c, r: r, sx: sx, sy: sy, kind: kind))
                        }
                    }
                    ctx.setShouldAntialias(true)
                    continue
                }
                rowFg[c] = fgRGBA
                rowPositions[c] = CGPoint(x: adv.width * CGFloat(c), y: yTop + descent)
                var u = Array(String(ch).utf16)
                if u.count == 1 {
                    var g: CGGlyph = 0
                    if CTFontGetGlyphsForCharacters(f, &u, &g, 1) { rowGlyphs[c] = g }
                }
            }

            // Batch contiguous runs of equal fg colour with CTFontDrawGlyphs;
            // only fall back to CTLineDraw for glyphs missing from primary font (e.g. braille).
            var c = 0
            while c < count {
                if let kind = settings.dialect.kind, kind != .braille,
                   SubCell.mask(of: chars[c], kind: kind) != nil {
                    c += 1
                    continue
                }
                if rowGlyphs[c] == 0 {
                    let ch = chars[c]
                    if ch != " " {
                        let ctLine = fallbackLine(ch, rgba: rowFg[c])
                        ctx.textPosition = rowPositions[c]
                        CTLineDraw(ctLine, ctx)
                    }
                    c += 1
                    continue
                }
                let runFg = rowFg[c]
                var end = c + 1
                while end < count, rowGlyphs[end] != 0, rowFg[end] == runFg { end += 1 }
                ctx.setFillColor(cgColor(runFg))
                CTFontDrawGlyphs(f, Array(rowGlyphs[c..<end]), Array(rowPositions[c..<end]), end - c, ctx)
                c = end
            }
        }

        let meanInkVal = chosen.isEmpty && settings.dialect.kind == nil && settings.dialect != .word
            ? 1.0 : inkSum / Double(max(rows * cols, 1))
        guard var image = ctx.makeImage() else { return nil }
        if let stats, usesArtDrawing {
            if let inkImage = ArtInk.render(stats:stats,cols:cols,recipe:settings.art,text:settings.word,dark:settings.dark,cell:adv.width,lines:displayLines,mask:artMask,overrides:overrides,colours:colourCells,curve:settings.toneMap) { image = inkImage }
        }
        if dualLayer != .off, let photoCG {
            if transparentPaper {
                // Empty paper reveals the photo, including under the soft silhouette.
                let photo = CIImage(cgImage: photoCG)
                let ink = CIImage(cgImage: image).transformed(by: CGAffineTransform(
                    scaleX: CGFloat(photoCG.width) / CGFloat(image.width),
                    y: CGFloat(photoCG.height) / CGFloat(image.height)))
                if let overPhoto = CIContext().createCGImage(ink.composited(over: photo), from: photo.extent) {
                    image = overPhoto
                } else if let context = CGContext(data:nil,width:photoCG.width,height:photoCG.height,bitsPerComponent:8,bytesPerRow:photoCG.width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) {
                    let bounds = CGRect(x:0,y:0,width:photoCG.width,height:photoCG.height)
                    context.draw(photoCG,in:bounds); context.draw(image,in:bounds)
                    if let composited = context.makeImage() { image = composited }
                }
            }
            let baseMask: CGImage? = maskEngine != .vision ? coreMask : (analysis?.softMask(for: selected) ?? visionMask)
            if let finalMask = SubjectIsolate.applyStrokes(strokes, to: baseMask,
                                                           width: photoCG.width, height: photoCG.height,
                                                           smartSnapGuide: smartSnap ? photoCG : nil, detailSource: photoCG),
               let dual = SubjectIsolate.dualLayerComposite(photo: photoCG, ascii: image, mask: finalMask,
                                                            asciiOnSubject: dualLayer == .subjectAscii) {
                image = dual
            }
        }
        func filtered(_ name: String, parameters: [String: Any]) -> CGImage? {
            let ci = CIImage(cgImage: image)
            let inputs = parameters.merging([kCIInputImageKey: ci]) { _, image in image }
            guard let output = CIFilter(name: name, parameters: inputs)?.outputImage?.cropped(to: ci.extent) else { return nil }
            return CIContext().createCGImage(output, from: ci.extent)
        }
        if squint, let blurred = filtered("CIGaussianBlur", parameters: [kCIInputRadiusKey: 6.0]) {
            image = blurred
        }
        if inkMatch, let aInk = compareAMeanInk,
           let matched = filtered("CIColorControls", parameters: [kCIInputBrightnessKey: (aInk - meanInkVal) * 0.5]) {
            image = matched
        }
        return (image, adv.width, lineH, meanInkVal, W, H, nil)
    }
}

private struct CellKey: Hashable {
    let ch: Character
    let rgba: UInt32
}

