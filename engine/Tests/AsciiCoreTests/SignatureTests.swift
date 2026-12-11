import XCTest
import CoreGraphics
import CoreText
import ImageIO
@testable import AsciiCore

final class SignatureTests: XCTestCase {
    let root=URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func portrait() throws -> CGImage {
        let source=try XCTUnwrap(CGImageSourceCreateWithURL(root.appendingPathComponent("app/Sources/Hierogram/Resources/sample-reaction.jpg") as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }
    func stats(_ cols: Int = 120) throws -> CellStats {try XCTUnwrap(Converter.convertDetailed(image: portrait(), cols: cols, mode: .tone, dic: GlyphDictionary.sfMono())?.stats)}
    func testCarryRoundTripAndSingleLetterDamage() throws {
        XCTAssertEqual(Carry.tiers.map(\.count), [Int](repeating: 8, count: 9));XCTAssertEqual(Set(Carry.tiers.flatMap {$0}).count, 72)
        let start=Date(), encoded=try Carry.encode(image: portrait(), cols: 120)
        let decoded=try Carry.decode(encoded.text.replacingOccurrences(of:"\n", with:"\r\n")+"\r\n")
        XCTAssertEqual(decoded.width, encoded.width);XCTAssertGreaterThan(encoded.psnr, 20)
        let repeated=try Carry.encode(image: portrait(), cols: 120);XCTAssertEqual(encoded.text, repeated.text)
        var lines=encoded.text.components(separatedBy:"\n"), row=Array(lines[1]);row[3] = row[3] == "a" ? "b" : "a";lines[1]=String(row)
        XCTAssertThrowsError(try Carry.decode(lines.joined(separator:"\n"))) {XCTAssertTrue($0.localizedDescription.contains("line 1"))}
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".scratch/p3b"), withIntermediateDirectories: true)
        try encoded.text.write(to: root.appendingPathComponent(".scratch/p3b/carry.txt"), atomically: true, encoding: .utf8)
        try CutoutFinish.png(decoded.image)?.write(to: root.appendingPathComponent(".scratch/p3b/carry-decoded.png"))
        let report="Carry portrait: \(encoded.width)x\(encoded.height), PSNR \(encoded.psnr) dB, \(Date().timeIntervalSince(start)) seconds\n"
        print(report);try report.write(to: root.appendingPathComponent(".scratch/p3b/carry-metrics.txt"), atomically: true, encoding: .utf8)
    }
    func testMangledLinesAndHeadersRejected() throws {
        let e=try Carry.encode(image: portrait(), cols: 80)
        var lines=e.text.components(separatedBy:"\n");lines.swapAt(1, 2);XCTAssertThrowsError(try Carry.decode(lines.joined(separator:"\n")))
        lines=e.text.components(separatedBy:"\n");lines.remove(at: 2);XCTAssertThrowsError(try Carry.decode(lines.joined(separator:"\n")))
        XCTAssertThrowsError(try Carry.decode(e.text.replacingOccurrences(of:"HIERO-CARRY/1", with:"wrong")))
        let lines2=e.text.components(separatedBy:"\n");XCTAssertThrowsError(try Carry.decode(lines2[0]+"\n"+lines2[1].trimmingCharacters(in: .whitespaces)))
    }
    func testStreamlineSpacingAndNoCrossing() throws {
        let s=try stats(40), f=SignatureInk.field(stats: s, cols: 40, recipe: ArtRecipe(), dark: false, curve: .stretch)
        let lines=SignatureInk.streamlines(field: f, width: 160, height: Double(s.rows)*8, spacing: 8)
        XCTAssertGreaterThan(lines.count, 4)
        func cross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint)->Double {(b.x-a.x)*(c.y-a.y)-(b.y-a.y)*(c.x-a.x)}
        for (li, line) in lines.enumerated() {for j in 1..<line.count {for (mi, other) in lines.enumerated() where mi>=li {for k in 1..<other.count {
            if li==mi && abs(j-k)<=1 {continue}
            let a=line[j-1], b=line[j], c=other[k-1], d=other[k]
            XCTAssertFalse(cross(a, b, c)*cross(a, b, d)<0 && cross(c, d, a)*cross(c, d, b)<0,"Streamlines crossed")
        }}}}
        // Different lines respect the collision radius at every sampled point.
        for i in lines.indices {for j in lines.indices where j>i {for p in lines[i] {for q in lines[j] {XCTAssertGreaterThanOrEqual(hypot(p.x-q.x, p.y-q.y), 8*0.55-0.001)}}}}
    }
    func testSpiralLayoutAndOutlinedVector() throws {
        let paths=SignatureInk.spiral(width: 200, height: 120, spacing: 8)
        XCTAssertFalse(paths.isEmpty)
        let points=paths.flatMap {$0};XCTAssertTrue(points.allSatisfy {$0.x>=0 && $0.y>=0 && $0.x<200 && $0.y<120})
        let radii=points.map {hypot($0.x-100, $0.y-60)};for i in 1..<radii.count {XCTAssertGreaterThanOrEqual(radii[i], radii[i-1]-1e-8)}
        var r=ArtRecipe();r.ink="Spiral";let geometry=SignatureInk.layout(stats: try stats(40), cols: 40, recipe: r, dark: false, cell: 4)
        XCTAssertGreaterThan(geometry.letters.count, 100)
        let svg=SignatureInk.svg(geometry, width: 160, height: 200, text:"a sentence follows one spiral")
        XCTAssertTrue(svg.contains("<path"));XCTAssertFalse(svg.contains("<image"));XCTAssertFalse(svg.contains("<text"));XCTAssertTrue(XMLParser(data: Data(svg.utf8)).parse())
        let pdf=try Editions.signaturePDF(geometry: geometry, width: 160, height: 200, text:"a sentence follows one spiral", offset: 0)
        let document=try XCTUnwrap(CGDataProvider(data: pdf as CFData).flatMap {CGPDFDocument($0)})
        XCTAssertEqual(document.numberOfPages, 1)
    }
    func testThreadSequenceAndResidualTiming() throws {
        let s=try stats(60), start=Date();var r=ArtRecipe();r.ink="Thread"
        let geometry=SignatureInk.layout(stats: s, cols: 60, recipe: r, dark: false, cell: 4)
        XCTAssertEqual(geometry.pins.count, 200);XCTAssertEqual(geometry.sequence.count, 2601);XCTAssertEqual(geometry.strokes.count, 2600)
        for i in 1..<geometry.sequence.count {let gap=abs(geometry.sequence[i]-geometry.sequence[i-1]);XCTAssertGreaterThanOrEqual(min(gap, 200-gap), 14)}
        print("P3B Thread 2600: \(Date().timeIntervalSince(start)) seconds")
    }
    func testEveryEditionProducesValidFiles() throws {
        let s=try stats(40), dir=root.appendingPathComponent(".scratch/p3b/editions");try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for kind in Editions.Kind.allCases {let files=try Editions.write(kind, stats: s, cols: 40, recipe: ArtRecipe(), text:"light and shadow", dark: false);XCTAssertFalse(files.isEmpty)
            for file in files {XCTAssertGreaterThan(file.data.count, 20);try file.data.write(to: dir.appendingPathComponent(file.name))
                if file.name.hasSuffix("pdf") {let doc=try XCTUnwrap(CGDataProvider(data: file.data as CFData).flatMap {CGPDFDocument($0)});XCTAssertGreaterThan(doc.numberOfPages, 0)}
                if file.name.hasSuffix("svg") {XCTAssertTrue(XMLParser(data: file.data).parse());XCTAssertFalse(String(decoding: file.data, as: UTF8.self).contains("<image"))}
                if file.name.hasSuffix("brf") {XCTAssertTrue(file.data.allSatisfy {$0<128});XCTAssertTrue(String(decoding: file.data, as: UTF8.self).components(separatedBy:"\r\n").allSatisfy {$0.count<=41})}
            }
        }
        let input=[[CGPoint(x: 20, y: 0), CGPoint(x: 10, y: 0)], [CGPoint(x: 1, y: 0), CGPoint(x: 2, y: 0)]]
        XCTAssertEqual(Editions.penOrder(input).first?.first, CGPoint(x: 1, y: 0))
    }
    func testPortraitContactSheetAndRenderTiming() throws {
        let s=try stats(), dir=root.appendingPathComponent(".scratch/p3b/ink-previews");try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tileW=320, tileH=260, nrows=(ArtInk.all.count+6)/7
        let sheet=try XCTUnwrap(CGContext(data: nil, width: tileW*7, height: tileH*nrows, bitsPerComponent: 8, bytesPerRow: tileW*7*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        sheet.setFillColor(gray: 0.12, alpha: 1);sheet.fill(CGRect(x: 0, y: 0, width: tileW*7, height: tileH*nrows))
        var timing=[String: Double]()
        for (i, name) in ArtInk.all.enumerated() {var r=ArtRecipe();r.ink=name;let start=Date()
            let image=try XCTUnwrap(ArtInk.render(stats: s, cols: 120, recipe: r, text:"a face in the light, a photograph writes itself. ", dark: false))
            timing[name]=Date().timeIntervalSince(start)
            try CutoutFinish.png(image)?.write(to: dir.appendingPathComponent(name+".png"))
            let x=i%7*tileW, y=(nrows-1-i/7)*tileH
            let scale=min(Double(tileW)/Double(image.width), Double(tileH-28)/Double(image.height))
            sheet.draw(image, in: CGRect(x: Double(x)+(Double(tileW)-Double(image.width)*scale)/2, y: Double(y+26), width: Double(image.width)*scale, height: Double(image.height)*scale))
            let line=CTLineCreateWithAttributedString(NSAttributedString(string: name, attributes: [NSAttributedString.Key(kCTFontAttributeName as String):CTFontCreateWithName(".AppleSystemUIFont" as CFString, 13, nil), NSAttributedString.Key(kCTForegroundColorAttributeName as String):CGColor(gray: 0.9, alpha: 1)]));sheet.textPosition=CGPoint(x: x+8, y: y+7);CTLineDraw(line, sheet)
        }
        try CutoutFinish.png(try XCTUnwrap(sheet.makeImage()))?.write(to: root.appendingPathComponent(".scratch/p3b/ink-contact-sheet.png"))
        try JSONSerialization.data(withJSONObject: timing, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent(".scratch/p3b/timings.json"))
    }
    func testSignatureMixAndEditsKeepVectorText() throws {
        let s=try stats(30);var r=ArtRecipe();r.ink="Flow"
        let single=SignatureInk.sceneSVG(stats: s, cols: 30, recipe: r, text:"flow", dark: false)
        XCTAssertTrue(XMLParser(data: Data(single.utf8)).parse());XCTAssertTrue(single.contains("<path"));XCTAssertFalse(single.contains("<image"))
        r.second="Stipple";r.mix = .mask
        let mixed=SignatureInk.sceneSVG(stats: s, cols: 30, recipe: r, text:"flow", dark: false, mask: [Float](repeating: 0.7, count: s.rows*30), overrides: [0:"X"])
        XCTAssertTrue(XMLParser(data: Data(mixed.utf8)).parse());XCTAssertTrue(mixed.contains("<path"));XCTAssertTrue(mixed.contains("<image"));XCTAssertTrue(mixed.contains("clipPath"))
        XCTAssertTrue(CTFontGetSymbolicTraits(ArtInk.typeFont(size: 12)).contains(.traitMonoSpace))
        let inks=ArtInk.measuredFace.ink
        for k in [0.1, 0.5, 0.9] {let ch=ArtInk.glyph(ink:"Face-true", darkness: k, index: 0, text:"ignored"), index=try XCTUnwrap(ArtInk.measuredFace.glyphs.firstIndex(of: ch)), target=Float(k)*inks.max()!
            XCTAssertEqual(abs(inks[index]-target), inks.map {abs($0-target)}.min()!, accuracy: 0.00001)
        }
    }
    func testGeneralGIFWriterAndShiftedOutlines() throws {
        let s=try stats(30);var r=ArtRecipe();r.ink="Breathe"
        let a=try XCTUnwrap(ArtInk.render(stats: s, cols: 30, recipe: r, text:"words flow along the light", dark: false));r.offset=1
        let b=try XCTUnwrap(ArtInk.render(stats: s, cols: 30, recipe: r, text:"words flow along the light", dark: false))
        XCTAssertNotEqual(a.dataProvider?.data as Data?, b.dataProvider?.data as Data?)
        let url=root.appendingPathComponent(".scratch/p3b/breathe.gif");try ParallaxExport.writeGIF(frames: [a, b], to: url)
        let source=try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil));XCTAssertEqual(CGImageSourceGetCount(source), 2)
    }
}
