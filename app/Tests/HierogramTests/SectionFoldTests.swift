import XCTest
@testable import Hierogram

@MainActor final class SectionFoldTests: XCTestCase {
    func testNewPhotoFoldsEverySectionOnBothTabs() {
        let model = Model()
        model.sourceURL = URL(fileURLWithPath: "/a.jpg")
        model.openSections = [.glyphs: ["Image"], .cutout: ["Subject"]]
        model.sourceURL = URL(fileURLWithPath: "/a.jpg")
        XCTAssertEqual(model.openSections[.glyphs], ["Image"], "same photo keeps what you opened")
        model.sourceURL = URL(fileURLWithPath: "/b.jpg")
        XCTAssertTrue(model.openSections.isEmpty)
    }
}
