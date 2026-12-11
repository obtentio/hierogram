import CoreGraphics
import CoreImage
import CoreML
import Foundation

/// On-device CoreML matting engine (e.g., BiRefNet-lite MIT, ~92 MB FP16).
/// Auto-discovers pre-compiled `.mlmodelc` or `.mlpackage` models from:
/// 1. App bundle (`Contents/Resources/Models/`)
/// 2. User models (`~/Library/Application Support/Hierogram/Models/`)
/// Supports both image-input and (1,3,H,W) ImageNet-normalized MultiArray models
/// via dynamic CoreML feature introspection so any matting model drops right in.
public final class CoreMLMatting: @unchecked Sendable {
    public let modelName: String
    private let model: MLModel
    private let inputName: String
    private let inputType: MLFeatureType
    private let inputWidth: Int
    private let inputHeight: Int
    private let outputName: String

    public init(compiledURL: URL) throws {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        self.model = try MLModel(contentsOf: compiledURL, configuration: cfg)
        self.modelName = compiledURL.deletingPathExtension().lastPathComponent

        let desc = model.modelDescription
        guard let (inName, inDesc) = desc.inputDescriptionsByName.first else {
            throw NSError(domain: "CoreMLMatting", code: 1, userInfo: [NSLocalizedDescriptionKey: "Model has no inputs"])
        }
        self.inputName = inName
        self.inputType = inDesc.type
        if inDesc.type == .image, let c = inDesc.imageConstraint {
            self.inputWidth = c.pixelsWide
            self.inputHeight = c.pixelsHigh
        } else if inDesc.type == .multiArray, let c = inDesc.multiArrayConstraint, c.shape.count >= 4 {
            self.inputHeight = c.shape[c.shape.count - 2].intValue
            self.inputWidth = c.shape[c.shape.count - 1].intValue
        } else {
            self.inputWidth = 1024
            self.inputHeight = 1024
        }
        // Prefer the last output (BiRefNet outputs multi-scale maps; final/primary is the refined matte)
        // or the single output if only one exists.
        if let out = desc.outputDescriptionsByName.first(where: { $0.value.type == .image }) {
            self.outputName = out.key
        } else if let out = desc.outputDescriptionsByName.sorted(by: { $0.key < $1.key }).last {
            self.outputName = out.key
        } else {
            throw NSError(domain: "CoreMLMatting", code: 2, userInfo: [NSLocalizedDescriptionKey: "Model has no outputs"])
        }
    }

    /// Standard directories where bundled or user-installed matting models live.
    public static func modelSearchDirectories() -> [URL] {
        var dirs: [URL] = []
        if let res = Bundle.main.resourceURL {
            dirs.append(res.appendingPathComponent("Models", isDirectory: true))
        }
        if let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            dirs.append(appSup.appendingPathComponent("Hierogram/Models", isDirectory: true))
            dirs.append(appSup.appendingPathComponent("GlyphPress/Models", isDirectory: true))
        }
        return dirs
    }

    /// Returns the first available `.mlmodelc` or `.mlpackage` matting model URL.
    public static func discoverModelURL() -> URL? {
        let fm = FileManager.default
        for dir in modelSearchDirectories() {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            if let compiled = items.first(where: { $0.pathExtension == "mlmodelc" }) { return compiled }
            if let pkg = items.first(where: { $0.pathExtension == "mlpackage" }) { return pkg }
        }
        return nil
    }

    /// Compile an `.mlpackage` into `~/Library/Application Support/Hierogram/Models/`
    /// (or copy an already-compiled `.mlmodelc`) so future launches load in milliseconds.
    public static func installModel(from sourceURL: URL) throws -> URL {
        let fm = FileManager.default
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hierogram/Models", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = sourceURL.deletingPathExtension().lastPathComponent
        let dest = dir.appendingPathComponent(base + ".mlmodelc")
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        if sourceURL.pathExtension == "mlmodelc" {
            try fm.copyItem(at: sourceURL, to: dest)
            return dest
        }
        let compiledTmp = try MLModel.compileModel(at: sourceURL)
        try fm.moveItem(at: compiledTmp, to: dest)
        return dest
    }

    public static func loadAvailable() -> CoreMLMatting? {
        guard let url = discoverModelURL() else { return nil }
        if url.pathExtension == "mlpackage" {
            guard let compiled = try? installModel(from: url) else { return nil }
            return try? CoreMLMatting(compiledURL: compiled)
        }
        return try? CoreMLMatting(compiledURL: url)
    }

    /// Run matting inference on an oriented CGImage; returns a soft 8-bit grayscale matte.
    /// When `focusRect` (normalized 0...1, top-left origin) is set, zooms BiRefNet's full
    /// 1024x1024 resolution directly onto that region (rescues small or off-center subjects
    /// like a church under a huge sky) and composites the result back into the full frame.
    public func predictMask(for image: CGImage, boost: Bool = false, focusRect: CGRect? = nil) -> CGImage? {
        if let rect = focusRect, rect.width > 0.02, rect.height > 0.02 {
            // Pad slightly so the model sees local context around the target, then
            // clip back to the user's box when pasting into the full-frame matte.
            let padX = rect.width * 0.12, padY = rect.height * 0.12
            let padded = rect.insetBy(dx: -padX, dy: -padY).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            let cropPx = CGRect(x: padded.minX * CGFloat(image.width),
                                y: padded.minY * CGFloat(image.height),
                                width: padded.width * CGFloat(image.width),
                                height: padded.height * CGFloat(image.height)).integral
            if let cropped = image.cropping(to: cropPx),
               let subMask = predictMask(for: cropped, boost: boost, focusRect: nil) {
                let w = image.width, h = image.height
                guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return subMask }
                ctx.setFillColor(gray: 0, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                // Clip to the user's exact focus box (in CG bottom-left y coords).
                let clipRect = CGRect(x: rect.minX * CGFloat(w),
                                      y: (1 - rect.maxY) * CGFloat(h),
                                      width: rect.width * CGFloat(w),
                                      height: rect.height * CGFloat(h))
                ctx.clip(to: clipRect)
                let drawRect = CGRect(x: cropPx.minX,
                                      y: CGFloat(h) - cropPx.maxY,
                                      width: cropPx.width,
                                      height: cropPx.height)
                ctx.interpolationQuality = .high
                ctx.draw(subMask, in: drawRect)
                return ctx.makeImage()
            }
        }
        let health = MatteEnhance.analyzeHealth(image: image)
        let useShadowSight = health.needsShadowSight
        let modelInput = useShadowSight ? MatteEnhance.shadowSightImage(from: image, health: health) : image
        guard let pass1 = runSinglePass(for: modelInput) else {
            return nil
        }
        var combined = pass1
        if boost || useShadowSight {
            // Flip-consistency TTA on the SAME exposure (never mix raw + lifted exposures,
            // which smears dark clothing into dark backgrounds as a blurry grey cloud).
            if let flippedIn = MatteEnhance.flipHorizontal(modelInput),
               let flippedMask = runSinglePass(for: flippedIn),
               let unflippedMask = MatteEnhance.flipHorizontal(flippedMask),
               let avg = MatteEnhance.averageMasks(pass1, unflippedMask) {
                combined = avg
            }
        }
        // Do NOT run box-filter Guided Filter over BiRefNet-1024: it bleeds horizontal
        // background lines (like window trim) into the silhouette. BiRefNet's native
        // probability map upscaled + crisp-steepened at 4K is dramatically cleaner.
        return MatteEnhance.removeSmallIslands(mask: combined) ?? combined
    }

    private func runSinglePass(for image: CGImage) -> CGImage? {
        do {
            let feature: MLFeatureValue
            if inputType == .image {
                guard let pb = Self.makePixelBuffer(from: image, width: inputWidth, height: inputHeight) else { return nil }
                feature = MLFeatureValue(pixelBuffer: pb)
            } else {
                guard let arr = Self.makeImageNetMultiArray(from: image, width: inputWidth, height: inputHeight) else { return nil }
                feature = MLFeatureValue(multiArray: arr)
            }
            let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: feature])
            let out = try model.prediction(from: provider)
            guard let outVal = out.featureValue(for: outputName) else { return nil }
            if let pb = outVal.imageBufferValue {
                let ci = CIImage(cvPixelBuffer: pb)
                return MatteEnhance.sharedCIContext.createCGImage(ci, from: ci.extent)
            }
            if let arr = outVal.multiArrayValue {
                return multiArrayToMask(arr)
            }
            return nil
        } catch {
            return nil
        }
    }

    static func makePixelBuffer(from image: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true,
                     kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess,
              let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb),
              let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pb
    }

    static func makeImageNetMultiArray(from image: CGImage, width: Int, height: Int) -> MLMultiArray? {
        var px = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(data: &px, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let arr = try? MLMultiArray(shape: [1, 3, NSNumber(value: height), NSNumber(value: width)], dataType: .float32) else {
            return nil
        }
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
        let plane = width * height
        let mean: (Float, Float, Float) = (0.485, 0.456, 0.406)
        let std: (Float, Float, Float) = (0.229, 0.224, 0.225)
        for i in 0..<plane {
            let r = Float(px[i * 4]) / 255
            let g = Float(px[i * 4 + 1]) / 255
            let b = Float(px[i * 4 + 2]) / 255
            ptr[i] = (r - mean.0) / std.0
            ptr[plane + i] = (g - mean.1) / std.1
            ptr[2 * plane + i] = (b - mean.2) / std.2
        }
        return arr
    }

    private func multiArrayToMask(_ arr: MLMultiArray) -> CGImage? {
        let shape = arr.shape.map(\.intValue)
        guard shape.count >= 2 else { return nil }
        let h = shape[shape.count - 2]
        let w = shape[shape.count - 1]
        let n = w * h
        guard n > 0 else { return nil }

        // Read float values (handle float32 or float16).
        var vals = [Float](repeating: 0, count: n)
        var minV: Float = .greatestFiniteMagnitude
        var maxV: Float = -.greatestFiniteMagnitude
        if arr.dataType == .float32 {
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<n {
                let v = ptr[i]
                vals[i] = v
                if v < minV { minV = v }
                if v > maxV { maxV = v }
            }
        } else {
            for i in 0..<n {
                let v = arr[i].floatValue
                vals[i] = v
                if v < minV { minV = v }
                if v > maxV { maxV = v }
            }
        }
        // Raw logits span outside [0,1]; apply sigmoid automatically when detected.
        let needsSigmoid = outputName == "mask_logits" || minV < -0.05 || maxV > 1.05
        var buf = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            let p = needsSigmoid ? 1 / (1 + exp(-vals[i])) : vals[i]
            buf[i] = UInt8(min(max(p, 0), 1) * 255)
        }
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        return ctx.makeImage()
    }
}
