import XCTest
import AsciiCore
@testable import Hierogram

final class SignatureControlsTests:XCTestCase {
    func sampleStats() throws -> CellStats {
        let sample=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Hierogram/Resources/sample-reaction.jpg")
        let image=try XCTUnwrap(Converter.loadOrientedImage(url:sample))
        return try XCTUnwrap(Converter.convertDetailed(image:image,cols:24,mode:.tone,dic:GlyphDictionary.sfMono())?.stats)
    }
    func testBreatheFramesMoveTextAndThreadAccumulates() throws {
        let stats=try sampleStats();var s=Settings();s.cols=24;s.word="words follow the light";s.art.ink="Breathe"
        let frames=Model.signatureFrames(stats:stats,settings:s)
        XCTAssertEqual(frames.count,s.word.count)
        XCTAssertNotEqual(frames.first?.dataProvider?.data as Data?,frames.last?.dataProvider?.data as Data?)
        s.art.ink="Thread";let thread=Model.signatureFrames(stats:stats,settings:s)
        XCTAssertEqual(thread.count,32);XCTAssertNotEqual(thread.first?.dataProvider?.data as Data?,thread.last?.dataProvider?.data as Data?)
    }
    @MainActor func testSignatureSelectionPreservesUndoAndRecipes() throws {
        let model=Model()
        for ink in ["Flow","Spiral","Thread","Breathe","Micrography"] {
            let old=model.settings;model.selectInk(ink);XCTAssertEqual(model.settings.art.ink,ink)
            let data=try JSONEncoder().encode(model.settings);XCTAssertEqual(try JSONDecoder().decode(Settings.self,from:data),model.settings)
            model.undo();XCTAssertEqual(model.settings,old)
        }
    }
}
