import XCTest
import AsciiCore
@testable import Hierogram

final class OptionalModelControlsTests: XCTestCase {
    @MainActor func testEngineAvailabilityTracksSubjectSlot() {
        let m=Model(); m.subjectSlotName=nil
        XCTAssertEqual(m.availableEngines, [.vision, .birefnet])
        m.setMaskEngine(.vote); XCTAssertEqual(m.maskEngine, .vision)
        m.subjectSlotName="Local RMBG"
        XCTAssertEqual(m.availableEngines, [.vision, .birefnet, .rmbg, .vote])
    }
    @MainActor func testPhotoCancellationClearsDepthAndDisagreementAndTokens() throws {
        let m=Model(), oldPhoto=m.photoGeneration, oldRequest=m.inferenceGeneration
        m.depthMap=try XCTUnwrap(DepthEffects.gray([1], width: 1, height: 1))
        m.voteDoubt=m.depthMap; m.depthSlice=0.4; m.artDepth = .parallax
        m.preparingModel="Preparing model…"; m.analyzingSubject=true
        m.cancelPhotoWork()
        XCTAssertNotEqual(m.photoGeneration, oldPhoto); XCTAssertNotEqual(m.inferenceGeneration, oldRequest)
        XCTAssertNil(m.depthMap); XCTAssertNil(m.voteDoubt); XCTAssertNil(m.preparingModel)
        XCTAssertFalse(m.analyzingSubject); XCTAssertEqual(m.depthSlice, 1); XCTAssertEqual(m.artDepth, .off)
    }
    @MainActor func testConcurrentPreparationAndStaleCompletion() {
        let m=Model(), a=m.beginModelPreparation(), b=m.beginModelPreparation()
        m.endModelPreparation(a); XCTAssertNotNil(m.preparingModel)
        m.endModelPreparation(b); XCTAssertNil(m.preparingModel)
        let stale=m.beginModelPreparation(); m.cancelPhotoWork()
        let current=m.beginModelPreparation(); m.endModelPreparation(stale)
        XCTAssertNotNil(m.preparingModel)
        m.endModelPreparation(current); XCTAssertNil(m.preparingModel)
    }
    @MainActor func testDepthControlsUndoAndRecipeCompatibility() throws {
        let m=Model(); m.pushUndo(); m.depthSlice=0.35; m.artDepth = .stereogram
        m.undo(); XCTAssertEqual(m.depthSlice, 1); XCTAssertEqual(m.artDepth, .off)
        m.redo(); XCTAssertEqual(m.depthSlice, 0.35); XCTAssertEqual(m.artDepth, .stereogram)
        let data=try JSONEncoder().encode(m.cutoutState)
        let back=try JSONDecoder().decode(Model.CutoutState.self, from: data)
        XCTAssertEqual(back.slice, 0.35); XCTAssertEqual(back.artDepthMode, .stereogram)
        var old=try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey:"slice");old.removeValue(forKey:"artDepthMode")
        let legacy=try JSONDecoder().decode(Model.CutoutState.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(legacy.slice);XCTAssertNil(legacy.artDepthMode)
    }
}
