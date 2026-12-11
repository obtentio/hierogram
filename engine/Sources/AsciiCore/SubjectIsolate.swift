import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Vision

/// F5 - subject isolation, the native answer to GrabCut: the system
/// Vision foreground-instance mask, subject composited over paper
/// white, returned as PNG data. macOS 14+.
public enum SubjectIsolate {
    /// Normalized bounding box (0...1, origin top-left, y down - the
    /// mask buffer's own space, which is also CGImage pixel space) of
    /// every foreground instance, or nil when no subject is found.
    /// Powers auto-trim: isolation says what the subject IS; this says
    /// WHERE it is, so a reaction image can stop wasting most of its
    /// columns on empty frame.
    public static func subjectBounds(url: URL, margin: Double = 0.05) -> CGRect? {
        guard #available(macOS 14.0, *) else { return nil }
        // Same route as maskedPNG (CGImage handler, stored-pixel
        // space): bounds are in the stored frame, the same space
        // maskedPNG works in; EXIF-rotated files trim to the stored
        // frame's subject, a documented v1 limit. (An earlier bounds
        // crash was the CLI reading its `url` global before top-level
        // initialization - not this API.)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cg)
        do {
            try handler.perform([request])
            guard let obs = request.results?.first else { return nil }
            // The documented accessor: a one-component mask scaled to
            // the image, scanned for the foreground bounding box.
            let mask = try obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
            CVPixelBufferLockBaseAddress(mask, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }
            let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask)
            let bpr = CVPixelBufferGetBytesPerRow(mask)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            var minX = w, minY = h, maxX = -1, maxY = -1
            let step = max(1, min(w, h) / 400)
            var y = 0
            while y < h {
                var x = 0
                while x < w {
                    if ptr[y * bpr + x] != 0 {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                    x += step
                }
                y += step
            }
            guard maxX >= 0 else { return nil }
            var rect = CGRect(x: Double(minX) / Double(w), y: Double(minY) / Double(h),
                              width: Double(maxX - minX) / Double(w), height: Double(maxY - minY) / Double(h))
            rect = rect.insetBy(dx: -rect.width * margin, dy: -rect.height * margin)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            return rect
        } catch {
            return nil
        }
    }

    public static func maskedPNG(url: URL) -> Data? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return maskedPNG(cgImage: cg)
    }

    public static func maskedPNG(cgImage cg: CGImage) -> Data? {
        guard #available(macOS 14.0, *) else { return nil }
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cg)
        do {
            try handler.perform([request])
            guard let obs = request.results?.first else { return nil }
            let buffer = try obs.generateMaskedImage(ofInstances: obs.allInstances,
                                                     from: handler,
                                                     croppedToInstancesExtent: false)
            let ci = CIImage(cvPixelBuffer: buffer)
            let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: ci.extent)
            let composited = ci.composited(over: white)
            guard let outCG = MatteEnhance.sharedCIContext.createCGImage(composited, from: ci.extent) else { return nil }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, outCG, nil)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return out as Data
        } catch {
            return nil
        }
    }

    // MARK: Non-destructive MaskNode (per-instance hit test + soft 8-bit alpha composite)

    /// Cached Vision foreground instance analysis for one oriented image.
    /// Supports multi-object VNGenerateForegroundInstanceMaskRequest with
    /// automatic fallback to VNGeneratePersonSegmentationRequest (.accurate)
    /// when no discrete instance is found (e.g. tight portraits/headshots).
    public final class Analysis: @unchecked Sendable {
        public let instanceIDs: [Int]
        public let width: Int
        public let height: Int
        public let isPersonFallback: Bool
        private let observation: VNInstanceMaskObservation?
        private let handler: VNImageRequestHandler?
        private let personMask: CGImage?

        init(observation: VNInstanceMaskObservation, handler: VNImageRequestHandler, width: Int, height: Int) {
            self.observation = observation
            self.handler = handler
            self.personMask = nil
            self.isPersonFallback = false
            self.width = width
            self.height = height
            self.instanceIDs = Array(observation.allInstances).sorted()
        }

        init(personMask: CGImage, width: Int, height: Int) {
            self.observation = nil
            self.handler = nil
            self.personMask = personMask
            self.isPersonFallback = true
            self.width = width
            self.height = height
            self.instanceIDs = [1]
        }

        /// O(1) object hit-test at normalized (0...1, top-left origin) image coordinates.
        public func instanceAt(normalizedPoint pt: CGPoint) -> Int? {
            guard pt.x >= 0, pt.x <= 1, pt.y >= 0, pt.y <= 1 else { return nil }
            guard let observation else { return personMask != nil ? 1 : nil }
            let buf = observation.instanceMask
            CVPixelBufferLockBaseAddress(buf, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buf) else { return nil }
            let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf)
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            let x = min(max(Int(pt.x * CGFloat(w)), 0), w - 1)
            let y = min(max(Int(pt.y * CGFloat(h)), 0), h - 1)
            let id = Int(base.assumingMemoryBound(to: UInt8.self)[y * bpr + x])
            return id > 0 ? id : nil
        }

        /// Soft 8-bit grayscale alpha matte for the selected instances.
        public func softMask(for selected: Set<Int>) -> CGImage? {
            if let personMask { return selected.contains(1) ? personMask : nil }
            guard let observation, let handler else { return nil }
            let valid = IndexSet(selected.filter { observation.allInstances.contains($0) })
            guard !valid.isEmpty else { return nil }
            guard let maskBuf = try? observation.generateScaledMaskForImage(forInstances: valid, from: handler) else {
                return nil
            }
            let ci = CIImage(cvPixelBuffer: maskBuf)
            return MatteEnhance.sharedCIContext.createCGImage(ci, from: ci.extent)
        }

        /// Tight normalized bounding box (0...1, top-left origin) for the selected instances.
        public func bounds(for selected: Set<Int>, margin: Double = 0.05) -> CGRect? {
            guard let cg = softMask(for: selected) else { return nil }
            let w = cg.width, h = cg.height
            var buf = [UInt8](repeating: 0, count: w * h)
            guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            var minX = w, minY = h, maxX = -1, maxY = -1
            let step = max(1, min(w, h) / 400)
            var y = 0
            while y < h {
                var x = 0
                while x < w {
                    if buf[y * w + x] > 16 {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                    x += step
                }
                y += step
            }
            guard maxX >= 0 else { return nil }
            var rect = CGRect(x: Double(minX) / Double(w), y: Double(minY) / Double(h),
                              width: Double(maxX - minX) / Double(w), height: Double(maxY - minY) / Double(h))
            rect = rect.insetBy(dx: -rect.width * margin, dy: -rect.height * margin)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            return rect
        }
    }

    public static func analyze(image cg: CGImage, boost: Bool = false) -> Analysis? {
        guard #available(macOS 14.0, *) else { return nil }
        let health = MatteEnhance.analyzeHealth(image: cg)
        // Shadow-Sight: on dark, low-contrast, or low-res photos, let Vision see
        // an enhanced/denoised proxy while keeping the exported photo untouched.
        let visionInput = (boost || health.needsShadowSight)
            ? MatteEnhance.shadowSightImage(from: cg, health: health)
            : cg
        let handler = VNImageRequestHandler(cgImage: visionInput)
        let instReq = VNGenerateForegroundInstanceMaskRequest()
        if (try? handler.perform([instReq])) != nil,
           let obs = instReq.results?.first, !obs.allInstances.isEmpty {
            return Analysis(observation: obs, handler: handler, width: cg.width, height: cg.height)
        }
        // Fallback: accurate person segmentation catches tight headshots/portraits
        // where foreground-instance saliency returns empty.
        let personReq = VNGeneratePersonSegmentationRequest()
        personReq.qualityLevel = .accurate
        personReq.outputPixelFormat = kCVPixelFormatType_OneComponent8
        if (try? handler.perform([personReq])) != nil,
           let pixelBuf = personReq.results?.first?.pixelBuffer {
            let ci = CIImage(cvPixelBuffer: pixelBuf)
            if let maskCG = MatteEnhance.sharedCIContext.createCGImage(ci, from: ci.extent) {
                return Analysis(personMask: maskCG, width: cg.width, height: cg.height)
            }
        }
        return nil
    }

    /// Refine a soft grayscale matte at native output resolution:
    /// 1. Resolution-aware Shift Edge (`choke`: >0 shaves halos inward, <0 expands outward)
    /// 2. Crisp alpha contrast steepening around `cutoff` (`sharpness`: 0 = soft raw matte,
    ///    1 = razor-sharp 1-2px studio contour — eliminates 20px fuzzy glow at 4K!)
    /// 3. Optional Gaussian `feather` for intentional soft fade.
    static func refineMask(_ mask: CIImage, extent: CGRect, choke: Double, feather: Double,
                           cutoff: Double = 0.5, sharpness: Double = 0.72) -> CIImage {
        var m = mask.clampedToExtent()
        let maxDim = max(extent.width, extent.height)
        if abs(choke) > 0.01 {
            // Scale morphology radius with image resolution (up to ~0.4% of longest side,
            // e.g. ~16px on a 4032px iPhone photo instead of an invisible 4px).
            let radius = max(1.0, abs(choke) * max(4.0, Double(maxDim) * 0.004))
            let name = choke > 0 ? "CIMorphologyMinimum" : "CIMorphologyMaximum"
            if let f = CIFilter(name: name, parameters: [kCIInputImageKey: m, kCIInputRadiusKey: radius])?.outputImage {
                m = f
            }
        }
        // Native-resolution linear contrast steepening around `cutoff`:
        // out = clamp((m - cutoff) * gain + 0.5, 0, 1).
        // Upscaling the smooth 1024px probability field first, then steepening here at
        // native 4K resolution gives razor-sharp, anti-aliased contours with zero halo blur.
        let c = min(max(cutoff, 0.05), 0.95)
        let s = min(max(sharpness, 0.0), 1.0)
        let gain = 1.06 + s * 6.5   // s=0 -> 1.06 (soft), s=0.72 -> ~5.7 (crisp studio), s=1 -> ~7.5
        let bias = 0.5 - c * gain
        if let steep = CIFilter(name: "CIColorMatrix", parameters: [
            kCIInputImageKey: m,
            "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
            "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0),
        ])?.outputImage {
            m = CIFilter(name: "CIColorClamp", parameters: [
                kCIInputImageKey: steep,
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
            ])?.outputImage ?? steep
        }
        if feather > 0.05,
           let blur = CIFilter(name: "CIGaussianBlur", parameters: [
               kCIInputImageKey: m.clampedToExtent(),
               kCIInputRadiusKey: feather,
           ])?.outputImage {
            m = blur
        }
        return m.cropped(to: extent)
    }

    /// Non-destructive soft-alpha cutout (or background fade when bgOpacity > 0).
    /// Applies Forte foreground color decontamination by default so colored edge halos disappear.
    public static func composite(image: CGImage, mask: CGImage,
                                 backgroundGray: CGFloat, invertMask: Bool = false,
                                 bgOpacity: Double = 0, choke: Double = 0, feather: Double = 0,
                                 cutoff: Double = 0.5, sharpness: Double = 0.72,
                                 decontaminate: Bool = true, decontaminationAmount: Double = 1) -> CGImage? {
        let recovered = (decontaminate && !invertMask && bgOpacity < 0.01)
            ? (MatteEnhance.decontaminateForeground(image: image, mask: mask) ?? image) : image
        let mixed = CIImage(cgImage: recovered).applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: CIImage(cgImage:image), kCIInputTimeKey: 1-max(0,min(1,decontaminationAmount))])
        let fgCG = MatteEnhance.sharedCIContext.createCGImage(mixed,from:mixed.extent) ?? image
        let src = CIImage(cgImage: fgCG)
        let rawSrc = CIImage(cgImage: image)
        var m = CIImage(cgImage: mask)
        if m.extent.size != src.extent.size, m.extent.width > 0, m.extent.height > 0 {
            m = m.transformed(by: CGAffineTransform(scaleX: src.extent.width / m.extent.width,
                                                    y: src.extent.height / m.extent.height))
        }
        m = refineMask(m, extent: src.extent, choke: choke, feather: feather, cutoff: cutoff, sharpness: sharpness)
        if invertMask, let inv = CIFilter(name: "CIColorInvert", parameters: [kCIInputImageKey: m])?.outputImage {
            m = inv.cropped(to: src.extent)
        }
        let flatBg = CIImage(color: CIColor(red: backgroundGray, green: backgroundGray, blue: backgroundGray))
            .cropped(to: src.extent)
        let bg: CIImage
        if bgOpacity > 0.01,
           let faded = CIFilter(name: "CIDissolveTransition", parameters: [
               kCIInputImageKey: flatBg,
               kCIInputTargetImageKey: rawSrc,
               kCIInputTimeKey: min(max(bgOpacity, 0), 1),
           ])?.outputImage?.cropped(to: src.extent) {
            bg = faded
        } else {
            bg = flatBg
        }
        guard let blended = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: src,
            kCIInputBackgroundImageKey: bg,
            kCIInputMaskImageKey: m,
        ])?.outputImage?.cropped(to: src.extent) else { return nil }
        if let output = MatteEnhance.sharedCIContext.createCGImage(blended,from:src.extent) { return output }
        let w = image.width,h = image.height
        let alpha = CutoutCPU.mask(mask,w,h,edge:choke,feather:feather,cutoff:cutoff,sharp:sharpness,invert:invertMask)
        let p = CutoutFinish.rgba(image,width:w,height:h),c = CutoutFinish.rgba(recovered,width:w,height:h)
        var pixels = p
        for i in 0..<(w*h) {
            for ch in 0..<3 {
                let fg = Float(p[i*4+ch])*(1-Float(decontaminationAmount))+Float(c[i*4+ch])*Float(decontaminationAmount)
                let bg = Float(backgroundGray)*255*(1-Float(bgOpacity))+Float(p[i*4+ch])*Float(bgOpacity)
                pixels[i*4+ch] = UInt8(max(0,min(255,fg*alpha[i]+bg*(1-alpha[i]))))
            }
            pixels[i*4+3] = 255
        }
        return CutoutCPU.image(pixels,w,h)
    }

    /// Standalone transparent cutout (Firefly Remove Background style): outputs
    /// a true RGBA image + PNG with alpha=0 outside the refined soft matte and
    /// Forte color decontamination along semi-transparent edges.
    public static func transparentCutout(image: CGImage, mask: CGImage,
                                         invertMask: Bool = false, choke: Double = 0,
                                         feather: Double = 0, cutoff: Double = 0.5,
                                         sharpness: Double = 0.72,
                                         cropRect: CGRect? = nil,
                                         decontaminate: Bool = true,
                                         dropShadow: Double = 0) -> (cgImage: CGImage, pngData: Data)? {
        let fgCG: CGImage = (decontaminate && !invertMask)
            ? (MatteEnhance.decontaminateForeground(image: image, mask: mask) ?? image)
            : image
        let src = CIImage(cgImage: fgCG)
        var m = CIImage(cgImage: mask)
        if m.extent.size != src.extent.size, m.extent.width > 0, m.extent.height > 0 {
            m = m.transformed(by: CGAffineTransform(scaleX: src.extent.width / m.extent.width,
                                                    y: src.extent.height / m.extent.height))
        }
        m = refineMask(m, extent: src.extent, choke: choke, feather: feather, cutoff: cutoff, sharpness: sharpness)
        if invertMask, let inv = CIFilter(name: "CIColorInvert", parameters: [kCIInputImageKey: m])?.outputImage {
            m = inv.cropped(to: src.extent)
        }
        let clear = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: src.extent)
        guard let blended = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: src,
            kCIInputBackgroundImageKey: clear,
            kCIInputMaskImageKey: m,
        ])?.outputImage?.cropped(to: src.extent) else { return nil }
        var finalCI = blended
        if dropShadow > 0.01 {
            let strength = min(max(dropShadow, 0), 1)
            let side = Double(max(image.width, image.height))
            let blurRadius = max(3.0, side * 0.02 * strength)
            let dy = -max(2.0, side * 0.015 * strength)
            let shifted = m.transformed(by: CGAffineTransform(translationX: 0, y: dy))
            if let blurred = CIFilter(name: "CIGaussianBlur", parameters: [
                kCIInputImageKey: shifted,
                kCIInputRadiusKey: blurRadius,
            ])?.outputImage,
               let shadow = CIFilter(name: "CIColorMatrix", parameters: [
                   kCIInputImageKey: blurred,
                   "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                   "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                   "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                   "inputAVector": CIVector(x: 0.6 * strength, y: 0, z: 0, w: 0),
                   "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
               ])?.outputImage?.cropped(to: src.extent) {
                finalCI = blended.composited(over: shadow).cropped(to: src.extent)
            }
        }
        guard var outCG = MatteEnhance.sharedCIContext.createCGImage(finalCI, from: src.extent) else {
            var options = CutoutFinish.Options(); options.halo = decontaminate ? 1 : 0; options.shadow = .drop; options.strength = dropShadow
            guard let result = CutoutCPU.render(image:image,mask:mask,crop:cropRect,options:options,edge:choke,feather:feather,cutoff:cutoff,sharp:sharpness,invert:invertMask,backdrop:"Checker",glyphs:nil),let png = CutoutFinish.png(result.image) else { return nil }
            return (result.image,png)
        }
        if let rect = cropRect {
            let px = CGRect(x: rect.minX * CGFloat(outCG.width),
                            y: rect.minY * CGFloat(outCG.height),
                            width: rect.width * CGFloat(outCG.width),
                            height: rect.height * CGFloat(outCG.height)).integral
            if let cropped = outCG.cropping(to: px) { outCG = cropped }
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, outCG, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (outCG, data as Data)
    }

    /// Dual-layer blend: composites `ascii` over `photo` inside `mask` when `asciiOnSubject`
    /// is true, or `photo` over `ascii` when false. Scales `ascii` and `mask` to `photo.extent`.
    public static func dualLayerComposite(photo: CGImage, ascii: CGImage, mask: CGImage,
                                          asciiOnSubject: Bool) -> CGImage? {
        let photoCI = CIImage(cgImage: photo)
        let extent = photoCI.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        var asciiCI = CIImage(cgImage: ascii)
        if asciiCI.extent.size != extent.size, asciiCI.extent.width > 0, asciiCI.extent.height > 0 {
            asciiCI = asciiCI.transformed(by: CGAffineTransform(
                scaleX: extent.width / asciiCI.extent.width,
                y: extent.height / asciiCI.extent.height))
        }
        var maskCI = CIImage(cgImage: mask)
        if maskCI.extent.size != extent.size, maskCI.extent.width > 0, maskCI.extent.height > 0 {
            maskCI = maskCI.transformed(by: CGAffineTransform(
                scaleX: extent.width / maskCI.extent.width,
                y: extent.height / maskCI.extent.height))
        }
        let fg = asciiOnSubject ? asciiCI : photoCI
        let bg = asciiOnSubject ? photoCI : asciiCI
        guard let out = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: fg,
            kCIInputBackgroundImageKey: bg,
            kCIInputMaskImageKey: maskCI,
        ])?.outputImage?.cropped(to: extent) else { return nil }
        if let output = MatteEnhance.sharedCIContext.createCGImage(out,from:extent) { return output }
        let w = photo.width,h = photo.height
        let p = CutoutFinish.rgba(photo,width:w,height:h),a = CutoutFinish.rgba(ascii,width:w,height:h),m = CutoutFinish.rgba(mask,width:w,height:h)
        var pixels = p
        for i in 0..<(w*h) {
            let weight = Float(m[i*4])/255
            for c in 0..<4 {
                let fg = asciiOnSubject ? a[i*4+c] : p[i*4+c],bg = asciiOnSubject ? p[i*4+c] : a[i*4+c]
                pixels[i*4+c] = UInt8(clamping:Int((Float(fg)*weight+Float(bg)*(1-weight)).rounded()))
            }
        }
        return CutoutCPU.image(pixels,w,h)
    }

    /// A single freehand brush stroke on the cutout mask in normalized (0...1, top-left origin)
    /// full-image coordinates. Stored as data so strokes are non-destructive and undoable.
    /// - `keep`: solid restore (white)
    /// - `erase`: solid remove (black)
    /// - `detailDark`: local optical alpha extractor for fine dark details (twigs, branches,
    ///   birds, dark hair, power lines) against brighter/cloudy skies without trapping sky pixels.
    public struct MaskStroke: Sendable, Equatable, Codable {
        public enum Kind: String, Sendable, Equatable, Codable {
            case keep, erase, detailDark
        }
        public let points: [CGPoint]
        public let radius: Double      // fraction of image width (0.005 ... 0.15)
        public let kind: Kind
        public var erase: Bool { kind == .erase }

        public init(points: [CGPoint], radius: Double, erase: Bool) {
            self.points = points
            self.radius = radius
            self.kind = erase ? .erase : .keep
        }
        public init(points: [CGPoint], radius: Double, kind: Kind) {
            self.points = points
            self.radius = radius
            self.kind = kind
        }
    }

    /// Paint non-destructive manual Keep/Erase/Detail strokes over a base soft matte
    /// (Vision, BiRefNet, or nil for pure freehand masking). When `smartSnapGuide`
    /// is provided, solid Keep/Erase strokes snap to photo edges via Guided Filter;
    /// `.detailDark` strokes extract 1-2px twigs/hair/birds directly at native
    /// resolution using a local sky-envelope optical alpha matte.
    public static func applyStrokes(_ strokes: [MaskStroke], to baseMask: CGImage?,
                                    width: Int, height: Int,
                                    smartSnapGuide: CGImage? = nil,
                                    detailSource: CGImage? = nil) -> CGImage? {
        guard width > 0, height > 0 else { return baseMask }
        guard !strokes.isEmpty else { return baseMask }
        let n = width * height
        let grayCS = CGColorSpaceCreateDeviceGray()
        var maskBuf = [UInt8](repeating: 0, count: n)
        guard let ctx = CGContext(data: &maskBuf, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width, space: grayCS,
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return baseMask }
        if let baseMask {
            ctx.interpolationQuality = .high
            ctx.draw(baseMask, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        func toCG(_ pt: CGPoint) -> CGPoint {
            CGPoint(x: pt.x * CGFloat(width), y: (1 - pt.y) * CGFloat(height))
        }
        let solidStrokes = strokes.filter { $0.kind != .detailDark && !$0.points.isEmpty }
        let detailStrokes = strokes.filter { $0.kind == .detailDark && !$0.points.isEmpty }

        if !solidStrokes.isEmpty {
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            for stroke in solidStrokes {
                let r = max(2, CGFloat(stroke.radius) * CGFloat(width))
                ctx.setStrokeColor(gray: stroke.erase ? 0 : 1, alpha: 1)
                ctx.setFillColor(gray: stroke.erase ? 0 : 1, alpha: 1)
                ctx.setLineWidth(r * 2)
                if stroke.points.count == 1 {
                    let p = toCG(stroke.points[0])
                    ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                } else {
                    ctx.beginPath()
                    ctx.move(to: toCG(stroke.points[0]))
                    for pt in stroke.points.dropFirst() { ctx.addLine(to: toCG(pt)) }
                    ctx.strokePath()
                }
            }
            if let guide = smartSnapGuide, let painted = ctx.makeImage(),
               let snapped = MatteEnhance.guidedRefine(mask: painted, guide: guide, radius: 8, eps: 0.012) {
                ctx.interpolationQuality = .high
                ctx.draw(snapped, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }

        var detailNeedsCPU = true
        // Local Optical Alpha Extractor for fine dark details (twigs, bare trees, birds, hair)
        // against bright/cloudy skies: estimates the smooth local sky envelope so uneven clouds
        // stay transparent while every 1-2px dark branch pops out at native resolution.
        if !detailStrokes.isEmpty, let src = detailSource ?? smartSnapGuide {
            var brushWeight = [UInt8](repeating: 0, count: n)
            if let bCtx = CGContext(data: &brushWeight, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width, space: grayCS,
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue) {
                bCtx.setLineCap(.round)
                bCtx.setLineJoin(.round)
                bCtx.setStrokeColor(gray: 1, alpha: 1)
                bCtx.setFillColor(gray: 1, alpha: 1)
                for stroke in detailStrokes {
                    let r = max(3, CGFloat(stroke.radius) * CGFloat(width))
                    bCtx.setLineWidth(r * 2)
                    if stroke.points.count == 1 {
                        let p = toCG(stroke.points[0])
                        bCtx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                    } else {
                        bCtx.beginPath()
                        bCtx.move(to: toCG(stroke.points[0]))
                        for pt in stroke.points.dropFirst() { bCtx.addLine(to: toCG(pt)) }
                        bCtx.strokePath()
                    }
                }
            }
            if let baseMask,let refined = MatteEnhance.guidedRefine(mask:baseMask,guide:src,radius:8,eps:0.002) {
                let alpha = CutoutFinish.rgba(refined,width:width,height:height)
                for i in 0..<n where brushWeight[i]>0 {
                    let blend = Float(brushWeight[i])/255
                    maskBuf[i] = UInt8(min(255,max(0,Float(maskBuf[i])*(1-blend)+Float(alpha[i*4])*blend)))
                }
            }
            let srcCI = CIImage(cgImage: src)
            let extent = srcCI.extent
            let envRadius = max(10.0, Double(min(src.width, src.height)) * 0.022)
            let dilated = CIFilter(name: "CIMorphologyMaximum", parameters: [
                kCIInputImageKey: srcCI.clampedToExtent(),
                kCIInputRadiusKey: envRadius,
            ])?.outputImage?.cropped(to: extent) ?? srcCI
            let envCI = CIFilter(name: "CIGaussianBlur", parameters: [
                kCIInputImageKey: dilated.clampedToExtent(),
                kCIInputRadiusKey: envRadius * 0.6,
            ])?.outputImage?.cropped(to: extent) ?? dilated

            var srcGray = [UInt8](repeating: 0, count: n)
            var envGray = [UInt8](repeating: 0, count: n)
            if let sCtx = CGContext(data: &srcGray, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width, space: grayCS, bitmapInfo: CGImageAlphaInfo.none.rawValue),
               let envCG = MatteEnhance.sharedCIContext.createCGImage(envCI, from: extent),
               let eCtx = CGContext(data: &envGray, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width, space: grayCS, bitmapInfo: CGImageAlphaInfo.none.rawValue) {
                sCtx.interpolationQuality = .high
                sCtx.draw(src, in: CGRect(x: 0, y: 0, width: width, height: height))
                eCtx.interpolationQuality = .high
                eCtx.draw(envCG, in: CGRect(x: 0, y: 0, width: width, height: height))

                detailNeedsCPU = false
                let noiseFloor: Float = 0.16
                let span: Float = 0.24
                for i in 0..<n where brushWeight[i] > 0 {
                    let delta = (Float(envGray[i]) - Float(srcGray[i])) / 255.0
                    let rawA = min(max((delta - noiseFloor) / span, 0), 1)
                    let weighted = UInt8(rawA * Float(brushWeight[i]))
                    if weighted > maskBuf[i] { maskBuf[i] = weighted }
                }
            }
        }
        if detailNeedsCPU, !detailStrokes.isEmpty, let src = detailSource ?? smartSnapGuide {
            // Guided local matting also works when Core Image cannot create a renderer.
            var weights = [UInt8](repeating:0,count:n)
            if let b = CGContext(data:&weights,width:width,height:height,bitsPerComponent:8,bytesPerRow:width,space:grayCS,bitmapInfo:0) {
                b.setLineCap(.round); b.setStrokeColor(gray:1,alpha:1); b.setFillColor(gray:1,alpha:1)
                for stroke in detailStrokes {
                    let r = max(3,CGFloat(stroke.radius)*CGFloat(width)); b.setLineWidth(r*2)
                    if stroke.points.count == 1 { let p = toCG(stroke.points[0]); b.fillEllipse(in:CGRect(x:p.x-r,y:p.y-r,width:r*2,height:r*2)) }
                    else if let first = stroke.points.first { b.beginPath(); b.move(to:toCG(first)); for p in stroke.points.dropFirst() { b.addLine(to:toCG(p)) }; b.strokePath() }
                }
            }
            // The existing soft matte supplies a trimap prior. Guided refinement solves
            // the local alpha boundary against the source; only the Detail band changes.
            if let baseMask,let refined = MatteEnhance.guidedRefine(mask:baseMask,guide:src,radius:8,eps:0.002) {
                let alpha = CutoutFinish.rgba(refined,width:width,height:height)
                for i in 0..<n where weights[i]>0 {
                    let blend = Float(weights[i])/255
                    maskBuf[i] = UInt8(min(255,max(0,Float(maskBuf[i])*(1-blend)+Float(alpha[i*4])*blend)))
                }
            }
            let rgb = CutoutFinish.rgba(src,width:width,height:height)
            let l = (0..<n).map { Float(rgb[$0*4])*0.2126/255+Float(rgb[$0*4+1])*0.7152/255+Float(rgb[$0*4+2])*0.0722/255 }
            let radius = max(10,Int(Double(min(width,height))*0.022))
            let envelope = CutoutCPU.blur(CutoutCPU.morphology(l,width,height,radius,true),width,height,max(1,Int(Double(radius)*0.6)))
            for i in 0..<n where weights[i]>0 {
                let alpha = min(1,max(0,(envelope[i]-l[i]-0.16)/0.24))*Float(weights[i])
                maskBuf[i] = max(maskBuf[i],UInt8(alpha))
            }
        }
        return ctx.makeImage()
    }

    /// Tight normalized bounding box (0...1, top-left origin) of any soft grayscale mask.
    public static func maskBounds(_ cg: CGImage, margin: Double = 0.05) -> CGRect? {
        let w = cg.width, h = cg.height
        var buf = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var minX = w, minY = h, maxX = -1, maxY = -1
        let step = max(1, min(w, h) / 400)
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                if buf[y * w + x] > 16 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
                x += step
            }
            y += step
        }
        guard maxX >= 0 else { return nil }
        var rect = CGRect(x: Double(minX) / Double(w), y: Double(minY) / Double(h),
                          width: Double(maxX - minX) / Double(w), height: Double(maxY - minY) / Double(h))
        rect = rect.insetBy(dx: -rect.width * margin, dy: -rect.height * margin)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return rect
    }

    /// Visual overlay for Object Picker & Mask Brush modes: dims background/dropped
    /// regions and highlights kept regions with a subtle blue tint.
    public static func pickerOverlay(image: CGImage, mask: CGImage?) -> CGImage? {
        let src = CIImage(cgImage: image)
        let dim = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: src,
            kCIInputBrightnessKey: -0.35,
            kCIInputSaturationKey: 0.25,
        ])?.outputImage?.cropped(to: src.extent) ?? src
        guard let mask else {
            return MatteEnhance.sharedCIContext.createCGImage(dim, from: src.extent)
        }
        var m = CIImage(cgImage: mask)
        if m.extent.size != src.extent.size, m.extent.width > 0, m.extent.height > 0 {
            m = m.transformed(by: CGAffineTransform(scaleX: src.extent.width / m.extent.width,
                                                    y: src.extent.height / m.extent.height))
        }
        let tint = CIImage(color: CIColor(red: 0.2, green: 0.55, blue: 1.0, alpha: 0.18)).cropped(to: src.extent)
        let highlighted = tint.composited(over: src)
        guard let out = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: highlighted,
            kCIInputBackgroundImageKey: dim,
            kCIInputMaskImageKey: m,
        ])?.outputImage?.cropped(to: src.extent) else { return nil }
        return MatteEnhance.sharedCIContext.createCGImage(out, from: src.extent)
    }

    public static func pickerOverlay(image: CGImage, analysis: Analysis, selected: Set<Int>) -> CGImage? {
        pickerOverlay(image: image, mask: analysis.softMask(for: selected))
    }
}
