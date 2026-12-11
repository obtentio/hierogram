import XCTest
import ImageIO
@testable import AsciiCore

final class Card1Tests: XCTestCase {
    func testDithersAreDeterministicAndPreserveMidGrayCoverage() {
        for method in [Binarize.riemersma, .blueNoise] {
            for (width, height) in [(64, 64), (37, 23), (1, 31), (29, 1)] {
                let grid = (0..<(width * height)).map { i in
                    Float(0.25) + Float(i) / Float(max(1, width * height - 1)) * 0.5
                }
                let ink = SubCell.binarize(grid: grid, gw: width, gh: height, method: method)
                XCTAssertEqual(ink.count, grid.count)
                XCTAssertEqual(ink, SubCell.binarize(grid: grid, gw: width, gh: height, method: method))
                let fraction = Double(ink.filter { $0 }.count) / Double(ink.count)
                XCTAssertTrue((0.3...0.7).contains(fraction), "coverage \(fraction) at \(width)×\(height)")
            }
            for value: Float in [0, 1] {
                let ink = SubCell.binarize(grid: Array(repeating: value, count: 37 * 23), gw: 37, gh: 23, method: method)
                // Rank zero has threshold zero, so blue noise may leave one white pixel at black.
                XCTAssertLessThanOrEqual(ink.filter { $0 != (value == 0) }.count, 1)
            }
        }
    }

    func testBlueNoiseUsesTiledRanks() {
        let width = 131, height = 67
        let ink = SubCell.binarize(grid: Array(repeating: 0.5, count: width * height), gw: width, gh: height, method: .blueNoise)
        for r in 0..<height {
            for c in 0..<width {
                XCTAssertEqual(ink[r * width + c], 0.5 < BlueNoise.values[(r % 64) * 64 + c % 64])
            }
        }
    }

    func testPNGRecipeRoundTripAndReplacement() throws {
        let png = try XCTUnwrap(Render.grayPNG(luminance: [0, 0.5, 1, 0.25], width: 2, height: 2))
        let json = Data(#"{"name":"Recipe \\u2603","settings":{"cols":500}}"#.utf8)
        let embedded = try XCTUnwrap(PNGRecipe.embed(json: json, in: png))
        XCTAssertEqual(PNGRecipe.extract(from: embedded), json)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(embedded as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 2)
        let replacement = Data(#"{"name":"second"}"#.utf8)
        let replaced = try XCTUnwrap(PNGRecipe.embed(json: replacement, in: embedded))
        XCTAssertEqual(PNGRecipe.extract(from: replaced), replacement)
        XCTAssertNil(PNGRecipe.extract(from: png))
        XCTAssertNil(PNGRecipe.embed(json: json, in: Data("not PNG".utf8)))
        for size in 0..<embedded.count {
            XCTAssertNil(PNGRecipe.extract(from: Data(embedded.prefix(size))))
        }
        var corrupt = embedded
        let keyword = try XCTUnwrap(corrupt.range(of: Data("HierogramRecipe".utf8)))
        corrupt[keyword.upperBound + 1] ^= 1
        XCTAssertNil(PNGRecipe.extract(from: corrupt))
    }
}
