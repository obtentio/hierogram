import CoreGraphics
import Foundation

/// CPU fallback for systems without an available Core Image renderer (including headless services).
enum CutoutCPU {
    static func image(_ bytes: [UInt8], _ w: Int, _ h: Int) -> CGImage? {
        guard let provider = CGDataProvider(data:Data(bytes) as CFData) else { return nil }
        return CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
    }
    static func blur(_ a:[Float],_ w:Int,_ h:Int,_ radius:Int) -> [Float] {
        guard radius > 0 else { return a }
        func pass(_ input:[Float], lines:Int, length:Int, index:(Int,Int)->Int) -> [Float] {
            var output = input
            for line in 0..<lines {
                var sum:Float = 0
                for p in -radius...radius { sum += input[index(line,max(0,min(length-1,p)))] }
                for p in 0..<length {
                    output[index(line,p)] = sum/Float(radius*2+1)
                    sum += input[index(line,min(length-1,p+radius+1))]-input[index(line,max(0,p-radius))]
                }
            }
            return output
        }
        let temp = pass(a,lines:h,length:w) { $0*w+$1 }
        return pass(temp,lines:w,length:h) { $1*w+$0 }
    }
    static func morphology(_ a:[Float],_ w:Int,_ h:Int,_ radius:Int,_ maximum:Bool) -> [Float] {
        guard radius > 0 else { return a }
        func pass(_ input:[Float], horizontal:Bool) -> [Float] {
            var output = input
            for y in 0..<h { for x in 0..<w {
                let p = horizontal ? x : y, length = horizontal ? w : h
                var v:Float = maximum ? 0 : 1
                for k in max(0,p-radius)...min(length-1,p+radius) {
                    let value = input[horizontal ? y*w+k : k*w+x]
                    v = maximum ? max(v,value) : min(v,value)
                }
                output[y*w+x] = v
            } }
            return output
        }
        return pass(pass(a,horizontal:true),horizontal:false)
    }
    static func mask(_ image:CGImage,_ w:Int,_ h:Int,edge:Double,feather:Double,cutoff:Double,sharp:Double,invert:Bool = false) -> [Float] {
        let p = CutoutFinish.rgba(image,width:w,height:h)
        var a = stride(from:0,to:p.count,by:4).map { Float(p[$0])/255 }
        if abs(edge)>0.01 { a = morphology(a,w,h,Int(max(1,abs(edge)*max(4,Double(max(w,h))*0.004))),edge < 0) }
        let gain = Float(1.06+min(1,max(0,sharp))*6.5)
        a = a.map { min(1,max(0,($0-Float(cutoff))*gain+0.5)) }
        if feather>0.05 { a = blur(a,w,h,Int(ceil(feather))) }
        return invert ? a.map { 1-$0 } : a
    }
    static func backdropPixels(_ src: CGImage, _ sourceMask: CGImage, _ p: [UInt8],
                                       _ w: Int, _ h: Int, _ z: [Float]?, _ backdrop: String,
                                       _ glyphs: CGImage?) -> [Float] {
        var background = [Float]()
        if backdrop == "Photo Blur" || backdrop == "Lens Blur" {
            background = [Float](repeating:0, count: w*h*3)
            for c in 0..<3 {
                let channel = (0..<(w*h)).map { Float(p[$0*4+c])/255 }
                let b = blur(channel, w, h, max(1, Int(Double(w)*0.025)))
                let mid = backdrop == "Lens Blur" ? blur(channel, w, h, max(1, Int(Double(w)*0.009))) : b
                for i in b.indices {
                    let far = backdrop == "Lens Blur" ? 1-(z?[i] ?? 0) : 1
                    background[i*3+c] = far < 0.5 ? channel[i]*(1-far*2)+mid[i]*far*2 : mid[i]*(2-far*2)+b[i]*(far*2-1)
                }
            }
        } else if backdrop == "Glyphs", let glyphs {
            let g = CutoutFinish.rgba(glyphs, width: w, height: h)
            background = (0..<(w*h*3)).map { Float(g[($0/3)*4+$0%3])/255 }
        } else if backdrop == "Fringe" {
            let ci = CutoutFinish.fringe(image: src, mask: sourceMask)
            let c = [Float(ci?.red ?? 0.5), Float(ci?.green ?? 0.5), Float(ci?.blue ?? 0.5)]
            background = (0..<(w*h*3)).map { c[$0%3] }
        }
        return background
    }

}
