import XCTest
import AppKit
import CoreGraphics
import CryptoKit
import Metal
@testable import AsciiCore

/// Headless: never opens a window. Run with P4B_MEASURE=1 to record 120/160/320
/// GPU timestamps, end-to-end times, the exact p4a drag and batched look timings.
final class MetalPreviewTests: XCTestCase {
    private let root=URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var directory: URL {root.appendingPathComponent(".scratch/p4b3/results")}
    private func save(_ object: Any, _ name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: directory.appendingPathComponent(name))
    }
    private func photo() throws -> CGImage {try XCTUnwrap(Converter.loadOrientedImage(url: root.appendingPathComponent("app/Sources/Hierogram/Resources/sample-reaction.jpg")))}
    private func bytes(_ image: CGImage) throws -> [UInt8] {
        var result=[UInt8](repeating: 0, count: image.width*image.height*4)
        let context=try XCTUnwrap(CGContext(data: &result, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy);context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return result
    }
    private func error(_ a: CGImage, _ b: CGImage) throws -> (Double, CGImage) {
        XCTAssertEqual(a.width, b.width);XCTAssertEqual(a.height, b.height)
        let left=try bytes(a), right=try bytes(b)
        var difference=[UInt8](repeating: 0, count: left.count), sum=0
        for i in left.indices {
            let delta=abs(Int(left[i])-Int(right[i]))
            if i%4 != 3 {sum+=delta;difference[i]=UInt8(min(255, delta*10))} else {difference[i]=255}
        }
        let provider=try XCTUnwrap(CGDataProvider(data: Data(difference) as CFData))
        let diff=try XCTUnwrap(CGImage(width: a.width, height: a.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: a.width*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        return (Double(sum)/Double(a.width*a.height*3)/255, diff)
    }
    private func gpu() throws -> MetalPreview {
        let renderer=MetalPreview.shared
        guard renderer.device != nil else {throw XCTSkip("NO_METAL_DEVICE: rerun headlessly outside the sandbox")}
        XCTAssertTrue(renderer.available, renderer.initializationError ?? "A device exists but Metal library/pipeline creation failed")
        return try XCTUnwrap(renderer.available ? renderer : nil)
    }
    func testAtlasCoverageUsesActualInkAndExactPixelOriginWithoutMetal() throws {
        // Exercises the production atlas rasterizer, including the coverage issue
        // responsible for the large ANSI/PETSCII/Breed and text differences.
        for cell in [3, 8] {
            let side=max(16, cell*8)+cell%2, font=ArtInk.typeFont(size: CGFloat(cell)*1.6)
            let context=try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let black=MetalPreview.glyphCoverage(glyph:"▓", font: font, stroke: -1, ink: CGColor(gray: 0, alpha: 1), context: context, side: side, baseline: -CGFloat(cell)*0.65)
            let white=MetalPreview.glyphCoverage(glyph:"▓", font: font, stroke: -1, ink: CGColor(gray: 1, alpha: 1), context: context, side: side, baseline: -CGFloat(cell)*0.65)
            XCTAssertNotEqual(black.bytes, white.bytes,"A white atlas cannot represent dark glyph coverage")
            // Composite black coverage over white, then compare an independent
            // direct Core Text draw at exactly the same device pixel origin.
            context.setFillColor(gray: 1, alpha: 1);context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let line=CTLineCreateWithAttributedString(NSAttributedString(string:"▓", attributes: [NSAttributedString.Key(kCTFontAttributeName as String):font, NSAttributedString.Key(kCTForegroundColorAttributeName as String):CGColor(gray: 0, alpha: 1)]))
            context.textPosition=CGPoint(x: CGFloat(side)/2-black.width/2, y: floor(CGFloat(side)/2)-CGFloat(cell)*0.65)
            CTLineDraw(line, context)
            let p=context.data!.assumingMemoryBound(to: UInt8.self)
            let expected=withExtendedLifetime(context) {(0..<(side*side)).map {255-p[$0*4]}}
            XCTAssertEqual(black.bytes, expected)
            // Both quad bounds must land on integral device pixels. Odd cell
            // centres are half integral; the atlas matches that horizontal phase.
            XCTAssertEqual((CGFloat(cell)/2-CGFloat(side)/2).truncatingRemainder(dividingBy: 1), 0)
        }
    }

    func testNoDeviceFallbackIsByteIdenticalForEveryInk() throws {
        let renderer=MetalPreview(device: nil), image=ArtInkTests().image(), cols=24
        XCTAssertFalse(renderer.available)
        let stats=try XCTUnwrap(Converter.convertDetailed(image: image, cols: cols, mode: .tone, dic: GlyphDictionary.sfMono())?.stats)
        for name in ArtInk.all {
            var recipe=ArtRecipe();recipe.ink=name;recipe.inkHex="#1c435d";recipe.clearPaper=true
            let args: [Int: Character]=[0:"W", cols+1:" "]
            let expected=try XCTUnwrap(ArtInk.render(stats: stats, cols: cols, recipe: recipe, text:"light and shadow", dark: true, cell: 4, overrides: args))
            let actual=try XCTUnwrap(renderer.renderOrCPU(stats: stats, cols: cols, recipe: recipe, text:"light and shadow", dark: true, cell: 4, overrides: args))
            XCTAssertEqual(try bytes(actual), try bytes(expected), name)
            XCTAssertNil(renderer.render(stats: stats, cols: cols, recipe: recipe, text:"x", dark: false))
        }
        XCTAssertTrue(renderer.renderBatch(stats: stats, cols: cols, recipes: [ArtRecipe()], text:"x", dark: false).isEmpty)
    }
    func testPipelineFailureAndUnsupportedRecipesFallBack() throws {
        let renderer=MetalPreview(device: MTLCreateSystemDefaultDevice(), shaderSource:"intentionally invalid Metal source"), cols=12
        let stats=try XCTUnwrap(Converter.convertDetailed(image: ArtInkTests().image(), cols: cols, mode: .tone, dic: GlyphDictionary.sfMono())?.stats)
        XCTAssertFalse(renderer.available)
        if renderer.device != nil {XCTAssertNotNil(renderer.initializationError)}
        var r=ArtRecipe();r.ink="Typewriter";r.second="Braille";r.mix = .layer;r.amount=0.25
        let expected=try XCTUnwrap(ArtInk.render(stats: stats, cols: cols, recipe: r, text:"abc", dark: false))
        let actual=try XCTUnwrap(renderer.renderOrCPU(stats: stats, cols: cols, recipe: r, text:"abc", dark: false))
        XCTAssertEqual(try bytes(actual), try bytes(expected))
        XCTAssertEqual(Set(MetalPreview.supportedInks).union(MetalPreview.cpuOnly).union(MetalPreview.fidelityFallbacks), Set(ArtInk.all))
        XCTAssertTrue(Set(MetalPreview.supportedInks).isDisjoint(with: MetalPreview.cpuOnly))
        XCTAssertEqual(MetalPreview.textFallbacks.count, 11)
        for name in MetalPreview.textFallbacks {
            var recipe=ArtRecipe();recipe.ink=name
            XCTAssertFalse(MetalPreview.stageEligible(recipe, cols: 160), name)
            XCTAssertFalse(MetalPreview.supportedInks.contains(name), name)
        }
    }
    func testCPUExportGoldensRemainExact() throws {
        let url=root.appendingPathComponent(".scratch/p4a/golden-before.json")
        guard FileManager.default.fileExists(atPath: url.path) else {throw XCTSkip("p4a goldens are required for this workspace audit")}
        let golden=try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
        let image=try photo(), dic=GlyphDictionary.sfMono()
        var actual=[String: String]()
        func digest(_ data: Data)->String {SHA256.hash(data: data).map {String(format:"%02x", $0)}.joined()}
        for cols in [120, 160] {for name in ArtInk.all {
            var r=ArtRecipe();r.ink=name
            let out=try XCTUnwrap(Converter.convertDetailed(image: image, cols: cols, mode: .tone, dic: dic, art: r))
            let text=ArtInk.lines(stats: out.stats, cols: cols, recipe: r, text:"light and shadow", dark: false)
            let raster=try XCTUnwrap(ArtInk.render(stats: out.stats, cols: cols, recipe: r, text:"light and shadow", dark: false))
            actual["\(cols)/\(name)/text"]=digest(Data(text.joined(separator:"\n").utf8))
            actual["\(cols)/\(name)/raster"]=digest(try XCTUnwrap(raster.dataProvider?.data) as Data)
        }}
        try save(actual,"golden-cpu.json")
        XCTAssertEqual(actual.count, 204);XCTAssertEqual(actual, golden)
    }
    func testGPUIndicesAndRasterFidelity() throws {
        let image=try photo(), dic=GlyphDictionary.sfMono(), renderer=MetalPreview.shared
        var results=[String: Any](), sheet=[(String, CGImage, CGImage?, CGImage?)]()
        // Produce an honest unavailable sheet rather than comparing CPU to itself.
        // On a GPU-capable host this same test emits the actual CPU | GPU | diff x10.
        for cols in [120, 160] {
            var inks=[String: Any]()
            for name in ArtInk.all {
                var r=ArtRecipe();r.ink=name
                let stats=try XCTUnwrap(Converter.convertDetailed(image: image, cols: cols, mode: .tone, dic: dic, art: r)?.stats)
                let cpu=try XCTUnwrap(ArtInk.render(stats: stats, cols: cols, recipe: r, text:"light and shadow", dark: false))
                if !MetalPreview.supportedInks.contains(name) {
                    let fallback=try XCTUnwrap(renderer.renderOrCPU(stats: stats, cols: cols, recipe: r, text:"light and shadow", dark: false))
                    XCTAssertEqual(try bytes(cpu), try bytes(fallback),"CPU fallback changed: \(name)")
                    inks[name]=["status":"CPU_FALLBACK","meanAbsoluteDifference":0,"glyphMismatches":0]
                    sheet.append(("\(name) · \(cols) · CPU fallback", cpu, fallback, try error(cpu, fallback).1));continue
                }
                if renderer.device == nil {
                    inks[name]=["status":"NO_METAL_DEVICE","meanAbsoluteDifference":NSNull(),"glyphMismatches":NSNull()]
                    sheet.append(("\(name) · \(cols)", cpu, nil, nil));continue
                }
                let frame=try XCTUnwrap(renderer.render(stats: stats, cols: cols, recipe: r, text:"light and shadow", dark: false),"\(cols) \(name): device exists; GPU rendering failed")
                let (mad, diff)=try error(cpu, frame.image)
                let mismatches=zip(frame.selectedIndices, frame.referenceIndices).filter {$0 != $1}.count
                XCTAssertEqual(frame.selectedIndices.count, stats.rawMeans.count)
                XCTAssertEqual(mismatches, 0,"\(cols) \(name): different glyph")
                XCTAssertLessThanOrEqual(mad, 2.0/255,"\(cols) \(name): raster differs by \(mad*255)/255")
                inks[name]=["status":"measured","meanAbsoluteDifference":mad,"glyphMismatches":mismatches]
                sheet.append(("\(name) · \(cols)", cpu, frame.image, diff))
            }
            results[String(cols)]=inks
        }
        try save(results,"fidelity.json");try contactSheet(sheet)
        _=try gpu()
    }
    private func contactSheet(_ images: [(String, CGImage, CGImage?, CGImage?)]) throws {
        let tileW=256, tileH=160, labelH=24, rowH=tileH+labelH, w=tileW*3, h=32+rowH*images.count
        let context=try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 0.12, alpha: 1);context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        func label(_ text: String, _ x: CGFloat, _ y: CGFloat) {
            let attrs: [NSAttributedString.Key: Any]=[.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: CGColor(gray: 1, alpha: 1)]
            context.textPosition=CGPoint(x: x, y: y);CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs)), context)
        }
        for (i, title) in ["CPU","GPU","Difference ×10"].enumerated() {label(title, CGFloat(i*tileW+8), CGFloat(h-21))}
        for (row, entry) in images.enumerated() {
            let y=h-32-(row+1)*rowH
            label(entry.0, 8, CGFloat(y+tileH+6))
            for (col, image) in [entry.1, entry.2, entry.3].enumerated() {
                if let image {
                    let fit=min(CGFloat(tileW)/CGFloat(image.width), CGFloat(tileH)/CGFloat(image.height))
                    context.draw(image, in: CGRect(x: CGFloat(col*tileW), y: CGFloat(y), width: CGFloat(image.width)*fit, height: CGFloat(image.height)*fit))
                } else {label("NO METAL DEVICE", CGFloat(col*tileW+16), CGFloat(y+tileH/2))}
            }
        }
        let result=try XCTUnwrap(context.makeImage())
        try XCTUnwrap(CutoutFinish.png(result)).write(to: directory.appendingPathComponent("gpu-vs-cpu.png"))
    }
    func testGPUCurveBoundariesDiffusionAndAtlasReuse() throws {
        let renderer=try gpu(), cols=16, image=ArtInkTests().image(), dic=GlyphDictionary.sfMono()
        // Probe both sides of every ramp midpoint and special threshold, using
        // Float source samples but the CPU's original Double tone arithmetic.
        let thresholds: [Double]=[0, 1, 0.03, 0.04, 0.05, 0.06, 0.08, 0.25, 0.28, 0.32, 0.33, 0.45, 0.6, 0.66, 0.8]+(0..<70).map {(Double($0)+0.5)/70}
        let values=thresholds.flatMap {t in [-0.0000001, 0, 0.0000001].map {Float(1-min(1, max(0, t+$0)))}}
        for width in [120, 160] {
            let raw=(0..<(width*2)).map {values[$0%values.count]}, n=raw.count
            let stats=CellStats(means: raw, rawMeans: raw, toneLo: 0, toneHi: 1, inkPatches: [], edges: (0..<n).map {Float($0%3)*0.001+0.034}, gradX: (0..<n).map {cos(Float($0)*0.17)}, gradY: (0..<n).map {sin(Float($0)*0.17)}, rows: 2)
            for name in MetalPreview.supportedInks {
                var r=ArtRecipe();r.ink=name
                let frame=try XCTUnwrap(renderer.render(stats: stats, cols: width, recipe: r, text:"light and shadow", dark: false, cell: 3, curve: .linear))
                XCTAssertEqual(frame.selectedIndices, frame.referenceIndices,"Boundary probe: \(name), \(width)")
            }
        }
        for curve in ToneMap.allCases {for dark in [false, true] {
            for name in MetalPreview.supportedInks {
                var r=ArtRecipe();r.ink=name;r.gamma=1.7;r.exposure=0.2;r.contrast=1.3;r.offset=7
                let stats=try XCTUnwrap(Converter.convertDetailed(image: image, cols: cols, mode: .tone, dic: dic, toneMap: curve, art: r)?.stats)
                let frame=try XCTUnwrap(renderer.render(stats: stats, cols: cols, recipe: r, text:"Á龍 x", dark: dark, cell: 4, curve: curve))
                XCTAssertEqual(frame.selectedIndices, frame.referenceIndices,"\(name), \(curve), dark=\(dark)")
            }
        }}
        for dither: Dither in [.none, .ordered(size: 4, amount: 1), .blueNoise(amount: 1, seed: 42), .riemersma(amount: 1), .diffusion(kernel: .floydSteinberg, amount: 1, serpentine: true), .diffusion(kernel: .atkinson, amount: 1, serpentine: false)] {
            let out=try XCTUnwrap(Converter.convertDetailed(image: image, cols: cols, mode: .tone, dic: dic, dither: dither))
            var r=ArtRecipe();r.ink="Half"
            let lines=out.result.lines
            let cpu=try XCTUnwrap(ArtInk.render(stats: out.stats, cols: cols, recipe: r, text:"x", dark: false, cell: 4, lines: lines))
            let frame=try XCTUnwrap(renderer.render(stats: out.stats, cols: cols, recipe: r, text:"x", dark: false, cell: 4, lines: lines))
            XCTAssertLessThanOrEqual(try error(cpu, frame.image).0, 2.0/255)
            XCTAssertEqual(lines, out.result.lines,"GPU must never mutate the CPU diffusion solution")
        }
        let stats=try XCTUnwrap(Converter.convertDetailed(image: image, cols: cols, mode: .tone, dic: dic)?.stats)
        var r=ArtRecipe();r.ink="ANSI"
        _=try XCTUnwrap(renderer.render(stats: stats, cols: cols, recipe: r, text:"abc", dark: false))
        let usage=renderer.atlasUsage
        r.inkHex="#994422"
        _=try XCTUnwrap(renderer.render(stats: stats, cols: cols, recipe: r, text:"abc", dark: false))
        XCTAssertEqual(renderer.atlasUsage.textures, usage.textures)
        XCTAssertGreaterThan(renderer.atlasUsage.glyphs, usage.glyphs,"Core Text coverage depends on ink luminance, so a new colour needs its own coverage")
        let recoloured=renderer.atlasUsage
        _=try XCTUnwrap(renderer.render(stats: stats, cols: cols, recipe: r, text:"abc", dark: false))
        XCTAssertEqual(renderer.atlasUsage.glyphs, recoloured.glyphs,"Repeated colour must reuse coverage")
        let batch=renderer.renderBatch(stats: stats, cols: cols, recipes: [r], text:"abc", dark: false, cell: 8)
        let individual=try XCTUnwrap(renderer.render(stats: stats, cols: cols, recipe: r, text:"abc", dark: false))
        XCTAssertEqual(try bytes(XCTUnwrap(batch[r.ink]).image), try bytes(individual.image))
    }
    func testNativeTypePreviewPreservesFontGeometryAndDiffusedGlyphs() throws {
        let renderer=try gpu(), dic=GlyphDictionary.sfMono(), cols=120
        let font=CTFontCreateCopyWithAttributes(dic.font, 12, nil, nil)
        var glyph: CGGlyph=0, advance=CGSize.zero
        CTFontGetGlyphsForCharacters(font, [77], &glyph, 1)
        CTFontGetAdvancesForGlyphs(font, .default, &glyph, &advance, 1)
        let lineHeight=CTFontGetAscent(font)+CTFontGetDescent(font)+CTFontGetLeading(font), descent=CTFontGetDescent(font)
        let image=try photo()
        for dark in [false, true] {
            let out=try XCTUnwrap(Converter.convertDetailed(image: image, cols: cols, mode: .tone, dic: dic, dither: .diffusion(kernel: .floydSteinberg, amount: 1, serpentine: true)))
            let lines=out.result.lines, w=Int(ceil(advance.width*CGFloat(cols))), h=Int(ceil(lineHeight*CGFloat(lines.count)))
            let cpu=try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            cpu.setFillColor(gray: dark ? 0.05 : 1, alpha: 1);cpu.fill(CGRect(x: 0, y: 0, width: w, height: h))
            cpu.setFillColor(gray: dark ? 1 : 0, alpha: 1)
            for (r, line) in lines.enumerated() {
                var glyphs=[CGGlyph](), positions=[CGPoint]()
                for (c, ch) in line.enumerated() {
                    let chars=Array(String(ch).utf16)
                    XCTAssertEqual(chars.count, 1)
                    var g: CGGlyph=0;CTFontGetGlyphsForCharacters(font, chars, &g, 1)
                    glyphs.append(g);positions.append(CGPoint(x: advance.width*CGFloat(c), y: CGFloat(h)-lineHeight*CGFloat(r+1)+descent))
                }
                CTFontDrawGlyphs(font, glyphs, positions, glyphs.count, cpu)
            }
            XCTAssertNil(renderer.renderText(lines: lines, font: font, advance: advance.width, lineHeight: lineHeight, descent: descent, dark: dark),"Native CTFontDrawGlyphs must stay on CPU: fractional font origins cannot reuse CTLine coverage")
            XCTAssertNotNil(cpu.makeImage())
        }
        XCTAssertNil(renderer.renderText(lines: ["👩🏽‍💻"], font: font, advance: advance.width, lineHeight: lineHeight, descent: descent, dark: false),"Colour emoji must fall back to full-colour Core Text")
    }
    func testStageDevicePositionsAndLazyReadback() async throws {
        let renderer=try gpu(), dic=GlyphDictionary.sfMono(), image=try photo()
        let font=CTFontCreateCopyWithAttributes(dic.font, 12, nil, nil)
        var glyph: CGGlyph=0, advance=CGSize.zero
        CTFontGetGlyphsForCharacters(font, [77], &glyph, 1);CTFontGetAdvancesForGlyphs(font, .default, &glyph, &advance, 1)
        var results=[String: Any]()
        for cols in [120, 160] {
            var inks=[String: Any]()
            for name in MetalPreview.supportedInks {
                var r=ArtRecipe();r.ink=name
                let stats=try XCTUnwrap(Converter.convertDetailed(image: image, cols: cols, mode: .tone, dic: dic, art: r)?.stats)
                guard let frame=await renderer.renderAsync(stats: stats, cols: cols, recipe: r, text:"light and shadow", dark: false, cell: advance.width) else {
                    inks[name]=["status":"CPU_FALLBACK"];continue
                }
                XCTAssertFalse(frame.hasReadback,"Completing a stage frame must not copy texture pixels")
                let cpu=try XCTUnwrap(ArtInk.render(stats: stats, cols: cols, recipe: r, text:"light and shadow", dark: false, cell: advance.width))
                let mad=try error(cpu, frame.image).0
                XCTAssertTrue(frame.hasReadback)
                XCTAssertEqual(frame.selectedIndices, frame.referenceIndices,"Native stage glyphs: \(name)")
                XCTAssertLessThanOrEqual(mad, 2.0/255,"Device position fidelity: \(name), \(cols)")
                inks[name]=["status":"measured","meanAbsoluteDifference":mad,"glyphMismatches":zip(frame.selectedIndices, frame.referenceIndices).filter {$0 != $1}.count]
            }
            results[String(cols)]=inks
        }
        try save(results,"stage-fidelity.json")
    }

    func testThumbnailRasterFidelity() throws {
        let renderer=try gpu(), cols=36
        let stats=try XCTUnwrap(Converter.convertDetailed(image: try photo(), cols: cols, mode: .tone, dic: GlyphDictionary.sfMono())?.stats)
        let recipes=MetalPreview.supportedInks.filter {MetalPreview.thumbnailCandidates.contains($0)}.map {name in var r=ArtRecipe();r.ink=name;return r}
        let frames=renderer.renderBatch(stats: stats, cols: cols, recipes: recipes, text:"light and shadow", dark: false, cell: 3)
        var results=[String: Any]()
        for recipe in recipes {
            let frame=try XCTUnwrap(frames[recipe.ink])
            let cpu=try XCTUnwrap(ArtInk.render(stats: stats, cols: cols, recipe: recipe, text:"light and shadow", dark: false, cell: 3))
            let mad=try error(cpu, frame.image).0
            XCTAssertLessThanOrEqual(mad, 2.0/255,"Thumbnail fidelity: \(recipe.ink)")
            XCTAssertEqual(frame.selectedIndices, frame.referenceIndices)
            results[recipe.ink]=["status":"measured","meanAbsoluteDifference":mad]
        }
        try save(results,"thumbnail-fidelity.json")
    }

    func testGPUPreviewTimings() async throws {
        guard ProcessInfo.processInfo.environment["P4B_MEASURE"] == "1" else {throw XCTSkip("Opt-in headless GPU benchmark: P4B_MEASURE=1")}
        guard MetalPreview.shared.device != nil else {
            var unavailable=[String: Any]()
            for cols in [120, 160, 320] {unavailable[String(cols)]=Dictionary(uniqueKeysWithValues: MetalPreview.supportedInks.map {($0, ["status":"NO_METAL_DEVICE","gpuMedianSeconds":NSNull(),"wallMedianSeconds":NSNull()] as [String: Any])})}
            unavailable["drag"]=["status":"NO_METAL_DEVICE"]
            unavailable["lookStrip"]=["status":"NO_METAL_DEVICE"]
            try save(unavailable,"timings.json");throw XCTSkip("NO_METAL_DEVICE: no timings fabricated")
        }
        let renderer=try gpu(), image=try photo(), dic=GlyphDictionary.sfMono()
        var timings=[String: Any]()
        let font=CTFontCreateCopyWithAttributes(dic.font, 12, nil, nil)
        var glyph: CGGlyph=0, advance=CGSize.zero
        CTFontGetGlyphsForCharacters(font, [77], &glyph, 1);CTFontGetAdvancesForGlyphs(font, .default, &glyph, &advance, 1)
        for cols in [120, 160, 320] {
            var inks=[String: Any]()
            for name in MetalPreview.supportedInks {
                var r=ArtRecipe();r.ink=name
                let stats=try XCTUnwrap(Converter.convertDetailed(image: image, cols: cols, mode: .tone, dic: dic, art: r)?.stats)
                var gpu=[Double](), wall=[Double](), preparation=[Double](), readback=[Double](), cpu=[Double](), stage=[Double](), stagePreparation=[Double]()
                for iteration in 0..<8 {
                    let start=ProcessInfo.processInfo.systemUptime
                    let result=await renderer.renderAsync(stats: stats, cols: cols, recipe: r, text:"light and shadow", dark: false)
                    let frame=try XCTUnwrap(result)
                    let elapsed=ProcessInfo.processInfo.systemUptime-start
                    XCTAssertFalse(frame.hasReadback)
                    let rb=ProcessInfo.processInfo.systemUptime
                    _=frame.image
                    let read=ProcessInfo.processInfo.systemUptime-rb
                    let cs=ProcessInfo.processInfo.systemUptime
                    let cpuImage=ArtInk.render(stats: stats, cols: cols, recipe: r, text:"light and shadow", dark: false, cell: advance.width)
                    let ce=ProcessInfo.processInfo.systemUptime-cs
                    XCTAssertNotNil(cpuImage)
                    let ss=ProcessInfo.processInfo.systemUptime
                    let stageFrame=await renderer.renderAsync(stats: stats, cols: cols, recipe: r, text:"light and shadow", dark: false, cell: advance.width)
                    let se=ProcessInfo.processInfo.systemUptime-ss
                    if iteration>0 {
                        wall.append(elapsed);gpu.append(frame.gpuSeconds);preparation.append(frame.preparationSeconds);readback.append(read);cpu.append(ce)
                        if let stageFrame {stage.append(se);stagePreparation.append(stageFrame.preparationSeconds)}
                    }
                }
                func median(_ values: [Double])->Double {values.sorted()[values.count/2]}
                var row: [String: Any]=["status":"measured","gpuMedianSeconds":median(gpu),"wallMedianSeconds":median(wall),"preparationMedianSeconds":median(preparation),"readbackMedianSeconds":median(readback),"cpuStageMedianSeconds":median(cpu),"gpuSamplesSeconds":gpu,"wallSamplesSeconds":wall,"stageCell":advance.width]
                if !stage.isEmpty {row["stageWallMedianSeconds"]=median(stage);row["stagePreparationMedianSeconds"]=median(stagePreparation)}
                inks[name]=row
            }
            timings[String(cols)]=inks
        }
        let source=ArtInkTests().image()
        var wall=[Double](), gpuSamples=[Double]()
        for i in 0..<9 {
            var r=ArtRecipe();r.ink="Engraving";r.second="Braille";r.mix = .edges;r.contrast=1+Double(max(0, i-1))*0.03
            let start=ProcessInfo.processInfo.systemUptime
            let out=try XCTUnwrap(Converter.convertDetailed(image: source, cols: 160, mode: .tone, dic: dic, dither: .diffusion(kernel: .floydSteinberg, amount: 1, serpentine: true), art: r))
            let frame=await renderer.renderAsync(stats: out.stats, cols: 160, recipe: r, text:"light and shadow", dark: false, cell: advance.width)
            if frame == nil {XCTAssertNotNil(ArtInk.render(stats: out.stats, cols: 160, recipe: r, text:"light and shadow", dark: false, cell: advance.width))}
            if i>0 {wall.append(ProcessInfo.processInfo.systemUptime-start);gpuSamples.append(frame?.gpuSeconds ?? 0)}
        }
        timings["drag"]=["path":gpuSamples.contains(where: {$0>0}) ? "GPU" : "CPU_FALLBACK","wallMedianSeconds":wall.sorted()[4],"maxSeconds":wall.max()!,"wallSamplesSeconds":wall,"gpuSamplesSeconds":gpuSamples]
        let stats=try XCTUnwrap(Converter.convertDetailed(image: image, cols: 36, mode: .tone, dic: dic)?.stats)
        let recipes=ArtInk.all.filter {MetalPreview.supportedInks.contains($0) || MetalPreview.textFallbacks.contains($0)}.map {name in var r=ArtRecipe();r.ink=name;return r}
        let start=ProcessInfo.processInfo.systemUptime
        let batch=renderer.renderBatch(stats: stats, cols: 36, recipes: recipes.filter {MetalPreview.thumbnailCandidates.contains($0.ink)}, text:"light and shadow", dark: false)
        let fallbackRecipes=recipes.filter {batch[$0.ink] == nil}
        let fallbackImages=RowWork.map(fallbackRecipes.count) {i in ArtInk.render(stats: stats, cols: 36, recipe: fallbackRecipes[i], text:"light and shadow", dark: false, cell: 3)}
        XCTAssertTrue(fallbackImages.allSatisfy {$0 != nil})
        timings["lookStrip"]=["count":recipes.count,"gpuCount":batch.count,"wallSeconds":ProcessInfo.processInfo.systemUptime-start,"batchGPUSeconds":batch.values.first?.gpuSeconds ?? 0]
        try save(timings,"timings.json")
    }
}
