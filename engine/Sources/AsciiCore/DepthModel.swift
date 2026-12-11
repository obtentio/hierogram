import CoreML
import CoreGraphics
import Foundation

public final class DepthModel: @unchecked Sendable {
    private let model: MLModel
    public init(compiledURL: URL) throws {
        let cfg = MLModelConfiguration(); cfg.computeUnits = .all
        model = try MLModel(contentsOf: compiledURL, configuration: cfg)
        try ModelContract.check(slot:.depth, description:model.modelDescription)
    }
    /// White means near; relative inverse depth is normalized once, preserving it in the cache.
    public func predict(_ image: CGImage) throws -> CGImage {
        let (name, desc) = model.modelDescription.inputDescriptionsByName.first!
        let input: MLFeatureValue
        if let c = desc.imageConstraint {
            guard let pb = CoreMLMatting.makePixelBuffer(from:image,width:c.pixelsWide,height:c.pixelsHigh) else { throw ModelRefusal("Depth image could not be prepared.") }
            input = MLFeatureValue(pixelBuffer:pb)
        } else {
            let shape = desc.multiArrayConstraint!.shape.map(\.intValue)
            guard let array = CoreMLMatting.makeImageNetMultiArray(from:image,width:shape[3],height:shape[2]) else { throw ModelRefusal("Depth image could not be prepared.") }
            input = MLFeatureValue(multiArray:array)
        }
        let out = try model.prediction(from:MLDictionaryFeatureProvider(dictionary:[name:input]))
        let v = out.featureValue(for:model.modelDescription.outputDescriptionsByName.first!.key)!
        let w: Int, h: Int
        var values: [Float]
        if let a = v.multiArrayValue {
            let shape = a.shape.map(\.intValue); w = shape[shape.count-1]; h = shape[shape.count-2]
            // Honor strides, including padded and non-contiguous output arrays.
            let strides = a.strides.map(\.intValue)
            values = (0..<(w*h)).map { a[($0/w)*strides[strides.count-2]+($0%w)*strides.last!].floatValue }
        } else if let pb = v.imageBufferValue {
            w = CVPixelBufferGetWidth(pb); h = CVPixelBufferGetHeight(pb)
            CVPixelBufferLockBaseAddress(pb,.readOnly); defer { CVPixelBufferUnlockBaseAddress(pb,.readOnly) }
            guard let ptr = CVPixelBufferGetBaseAddress(pb) else { throw ModelRefusal("Depth output pixels could not be read.") }
            let row = CVPixelBufferGetBytesPerRow(pb)
            switch CVPixelBufferGetPixelFormatType(pb) {
            case kCVPixelFormatType_OneComponent32Float:
                values = (0..<(w*h)).map { ptr.assumingMemoryBound(to:Float.self)[($0/w)*(row/4)+$0%w] }
            case kCVPixelFormatType_OneComponent16Half:
                values = (0..<(w*h)).map { Float(ptr.assumingMemoryBound(to:Float16.self)[($0/w)*(row/2)+$0%w]) }
            case kCVPixelFormatType_OneComponent8:
                values = (0..<(w*h)).map { Float(ptr.assumingMemoryBound(to:UInt8.self)[($0/w)*row+$0%w])/255 }
            default: throw ModelRefusal("Depth image output must be a single-channel depth map.")
            }
        } else { throw ModelRefusal("Depth model returned no depth map.") }
        guard values.allSatisfy(\.isFinite), let lo = values.min(), let hi = values.max() else { throw ModelRefusal("Depth model returned invalid values.") }
        values = values.map { hi > lo ? ($0-lo)/(hi-lo) : 0.5 }
        return DepthEffects.gray(values,width:w,height:h)!
    }
}

public enum DepthEffects {
    public static func gray(_ values:[Float],width:Int,height:Int) -> CGImage? {
        guard width>0,height>0,values.count == width*height else { return nil }
        let bytes = values.map { UInt8(max(0,min(255,($0.isFinite ? $0 : 0)*255))) }
        guard let provider = CGDataProvider(data:Data(bytes) as CFData) else { return nil }
        return CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:width,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
    }
    public static func samples(_ image:CGImage,width:Int,height:Int)->[Float] {
        let p = CutoutFinish.rgba(image,width:width,height:height)
        return stride(from:0,to:p.count,by:4).map { Float(p[$0])/255 }
    }
    public static func sliceAlpha(near:Float,fraction:Double)->Float {
        if fraction >= 1 { return 1 }
        return max(0,min(1,(near-Float(1-fraction))/0.02+0.5))
    }
    public static func slice(_ depth:CGImage,fraction:Double,width:Int,height:Int)->CGImage? {
        gray(samples(depth,width:width,height:height).map { sliceAlpha(near:$0,fraction:fraction) },width:width,height:height)
    }
    /// Soft alpha thins the printed glyph coverage, including hair, rather than thresholding it.
    public static func fade(lines:[String],alpha:CGImage)->[String] {
        let w = lines.map(\.count).max() ?? 0, h = lines.count
        guard w>0,h>0 else { return lines }
        let a = samples(alpha,width:w,height:h)
        let bayer:[Float] = [0,8,2,10,12,4,14,6,3,11,1,9,15,7,13,5]
        return lines.enumerated().map { y,line in String(line.enumerated().map { x,c in a[y*w+x] > (bayer[(y%4)*4+x%4]+0.5)/16 ? c : Character(" ") }) }
    }
    /// Parallel-view random-dot autostereogram. Union constraints pair both eyes at a
    /// depth-dependent separation; foreground occlusion prevents links through nearer surfaces.
    public static func stereogram(depth:CGImage,columns:Int,rows:Int,repeatWidth:Int = 14,seed:UInt64 = 1)->[String] {
        guard columns>repeatWidth,rows>0,repeatWidth>=4 else { return [] }
        let z = samples(depth,width:columns,height:rows)
        let alphabet = Array(".:+*x%#@o=-~")
        var rng = seed
        return (0..<rows).map { y in
            var parent = Array(0..<columns)
            func root(_ v:Int)->Int { var i=v; while parent[i] != i { i=parent[i] }; return i }
            for x in 0..<columns {
                let near = z[y*columns+x]
                let separation = repeatWidth-Int((near*3).rounded())
                let left=x-separation/2,right=x+(separation+1)/2
                guard left>=0,right<columns else { continue }
                var visible=true
                for k in 1...max(1,separation/2) {
                    let limit=near+Float(k)*0.25
                    if x-k>=0 && z[y*columns+x-k]>limit || x+k<columns && z[y*columns+x+k]>limit { visible=false; break }
                }
                if visible { let l=root(left), r=root(right); parent[max(l,r)] = min(l,r) }
            }
            var chars=[Character](repeating:" ",count:columns)
            for x in 0..<columns {
                let r=root(x)
                if r == x { rng = rng &* 6364136223846793005 &+ 1; chars[x]=alphabet[Int((rng>>32)%UInt64(alphabet.count))] }
                else { chars[x]=chars[r] }
            }
            return String(chars)
        }
    }
    public static func parallax(_ image:CGImage,depth:CGImage,phase:Double)->CGImage? {
        let w=image.width,h=image.height,p=CutoutFinish.rgba(image,width:w,height:h),z=samples(depth,width:w,height:h)
        var result=p
        let shift=sin(phase*2 * .pi)*Double(w)*0.018
        // Inverse sampling avoids holes; repeat endpoints are never duplicated in the exporter.
        for y in 0..<h { for x in 0..<w {
            let sx=max(0,min(w-1,x-Int((shift*Double(z[y*w+x])).rounded())))
            for c in 0..<4 { result[(y*w+x)*4+c]=p[(y*w+sx)*4+c] }
        } }
        return CutoutCPU.image(result,w,h)
    }
}
