import XCTest
import CoreGraphics
import ImageIO
@testable import AsciiCore

final class CutoutFinishTests: XCTestCase {
    func testFramesGrowWithoutClippingSubject() {
        let subject = CGRect(x: 0.2, y: 0.3, width: 0.4, height: 0.2)
        var options = CutoutFinish.Options(); options.padding = 0.1
        let padded = CutoutFinish.frame(source: CGSize(width: 1000, height: 500), subject: subject, options: options)
        XCTAssertEqual(padded, CGRect(x: 160, y: 110, width: 480, height: 180))
        options.frame = .square
        let square = CutoutFinish.frame(source: CGSize(width: 1000, height: 500), subject: subject, options: options)
        XCTAssertEqual(square.width, square.height)
        XCTAssertTrue(square.contains(padded))
        options.frame = .portrait
        let portrait = CutoutFinish.frame(source: CGSize(width: 1000, height: 500), subject: subject, options: options)
        XCTAssertEqual(portrait.width/portrait.height, 0.8, accuracy: 0.002)
        XCTAssertTrue(portrait.contains(padded))
    }
    func testFreeFrameAndEmptySubject() {
        let size = CGSize(width: 123, height: 321)
        XCTAssertEqual(CutoutFinish.frame(source: size, subject: nil, options: .init()), CGRect(origin: .zero, size: size))
        XCTAssertEqual(CutoutFinish.frame(source: size, subject: .zero, options: .init()), CGRect(origin: .zero, size: size))
    }
    func testDoubtBand() {
        XCTAssertEqual(CutoutFinish.doubt(0), 0); XCTAssertEqual(CutoutFinish.doubt(1), 0)
        XCTAssertEqual(CutoutFinish.doubt(0.5), 1)
        XCTAssertEqual(CutoutFinish.doubt(0.25), CutoutFinish.doubt(0.75))
        XCTAssertEqual(CutoutFinish.doubt(-0.1), 0)
    }
    private func image(_ values: [Float], _ width: Int, _ height: Int) throws -> CGImage {
        let png = try XCTUnwrap(Render.grayPNG(luminance: values, width: width, height: height))
        let src = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
    }
    func testFinishMatteDoubtAndExportHaveSameFrame() throws {
        let src = try image(Array(repeating: 0.7, count: 256), 16, 16)
        let mask = try image((0..<256).map { $0%16 > 3 && $0%16 < 12 ? 1 : 0 }, 16, 16)
        var opts = CutoutFinish.Options(); opts.padding = 0.2; opts.frame = .portrait; opts.halo = 0
        let result = try XCTUnwrap(CutoutFinish.render(image: src, mask: mask, crop: CGRect(x: 0.25, y: 0, width: 0.5, height: 1), options: opts, edge: 0, feather: 1, cutoff: 0.5, sharp: 0))
        XCTAssertEqual(result.image.width, result.matte.width)
        XCTAssertEqual(result.image.height, result.doubt.height)
        XCTAssertEqual(result.photo.width, result.image.width)
        XCTAssertEqual(Double(result.image.width)/Double(result.image.height), 0.8, accuracy: 0.05)
        let png = try XCTUnwrap(CutoutFinish.png(result.image))
        XCTAssertNotNil(CGImageSourceCreateWithData(png as CFData, nil))
        let d = CutoutFinish.rgba(result.doubt, width: result.doubt.width, height: result.doubt.height)
        XCTAssertTrue(stride(from: 0, to: d.count, by: 4).contains { d[$0] > 0 })
    }
    func testLayeredTIFFDecodesAndContainsEditableMask() throws {
        let src = try image([0.2, 0.4, 0.6, 0.8], 2, 2)
        let mask = try image([0, 1, 0.5, 1], 2, 2)
        let data = try XCTUnwrap(LayeredTIFF.encode(photo: src, mask: mask, preview: src))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 2); XCTAssertEqual(decoded.height, 2)
        XCTAssertNotNil(data.range(of: Data("Adobe Photoshop Document Data Block\0".utf8)))
        XCTAssertNotNil(data.range(of: Data("8BIMLayr".utf8)))
        XCTAssertNotNil(data.range(of: Data("Subject".utf8)))
        XCTAssertNotNil(data.range(of: Data("Original".utf8)))
        // Layer 0 carries RGB plus channel -2, the user-editable mask.
        let layr = try XCTUnwrap(data.range(of: Data("8BIMLayr".utf8)))
        let layerStart = layr.upperBound+4
        XCTAssertEqual(Array(data[layerStart..<(layerStart+2)]), [0, 2])
        let count = layerStart+2+16
        XCTAssertEqual(Array(data[count..<(count+2)]), [0, 4])
        let maskID = count+2+3*6
        XCTAssertEqual(Array(data[maskID..<(maskID+2)]), [255, 254])
    }
    func testMatchLightFallsOppositeBrightSide() throws {
        let src = try image((0..<64).map { $0%8 < 4 ? 1 : 0.2 }, 8, 8)
        let mask = try image(Array(repeating: 1, count: 64), 8, 8)
        XCTAssertGreaterThan(CutoutFinish.matchLight(image: src, mask: mask), 0)
    }
    func testLegacyPNGKeyIsReadAndReplaced() throws {
        let png = try XCTUnwrap(Render.grayPNG(luminance: [0, 1], width: 2, height: 1))
        let json = Data("{\"legacy\":true}".utf8)
        var bytes = Array(try XCTUnwrap(PNGRecipe.embed(json: json, in: png)))
        let key = try XCTUnwrap(Data(bytes).range(of: Data("HierogramRecipe".utf8)))
        bytes.replaceSubrange(key, with: Array("GlyphPressRecipe".utf8))
        let chunkStart = key.lowerBound-8
        let length = 17+json.count
        func word(_ value: UInt32)->[UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
        bytes.replaceSubrange(chunkStart..<(chunkStart+4), with: word(UInt32(length)))
        var crc = UInt32.max
        for b in bytes[(chunkStart+4)..<(chunkStart+8+length)] {
            crc ^= UInt32(b)
            for _ in 0..<8 { crc = (crc>>1) ^ (crc&1 == 1 ? 0xEDB88320 : 0) }
        }
        bytes.replaceSubrange((chunkStart+8+length)..<(chunkStart+12+length), with: word(crc ^ UInt32.max))
        let legacy = Data(bytes)
        XCTAssertEqual(PNGRecipe.extract(from: legacy), json)
        let migrated = try XCTUnwrap(PNGRecipe.embed(json: Data("new".utf8), in: legacy))
        XCTAssertNil(migrated.range(of: Data("GlyphPressRecipe".utf8)))
        XCTAssertNotNil(migrated.range(of: Data("HierogramRecipe".utf8)))
        XCTAssertEqual(PNGRecipe.extract(from: migrated), Data("new".utf8))
    }
    func testOutlineAndEachShadowChangeOutputWithoutChangingMatte() throws {
        let src = try image(Array(repeating: 0.6, count: 64*64), 64, 64)
        let mask = try image((0..<(64*64)).map { (20..<44).contains($0%64) && (16..<40).contains($0/64) ? 1 : 0 }, 64, 64)
        var options = CutoutFinish.Options(); options.halo = 0
        func render(_ options: CutoutFinish.Options) throws -> CutoutFinish.Result {
            try XCTUnwrap(CutoutFinish.render(image: src, mask: mask, crop: nil, options: options, edge: 0, feather: 0, cutoff: 0.5, sharp: 0.72))
        }
        let base = try render(options)
        let basePixels = CutoutFinish.rgba(base.image, width: 64, height: 64)
        for style in CutoutFinish.Shadow.allCases {
            options.shadow = style; options.strength = 0.8
            let result = try render(options)
            XCTAssertNotEqual(CutoutFinish.rgba(result.image, width: 64, height: 64), basePixels)
            XCTAssertEqual(CutoutFinish.rgba(result.matte, width: 64, height: 64), CutoutFinish.rgba(base.matte, width: 64, height: 64))
        }
        options.strength = 0; options.outline = 0.03
        let outlined = try render(options)
        let pixels = CutoutFinish.rgba(outlined.image, width: 64, height: 64)
        XCTAssertGreaterThan(stride(from: 3, to: pixels.count, by: 4).filter { pixels[$0]>0 }.count, stride(from: 3, to: basePixels.count, by: 4).filter { basePixels[$0]>0 }.count)
    }

}
