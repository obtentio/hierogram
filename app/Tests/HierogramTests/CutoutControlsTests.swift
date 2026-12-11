import XCTest
import AsciiCore
import ImageIO
@testable import Hierogram

final class CutoutControlsTests: XCTestCase {
    func testValueWordsAndPercentages() {
        XCTAssertEqual(Ink.value(0,label:"Wrap",format:"%.0f"),"Off")
        XCTAssertEqual(Ink.value(0.5,label:"Defringe",format:"%.0f"),"50%")
        XCTAssertEqual(Ink.value(0.014,label:"Outline",format:"%.0f"),"1.4%")
        XCTAssertEqual(Ink.value(-30,label:"Light",format:"%.0f"),"-30°")
        XCTAssertEqual(Ink.value(1,label:"Slice",format:"%.0f"),"Off")
    }
    func testChangedFieldsAreUniqueAndResettable() {
        XCTAssertEqual(Ink.changedCount([]),0)
        XCTAssertEqual(Ink.changedCount([true,false,true,false]),2)
        var settings = Settings(); settings.rows = 42; settings.cols = 200
        XCTAssertEqual(Set(settings.changedFields().map(\.key)),["rows","cols"])
        settings.resetField("rows"); XCTAssertEqual(settings.changedFields().count,1)
        settings.resetField("cols"); XCTAssertEqual(settings.changedFields().count,0)
    }
    @MainActor
    func testCutoutUndoAndRedoRestoreControlsAndStrokes() {
        let model = Model(); model.pushUndo()
        model.cutoutFinish.padding = 0.25; model.maskCutoff = 0.7
        model.maskStrokes = [.init(points:[.init(x:0.3,y:0.6)],radius:0.04,kind:.keep)]
        model.undo()
        XCTAssertEqual(model.cutoutFinish.padding,0); XCTAssertEqual(model.maskCutoff,0.5); XCTAssertTrue(model.maskStrokes.isEmpty)
        model.redo()
        XCTAssertEqual(model.cutoutFinish.padding,0.25); XCTAssertEqual(model.maskCutoff,0.7); XCTAssertEqual(model.maskStrokes.count,1)
    }
    @MainActor
    func testCutoutRecipeRoundTripAndLegacyRecipe() throws {
        let model = Model(); model.cutoutFinish.frame = .portrait; model.cutoutFinish.outline = 0.02
        model.maskStrokes = [.init(points:[.init(x:0.3,y:0.6)],radius:0.04,kind:.detailDark)]
        let data = try XCTUnwrap(model.recipeDragData())
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let recipe = try dec.decode(RecipeFile.self,from:data)
        XCTAssertEqual(recipe.format,"hierogram-recipe"); XCTAssertEqual(recipe.cutout?.finish.frame,.portrait)
        XCTAssertEqual(recipe.cutout?.strokes.count,1)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        old["format"] = "glyphpress-recipe"; old.removeValue(forKey:"cutout")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".json")
        defer { try? FileManager.default.removeItem(at:url) }
        try JSONSerialization.data(withJSONObject:old).write(to:url)
        XCTAssertNotNil(Model.peekRecipe(url:url))
    }
    @MainActor
    func testCutoutBrushFrameAndExportStayAligned() async throws {
        let model = Model()
        let data = try XCTUnwrap(Render.grayPNG(luminance:Array(repeating:0.3,count:32*24),width:32,height:24))
        model.settings.cols = 12
        model.load(imageData:data,ext:"png")
        defer { if let url = model.sourceURL { try? FileManager.default.removeItem(at:url) } }
        model.workspaceMode = .cutout; model.maskMode = .cutout; model.autoTrim = false
        model.maskStrokes = [.init(points:[.init(x:0.5,y:0.5)],radius:0.2,kind:.keep)]
        model.cutoutFinish.frame = .square
        model.scheduleConvert()
        for _ in 0..<500 {
            if model.cutoutPNGData != nil && !model.busy { break }
            try await Task.sleep(nanoseconds:10_000_000)
        }
        let png = try XCTUnwrap(model.exportImageData())
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData,nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source,0,nil))
        XCTAssertEqual(image.width,32); XCTAssertEqual(image.height,32)
        XCTAssertEqual(model.cutoutFrame.width,32)
        XCTAssertEqual(try XCTUnwrap(model.interactionBounds).height,32.0/24,accuracy:0.0001)
        XCTAssertEqual(Model.extractRecipeFromPNG(data:png)?.cutout?.finish.frame,.square)
        let imageOutput = model.cutoutPNGData
        model.cutoutView = .doubt
        XCTAssertEqual(model.cutoutPNGData,imageOutput)
        model.takeSnapshot()
        XCTAssertEqual(model.snapshots.count,1)
    }

}
