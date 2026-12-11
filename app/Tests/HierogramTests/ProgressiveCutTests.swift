import XCTest
import AppKit
import AsciiCore
@testable import Hierogram

private final class ControlledCutSource: CutMaskSource, @unchecked Sendable {
    let first: CGImage
    let second: CGImage?
    let release = DispatchSemaphore(value: 0)
    init(_ first: CGImage, _ second: CGImage?) { self.first = first; self.second = second }
    func vision(_ image: CGImage, boost: Bool) -> CutMaskResult? { CutMaskResult(mask: first) }
    func refine(_ image: CGImage, boost: Bool, focus: CGRect?) -> CGImage? { release.wait(); return second }
}

final class ProgressiveCutTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func gray(_ value: Float) throws -> CGImage {
        let data = try XCTUnwrap(Render.grayPNG(luminance: Array(repeating: value, count: 32*24), width: 32, height: 24))
        return try XCTUnwrap(NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }
    private func insetSubject() throws -> CGImage {
        let g = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        g.setFillColor(gray: 0, alpha: 1); g.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        g.setFillColor(gray: 0.8, alpha: 1); g.fill(CGRect(x: 8, y: 6, width: 16, height: 12))
        return try XCTUnwrap(g.makeImage())
    }
    @MainActor private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }; try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Cut did not finish"); throw ModelRefusal("Cut timeout")
    }
    @MainActor
    func testVisionFirstFallbackRefinementExportAndUndo() async throws {
        for succeeds in [false, true] {
            let first = try insetSubject(), second = try gray(0.9), model = Model()
            let provider = ControlledCutSource(first, succeeds ? second : nil)
            defer { provider.release.signal() }
            model.settings.cols = 12; model.cutMaskSource = provider
            model.load(imageData: try XCTUnwrap(CutoutFinish.png(try gray(0.3))), ext:"png")
            defer { if let url = model.sourceURL { try? FileManager.default.removeItem(at: url) } }
            XCTAssertFalse(model.cutOn); XCTAssertNil(model.visionMaskCG)
            model.setWorkspaceMode(.cutout)
            XCTAssertFalse(model.cutOn)
            model.toggleCut()
            try await wait { model.cutoutPNGData != nil && model.progressiveCut }
            XCTAssertTrue(model.bestAvailableCutMask === first)
            XCTAssertNotNil(model.cutoutForExport()); XCTAssertNil(model.toast)
            let frame = model.cutoutFrame
            let crop = try XCTUnwrap(model.progressiveBounds)
            XCTAssertNotEqual(crop, SubjectIsolate.maskBounds(second))
            let before = model.cutRenderRevision
            provider.release.signal()
            if succeeds {
                try await wait { model.rmbgCutMaskCG != nil && model.cutRenderRevision > before+1 && !model.busy }
                XCTAssertTrue(model.bestAvailableCutMask === second)
                XCTAssertEqual(model.cutoutFrame, frame); XCTAssertEqual(model.progressiveBounds, crop)
                model.setWorkspaceMode(.glyphs)
                XCTAssertEqual(model.maskMode, .off)
                model.setWorkspaceMode(.cutout)
                try await wait { model.maskMode == .cutout && !model.busy }
                XCTAssertTrue(model.bestAvailableCutMask === second)
            } else {
                try await Task.sleep(nanoseconds: 30_000_000)
                XCTAssertTrue(model.bestAvailableCutMask === first); XCTAssertNil(model.toast)
            }
            // Snapshot recipes remember automatic mask selection. Turning off and undoing is safe.
            XCTAssertEqual(model.cutoutState.automaticCut, true)
            model.toggleCut(); XCTAssertFalse(model.cutOn)
            model.undo(); XCTAssertTrue(model.cutOn)
            model.stopWork()
        }
    }
    @MainActor
    func testNewPhotoRejectsLateRefinement() async throws {
        let model = Model(), first = try gray(0.4), second = try gray(0.9)
        let provider = ControlledCutSource(first, second)
        defer { provider.release.signal() }
        model.cutMaskSource = provider; model.settings.cols = 12
        let data = try XCTUnwrap(CutoutFinish.png(first))
        model.load(imageData: data, ext:"png")
        let old = model.sourceURL
        model.setWorkspaceMode(.cutout); model.toggleCut()
        try await wait { model.cutoutPNGData != nil }
        model.load(imageData: data, ext:"png")
        provider.release.signal()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertNil(model.rmbgCutMaskCG); XCTAssertFalse(model.cutOn); XCTAssertEqual(model.maskMode, .off)
        for url in [old, model.sourceURL].compactMap({$0}) { try? FileManager.default.removeItem(at: url) }
    }
    func testMaskCrossfadeIsAlphaOnly() throws {
        let a = try gray(0.2), b = try gray(0.8)
        let mixed = try XCTUnwrap(Model.blendMasks(a, b, fraction: 0.5))
        let x = CutoutFinish.rgba(a, width: 32, height: 24), y = CutoutFinish.rgba(b, width: 32, height: 24), z = CutoutFinish.rgba(mixed, width: 32, height: 24)
        XCTAssertEqual(mixed.width, a.width); XCTAssertEqual(mixed.height, a.height)
        XCTAssertEqual(Double(z[0]), (Double(x[0])+Double(y[0]))/2, accuracy: 2)
    }
    func testDeviceVisionFixtureIoUAndFirstMaskTime() throws {
        guard ProcessInfo.processInfo.environment["P4C_DEVICE"] == "1" else { throw XCTSkip("Vision/ANE and RMBG require headless device checks") }
        let fixture = root.appendingPathComponent("app/Sources/Hierogram/Resources/sample-reaction.jpg")
        let image = try XCTUnwrap(Converter.loadOrientedImage(url: fixture))
        let provider = SystemCutMaskSource(), start = ProcessInfo.processInfo.systemUptime
        let vision = try XCTUnwrap(provider.vision(image, boost: false))
        let milliseconds = (ProcessInfo.processInfo.systemUptime-start)*1000
        print("VISION_FIRST_MASK_MS: \(milliseconds)")
        // Use an isolated slot/cache; never install or alter the user's model selection.
        let dir = root.appendingPathComponent(".scratch/p4c/results")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let modelURL = ProcessInfo.processInfo.environment["P4C_RMBG_MODEL"].map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent(".scratch/models/RMBG-2.0.mlpackage")
        let slots = ModelSlots(root: dir.appendingPathComponent("model-slot"))
        _ = try slots.install(modelURL, slot: .subject)
        let service = PhotoInference(slots: slots, cache: PhotoResultCache(root: dir.appendingPathComponent("mask-cache")))
        let rmbg = try service.mask(image: image, photo: Model.imageHash(image), engine:"RMBG").0
        let a = CutoutFinish.rgba(vision.mask, width: image.width, height: image.height), b = CutoutFinish.rgba(rmbg, width: image.width, height: image.height)
        var intersection = 0, union = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            let x = a[i] >= 128, y = b[i] >= 128
            if x && y { intersection += 1 }; if x || y { union += 1 }
        }
        let iou = Double(intersection)/Double(max(1, union))
        print("VISION_RMBG_IOU: \(iou)")
        let result: [String: Any] = ["fixture":fixture.lastPathComponent,"first_mask_ms":milliseconds,"iou":iou,"required_iou":0.85]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: dir.appendingPathComponent("vision.json"))
        try CutoutFinish.png(vision.mask)?.write(to: dir.appendingPathComponent("vision-mask.png"))
        try CutoutFinish.png(rmbg)?.write(to: dir.appendingPathComponent("rmbg-mask.png"))
        XCTAssertGreaterThanOrEqual(iou, 0.85)
    }
}
