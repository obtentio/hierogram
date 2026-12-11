import CoreGraphics
import CoreImage
import ImageIO
import Foundation

/// The output frame is shared by preview, exports and pointer mapping.
public enum CutoutFinish {
    public enum Frame: String, Codable, CaseIterable { case free = "Free", square = "1:1", portrait = "4:5" }
    public enum Shadow: String, Codable, CaseIterable { case contact = "Contact", drop = "Drop", cast = "Cast" }
    public struct Options: Codable, Equatable {
        public var frame: Frame = .free
        public var padding: Double = 0
        public var outline: Double = 0
        public var halo: Double = 0.5
        public var shadow: Shadow = .contact
        public var strength: Double = 0
        public var light: Double = 30
        public init() {}
    }
    public static func frame(source: CGSize, subject: CGRect?, options: Options) -> CGRect {
        var r = subject.map { CGRect(x: $0.minX * source.width, y: $0.minY * source.height,
                                      width: $0.width * source.width, height: $0.height * source.height) }
            ?? CGRect(origin: .zero, size: source)
        guard r.width > 0, r.height > 0 else { return CGRect(origin: .zero, size: source) }
        let p = max(0, min(0.4, options.padding)) * max(r.width, r.height)
        r = r.insetBy(dx: -p, dy: -p)
        let ratio: CGFloat? = options.frame == .square ? 1 : options.frame == .portrait ? 0.8 : nil
        if let ratio {
            if r.width / r.height < ratio { r = r.insetBy(dx: -(r.height * ratio - r.width) / 2, dy: 0) }
            else { r = r.insetBy(dx: 0, dy: -(r.width / ratio - r.height) / 2) }
        }
        r = r.integral
        if options.frame == .square {
            let side = max(r.width,r.height)
            return CGRect(x:floor(r.midX-side/2),y:floor(r.midY-side/2),width:side,height:side)
        }
        if options.frame == .portrait {
            let unit = ceil(max(r.width/4,r.height/5))
            return CGRect(x:floor(r.midX-unit*2),y:floor(r.midY-unit*2.5),width:unit*4,height:unit*5)
        }
        return r
    }
    public static func doubt(_ alpha: Double) -> Double { max(0, 1 - abs(2 * alpha - 1)) }
    public static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, image, nil)
        return CGImageDestinationFinalize(dst) ? data as Data : nil
    }
    public struct Result {
        public let image: CGImage
        public let matte: CGImage
        public let doubt: CGImage
        public let photo: CGImage
        public let frame: CGRect
    }
    public static func render(image: CGImage, mask: CGImage, crop: CGRect?, options: Options,
                              edge: Double, feather: Double, cutoff: Double, sharp: Double,
                              invert: Bool = false, backdrop: String = "Checker", glyphs: CGImage? = nil, depth: CGImage? = nil, disagreement: CGImage? = nil) -> Result? {
        if depth != nil || disagreement != nil {
            return CutoutCPU.render(image:image,mask:mask,crop:crop,options:options,edge:edge,feather:feather,cutoff:cutoff,sharp:sharp,invert:invert,backdrop:backdrop,glyphs:glyphs,depth:depth,disagreement:disagreement)
        }
        let ctx = MatteEnhance.sharedCIContext
        let src = CIImage(cgImage: image), extent = src.extent
        let clean = options.halo > 0 ? (MatteEnhance.decontaminateForeground(image: image, mask: mask) ?? image) : image
        let cleaned = CIImage(cgImage: clean)
        // Amount blends the recovered foreground colour with the original photograph.
        let fg = cleaned.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: src, kCIInputTimeKey: 1 - options.halo])
        var m = CIImage(cgImage: mask)
        m = m.transformed(by: CGAffineTransform(scaleX: extent.width / m.extent.width, y: extent.height / m.extent.height))
        m = SubjectIsolate.refineMask(m, extent: extent, choke: edge, feather: feather, cutoff: cutoff, sharpness: sharp)
        if invert { m = m.applyingFilter("CIColorInvert") }
        let frame = frame(source: extent.size, subject: crop, options: options)
        // CGImage coordinates run downwards; Core Image's origin runs upwards.
        let outRect = CGRect(x: frame.minX, y: extent.height - frame.maxY, width: frame.width, height: frame.height)
        let clear = CIImage(color: .clear).cropped(to: outRect)
        var subject = fg.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: m])
        let white = CIImage(color: .white).cropped(to: extent)
        let silhouette = white.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: m])
        if options.outline > 0 {
            let expanded = silhouette.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: options.outline * min(frame.width, frame.height)])
            subject = subject.composited(over: expanded)
        }
        if options.strength > 0 {
            var shadow = silhouette
            let bounds = SubjectIsolate.maskBounds(mask, margin: 0) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            let base = extent.height * (1 - bounds.maxY)
            switch options.shadow {
            case .drop: shadow = shadow.transformed(by: CGAffineTransform(translationX: -sin(options.light * .pi / 180) * extent.width * 0.04, y: -extent.height * 0.025))
            case .cast:
                shadow = shadow.transformed(by: CGAffineTransform(translationX: 0, y: -base))
                    .transformed(by: CGAffineTransform(a: 1, b: 0, c: -tan(options.light * .pi / 180), d: 0.32, tx: 0, ty: base))
            case .contact:
                shadow = shadow.transformed(by: CGAffineTransform(translationX: 0, y: -base))
                    .transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: 0.045, tx: 0, ty: base))
            }
            shadow = shadow.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(2, extent.width * 0.012)])
                .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0,y: 0,z: 0,w: 0), "inputGVector": CIVector(x: 0,y: 0,z: 0,w: 0), "inputBVector": CIVector(x: 0,y: 0,z: 0,w: 0), "inputAVector": CIVector(x: 0,y: 0,z: 0,w: options.strength * 0.6)])
            subject = subject.composited(over: shadow)
        }
        switch backdrop {
        case "Photo Blur": subject = subject.composited(over: src.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: extent.width * 0.025]).cropped(to: outRect))
        case "Glyphs": if let glyphs { subject = subject.composited(over: CIImage(cgImage: glyphs).transformed(by: CGAffineTransform(scaleX: extent.width / CGFloat(glyphs.width), y: extent.height / CGFloat(glyphs.height)))) }
        case "Fringe":
            if let bg = fringe(image: image, mask: mask) { subject = subject.composited(over: CIImage(color: bg).cropped(to: outRect)) }
        case "Alpha": subject = silhouette
        default: break
        }
        let matte = m.composited(over: CIImage(color: .black).cropped(to: outRect))
        // Triangular mid-alpha confidence band, entirely from the real refined matte.
        guard let result = ctx.createCGImage(subject, from: outRect), let alpha = ctx.createCGImage(matte, from: outRect),
              let photo = ctx.createCGImage(src.composited(over: clear), from: outRect) else {
            return CutoutCPU.render(image:image,mask:mask,crop:crop,options:options,edge:edge,feather:feather,cutoff:cutoff,sharp:sharp,invert:invert,backdrop:backdrop,glyphs:glyphs)
        }
        let samples = rgba(alpha,width:alpha.width,height:alpha.height)
        let band = stride(from:0,to:samples.count,by:4).map { Float(doubt(Double(samples[$0])/255)) }
        guard let png = Render.grayPNG(luminance:band,width:alpha.width,height:alpha.height),
              let source = CGImageSourceCreateWithData(png as CFData,nil),
              let doubt = CGImageSourceCreateImageAtIndex(source,0,nil) else { return nil }
        return Result(image: result, matte: alpha, doubt: doubt, photo: photo, frame: frame)
    }
    public static func rgba(_ image: CGImage, width: Int, height: Int) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes { bytes in
            let ctx = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return data
    }
    public static func matchLight(image: CGImage, mask: CGImage) -> Double {
        let p = rgba(image, width: 64, height: 64), m = rgba(mask, width: 64, height: 64)
        let bounds = SubjectIsolate.maskBounds(mask, margin: 0) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        var l = 0.0, r = 0.0, ln = 0.0, rn = 0.0
        for i in 0..<4096 where m[i*4] > 128 {
            let v = Double(p[i*4]) * 0.3 + Double(p[i*4+1]) * 0.59 + Double(p[i*4+2]) * 0.11
            if Double(i % 64) / 64 < bounds.midX { l += v; ln += 1 } else { r += v; rn += 1 }
        }
        return max(-60, min(60, ((l / max(1,ln) - r / max(1,rn)) / 128 * 120).rounded()))
    }
    static func fringe(image: CGImage, mask: CGImage) -> CIColor? {
        let p = rgba(image, width: 64, height: 64), m = rgba(mask, width: 64, height: 64)
        var sums = [Double](repeating: 0, count: 3), n = 0.0
        for i in 65..<4031 where m[i*4] < 128 {
            if [i-1,i+1,i-64,i+64].contains(where: { m[$0*4] >= 128 }) {
                for c in 0..<3 { sums[c] += Double(p[i*4+c]) }; n += 1
            }
        }
        guard n > 0 else { return CIColor(red: 0.5, green: 0.5, blue: 0.5) }
        return CIColor(red: 1-sums[0]/n/255, green: 1-sums[1]/n/255, blue: 1-sums[2]/n/255)
    }
}
