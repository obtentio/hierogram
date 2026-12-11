import XCTest
import CryptoKit
import CoreGraphics
@testable import AsciiCore

/// Run P4A_PHASE=before|after swift test --filter PerformanceTests/testBaseline.
/// Timings include conversion, text selection and the CPU raster, with a warm source.
final class PerformanceTests: XCTestCase {
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func digest(_ data: Data) -> String { SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined() }
    func testBaseline() throws {
        guard let phase=ProcessInfo.processInfo.environment["P4A_PHASE"] else {throw XCTSkip("Opt-in full before/after benchmark")}
        let photo=try XCTUnwrap(Converter.loadOrientedImage(url:root.appendingPathComponent("app/Sources/Hierogram/Resources/sample-reaction.jpg")))
        let dic=GlyphDictionary.sfMono(), dir=root.appendingPathComponent(".scratch/p4a")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        var metrics=[String:Any](),goldens=[String:String]()
        for cols in [120,160] {
            var inks=[String:Any]()
            for name in ArtInk.all {
                var recipe=ArtRecipe();recipe.ink=name
                var samples=[Double]()
                for iteration in 0..<6 {
                    let start=ProcessInfo.processInfo.systemUptime
                    let output=try XCTUnwrap(Converter.convertDetailed(image:photo,cols:cols,mode:.tone,dic:dic,art:recipe))
                    let lines=ArtInk.lines(stats:output.stats,cols:cols,recipe:recipe,text:"light and shadow",dark:false)
                    let raster=try XCTUnwrap(ArtInk.render(stats:output.stats,cols:cols,recipe:recipe,text:"light and shadow",dark:false))
                    let elapsed=ProcessInfo.processInfo.systemUptime-start
                    if iteration>0 {samples.append(elapsed)}
                    if iteration==5 {
                        goldens["\(cols)/\(name)/text"]=digest(Data(lines.joined(separator:"\n").utf8))
                        goldens["\(cols)/\(name)/raster"]=digest(try XCTUnwrap(raster.dataProvider?.data) as Data)
                    }
                }
                inks[name] = ["medianSeconds":samples.sorted()[2],"samplesSeconds":samples]
                print("P4A \(phase) \(cols) \(name): \(samples.sorted()[2])")
            }
            metrics[String(cols)]=inks
        }
        // The exact p3a eight-edit recipe and synthetic source.
        let image=ArtInkTests().image()
        var drag=[Double]()
        for i in 0..<9 {
            var r=ArtRecipe();r.ink="Engraving";r.second="Braille";r.mix = .edges;r.contrast=1+Double(max(0,i-1))*0.03
            let start=ProcessInfo.processInfo.systemUptime
            let out=try XCTUnwrap(Converter.convertDetailed(image:image,cols:160,mode:.tone,dic:dic,dither:.diffusion(kernel:.floydSteinberg,amount:1,serpentine:true),art:r))
            XCTAssertNotNil(ArtInk.render(stats:out.stats,cols:160,recipe:r,text:"light and shadow",dark:false))
            if i>0 {drag.append(ProcessInfo.processInfo.systemUptime-start)}
        }
        metrics["drag"]=["samplesSeconds":drag,"medianSeconds":drag.sorted()[4],"maxSeconds":drag.max()!]
        try JSONSerialization.data(withJSONObject:metrics,options:[.prettyPrinted,.sortedKeys]).write(to:dir.appendingPathComponent("\(phase).json"))
        try JSONSerialization.data(withJSONObject:goldens,options:[.prettyPrinted,.sortedKeys]).write(to:dir.appendingPathComponent("golden-\(phase).json"))
        if phase=="after" {
            let before=try JSONDecoder().decode([String:String].self,from:Data(contentsOf:dir.appendingPathComponent("golden-before.json")))
            XCTAssertEqual(goldens,before,"Every text and raster must remain byte identical")
        }
    }
}

extension PerformanceTests {
    func testSamplingReuseAndInvalidation() throws {
        let cache=SamplingCache.shared
        cache.removeAll()
        let image=ArtInkTests().image(),dic=GlyphDictionary.sfMono()
        func convert(_ img:CGImage,_ cols:Int=40,_ invert:Bool=false,_ art:ArtRecipe=ArtRecipe(),_ curve:ToneMap = .stretch) throws -> CellStats {
            try XCTUnwrap(Converter.convertDetailed(image:img,cols:cols,mode:.tone,dic:dic,toneMap:curve,invert:invert,art:art)?.stats)
        }
        let first=try convert(image),initial=cache.usage
        var r=ArtRecipe();r.exposure=0.5;r.gamma=1.6;r.ink="Braille"
        let toned=try convert(image,40,false,r,.clip)
        XCTAssertEqual(cache.usage.entries,initial.entries)
        XCTAssertEqual(first.rawMeans,toned.rawMeans)
        XCTAssertEqual(first.inkPatches,toned.inkPatches)
        XCTAssertNotEqual(first.means,toned.means)
        let inverted=try convert(image,40,true)
        XCTAssertNotEqual(first.rawMeans,inverted.rawMeans)
        XCTAssertGreaterThan(cache.usage.entries,initial.entries)
        // A cache hit and a fresh computation must match exactly for every curve
        // and polarity (including means, patches, tone-dependent gradients).
        for invert in [false,true] {for curve in ToneMap.allCases {
            let cached=try convert(image,40,invert,r,curve)
            cache.removeAll()
            let fresh=try convert(image,40,invert,r,curve)
            XCTAssertEqual(cached.rawMeans,fresh.rawMeans);XCTAssertEqual(cached.means,fresh.means)
            XCTAssertEqual(cached.inkPatches,fresh.inkPatches);XCTAssertEqual(cached.edges,fresh.edges)
            XCTAssertEqual(cached.gradX,fresh.gradX);XCTAssertEqual(cached.gradY,fresh.gradY)
        }}
        let newPhoto=ArtInkTests().image()
        let count=cache.usage.entries
        _=try convert(newPhoto)
        XCTAssertGreaterThan(cache.usage.entries,count)
        let cropped=try XCTUnwrap(image.cropping(to:CGRect(x:5,y:5,width:80,height:100)))
        XCTAssertNotEqual(try convert(cropped).rawMeans,first.rawMeans)
        for cols in 41...60 {_=try convert(image,cols)}
        XCTAssertLessThanOrEqual(cache.usage.entries,cache.entryLimit)
        XCTAssertLessThanOrEqual(cache.usage.bytes,cache.byteLimit)
    }

    func testParallelRasterMatchesSerialForOverlappingCells() throws {
        let image=ArtInkTests().image(),cols=120
        let stats=try XCTUnwrap(Converter.convertDetailed(image:image,cols:cols,mode:.tone,dic:GlyphDictionary.sfMono())?.stats)
        for name in ArtInk.all {
            let texts=["Words","Type","Zoomorphic","Braille","Thread","Weight"].contains(name) ? ["light and shadow", "Á👩🏽‍💻龍 a face"] : ["light and shadow"]
            for text in texts {
            for clear in [false,true] {
                var r=ArtRecipe();r.ink=name;r.second=["Blocks","Half","Quad","Sextant","Octant","Woodcut"].contains(name) ? nil : "Typewriter";r.mix = .layer;r.amount=0.3;r.clearPaper=clear
                let raster=try XCTUnwrap(ArtInk.render(stats:stats,cols:cols,recipe:r,text:text,dark:false,overrides:text == "light and shadow" ? [:] : [cols*8:"W"]))
                let g=try XCTUnwrap(CGContext(data:nil,width:raster.width,height:raster.height,bitsPerComponent:8,bytesPerRow:raster.width*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
                ArtInk.draw(stats:stats,cols:cols,recipe:r,text:text,dark:false,in:g,overrides:text == "light and shadow" ? [:] : [cols*8:"W"])
                let serial=try XCTUnwrap(g.makeImage())
                let a=raster.dataProvider!.data! as Data,b=serial.dataProvider!.data! as Data
                XCTAssertTrue(a==b,"\(name), clear=\(clear), text=\(text)")
            }}
        }
    }
}

extension PerformanceTests {
    func testNativeGridCacheAndSamplingOptions() throws {
        let image=ArtInkTests().image(),dic=GlyphDictionary.sfMono(),cache=SamplingCache.shared
        cache.removeAll()
        for kind in SubCellKind.allCases {
            for method:Binarize in [.fixed(0.5),.blueNoise,.floydSteinberg] {
                let cached=try XCTUnwrap(SubCell.convert(image:image,cols:40,kind:kind,binarize:method,aspect:2))
                cache.removeAll()
                XCTAssertEqual(cached,SubCell.convert(image:image,cols:40,kind:kind,binarize:method,aspect:2))
            }
        }
        for cols in [40,240] {
            for unsharp:Float in [0,0.5] {
                let first=try XCTUnwrap(Converter.convertDetailed(image:image,cols:cols,mode:.tone,dic:dic,unsharp:unsharp))
                let cached=try XCTUnwrap(Converter.convertDetailed(image:image,cols:cols,mode:.tone,dic:dic,unsharp:unsharp))
                XCTAssertEqual(first.result.lines,cached.result.lines)
                cache.removeAll()
                let cold=try XCTUnwrap(Converter.convertDetailed(image:image,cols:cols,mode:.tone,dic:dic,unsharp:unsharp))
                XCTAssertEqual(cached.stats.inkPatches,cold.stats.inkPatches)
                XCTAssertEqual(cached.stats.rawMeans,cold.stats.rawMeans)
            }
        }
        let a=try XCTUnwrap(Converter.loadLinearGrid(image:image,cols:30,aspect:2))
        let channel=try XCTUnwrap(Converter.loadLinearGrid(image:image,cols:30,aspect:2,weights:(1,0,0)))
        XCTAssertNotEqual(a.grid,channel.grid)
        let mono=try XCTUnwrap(Converter.convertDetailed(image:image,cols:40,mode:.tone,dic:dic)).result
        func rgb() throws -> String {
            let cells=try XCTUnwrap(ColourConverter.convert(image:image,cols:40,dic:dic,mode:.source,mono:mono)).cells
            return Render.ansi(cells:cells)
        }
        let first=try rgb(),hit=try rgb();cache.removeAll()
        XCTAssertEqual(first,hit);XCTAssertEqual(hit,try rgb())
    }
}
