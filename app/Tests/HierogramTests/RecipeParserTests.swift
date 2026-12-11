import XCTest
@testable import Hierogram

final class RecipeParserTests: XCTestCase {
    func testPosterPhrase() {
        var settings = Settings()
        var layers = DualLayerMode.off
        XCTAssertNotNil(RecipeParser.apply("poster quad atkinson 300 dark", to: &settings, dualLayer: &layers))
        XCTAssertEqual(settings.job, .poster)
        XCTAssertEqual(settings.dialect, .quad)
        XCTAssertEqual(settings.binChoice, .atkinson)
        XCTAssertEqual(settings.cols, 300)
        XCTAssertTrue(settings.dark)
        XCTAssertEqual(settings.mode, Settings.poster.mode)
    }

    func testDestinationAndDelivery() {
        var settings = Settings()
        var layers = DualLayerMode.off
        _ = RecipeParser.apply("discord braille", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings.destination, .discord)
        XCTAssertEqual(settings.textFormat, .fenced)
        XCTAssertEqual(settings.dialect, .braille)
        _ = RecipeParser.apply("ghostty", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings.delivery, .ghostty)
        _ = RecipeParser.apply("terminal", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings.delivery, .terminal)
    }

    func testLayerPhrases() {
        var settings = Settings()
        var layers = DualLayerMode.off
        _ = RecipeParser.apply("subject ascii", to: &settings, dualLayer: &layers)
        XCTAssertEqual(layers, .subjectAscii)
        _ = RecipeParser.apply("bg ascii", to: &settings, dualLayer: &layers)
        XCTAssertEqual(layers, .bgAscii)
        _ = RecipeParser.apply("normal", to: &settings, dualLayer: &layers)
        XCTAssertEqual(layers, .off)
    }

    func testUnknownAndEmptyInputLeaveValuesUntouched() {
        for phrase in ["", "  \n", "unrecognized nonsense", "subject", "blue"] {
            var settings = Settings.poster
            var layers = DualLayerMode.bgAscii
            XCTAssertNil(RecipeParser.apply(phrase, to: &settings, dualLayer: &layers), phrase)
            XCTAssertEqual(settings, .poster)
            XCTAssertEqual(layers, .bgAscii)
        }
    }

    func testVocabularyAndReset() {
        var settings = Settings()
        var layers = DualLayerMode.off
        for dialect in DialectChoice.allCases {
            _ = RecipeParser.apply(dialect.rawValue, to: &settings, dualLayer: &layers)
            XCTAssertEqual(settings.dialect, dialect)
        }
        for (phrase, bin) in [("otsu", BinChoice.otsu), ("fixed", .fixed), ("fs", .fs), ("floyd", .fs),
                              ("atkinson", .atkinson), ("stucki", .stucki), ("riemersma", .riemersma), ("blue noise", .blueNoise)] {
            _ = RecipeParser.apply(phrase, to: &settings, dualLayer: &layers)
            XCTAssertEqual(settings.binChoice, bin)
        }
        for colour in ColourChoice.allCases {
            _ = RecipeParser.apply(colour.rawValue, to: &settings, dualLayer: &layers)
            XCTAssertEqual(settings.colour, colour)
        }
        _ = RecipeParser.apply("banner 123 cols paper invert", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings.cols, 123)
        XCTAssertFalse(settings.dark)
        XCTAssertTrue(settings.invert)
        _ = RecipeParser.apply("clean", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings, .banner)
        _ = RecipeParser.apply("reaction reset", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings, .reaction)
    }

    func testColumnBoundsAndColourNumbers() {
        var settings = Settings()
        var layers = DualLayerMode.off
        _ = RecipeParser.apply("16 80", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings.colour, .ansi16)
        XCTAssertEqual(settings.cols, 80)
        _ = RecipeParser.apply("16 cols", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings.cols, 24)
        _ = RecipeParser.apply("999 cols", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings.cols, 500)
        _ = RecipeParser.apply("1 cols", to: &settings, dualLayer: &layers)
        XCTAssertEqual(settings.cols, 24)
    }

    @MainActor
    func testDescriptionIsOneUndoableTransaction() {
        let model = Model()
        let original = model.settings
        XCTAssertNotNil(model.applyDescription("poster quad atkinson 300 dark subject ascii"))
        let applied = model.settings
        XCTAssertEqual(model.dualLayer, .subjectAscii)
        model.undo()
        XCTAssertEqual(model.settings, original)
        XCTAssertEqual(model.dualLayer, .off)
        XCTAssertFalse(model.canUndo)
        model.redo()
        XCTAssertEqual(model.settings, applied)
        XCTAssertEqual(model.dualLayer, .subjectAscii)
    }
}
