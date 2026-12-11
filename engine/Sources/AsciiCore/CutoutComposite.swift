import CoreGraphics
import Foundation

extension CutoutCPU {
    private static func shadowAt(_ x: Int, _ y: Int, _ i: Int, _ inside: Bool,
                                 _ size: (w: Int, h: Int, base: Double), _ z: [Float]?,
                                 _ soft: [Float], _ options: CutoutFinish.Options) -> Float {
        let (w, h, base) = size
        func sample(_ field:[Float], _ x: Int, _ y: Int)->Float { x>=0 && y>=0 && x<w && y<h ? field[y*w+x] : 0 }
        guard options.strength>0 else { return 0 }
        var sx = Double(x), sy = Double(y)
        switch options.shadow {
        case .drop: sx += sin(options.light * .pi/180)*Double(w)*0.04; sy -= Double(h)*0.025
        case .cast:
            let bend = inside ? Double(z?[i] ?? 0.5)-0.5 : 0
            sy = base+(Double(y)-base)/(0.32+bend*0.14)
            sx += tan(options.light * .pi/180)*(sy-base)+bend*Double(w)*0.07
        case .contact: sy = base+(Double(y)-base)/0.045
        }
        return sample(soft, Int(sx), Int(sy))*Float(options.strength*0.6)
    }

    static func render(image src: CGImage, mask sourceMask: CGImage, crop: CGRect?, options: CutoutFinish.Options,
                       edge: Double, feather: Double, cutoff: Double, sharp: Double, invert: Bool, backdrop: String, glyphs: CGImage?, depth: CGImage? = nil, disagreement: CGImage? = nil) -> CutoutFinish.Result? {
        let w = src.width, h = src.height
        let p = CutoutFinish.rgba(src, width: w, height: h)
        let z = depth.map { DepthEffects.samples($0, width: w, height: h) }
        let disputes = disagreement.map { DepthEffects.samples($0, width: w, height: h) }
        let cleanCG = options.halo>0 ? MatteEnhance.decontaminateForeground(image: src, mask: sourceMask) ?? src : src
        let clean = CutoutFinish.rgba(cleanCG, width: w, height: h)
        let a = mask(sourceMask, w, h, edge: edge, feather: feather, cutoff: cutoff, sharp: sharp, invert: invert)
        let frame = CutoutFinish.frame(source: CGSize(width: w, height: h), subject: crop, options: options)
        let ow = Int(frame.width), oh = Int(frame.height)
        guard ow>0, oh>0, Double(ow)*Double(oh)<100_000_000 else { return nil }
        let outline = options.outline>0 ? morphology(a, w, h, Int(ceil(options.outline*min(frame.width, frame.height))), true) : a
        let soft = options.strength>0 ? blur(a, w, h, max(2, Int(Double(w)*0.012))) : a
        let base = Double((SubjectIsolate.maskBounds(sourceMask, margin:0)?.maxY ?? 1)*CGFloat(h))
        let background = backdropPixels(src, sourceMask, p, w, h, z, backdrop, glyphs)
        var result = [UInt8](repeating:0, count: ow*oh*4), matte = result, doubt = result, photo = result
        func byte(_ v: Float)->UInt8 { UInt8(min(255, max(0, v*255))) }
        for oy in 0..<oh { for ox in 0..<ow {
            let x = ox+Int(frame.minX), y = oy+Int(frame.minY), o = (oy*ow+ox)*4
            let inside = x>=0 && y>=0 && x<w && y<h
            let i = inside ? y*w+x : 0
            let alpha: Float = inside ? a[i] : 0
            let dilated: Float = inside ? outline[i] : 0
            let q = max(Float(CutoutFinish.doubt(Double(alpha))), inside ? disputes?[i] ?? 0 : 0)
            for c in 0..<3 { matte[o+c] = byte(alpha); doubt[o+c] = byte(q) }
            matte[o+3] = 255; doubt[o+3] = 255
            if inside { for c in 0..<4 { photo[o+c] = p[i*4+c] } }
            let shadow = shadowAt(x, y, i, inside, (w, h, base), z, soft, options)
            let hasBG = !background.isEmpty && inside
            let outlineA = options.outline>0 ? dilated : 0
            let underA = outlineA+shadow*(1-outlineA)
            let finalA = alpha+underA*(1-alpha)
            let outputA: Float = hasBG ? 1 : finalA
            for c in 0..<3 {
                let colour: Float = inside ? (Float(p[i*4+c])*(1-Float(options.halo))+Float(clean[i*4+c])*Float(options.halo))/255 : 0
                var v = colour*alpha+outlineA*(1-alpha)
                if hasBG { v += background[i*3+c]*(1-finalA) }
                result[o+c] = byte(v)
            }
            result[o+3] = byte(outputA)
            if backdrop == "Alpha" { result[o] = byte(alpha); result[o+1] = byte(alpha); result[o+2] = byte(alpha); result[o+3] = byte(alpha) }
        } }
        guard let output = image(result, ow, oh), let m = image(matte, ow, oh), let d = image(doubt, ow, oh), let p = image(photo, ow, oh) else { return nil }
        return CutoutFinish.Result(image: output, matte: m, doubt: d, photo: p, frame: frame)
    }
}
