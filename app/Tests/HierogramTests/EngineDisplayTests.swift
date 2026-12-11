import XCTest
import AppKit
import ImageIO
import AsciiCore
@testable import Hierogram

final class EngineDisplayTests: XCTestCase {
    @MainActor
    private func waitForDisplay(_ model: Model, after previous: NSImage? = nil) async throws -> CGImage {
        for _ in 0..<500 {
            if let image = model.displayImage, image !== previous,
               let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) { return cg }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "Display render timed out", code: 1)
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: image.width, height: image.height,
                                             bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }

    @MainActor
    func testSolidBlockRowsHaveNoScanlinesAndOverridesStillRender() async throws {
        let model = Model()
        model.settings.cols = 12
        for dialect in [DialectChoice.half, .quad, .sextant, .octant] {
            model.settings.dialect = dialect
            let previous = model.displayImage
            model.applyImportedGrid(Array(repeating: String(repeating: "█", count: 12), count: 8))
            let image = try await waitForDisplay(model, after: previous)
            let bytes = try pixels(image)
            // Stay inside the outer fractional cell boundary; inspect every interior row.
            for y in 1..<(image.height - 1) {
                for x in 1..<(image.width - 1) {
                    XCTAssertEqual(bytes[(y * image.width + x) * 4], 0, "\(dialect), \(x),\(y)")
                }
            }
            model.overrides[0] = " "
            let edited = try await waitForDisplay(model, after: model.displayImage)
            XCTAssertNotEqual(try pixels(edited), bytes)
            model.overrides = [:]
        }
    }

    @MainActor
    func testPNGExportRestoresSettingsAndKeepsImageLoaded() async throws {
        let model = Model()
        model.settings.cols = 12
        model.settings.dialect = .quad
        model.settings.binChoice = .riemersma
        model.applyImportedGrid(["████████████"])
        _ = try await waitForDisplay(model)
        let png = try XCTUnwrap(model.exportImageData())
        let restored = Model()
        restored.load(imageData: png, ext: "png")
        XCTAssertNotNil(restored.sourceImage)
        XCTAssertEqual(restored.settings, model.settings)
        XCTAssertEqual(restored.toast, "Restored embedded Hierogram recipe")
        if let url = restored.sourceURL { try? FileManager.default.removeItem(at: url) }
    }

    @MainActor
    func testTransparentDualPaperHasNoWhitePaperAndExportsFullResolution() async throws {
        let model = Model()
        XCTAssertTrue(model.transparentDualPaper)
        let data = try XCTUnwrap(Render.grayPNG(luminance: Array(repeating: 0.3, count: 32 * 24), width: 32, height: 24))
        model.settings.cols = 12
        model.settings.dialect = .quad
        model.load(imageData: data, ext: "png")
        defer { if let url = model.sourceURL { try? FileManager.default.removeItem(at: url) } }
        for _ in 0..<500 {
            if !model.busy { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Avoid Vision nondeterminism: manual keep strokes provide a soft mask.
        model.maskStrokes = [SubjectIsolate.MaskStroke(points: [CGPoint(x: 0.5, y: 0.5)], radius: 0.4, erase: false)]
        model.maskMode = .cutout
        for mode in [DualLayerMode.subjectAscii, .bgAscii] {
            model.dualLayer = mode
            let previous = model.displayImage
            model.applyImportedGrid(Array(repeating: String(repeating: " ", count: 12), count: 8))
            let image = try await waitForDisplay(model, after: previous)
            let bytes = try pixels(image)
            for i in stride(from: 0, to: bytes.count, by: 4) {
                XCTAssertLessThan(bytes[i], 100, "empty ink must reveal photo, not white paper")
                XCTAssertEqual(bytes[i + 3], 255)
            }
            let png = try XCTUnwrap(model.exportImageData())
            let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
            let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(exported.width, 32)
            XCTAssertEqual(exported.height, 24)
        }
    }
}
