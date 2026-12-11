import XCTest
import CoreGraphics
import CoreText
import ImageIO
@testable import AsciiCore

final class InkToneTests: XCTestCase {
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func samples(_ image:CGImage, width:Int, height:Int) -> [Double] {
        var bytes=[UInt8](repeating:0,count:width*height)
        bytes.withUnsafeMutableBytes { p in
            let g=CGContext(data:p.baseAddress,width:width,height:height,bitsPerComponent:8,bytesPerRow:width,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0)!
            g.interpolationQuality = .high
            g.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
        }
        return bytes.map {Double($0)/255}
    }
    func correlation(_ a:[Double],_ b:[Double])->Double {
        let ma=a.reduce(0,+)/Double(a.count),mb=b.reduce(0,+)/Double(b.count)
        let da=a.map {$0-ma},db=b.map {$0-mb}
        return zip(da,db).map(*).reduce(0,+)/sqrt(da.map {$0*$0}.reduce(0,+)*db.map {$0*$0}.reduce(0,+))
    }
    func testEveryInkTracksPortraitLuminanceAndContactSheet() throws {
        let src=try XCTUnwrap(CGImageSourceCreateWithURL(root.appendingPathComponent("app/Sources/Hierogram/Resources/sample-reaction.jpg") as CFURL,nil))
        let photo=try XCTUnwrap(CGImageSourceCreateImageAtIndex(src,0,nil))
        let stats=try XCTUnwrap(Converter.convertDetailed(image:photo,cols:120,mode:.tone,dic:GlyphDictionary.sfMono())?.stats)
        let dir=root.appendingPathComponent(".scratch/p3c")
        try FileManager.default.createDirectory(at:dir.appendingPathComponent("ink-previews"),withIntermediateDirectories:true)
        let tw=320,th=260,nrows=(ArtInk.all.count+6)/7
        let sheet=try XCTUnwrap(CGContext(data:nil,width:tw*7,height:th*nrows,bitsPerComponent:8,bytesPerRow:tw*7*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        sheet.setFillColor(gray:0.12,alpha:1);sheet.fill(CGRect(x:0,y:0,width:tw*7,height:th*nrows));sheet.interpolationQuality = .high
        let reference=samples(photo,width:30,height:max(1,stats.rows/2))
        var metrics=[String:[String:Double]]()
        for (i,name) in ArtInk.all.enumerated() {
            var r=ArtRecipe();r.ink=name
            let start=Date(),render=try XCTUnwrap(ArtInk.render(stats:stats,cols:120,recipe:r,text:"a face in the light, a photograph writes itself. ",dark:false))
            let output=samples(render,width:30,height:max(1,stats.rows/2))
            // Thread has a circular pin frame; compare the photograph within its
            // inscribed disk, excluding the unprinted paper outside the frame.
            let sampleHeight=max(1,stats.rows/2)
            let indices=output.indices.filter { j in
                guard name == "Thread" else {return true}
                let px=(Double(j%30)+0.5)/30*Double(120*8)
                let py=(Double(j/30)+0.5)/Double(sampleHeight)*Double(stats.rows*16)
                let radius=Double(min(120*8,stats.rows*16))*0.46
                return hypot(px-Double(120*8)/2,py-Double(stats.rows*16)/2)<radius
            }
            let pearson=correlation(indices.map {reference[$0]},indices.map {output[$0]})
            metrics[name] = ["pearson":pearson,"seconds":Date().timeIntervalSince(start),"range":output.max()!-output.min()!]
            XCTAssertGreaterThanOrEqual(pearson,0.5,name)
            if ArtInk.toneInks.contains(name) {
                // Correlation alone lets an almost-white print pass. Demand an
                // actual print range too, so a faint but correlated face fails.
                XCTAssertGreaterThanOrEqual(output.max()!-output.min()!,0.35,name)
            }
            try CutoutFinish.png(render)?.write(to:dir.appendingPathComponent("ink-previews/"+name+".png"))
            let x=i%7*tw,y=(nrows-1-i/7)*th,scale=min(Double(tw)/Double(render.width),Double(th-28)/Double(render.height))
            sheet.saveGState();sheet.draw(render,in:CGRect(x:Double(x)+(Double(tw)-Double(render.width)*scale)/2,y:Double(y+26),width:Double(render.width)*scale,height:Double(render.height)*scale))
            sheet.restoreGState()
            let line=CTLineCreateWithAttributedString(NSAttributedString(string:name,attributes:[NSAttributedString.Key(kCTFontAttributeName as String):CTFontCreateWithName(".AppleSystemUIFont" as CFString,13,nil),NSAttributedString.Key(kCTForegroundColorAttributeName as String):CGColor(gray:0.9,alpha:1)]))
            sheet.textPosition=CGPoint(x:x+8,y:y+7);CTLineDraw(line,sheet)
        }
        try CutoutFinish.png(try XCTUnwrap(sheet.makeImage()))?.write(to:dir.appendingPathComponent("ink-contact-sheet.png"))
        try JSONSerialization.data(withJSONObject:metrics,options:[.prettyPrinted,.sortedKeys]).write(to:dir.appendingPathComponent("tone-metrics.json"))
    }
}

extension InkToneTests {
    func testToneControlsReachEveryRetunedInkInBothPolarities() throws {
        let src=try XCTUnwrap(CGImageSourceCreateWithURL(root.appendingPathComponent("app/Sources/Hierogram/Resources/sample-reaction.jpg") as CFURL,nil))
        let photo=try XCTUnwrap(CGImageSourceCreateImageAtIndex(src,0,nil))
        for dark in [false,true] {
            let stats=try XCTUnwrap(Converter.convertDetailed(image:photo,cols:32,mode:.tone,dic:GlyphDictionary.sfMono(),dark:dark)?.stats)
            for name in ArtInk.toneInks.sorted() {
                var r=ArtRecipe();r.ink=name
                func values(_ recipe:ArtRecipe)throws->[Double] {
                    samples(try XCTUnwrap(ArtInk.render(stats:stats,cols:32,recipe:recipe,text:"light and shadow",dark:dark)),width:16,height:12)
                }
                let base=try values(r)
                r.exposure=0.6;let exposed=try values(r)
                XCTAssertGreaterThan(exposed.reduce(0,+),base.reduce(0,+),"Exposure: \(name), dark=\(dark)")
                r.exposure=0;r.contrast=1.8;XCTAssertNotEqual(try values(r),base,"Contrast: \(name)")
                r.contrast=1;r.gamma=2;XCTAssertNotEqual(try values(r),base,"Gamma: \(name)")
            }
        }
    }
}
