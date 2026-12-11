import XCTest
import AsciiCore
@testable import Hierogram

final class ArtRecipeTests: XCTestCase {
    @MainActor func testMixedRecipeRoundTripAndPNGMetadata() throws {
        var settings=Settings();settings.art.ink="Engraving";settings.art.second="Words";settings.art.mix = .layer;settings.art.amount=0.37;settings.art.exposure=0.2;settings.art.language="fr";settings.art.offset=17;settings.word="la lumière"
        let file=RecipeFile(name:"Two inks", settings: settings)
        let encoder=JSONEncoder();encoder.dateEncodingStrategy = .iso8601
        let decoder=JSONDecoder();decoder.dateDecodingStrategy = .iso8601
        let json=try encoder.encode(file)
        XCTAssertEqual(try decoder.decode(RecipeFile.self, from: json).settings, settings)
        let sample=URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Hierogram/Resources/sample-reaction.jpg")
        let image=try XCTUnwrap(Converter.loadOrientedImage(url: sample))
        let stats=try XCTUnwrap(Converter.convertDetailed(image: image, cols: 24, mode: .tone, dic: GlyphDictionary.sfMono())?.stats)
        let raster=try XCTUnwrap(ArtInk.render(stats: stats, cols: 24, recipe: settings.art, text: settings.word, dark: false))
        let png=try XCTUnwrap(CutoutFinish.png(raster))
        let embedded=try XCTUnwrap(PNGRecipe.embed(json: json, in: png))
        XCTAssertEqual(Model.extractRecipeFromPNG(data: embedded)?.settings, settings)
    }
    func testOldRecipeDefaultsNewArtFields() throws {
        let data=try JSONEncoder().encode(Settings.poster)
        var object=try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]);object.removeValue(forKey:"art")
        let decoded=try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded, Settings.poster)
    }
    func testArtChangedCountsResetAndMorph() {
        var settings=Settings();settings.art.contrast=1.7;settings.art.second="Words"
        XCTAssertEqual(Set(settings.changedFields().map(\.key)), ["art.contrast","art.second"])
        settings.resetField("art.contrast");XCTAssertEqual(settings.art.contrast, 1)
        settings.resetField("art.second");XCTAssertNil(settings.art.second)
        XCTAssertTrue(settings.changedFields().isEmpty)
    }
    @MainActor func testInkMixSelectionAndUndo() {
        let model=Model()
        model.selectInk("Engraving");model.selectInk("Words", mixing: true)
        XCTAssertEqual(model.settings.art.second,"Words")
        model.undo();XCTAssertNil(model.settings.art.second)
        model.redo();XCTAssertEqual(model.settings.art.second,"Words")
        let before=model.settings
        model.selectInk("Flow");XCTAssertEqual(model.settings.art.ink,"Flow");XCTAssertNil(model.settings.art.second)
        model.undo();XCTAssertEqual(model.settings, before)
    }
    @MainActor func testBindingCapturesPreviousValueAndCellEditUndo() {
        let model=Model(), before=Model().settings
        model.bindArt(\.contrast).wrappedValue=1.6
        model.undo();XCTAssertEqual(model.settings, before)
        model.workbenchClick(0);XCTAssertEqual(model.overrides[0],"█")
        model.undo();XCTAssertNil(model.overrides[0])
    }
}
