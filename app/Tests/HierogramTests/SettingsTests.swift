import XCTest
import AsciiCore
@testable import Hierogram

final class SettingsTests: XCTestCase {
    func testJobDefaultsAreClean() {
        for job in [Job.poster, .banner, .reaction] {
            let s = Settings.defaults(for: job)
            XCTAssertEqual(s.job, job)
            XCTAssertTrue(s.changedFields().isEmpty, "\(job) defaults report changes against themselves")
        }
    }

    func testChangedFieldsAndReset() {
        var s = Settings.banner
        s.cols = 120
        s.ditherChoice = .atkinson
        let changed = s.changedFields()
        XCTAssertEqual(Set(changed.map(\.key)), ["cols", "ditherChoice"])
        s.resetField("cols")
        XCTAssertEqual(s.cols, Settings.banner.cols)
        XCTAssertEqual(s.changedFields().map(\.key), ["ditherChoice"])
        s.resetField("ditherChoice")
        XCTAssertTrue(s.changedFields().isEmpty)
    }

    func testMorphNumericsAndEnumFlip() {
        var a = Settings.banner
        var b = Settings.poster
        a.cols = 80
        b.cols = 220
        a.unsharp = 0
        b.unsharp = 1
        let mid = Settings.morph(a, b, t: 0.5)
        XCTAssertEqual(mid.cols, 150)
        XCTAssertEqual(mid.unsharp, 0.5, accuracy: 1e-9)
        XCTAssertEqual(mid.dialect, b.dialect, "enums flip to B at the midpoint")
        XCTAssertEqual(mid.job, .custom)
        let zero = Settings.morph(a, b, t: 0)
        XCTAssertEqual(zero.cols, 80)
        XCTAssertEqual(zero.dialect, a.dialect)
        let one = Settings.morph(a, b, t: 1)
        XCTAssertEqual(one.cols, 220)
        XCTAssertEqual(one.dialect, b.dialect)
    }

    func testRecipeRoundTrip() throws {
        var s = Settings.reaction
        s.paletteHex = "#112233, #445566"
        s.alphabet = "LOOM "
        let recipe = RecipeFile(name: "test", parent: "older", settings: s)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(recipe)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let back = try dec.decode(RecipeFile.self, from: data)
        XCTAssertEqual(back.settings, s)
        XCTAssertEqual(back.parent, "older")
        XCTAssertEqual(back.format, "hierogram-recipe")
        let data2 = try enc.encode(back)
        XCTAssertEqual(data, data2, "recipe encoding must be byte-deterministic")
    }

    func testAspectOverrideMath() {
        var s = Settings()
        s.cols = 100
        s.rows = 25
        let aspect = s.aspectOverride(sourceW: 1000, sourceH: 500, fontAspect: 0.5)
        XCTAssertEqual(aspect ?? 0, 2.0, accuracy: 1e-9)
        s.rows = 0
        XCTAssertNil(s.aspectOverride(sourceW: 1000, sourceH: 500, fontAspect: 0.5))
    }

    func testDestinationPresets() {
        XCTAssertEqual(Destination.terminal.ansiDepth, .ansi256)
        XCTAssertEqual(Destination.scene.ansiDepth, .ansi256)
        XCTAssertEqual(Destination.ghostty.ansiDepth, .truecolor)
        XCTAssertEqual(Destination.discord.format, .fenced)
        XCTAssertEqual(Destination.terminal.delivery, .terminal)
        XCTAssertEqual(Destination.ghostty.delivery, .ghostty)
        XCTAssertNil(Destination.any.delivery)
    }

    func testHygieneMapping() {
        var s = Settings()
        s.crlf = true
        s.wrapWidth = 80
        s.padBraille = true
        let h = s.hygiene
        XCTAssertEqual(h.lineEnding, .crlf)
        XCTAssertEqual(h.wrapWidth, 80)
        XCTAssertTrue(h.padBrailleBlank)
        XCTAssertTrue(h.trimTrailingSpaces)
    }

    func testHashCoversEveryControl() {
        let base = Settings()
        var mutations: [Settings] = []
        var m = base; m.cols += 1; mutations.append(m)
        m = base; m.toneMap = .scurve; mutations.append(m)
        m = base; m.invert = true; mutations.append(m)
        m = base; m.fill = true; mutations.append(m)
        m = base; m.budget = 10; mutations.append(m)
        m = base; m.seed = 3; mutations.append(m)
        m = base; m.alphabet = "AB"; mutations.append(m)
        m = base; m.colourStyle = .cellFill; mutations.append(m)
        m = base; m.paletteHex = "#fff"; mutations.append(m)
        m = base; m.destination = .scene; mutations.append(m)
        m = base; m.rows = 40; mutations.append(m)
        for mutant in mutations {
            XCTAssertNotEqual(base.hashValue, mutant.hashValue)
        }
    }
}