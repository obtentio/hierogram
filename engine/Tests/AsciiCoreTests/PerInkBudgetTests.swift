import XCTest
import CoreGraphics
@testable import AsciiCore

/// M4 optimized-debug warm-source ceilings, frozen from p4a/after.json.
/// Each ceiling = max(20 ms, 2 * measured median), including sequential inks.
/// The full conversion + text + raster pipeline is measured, once warm and then
/// three checked renders. Never recalibrate in this test: update after profiling.
final class PerInkBudgetTests: XCTestCase {
    static let ceilings: [String:Double] = [
        "ANSI": 0.04688133322633803,
        "Beads": 0.05119624990038574,
        "Ben-Day": 0.025502666598185897,
        "Binary": 0.12318283319473267,
        "Blocks": 0.02,
        "Box": 0.04756699991412461,
        "Braille": 0.06871474999934435,
        "Braille text": 0.039270250126719475,
        "Breathe": 0.11259600007906556,
        "Breed": 0.04775725002400577,
        "Calligram": 0.15065791667439044,
        "Code": 0.16897716652601957,
        "Contour": 0.06967441644519567,
        "Cross-stitch": 0.03551141684874892,
        "Crosshatch": 0.03682174999266863,
        "Engraving": 0.02,
        "Face-true": 0.17177566653117537,
        "Flow": 0.1125205832067877,
        "Flow lines": 0.02385658328421414,
        "Half": 0.02,
        "Halftone": 0.04245024989359081,
        "Kana": 0.24282891675829887,
        "Knit": 0.04893758334219456,
        "Micrography": 0.16206425009295344,
        "Moji-e": 0.05376758333295584,
        "Morse": 0.03999608336016536,
        "Mosaic": 0.02,
        "Needlepoint": 0.0312843332067132,
        "Octant": 0.02,
        "Ogham": 0.10961633338592947,
        "PETSCII": 0.04739758325740695,
        "Pointillism": 0.12664991663768888,
        "Quad": 0.02,
        "Riso": 0.04370399983599782,
        "Runes": 0.22419908340089023,
        "Scribble": 0.0675804999191314,
        "Sextant": 0.02,
        "Single line": 0.02123441663570702,
        "Spiral": 0.10450150002725422,
        "Spiral line": 0.08539958344772458,
        "Stipple": 0.1240434164647013,
        "Thread": 0.23192983330227435,
        "Type": 0.18030083342455328,
        "Typewriter": 0.23212508321739733,
        "Waves": 0.06735216663219035,
        "Weave": 0.0745301665738225,
        "Weight": 0.0644225834403187,
        "Wide": 0.3592850831337273,
        "Woodcut": 0.02,
        "Words": 0.1608909168280661,
        "Zoomorphic": 0.06944758328609169,
    ]
    func testEveryInkStaysWithinIts120ColumnBudget() throws {
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let photo=try XCTUnwrap(Converter.loadOrientedImage(url:root.appendingPathComponent("app/Sources/Hierogram/Resources/sample-reaction.jpg")))
        let dic=GlyphDictionary.sfMono()
        XCTAssertEqual(Set(Self.ceilings.keys),Set(ArtInk.all).subtracting(ArtInk.deferred),"Every enabled ink requires a budget")
        for name in ArtInk.all where !ArtInk.deferred.contains(name) {
            let ceiling=try XCTUnwrap(Self.ceilings[name])
            var recipe=ArtRecipe();recipe.ink=name
            for iteration in 0..<4 {
                let start=ProcessInfo.processInfo.systemUptime
                let out=try XCTUnwrap(Converter.convertDetailed(image:photo,cols:120,mode:.tone,dic:dic,art:recipe))
                let text=ArtInk.lines(stats:out.stats,cols:120,recipe:recipe,text:"light and shadow",dark:false)
                let raster=ArtInk.render(stats:out.stats,cols:120,recipe:recipe,text:"light and shadow",dark:false)
                let elapsed=ProcessInfo.processInfo.systemUptime-start
                XCTAssertEqual(text.count,out.stats.rows);XCTAssertNotNil(raster)
                if iteration>0 {XCTAssertLessThan(elapsed,ceiling,"\(name): \(elapsed*1000) ms exceeds \(ceiling*1000) ms")}
            }
        }
    }
}

extension PerInkBudgetTests {
    func testEveryGPUInkStaysWithinItsMeasuredWallBudget() async throws {
        let renderer=MetalPreview.shared
        guard renderer.device != nil else {throw XCTSkip("NO_METAL_DEVICE: GPU budgets require external validation")}
        XCTAssertTrue(renderer.available,renderer.initializationError ?? "Metal pipeline unavailable")
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url=root.appendingPathComponent(".scratch/p4b3/gpu-budgets.json")
        guard FileManager.default.fileExists(atPath:url.path) else {throw XCTSkip("GPU budget calibration file not present")}
        let budgets=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any])
        let columns=try XCTUnwrap(budgets["columns"] as? [String:[String:[String:Double]]])
        let photo=try XCTUnwrap(Converter.loadOrientedImage(url:root.appendingPathComponent("app/Sources/Hierogram/Resources/sample-reaction.jpg")))
        let dic=GlyphDictionary.sfMono()
        for cols in [120,160,320] {
            let table=try XCTUnwrap(columns[String(cols)])
            XCTAssertEqual(Set(table.keys),Set(MetalPreview.supportedInks))
            for name in MetalPreview.supportedInks {
                let row=try XCTUnwrap(table[name]),median=try XCTUnwrap(row["medianSeconds"]),ceiling=try XCTUnwrap(row["ceilingSeconds"])
                XCTAssertEqual(ceiling,max(0.005,2*median),accuracy:0.000000001,"Budget must use completed wall time")
                var r=ArtRecipe();r.ink=name
                let stats=try XCTUnwrap(Converter.convertDetailed(image:photo,cols:cols,mode:.tone,dic:dic,art:r)?.stats)
                var samples=[Double]()
                for iteration in 0..<6 {
                    let start=ProcessInfo.processInfo.systemUptime
                    let result=await renderer.renderAsync(stats:stats,cols:cols,recipe:r,text:"light and shadow",dark:false)
                    let elapsed=ProcessInfo.processInfo.systemUptime-start
                    let frame=try XCTUnwrap(result)
                    XCTAssertFalse(frame.hasReadback)
                    XCTAssertGreaterThan(frame.gpuSeconds,0)
                    if iteration>0 {samples.append(elapsed)}
                }
                XCTAssertLessThanOrEqual(samples.sorted()[2],ceiling,"\(cols)/\(name): completed wall median exceeds measured budget")
            }
        }
        // Guard the stage routing decision against the same-device measurements.
        let timingsURL=root.appendingPathComponent(".scratch/p4b3/results/timings.json")
        let timings=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:timingsURL)) as? [String:Any])
        let fidelityURL=root.appendingPathComponent(".scratch/p4b3/results/stage-fidelity.json")
        let fidelity=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:fidelityURL)) as? [String:[String:[String:Any]]])
        for cols in [120,160,320] {
            let table=try XCTUnwrap(timings[String(cols)] as? [String:[String:Any]])
            for name in MetalPreviewPolicy.stageInks {
                let row=try XCTUnwrap(table[name])
                let gpu=try XCTUnwrap(row["stageWallMedianSeconds"] as? Double),cpu=try XCTUnwrap(row["cpuStageMedianSeconds"] as? Double)
                XCTAssertLessThanOrEqual(gpu,0.8*cpu,"Stage GPU ink must be at least 20% faster than CPU: \(name)")
                if cols != 320 {XCTAssertLessThanOrEqual(try XCTUnwrap(fidelity[String(cols)]?[name]?["meanAbsoluteDifference"] as? Double),2.0/255)}
            }
        }
    }
}
