import XCTest
import CoreML
import ImageIO
import AVFoundation
@testable import AsciiCore

final class OptionalModelsTests: XCTestCase {
    func temp() throws -> URL {
        let u=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }; return u
    }
    func testVoteUsesMajorityAndOnlyAgreeingSoftValues() {
        XCTAssertEqual(MaskVote.pixel(0.9, 0.7, 0.2).alpha, 0.8, accuracy: 0.0001)
        XCTAssertEqual(MaskVote.pixel(0.1, 0.3, 0.9).alpha, 0.2, accuracy: 0.0001)
        XCTAssertEqual(MaskVote.pixel(0.5, 0.5, 0.1).alpha, 0.5)
        XCTAssertEqual(MaskVote.pixel(0.9, 0.7, 0.2).disagreement, 1)
        XCTAssertEqual(MaskVote.pixel(0.1, 0.3, 0.4).disagreement, 0)
        for a: Float in [0.1, 0.9] { for b: Float in [0.1, 0.9] { for c: Float in [0.1, 0.9] {
            let p=MaskVote.pixel(a, b, c)
            XCTAssertEqual(p.alpha>=0.5, [a, b, c].filter { $0>=0.5 }.count>=2)
        } } }
    }
    func testHashDetectsContentRenameAndSymlink() throws {
        let dir=try temp(), f=dir.appendingPathComponent("weights")
        try Data([1, 2, 3]).write(to: f)
        let digest=try ModelHash.file(dir)
        try ModelHash.verify(dir, expected: digest)
        try Data([1, 2, 4]).write(to: f)
        XCTAssertThrowsError(try ModelHash.verify(dir, expected: digest))
        try Data([1, 2, 3]).write(to: f)
        try FileManager.default.moveItem(at: f, to: dir.appendingPathComponent("renamed"))
        XCTAssertNotEqual(try ModelHash.file(dir), digest)
        try FileManager.default.createSymbolicLink(at: f, withDestinationURL: dir.appendingPathComponent("renamed"))
        XCTAssertThrowsError(try ModelHash.file(dir))
    }
    func testContractsRefuseWrongNamesChannelsAndMaps() throws {
        let input=[ModelFeature("image", [1, 3, 1024, 1024])], output=[ModelFeature("mask_logits", [1, 1, 1024, 1024])]
        XCTAssertNoThrow(try ModelContract.check(slot: .subject, inputs: input, outputs: output))
        XCTAssertThrowsError(try ModelContract.check(slot: .subject, inputs: [.init("wrong", [1, 3, 1024, 1024])], outputs: output))
        XCTAssertThrowsError(try ModelContract.check(slot: .subject, inputs: [.init("image", [1, 3, 512, 512])], outputs: output))
        XCTAssertNoThrow(try ModelContract.check(slot: .depth, inputs: [.init("image", [518, 518], image: true)], outputs: [.init("depth", [1, 518, 518])]))
        XCTAssertThrowsError(try ModelContract.check(slot: .depth, inputs: input, outputs: [.init("depth", [1, 3, 518, 518])]))
        XCTAssertThrowsError(try ModelContract.check(slot: .depth, inputs: input, outputs: [.init("depth", [1, 0, 518])]))
    }
    func testCacheKeysDiskRoundTripAndMemoryBound() throws {
        let root=try temp(), cache=PhotoResultCache(root: root, memoryLimit: 20, diskLimit: 2000)
        let key=PhotoResultCache.key(photo:"a", engine:"Vision", model:"v1", options:"boost")
        XCTAssertNotEqual(key, PhotoResultCache.key(photo:"b", engine:"Vision", model:"v1", options:"boost"))
        XCTAssertNotEqual(key, PhotoResultCache.key(photo:"a", engine:"RMBG", model:"v1", options:"boost"))
        XCTAssertNotEqual(key, PhotoResultCache.key(photo:"a", engine:"Vision", model:"v2", options:"boost"))
        let img=try XCTUnwrap(DepthEffects.gray([0, 1, 0.5, 1], width: 2, height: 2))
        cache.insert(img, for: key)
        XCTAssertLessThanOrEqual(cache.memoryBytes, 20)
        let disk=PhotoResultCache(root: root, memoryLimit: 0)
        XCTAssertNotNil(disk.image(for: key)); XCTAssertEqual(disk.memoryBytes, 0)
        XCTAssertEqual(DepthEffects.samples(try XCTUnwrap(disk.image(for: key)), width: 2, height: 2)[1], 1)
        let bounded=PhotoResultCache(root: try temp(), memoryLimit: 0, diskLimit: 1)
        bounded.insert(img, for: key); XCTAssertNil(bounded.image(for: key))
    }
    func testDepthSliceBoundaryAndOff() {
        XCTAssertEqual(DepthEffects.sliceAlpha(near: 0, fraction: 1), 1)
        XCTAssertEqual(DepthEffects.sliceAlpha(near: 0.9, fraction: 0.2), 1)
        XCTAssertEqual(DepthEffects.sliceAlpha(near: 0.5, fraction: 0.2), 0)
        XCTAssertEqual(DepthEffects.sliceAlpha(near: 0.8, fraction: 0.2), 0.5, accuracy: 0.00001)
    }
    func testStereogramFourteenCharacterRepeatAndDepthDisparity() throws {
        let flat=try XCTUnwrap(DepthEffects.gray(Array(repeating: 0, count: 120), width: 60, height: 2))
        let text=DepthEffects.stereogram(depth: flat, columns: 60, rows: 2)
        XCTAssertEqual(text.count, 2)
        let c=Array(text[0]); XCTAssertEqual(c.count, 60)
        for x in 14..<60 { XCTAssertEqual(c[x], c[x-14]) }
        let near=try XCTUnwrap(DepthEffects.gray(Array(repeating: 1, count: 120), width: 60, height: 2))
        let n=Array(DepthEffects.stereogram(depth: near, columns: 60, rows: 2)[0])
        for x in 11..<60 { XCTAssertEqual(n[x], n[x-11]) }
        XCTAssertNotEqual(c, n)
    }
    func testFadeAndDisagreementRegions() throws {
        let alpha=try XCTUnwrap(DepthEffects.gray(Array(repeating: 0.5, count: 64), width: 8, height: 8))
        let lines=DepthEffects.fade(lines: Array(repeating:"########", count: 8), alpha: alpha)
        XCTAssertEqual(lines.joined().filter { $0 == "#" }.count, 32)
        var v=Array(repeating: Float(0), count: 64); v[0]=1;v[1]=1;v[63]=1
        let d=try XCTUnwrap(DepthEffects.gray(v, width: 8, height: 8))
        XCTAssertEqual(MaskVote.regions(d, grid: 8).count, 2)
    }
    func testLensBlurChangesFarPixelsAndPreservesNearPixels() throws {
        let w=32, h=16
        let image=try XCTUnwrap(DepthEffects.gray((0..<(w*h)).map { $0%2 == 0 ? 0 : 1 }, width: w, height: h))
        let mask=try XCTUnwrap(DepthEffects.gray(Array(repeating: 0, count: w*h), width: w, height: h))
        let depth=try XCTUnwrap(DepthEffects.gray((0..<(w*h)).map { $0%w < 16 ? 0 : 1 }, width: w, height: h))
        let result=try XCTUnwrap(CutoutFinish.render(image: image, mask: mask, crop: nil, options: .init(), edge: 0, feather: 0, cutoff: 0.5, sharp: 0, backdrop:"Lens Blur", depth: depth))
        let p=CutoutFinish.rgba(result.image, width: w, height: h)
        XCTAssertGreaterThan(p[(8*w+8)*4], 40)
        XCTAssertEqual(p[(8*w+24)*4], 0)
        XCTAssertEqual(p[(8*w+25)*4], 255)
    }
    func testGIFHasFramesAndInfiniteLoop() throws {
        let img=try XCTUnwrap(DepthEffects.gray((0..<256).map { Float($0%16)/15 }, width: 16, height: 16))
        let gif=try temp().appendingPathComponent("loop.gif")
        try ParallaxExport.writeGIF(image: img, depth: img, to: gif)
        let src=try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(src), 32)
        let properties=CGImageSourceCopyProperties(src, nil) as? [String: Any]
        let g=properties?[kCGImagePropertyGIFDictionary as String] as? [String: Any]
        XCTAssertEqual(g?[kCGImagePropertyGIFLoopCount as String] as? Int, 0)
    }
    func testDepthRenderAndLoopExport() async throws {
        let image=try XCTUnwrap(DepthEffects.gray((0..<256).map { Float($0%16)/15 }, width: 16, height: 16))
        let depth=try XCTUnwrap(DepthEffects.gray((0..<256).map { Float($0/16)/15 }, width: 16, height: 16))
        XCTAssertEqual(CutoutFinish.rgba(try XCTUnwrap(DepthEffects.parallax(image, depth: depth, phase: 0)), width: 16, height: 16), CutoutFinish.rgba(try XCTUnwrap(DepthEffects.parallax(image, depth: depth, phase: 1)), width: 16, height: 16))
        let dir=try temp(), gif=dir.appendingPathComponent("loop.gif"), mp4=dir.appendingPathComponent("loop.mp4")
        try ParallaxExport.writeGIF(image: image, depth: depth, to: gif)
        let gifSource=try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(gifSource), 32)
        try FileManager.default.removeItem(at: gif)
        do { try await ParallaxExport.write(image: image, depth: depth, gif: gif, mp4: mp4) }
        catch let error as NSError where error.domain == AVFoundationErrorDomain && error.code == -11834 {
            throw XCTSkip("H.264 encoder unavailable in this sandbox; 32-frame GIF verified independently.")
        }
        let source=try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 32)
        let asset=AVURLAsset(url: mp4)
        let duration=try await asset.load(.duration)
        XCTAssertEqual(CMTimeGetSeconds(duration), 2, accuracy: 0.1)
    }
    func testAppleDepthModelProducesRelativeDepth() async throws {
        let repo=URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url=repo.appendingPathComponent(".scratch/models/DepthAnythingV2SmallF16.mlpackage")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Local Apple depth package absent") }
        let slots=ModelSlots(root: try temp())
        let compiled=try await slots.fetchDepth(from: url, sha256: HierogramModels.depthDefaultSHA256)
        let model=try DepthModel(compiledURL: compiled)
        let image=try XCTUnwrap(Converter.loadOrientedImage(url: repo.appendingPathComponent("app/Sources/Hierogram/Resources/sample-reaction.jpg")))
        let depth=try model.predict(image)
        let samples=DepthEffects.samples(depth, width: depth.width, height: depth.height)
        XCTAssertGreaterThan(depth.width, 1);XCTAssertEqual(samples.min(), 0);XCTAssertEqual(samples.max(), 1)
    }
    func testBothRealOptionalModelsWhenPresent() async throws {
        let repo=URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let models=repo.appendingPathComponent(".scratch/models")
        let subject=models.appendingPathComponent("RMBG-2.0.mlpackage"), depth=models.appendingPathComponent("DepthAnythingV2SmallF16.mlpackage")
        guard FileManager.default.fileExists(atPath: subject.path), FileManager.default.fileExists(atPath: depth.path) else { throw XCTSkip("Optional local models not present") }
        let slots=ModelSlots(root: try temp()), cache=PhotoResultCache(root: try temp())
        let image=try XCTUnwrap(Converter.loadOrientedImage(url: repo.appendingPathComponent("app/Sources/Hierogram/Resources/sample-dog.jpg")) ?? DepthEffects.gray((0..<4096).map { Float($0%64)/63 }, width: 64, height: 64))
        let service=PhotoInference(slots: slots, cache: cache, bundledURL: repo.appendingPathComponent("app/Models/BiRefNetLite-1024-FP16Compute-FP32IO.mlmodelc"))
        var timings=[String: Double]()
        for (slot, url) in [(ModelSlot.subject, subject), (.depth, depth)] {
            let start=Date()
            if slot == .depth { _ = try await slots.fetchDepth(from: url, sha256: HierogramModels.depthDefaultSHA256) }
            else { _ = try slots.install(url, slot: slot) }
            timings[slot.rawValue+" first load"]=Date().timeIntervalSince(start)
            if let out=ProcessInfo.processInfo.environment["HIEROGRAM_TIMINGS"] { try JSONEncoder().encode(timings).write(to: URL(fileURLWithPath: out), options: .atomic) }
            let cached=Date(); _ = try slots.install(url, slot: slot)
            timings[slot.rawValue+" cached load"]=Date().timeIntervalSince(cached)
        }
        let start=Date(), r=try service.mask(image: image, photo:"test-photo", engine:"RMBG")
        timings["RMBG photo inference"]=Date().timeIntervalSince(start)
        if let out=ProcessInfo.processInfo.environment["HIEROGRAM_TIMINGS"] { try JSONEncoder().encode(timings).write(to: URL(fileURLWithPath: out), options: .atomic) }
        XCTAssertEqual(r.0.width, 1024)
        let ds=Date(), d=try service.depthMap(image: image, photo:"test-photo")
        timings["Depth photo inference"]=Date().timeIntervalSince(ds)
        if let out=ProcessInfo.processInfo.environment["HIEROGRAM_TIMINGS"] { try JSONEncoder().encode(timings).write(to: URL(fileURLWithPath: out), options: .atomic) }
        XCTAssertGreaterThan(d.width, 1)
        let cs=Date(); _ = try service.mask(image: image, photo:"test-photo", engine:"RMBG"); _ = try service.depthMap(image: image, photo:"test-photo")
        timings["Both photo cache hits"]=Date().timeIntervalSince(cs)
        for engine in ["BiRefNet"] {
            let t=Date(); _ = try service.mask(image: image, photo:"test-photo", engine: engine)
            timings[engine+" photo inference"]=Date().timeIntervalSince(t)
        }
        print("OPTIONAL_MODEL_TIMINGS \(timings)")
        if let out=ProcessInfo.processInfo.environment["HIEROGRAM_TIMINGS"] { try JSONEncoder().encode(timings).write(to: URL(fileURLWithPath: out)) }
        // Tampering must be refused even when the in-process model handle and photo cache exist.
        let url=try XCTUnwrap(slots.verifiedURL(.subject))
        try Data([42]).write(to: url.appendingPathComponent("tampered"))
        XCTAssertThrowsError(try service.mask(image: image, photo:"test-photo", engine:"RMBG"))
    }
}
