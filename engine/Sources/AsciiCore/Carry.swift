import Foundation
import CoreGraphics

/// A fixed alphabet, three payload bits per non-space letter. Framing checks every
/// character (including its tone tier), line order, whitespace and the payload.
public enum Carry {
    public static let tiers = ["`.',_-:;", "~\"^!|/\\i", "()<>=+lr", "jtfvc?7*", "1Ixnuzsy", "oeaJL{}[", "pqdbkh69", "GXSVmw&8", "#%@MWNBQ"].map(Array.init)
    public struct Encoded {public let text:String;public let width:Int,height:Int;public let psnr:Double}
    public struct Decoded {public let image:CGImage;public let width:Int,height:Int}
    static func hash(_ s:String)->UInt32 {s.utf8.reduce(UInt32(2166136261)){($0 ^ UInt32($1)) &* 16777619}}
    private static func luminance(_ pixels:[UInt8],_ j:Int) -> Double {
        (0.299*Double(pixels[j])+0.587*Double(pixels[j+1])+0.114*Double(pixels[j+2]))/255
    }
    public static func encode(image:CGImage,cols:Int = 120,dark:Bool = false) throws -> Encoded {
        guard (8...1000).contains(cols) else {throw ModelRefusal("Carry needs 8–1000 columns.")}
        let rows=max(1,Int((Double(cols)*Double(image.height)/Double(image.width)*0.5).rounded()))
        let original=CutoutFinish.rgba(image,width:cols,height:rows)
        let tones=(0..<cols*rows).map {i -> Int in let j=i*4,y=luminance(original,j),k=dark ? y : 1-y;return k<0.06 ? -1 : min(8,Int((k-0.06)/0.94*9))}
        let capacity=tones.filter {$0>=0}.count*3
        var w=min(63,cols),h=1
        while w>=1 {h=max(1,min(63,Int((Double(w)*Double(image.height)/Double(image.width)).rounded())));if 28+w*h*4+((w+2)/3)*((h+2)/3)*10+32<=capacity {break};w -= 1}
        guard w>0 else {throw ModelRefusal("Too little ink for Carry. Increase Columns or use a darker photo.")}
        let cw=(w+2)/3,ch=(h+2)/3,y=CutoutFinish.rgba(image,width:w,height:h),c=CutoutFinish.rgba(image,width:cw,height:ch)
        var bits=[Int]()
        func put(_ v:Int,_ n:Int) {for j in stride(from:n-1,through:0,by:-1) {bits.append((v>>j)&1)}}
        put(0xC0DE,16);put(w,6);put(h,6)
        for i in 0..<w*h {let j=i*4;put(Int((luminance(y,j)*15).rounded()),4)}
        for i in 0..<cw*ch {let j=i*4,r=Double(c[j])/255,g=Double(c[j+1])/255,b=Double(c[j+2])/255,l=0.299*r+0.587*g+0.114*b
            for d in [b-l,r-l] {put(Int((min(1,max(0,(d+0.4)/0.8))*31).rounded()),5)}}
        let checksum=hash(bits.map(String.init).joined());put(Int(checksum),32)
        var bi=0,lines=[String]()
        for row in 0..<rows {var line="";for x in 0..<cols {let tier=tones[row*cols+x];if tier<0 {line += " ";continue};var v=0;for _ in 0..<3 {v=v*2+(bi<bits.count ? bits[bi] : 0);bi += 1};line.append(tiers[tier][v])}
            lines.append("\(row+1):\(line)|\(String(format:"%08x",hash(line)))")}
        let text="HIERO-CARRY/1 \(cols) \(rows)\n"+lines.joined(separator:"\n")
        let decoded=try decode(text),pixels=CutoutFinish.rgba(decoded.image,width:w,height:h)
        var mse=0.0;for i in 0..<w*h*3 {let j=(i/3)*4+i%3,d=Double(pixels[j])-Double(y[j]);mse += d*d};mse /= Double(w*h*3)
        return Encoded(text:text,width:w,height:h,psnr:mse==0 ? .infinity : 10*log10(255*255/mse))
    }
    public static func decode(_ text:String) throws -> Decoded {
        let lines=text.replacingOccurrences(of:"\r\n",with:"\n").split(separator:"\n",omittingEmptySubsequences:false)
        guard let first=lines.first else {throw ModelRefusal("No Carry header.")}
        let header=first.split(separator:" ")
        guard header.count==3,header[0]=="HIERO-CARRY/1",let cols=Int(header[1]),let rows=Int(header[2]),(1...1000).contains(cols),(1...10000).contains(rows) else {throw ModelRefusal("Carry width header is missing or damaged.")}
        var body=Array(lines.dropFirst());if body.last=="" {body.removeLast()}
        guard body.count==rows else {throw ModelRefusal("Carry line count changed: expected \(rows), found \(body.count).")}
        var map=[Character:Int]();for tier in tiers {for (i,c) in tier.enumerated() {map[c]=i}}
        var bits=[Int]()
        for (i,line) in body.enumerated() {
            let prefix="\(i+1):";guard line.hasPrefix(prefix),let split=line.lastIndex(of:"|") else {throw ModelRefusal("Carry line \(i+1) is damaged or out of order.")}
            let art=String(line[line.index(line.startIndex,offsetBy:prefix.count)..<split]),check=String(line[line.index(after:split)...])
            guard art.count==cols,check==String(format:"%08x",hash(art)) else {throw ModelRefusal("Carry line \(i+1) changed. Paste the original line again.")}
            for c in art {if c==" " {continue};guard let v=map[c] else {throw ModelRefusal("Unknown Carry letter on line \(i+1).")};bits += [(v>>2)&1,(v>>1)&1,v&1]}
        }
        return try decodePayload(bits)
    }
}
