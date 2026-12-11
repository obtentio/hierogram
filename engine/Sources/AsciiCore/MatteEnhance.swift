import Accelerate
import CoreGraphics
import CoreImage
import Foundation

/// Low-light / low-quality resilience and studio-grade matte refinement:
/// 1. ImageHealth + Shadow-Sight: lifts shadows & denoises ONLY the model input
///    (never alters exported pixels) so Vision & BiRefNet see in the dark.
/// 2. Flip + Shadow-Sight Consensus TTA: averages original + unflipped enhanced
///    predictions to cancel noise artifacts and rescue dark silhouettes.
/// 3. Forte (2021) blur-approximation foreground color decontamination: unmixes
///    old background color trapped in semi-transparent hair/blur edges.
/// 4. He et al. fast Guided Filter (Accelerate vImage): snaps soft/blobby edges
///    tightly onto the original photo's true luminance boundaries.
public enum MatteEnhance {
    public static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    public struct ImageHealth: Sendable {
        public let meanLum: Float
        public let p05: Float
        public let p25: Float
        public let p95: Float
        public let width: Int
        public let height: Int
        public var span: Float { p95 - p05 }
        public var isLowLight: Bool { meanLum < 0.22 && p95 < 0.55 }
        public var isLowContrast: Bool { span < 0.30 }
        public var isLowRes: Bool { min(width, height) < 480 }
        public var isBacklit: Bool { p95 > 0.90 && p25 < 0.08 }
        public var needsShadowSight: Bool { isLowLight || isLowContrast || isLowRes || isBacklit }
    }

    /// Fast (<1 ms) exposure/contrast/resolution health probe on a 64x64 downsample.
    public static func analyzeHealth(image: CGImage) -> ImageHealth {
        let s = 64
        var px = [UInt8](repeating: 0, count: s * s * 4)
        guard let ctx = CGContext(data: &px, width: s, height: s, bitsPerComponent: 8,
                                  bytesPerRow: s * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return ImageHealth(meanLum: 0.5, p05: 0, p25: 0.25, p95: 1, width: image.width, height: image.height)
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: s, height: s))
        var lums = [Float](repeating: 0, count: s * s)
        var sum: Float = 0
        for i in 0..<(s * s) {
            let l = (0.2126 * Float(px[i * 4]) + 0.7152 * Float(px[i * 4 + 1]) + 0.0722 * Float(px[i * 4 + 2])) / 255
            lums[i] = l
            sum += l
        }
        lums.sort()
        return ImageHealth(meanLum: sum / Float(s * s),
                           p05: lums[Int(Float(lums.count - 1) * 0.05)],
                           p25: lums[Int(Float(lums.count - 1) * 0.25)],
                           p95: lums[Int(Float(lums.count - 1) * 0.95)],
                           width: image.width, height: image.height)
    }

    /// Model-input-only "Shadow-Sight" proxy: denoises high-ISO grain / JPEG blocks,
    /// lifts deep shadows, expands crushed contrast, and gently sharpens edges so
    /// Vision / BiRefNet can segment dark, muddy, or low-res photos cleanly.
    public static func shadowSightImage(from image: CGImage, health: ImageHealth? = nil) -> CGImage {
        let h = health ?? analyzeHealth(image: image)
        var ci = CIImage(cgImage: image)
        let extent = ci.extent
        // 1. Edge-preserving noise reduction (suppresses grain & JPEG blocks)
        if let nr = CIFilter(name: "CINoiseReduction", parameters: [
            kCIInputImageKey: ci,
            "inputNoiseLevel": h.isLowLight ? 0.04 : 0.02,
            "inputSharpness": 0.45,
        ])?.outputImage {
            ci = nr.cropped(to: extent)
        }
        // 2. Monotonic gamma lift for dark images (x^0.52 lifts 0.08 -> 0.27 without
        //    crushing shadows or clipping highlights), followed by shadow/highlight recovery.
        if h.isLowLight, let gamma = CIFilter(name: "CIGammaAdjust", parameters: [
            kCIInputImageKey: ci,
            "inputPower": 0.52,
        ])?.outputImage {
            ci = gamma.cropped(to: extent)
        }
        if let hs = CIFilter(name: "CIHighlightShadowAdjust", parameters: [
            kCIInputImageKey: ci,
            "inputShadowAmount": (h.isLowLight || h.isBacklit) ? 0.65 : 0.35,
            "inputHighlightAmount": 0.85,
        ])?.outputImage {
            ci = hs.cropped(to: extent)
        }
        // 3. Contrast expansion only when image isn't uniformly dark (avoids crushing shadows to 0)
        if !h.isLowLight && h.isLowContrast, let cc = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: ci,
            kCIInputContrastKey: 1.2,
            kCIInputSaturationKey: 1.08,
        ])?.outputImage {
            ci = cc.cropped(to: extent)
        }
        // 4. Subtle edge boost for blurry/low-res silhouettes
        if let us = CIFilter(name: "CIUnsharpMask", parameters: [
            kCIInputImageKey: ci,
            kCIInputRadiusKey: 1.8,
            kCIInputIntensityKey: h.isLowRes ? 0.65 : 0.35,
        ])?.outputImage {
            ci = us.cropped(to: extent)
        }
        if let output = sharedCIContext.createCGImage(ci,from:extent) { return output }
        var pixels = CutoutFinish.rgba(image,width:image.width,height:image.height)
        for i in stride(from:0,to:pixels.count,by:4) {
            for c in 0..<3 {
                let v = Double(pixels[i+c])/255
                pixels[i+c] = UInt8(min(255,pow(v,h.isLowLight ? 0.52 : 0.85)*255))
            }
        }
        return CutoutCPU.image(pixels,image.width,image.height) ?? image
    }

    public static func flipHorizontal(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        let isGray = image.colorSpace?.model == .monochrome
        let cs = isGray ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!
        let bpp = isGray ? 1 : 4
        let info: UInt32 = isGray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * bpp, space: cs, bitmapInfo: info) else { return nil }
        ctx.translateBy(x: CGFloat(w), y: 0)
        ctx.scaleBy(x: -1, y: 1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Pixel-wise average of two grayscale soft mattes (for Consensus TTA).
    public static func averageMasks(_ a: CGImage, _ b: CGImage) -> CGImage? {
        let w = a.width, h = a.height
        var bufA = [UInt8](repeating: 0, count: w * h)
        var bufB = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctxA = CGContext(data: &bufA, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: w, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let ctxB = CGContext(data: &bufB, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: w, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return a
        }
        ctxA.interpolationQuality = .high
        ctxB.interpolationQuality = .high
        ctxA.draw(a, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctxB.draw(b, in: CGRect(x: 0, y: 0, width: w, height: h))
        var out = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            out[i] = UInt8((Int(bufA[i]) + Int(bufB[i])) >> 1)
        }
        guard let ctxOut = CGContext(data: &out, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: w, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return a
        }
        return ctxOut.makeImage()
    }

    /// O(N) separable sliding-window box blur on a float plane with edge clamping.
    private static func boxBlur(_ src: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        let r = max(1, radius)
        let inv = 1 / Float(2 * r + 1)
        var tmp = [Float](repeating: 0, count: width * height)
        var out = [Float](repeating: 0, count: width * height)
        // Horizontal pass
        for y in 0..<height {
            let row = y * width
            var sum: Float = 0
            for dx in -r...r { sum += src[row + min(max(dx, 0), width - 1)] }
            tmp[row] = sum * inv
            for x in 1..<width {
                let addX = min(x + r, width - 1)
                let subX = max(x - r - 1, 0)
                sum += src[row + addX] - src[row + subX]
                tmp[row + x] = sum * inv
            }
        }
        // Vertical pass
        for x in 0..<width {
            var sum: Float = 0
            for dy in -r...r { sum += tmp[min(max(dy, 0), height - 1) * width + x] }
            out[x] = sum * inv
            for y in 1..<height {
                let addY = min(y + r, height - 1)
                let subY = max(y - r - 1, 0)
                sum += tmp[addY * width + x] - tmp[subY * width + x]
                out[y * width + x] = sum * inv
            }
        }
        return out
    }

    /// Fast Guided Filter (He et al. 2010): snaps a soft alpha matte onto the
    /// luminance boundaries of `guide` without losing smooth hair transparency.
    public static func guidedRefine(mask: CGImage, guide: CGImage, radius: Int = 5, eps: Float = 0.008) -> CGImage? {
        // Cap working resolution at 1024px on longest side for <15ms latency.
        let maxSide = 1024
        let scale = min(1.0, Double(maxSide) / Double(max(guide.width, guide.height)))
        let w = max(16, Int((Double(guide.width) * scale).rounded()))
        let h = max(16, Int((Double(guide.height) * scale).rounded()))
        let n = w * h
        let grayCS = CGColorSpaceCreateDeviceGray()
        var gU8 = [UInt8](repeating: 0, count: n)
        var pU8 = [UInt8](repeating: 0, count: n)
        guard let gCtx = CGContext(data: &gU8, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: w, space: grayCS, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pCtx = CGContext(data: &pU8, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: w, space: grayCS, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return mask
        }
        gCtx.interpolationQuality = .high
        pCtx.interpolationQuality = .high
        gCtx.draw(guide, in: CGRect(x: 0, y: 0, width: w, height: h))
        pCtx.draw(mask, in: CGRect(x: 0, y: 0, width: w, height: h))

        var I = [Float](repeating: 0, count: n)
        var P = [Float](repeating: 0, count: n)
        var II = [Float](repeating: 0, count: n)
        var IP = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let iv = Float(gU8[i]) / 255
            let pv = Float(pU8[i]) / 255
            I[i] = iv; P[i] = pv; II[i] = iv * iv; IP[i] = iv * pv
        }
        let meanI = boxBlur(I, width: w, height: h, radius: radius)
        let meanP = boxBlur(P, width: w, height: h, radius: radius)
        let meanII = boxBlur(II, width: w, height: h, radius: radius)
        let meanIP = boxBlur(IP, width: w, height: h, radius: radius)

        var a = [Float](repeating: 0, count: n)
        var b = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let cov = meanIP[i] - meanI[i] * meanP[i]
            let varI = meanII[i] - meanI[i] * meanI[i]
            let ai = cov / (varI + eps)
            a[i] = ai
            b[i] = meanP[i] - ai * meanI[i]
        }
        let meanA = boxBlur(a, width: w, height: h, radius: radius)
        let meanB = boxBlur(b, width: w, height: h, radius: radius)
        var outU8 = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            let q = min(max(meanA[i] * I[i] + meanB[i], 0), 1)
            outU8[i] = UInt8(q * 255)
        }
        guard let outCtx = CGContext(data: &outU8, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: w, space: grayCS, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return mask
        }
        return outCtx.makeImage()
    }

    /// Forte (2021) / PhotoRoom blur-approximation foreground color decontamination.
    /// Unmixes old background color from semi-transparent edge pixels (0.01 < a < 0.99)
    /// while leaving solid interior pixels (a >= 0.99) untouched.
    public static func decontaminateForeground(image: CGImage, mask: CGImage, radius: Int = 9) -> CGImage? {
        let w = image.width, h = image.height
        let n = w * h
        guard n > 0 else { return image }
        var rgba = [UInt8](repeating: 0, count: n * 4)
        var alphaU8 = [UInt8](repeating: 0, count: n)
        guard let rgbCtx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let aCtx = CGContext(data: &alphaU8, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return image
        }
        rgbCtx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        aCtx.interpolationQuality = .high
        aCtx.draw(mask, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Work at max 1024px for the smooth local F/B color fields, then upsample implicitly.
        let scale = min(1.0, 1024.0 / Double(max(w, h)))
        let sw = max(16, Int((Double(w) * scale).rounded()))
        let sh = max(16, Int((Double(h) * scale).rounded()))
        let sn = sw * sh
        var aF = [Float](repeating: 0, count: sn)
        var aB = [Float](repeating: 0, count: sn)
        var fR = [Float](repeating: 0, count: sn), fG = [Float](repeating: 0, count: sn), fB = [Float](repeating: 0, count: sn)
        var bR = [Float](repeating: 0, count: sn), bG = [Float](repeating: 0, count: sn), bB = [Float](repeating: 0, count: sn)

        for sy in 0..<sh {
            let y = min(h - 1, sy * h / sh)
            for sx in 0..<sw {
                let x = min(w - 1, sx * w / sw)
                let srcIdx = y * w + x
                let dstIdx = sy * sw + sx
                let a = Float(alphaU8[srcIdx]) / 255
                let oma = 1 - a
                let r = Float(rgba[srcIdx * 4]) / 255
                let g = Float(rgba[srcIdx * 4 + 1]) / 255
                let b = Float(rgba[srcIdx * 4 + 2]) / 255
                aF[dstIdx] = a; aB[dstIdx] = oma
                fR[dstIdx] = r * a; fG[dstIdx] = g * a; fB[dstIdx] = b * a
                bR[dstIdx] = r * oma; bG[dstIdx] = g * oma; bB[dstIdx] = b * oma
            }
        }
        let rScaled = max(3, Int((Double(radius) * scale).rounded()))
        let blurAF = boxBlur(aF, width: sw, height: sh, radius: rScaled)
        let blurAB = boxBlur(aB, width: sw, height: sh, radius: rScaled)
        let blurFR = boxBlur(fR, width: sw, height: sh, radius: rScaled)
        let blurFG = boxBlur(fG, width: sw, height: sh, radius: rScaled)
        let blurFB = boxBlur(fB, width: sw, height: sh, radius: rScaled)
        let blurBR = boxBlur(bR, width: sw, height: sh, radius: rScaled)
        let blurBG = boxBlur(bG, width: sw, height: sh, radius: rScaled)
        let blurBB = boxBlur(bB, width: sw, height: sh, radius: rScaled)

        let eps: Float = 1e-4
        for y in 0..<h {
            let sy = min(sh - 1, y * sh / h)
            for x in 0..<w {
                let idx = y * w + x
                let a = Float(alphaU8[idx]) / 255
                // Solid interior (a >= 0.98) and fully empty (a <= 0.01) stay untouched.
                guard a > 0.01 && a < 0.98 else { continue }
                let sx = min(sw - 1, x * sw / w)
                let si = sy * sw + sx
                let invAF = 1 / (blurAF[si] + eps)
                let invAB = 1 / (blurAB[si] + eps)
                let estFR = blurFR[si] * invAF, estFG = blurFG[si] * invAF, estFB = blurFB[si] * invAF
                let estBR = blurBR[si] * invAB, estBG = blurBG[si] * invAB, estBB = blurBB[si] * invAB
                let oma = 1 - a
                let r = Float(rgba[idx * 4]) / 255
                let g = Float(rgba[idx * 4 + 1]) / 255
                let b = Float(rgba[idx * 4 + 2]) / 255
                rgba[idx * 4]     = UInt8(min(max(r + oma * (estFR - estBR), 0), 1) * 255)
                rgba[idx * 4 + 1] = UInt8(min(max(g + oma * (estFG - estBG), 0), 1) * 255)
                rgba[idx * 4 + 2] = UInt8(min(max(b + oma * (estFB - estBB), 0), 1) * 255)
            }
        }
        guard let outCtx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return image
        }
        return outCtx.makeImage()
    }

    /// Drops detached foreground dust/noise islands smaller than `minFraction` of the
    /// largest 4-connected component while preserving soft anti-aliased edges on kept regions.
    public static func removeSmallIslands(mask: CGImage, minFraction: Double = 0.005) -> CGImage? {
        let origW = mask.width, origH = mask.height
        guard origW > 0, origH > 0 else { return mask }
        let scale = min(1.0, 256.0 / Double(max(origW, origH)))
        let w = max(1, Int((Double(origW) * scale).rounded()))
        let h = max(1, Int((Double(origH) * scale).rounded()))
        let n = w * h
        let grayCS = CGColorSpaceCreateDeviceGray()
        var small = [UInt8](repeating: 0, count: n)
        guard let sCtx = CGContext(data: &small, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: w, space: grayCS,
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return mask }
        sCtx.interpolationQuality = .medium
        sCtx.draw(mask, in: CGRect(x: 0, y: 0, width: w, height: h))

        var labels = [Int](repeating: 0, count: n)
        var sizes = [0]
        var queue = [Int]()
        queue.reserveCapacity(min(n, 4096))
        var largest = 0
        for i in 0..<n {
            guard small[i] > 32, labels[i] == 0 else { continue }
            let compID = sizes.count
            var count = 0
            labels[i] = compID
            queue.removeAll(keepingCapacity: true)
            queue.append(i)
            var head = 0
            while head < queue.count {
                let cur = queue[head]
                head += 1
                count += 1
                let x = cur % w, y = cur / w
                if x > 0 {
                    let nb = cur - 1
                    if small[nb] > 32 && labels[nb] == 0 { labels[nb] = compID; queue.append(nb) }
                }
                if x + 1 < w {
                    let nb = cur + 1
                    if small[nb] > 32 && labels[nb] == 0 { labels[nb] = compID; queue.append(nb) }
                }
                if y > 0 {
                    let nb = cur - w
                    if small[nb] > 32 && labels[nb] == 0 { labels[nb] = compID; queue.append(nb) }
                }
                if y + 1 < h {
                    let nb = cur + w
                    if small[nb] > 32 && labels[nb] == 0 { labels[nb] = compID; queue.append(nb) }
                }
            }
            sizes.append(count)
            if count > largest { largest = count }
        }
        guard largest > 0 else { return mask }
        let minPixels = max(4, Int(Double(largest) * minFraction))
        guard sizes.dropFirst().contains(where: { $0 < minPixels }) else { return mask }

        var keepCore = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            let id = labels[i]
            if id > 0 && sizes[id] >= minPixels { keepCore[i] = 255 }
        }
        // Dilate keep-mask by 1px at working resolution so soft edge fringes around kept regions stay intact.
        var keep = [UInt8](repeating: 0, count: n)
        for y in 0..<h {
            let y0 = max(0, y - 1), y1 = min(h - 1, y + 1)
            for x in 0..<w {
                let x0 = max(0, x - 1), x1 = min(w - 1, x + 1)
                var on: UInt8 = 0
                outer: for yy in y0...y1 {
                    let row = yy * w
                    for xx in x0...x1 where keepCore[row + xx] != 0 {
                        on = 255
                        break outer
                    }
                }
                keep[y * w + x] = on
            }
        }
        guard let kCtx = CGContext(data: &keep, width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: w, space: grayCS,
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let keepCG = kCtx.makeImage() else { return mask }

        let origN = origW * origH
        var origBuf = [UInt8](repeating: 0, count: origN)
        var keepBuf = [UInt8](repeating: 0, count: origN)
        guard let oCtx = CGContext(data: &origBuf, width: origW, height: origH, bitsPerComponent: 8,
                                   bytesPerRow: origW, space: grayCS,
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let kuCtx = CGContext(data: &keepBuf, width: origW, height: origH, bitsPerComponent: 8,
                                    bytesPerRow: origW, space: grayCS,
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return mask }
        oCtx.draw(mask, in: CGRect(x: 0, y: 0, width: origW, height: origH))
        kuCtx.interpolationQuality = .high
        kuCtx.draw(keepCG, in: CGRect(x: 0, y: 0, width: origW, height: origH))
        for i in 0..<origN {
            origBuf[i] = UInt8((Int(origBuf[i]) * Int(keepBuf[i]) + 127) / 255)
        }
        guard let outCtx = CGContext(data: &origBuf, width: origW, height: origH, bitsPerComponent: 8,
                                     bytesPerRow: origW, space: grayCS,
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return mask }
        return outCtx.makeImage()
    }
}
