import XCTest
import CoreGraphics
import CoreText
import ImageIO
@testable import AsciiCore

final class ArtInkTests: XCTestCase {
    func image() -> CGImage {
        let w = 320, h = 200
        var bytes = [UInt8](repeating: 255, count: w*h*4)
        for y in 0..<h {for x in 0..<w {
            let i = (y*w+x)*4
            bytes[i] = UInt8(x*255/w);bytes[i+1] = UInt8(y*255/h);bytes[i+2] = UInt8((x+y)*255/(w+h))
        }}
        return bytes.withUnsafeMutableBytes { p in
            CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        }
    }
    func testCurveIdentityBoundsAndMonotonicity() {
        var a = ArtRecipe()
        for n in 0...100 {let x = Double(n)/100;XCTAssertEqual(a.tone(x), x, accuracy: 1e-9)}
        for exposure in [-1.0, 0, 1] {for contrast in [0.4, 1, 2.5] {for gamma in [0.4, 1, 2.5] {
            a.exposure=exposure;a.contrast=contrast;a.gamma=gamma
            let values=(0...100).map {a.tone(Double($0)/100)}
            XCTAssertTrue(values.allSatisfy {(0...1).contains($0)})
            XCTAssertEqual(values, values.sorted())
        }}}
        a=ArtRecipe();a.exposure=1;XCTAssertEqual(a.tone(0.25), 0.75, accuracy: 1e-9)
        a=ArtRecipe();a.gamma=2;XCTAssertEqual(a.tone(0.25), 1-sqrt(0.75), accuracy: 1e-9)
    }
    func testEveryLibraryEntryAndFamilyRenders() throws {
        XCTAssertEqual(Set(ArtInk.all).count, ArtInk.all.count)
        let dic = GlyphDictionary.sfMono()
        let stats = try XCTUnwrap(Converter.convertDetailed(image: image(), cols: 36, mode: .full, dic: dic)?.stats)
        let previews=URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".scratch/p3a/ink-previews")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        let sheet=CGContext(data: nil, width: 7*288, height: 8*220, bitsPerComponent: 8, bytesPerRow: 7*288*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        sheet.setFillColor(gray: 0.12, alpha: 1);sheet.fill(CGRect(x: 0, y: 0, width: 7*288, height: 8*220))
        var ordinal = 0
        for (family, names) in ArtInk.families {
            for name in names where !ArtInk.deferred.contains(name) {
                var recipe=ArtRecipe();recipe.ink=name
                let output=try XCTUnwrap(ArtInk.render(stats: stats, cols: 36, recipe: recipe, text:"a photograph writes itself", dark: false),"\(family)/\(name)")
                XCTAssertEqual(output.width, 288)
                if let png=CutoutFinish.png(output) {try png.write(to: previews.appendingPathComponent(name+".png"))}
                let col=ordinal%7, row=ordinal/7
                sheet.draw(output, in: CGRect(x: col*288, y: (7-row)*220+24, width: 288, height: 180))
                let title=CTLineCreateWithAttributedString(NSAttributedString(string: name, attributes: [NSAttributedString.Key(kCTFontAttributeName as String):CTFontCreateWithName(".AppleSystemUIFont" as CFString, 14, nil), NSAttributedString.Key(kCTForegroundColorAttributeName as String):CGColor(gray: 0.9, alpha: 1)]))
                sheet.textPosition=CGPoint(x: col*288+8, y: (7-row)*220+6);CTLineDraw(title, sheet);ordinal += 1
                let data=try XCTUnwrap(output.dataProvider?.data) as Data
                XCTAssertGreaterThan(Set(data).count, 2,"\(name) must lay down visible ink")
            }
        }
        if let image=sheet.makeImage(), let png=CutoutFinish.png(image) {try png.write(to: previews.deletingLastPathComponent().appendingPathComponent("ink-contact-sheet.png"))}
    }
    func testWritingAndScreenMappings() {
        XCTAssertEqual(ArtInk.glyph(ink:"Words", darkness: 1, index: 2, text:"abcd"),"c")
        XCTAssertEqual(ArtInk.glyph(ink:"Code", darkness: 1, index: 0, text:""),"f")
        XCTAssertEqual(ArtInk.glyph(ink:"Binary", darkness: 1, index: 1, text:""),"1")
        XCTAssertEqual(ArtInk.glyph(ink:"Morse", darkness: 0, index: 0, text:"")," ")
        XCTAssertEqual(ArtInk.glyph(ink:"Blocks", darkness: 1, index: 0, text:""),"█")
        XCTAssertNotEqual(ArtInk.glyph(ink:"Runes", darkness: 1, index: 0, text:"a"), ArtInk.glyph(ink:"Kana", darkness: 1, index: 0, text:"a"))
    }
    func testFiveMixLaws() {
        func shares(_ m: InkMixMode, _ t: Double, _ k: Double=0.7, _ edge: Double=0.8, _ mask: Double=0.9)->(Double, Double) {ArtInk.share(mode: m, amount: t, x: 0, y: 0, darkness: k, edge: edge, mask: mask)}
        for m in InkMixMode.allCases {XCTAssertEqual(shares(m, 0).1, 0);XCTAssertEqual(shares(m, 1).1, 1)}
        XCTAssertEqual(shares(.luma, 0.2).1, 0);XCTAssertEqual(shares(.luma, 0.4).1, 1)
        XCTAssertEqual(shares(.edges, 0.1).1, 0);XCTAssertEqual(shares(.edges, 0.5).1, 1)
        XCTAssertEqual(shares(.mask, 0.2).1, 1);XCTAssertEqual(shares(.mask, 0.2, 0.7, 0.8, 0.1).1, 0)
        XCTAssertEqual(shares(.layer, 0.25).0, 1);XCTAssertEqual(shares(.layer, 0.25).1, 0.5)
        let count=(0..<4).flatMap {y in (0..<4).map {x in ArtInk.share(mode: .weave, amount: 0.5, x: x, y: y, darkness: 0, edge: 0, mask: 0).1}}.reduce(0, +)
        XCTAssertEqual(count, 8)
    }
    func testTransparentPaperAndCellEdits() throws {
        let stats=try XCTUnwrap(Converter.convertDetailed(image: image(), cols: 24, mode: .tone, dic: GlyphDictionary.sfMono())?.stats)
        var recipe=ArtRecipe();recipe.ink="Stipple";recipe.clearPaper=true
        let a=try XCTUnwrap(ArtInk.render(stats: stats, cols: 24, recipe: recipe, text:"test", dark: false))
        let data=try XCTUnwrap(a.dataProvider?.data) as Data
        XCTAssertTrue(stride(from: 3, to: data.count, by: 4).contains {data[$0]==0})
        let b=try XCTUnwrap(ArtInk.render(stats: stats, cols: 24, recipe: recipe, text:"test", dark: false, overrides: [0:"X"]))
        XCTAssertNotEqual(data, try XCTUnwrap(b.dataProvider?.data) as Data)
    }
    func testRiemersmaIsDeterministicAndAmountZeroIsTone() throws {
        let img=image(), dic=GlyphDictionary.sfMono()
        let a=try XCTUnwrap(Converter.convertDetailed(image: img, cols: 50, mode: .tone, dic: dic, dither: .riemersma(amount: 1)))
        let b=try XCTUnwrap(Converter.convertDetailed(image: img, cols: 50, mode: .tone, dic: dic, dither: .riemersma(amount: 1)))
        XCTAssertEqual(a.result.lines, b.result.lines)
        let zero=try XCTUnwrap(Converter.convertDetailed(image: img, cols: 50, mode: .tone, dic: dic, dither: .riemersma(amount: 0)))
        let tone=try XCTUnwrap(Converter.convertDetailed(image: img, cols: 50, mode: .tone, dic: dic, dither: Dither.none))
        XCTAssertEqual(zero.result.lines, tone.result.lines)
        XCTAssertNotEqual(a.result.lines, tone.result.lines)
    }
    func testDiscordWrappingAndFenceEscaping() {
        let message=DiscordExport.plainMessage(lines: ["abc def","```inside"], options: .init(wrapWidth: 4))
        XCTAssertTrue(message.hasPrefix("```\n"));XCTAssertTrue(message.hasSuffix("\n```"))
        XCTAssertEqual(message.components(separatedBy:"```").count, 3)
        XCTAssertTrue(message.contains("abc"))
    }
    func test160ColumnDragRenderTiming() throws {
        let img=image(), dic=GlyphDictionary.sfMono()
        var times: [Double]=[]
        for i in 0..<8 {
            var recipe=ArtRecipe();recipe.ink="Engraving";recipe.second="Braille";recipe.mix = .edges;recipe.contrast=1+Double(i)*0.03
            let start=Date()
            let output=try XCTUnwrap(Converter.convertDetailed(image: img, cols: 160, mode: .tone, dic: dic, dither: .diffusion(kernel: .floydSteinberg, amount: 1, serpentine: true), art: recipe))
            XCTAssertNotNil(ArtInk.render(stats: output.stats, cols: 160, recipe: recipe, text:"light and shadow", dark: false))
            times.append(Date().timeIntervalSince(start))
        }
        let sorted=times.sorted()
        let report: [String: Any] = ["columns":160,"mode":"tone + Floyd–Steinberg + Engraving/Braille Edges raster","samplesSeconds":times,"medianSeconds":sorted[4],"maxSeconds":sorted.last!]
        let timingsURL=URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hierogram-p3a-timings.json")
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: timingsURL)
        print("P3A 160-column conversion + mixed ink raster: median=\(sorted[4])s max=\(sorted.last!)s samples=\(times)")
        XCTAssertLessThan(sorted[4], 0.25,"160-column drag should remain interactive")
    }
}

extension ArtInkTests {
    func testMaskMixTextUsesActualSubjectAndGIFUsesArtRenderer() throws {
        let img=image(), dic=GlyphDictionary.sfMono()
        let stats=try XCTUnwrap(Converter.convertDetailed(image: img, cols: 24, mode: .tone, dic: dic)?.stats)
        var recipe=ArtRecipe();recipe.ink="Binary";recipe.second="Words";recipe.mix = .mask
        let n=stats.rows*24
        let a=ArtInk.lines(stats: stats, cols: 24, recipe: recipe, text:"zzzz", dark: false, mask: [Float](repeating: 0, count: n))
        let b=ArtInk.lines(stats: stats, cols: 24, recipe: recipe, text:"zzzz", dark: false, mask: [Float](repeating: 1, count: n))
        XCTAssertNotEqual(a, b);XCTAssertTrue(b.joined().contains("z"))
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".gif")
        defer {try? FileManager.default.removeItem(at: url)}
        let data=NSMutableData()
        let dest=try XCTUnwrap(CGImageDestinationCreateWithData(data,"com.compuserve.gif" as CFString, 2, nil))
        CGImageDestinationAddImage(dest, img, nil);CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest));try (data as Data).write(to: url)
        var calls=0
        let output=try XCTUnwrap(GifConvert.convert(url: url, cols: 24, mode: .tone, dic: dic, renderFrame: {_ in
            calls += 1
            return ArtInk.render(stats: stats, cols: 24, recipe: recipe, text:"zzzz", dark: false)
        }))
        XCTAssertEqual(calls, 2)
        let source=try XCTUnwrap(CGImageSourceCreateWithData(output as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
    }
}

extension ArtInkTests {
    func testSubcellExposureAndCurveReachTheEncodedText() throws {
        let img=image()
        var base=ArtRecipe()
        let a=try XCTUnwrap(SubCell.convert(image: img, cols: 30, kind: .braille, binarize: .fixed(0.5), aspect: 2, art: base))
        base.exposure=1
        let b=try XCTUnwrap(SubCell.convert(image: img, cols: 30, kind: .braille, binarize: .fixed(0.5), aspect: 2, art: base))
        XCTAssertNotEqual(a, b)
        base=ArtRecipe();base.gamma=2
        let c=try XCTUnwrap(SubCell.convert(image: img, cols: 30, kind: .quad, binarize: .fixed(0.5), aspect: 2, art: base, toneMap: .scurve))
        let d=try XCTUnwrap(SubCell.convert(image: img, cols: 30, kind: .quad, binarize: .fixed(0.5), aspect: 2, art: ArtRecipe(), toneMap: .linear))
        XCTAssertNotEqual(c, d)
    }
}
