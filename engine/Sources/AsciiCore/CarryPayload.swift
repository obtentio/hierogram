import Foundation

extension Carry {
    static func decodePayload(_ bits:[Int]) throws -> Decoded {
        var p=0
        func get(_ n:Int) throws -> Int {guard p+n<=bits.count else {throw ModelRefusal("Carry payload is truncated.")};defer {p += n};return bits[p..<p+n].reduce(0) {$0*2+$1}}
        guard try get(16)==0xC0DE else {throw ModelRefusal("Carry payload signature changed.")}
        let w=try get(6),h=try get(6);guard w>0,h>0 else {throw ModelRefusal("Invalid Carry image size.")}
        let cw=(w+2)/3,ch=(h+2)/3
        var y=[Double](),cb=[Double](),cr=[Double]()
        for _ in 0..<w*h {y.append(Double(try get(4))/15)}
        for _ in 0..<cw*ch {cb.append(Double(try get(5))/31*0.8-0.4);cr.append(Double(try get(5))/31*0.8-0.4)}
        let expected=hash(bits.prefix(p).map(String.init).joined())
        guard try get(32)==Int(expected) else {throw ModelRefusal("Carry payload checksum failed.")}
        var bytes=[UInt8](repeating:255,count:w*h*4)
        for row in 0..<h {for x in 0..<w {let i=row*w+x,ci=min(ch-1,row/3)*cw+min(cw-1,x/3),r=y[i]+cr[ci],b=y[i]+cb[ci],g=(y[i]-0.299*r-0.114*b)/0.587
            for (j,v) in [r,g,b].enumerated() {bytes[i*4+j]=UInt8((min(1,max(0,v))*255).rounded())}}}
        guard let image=CutoutCPU.image(bytes,w,h) else {throw ModelRefusal("Carry image could not be made.")}
        return Decoded(image:image,width:w,height:h)
    }
}
