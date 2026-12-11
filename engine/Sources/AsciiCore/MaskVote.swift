import CoreGraphics
import Foundation

public enum MaskVote {
    public static func pixel(_ a:Float,_ b:Float,_ c:Float)->(alpha:Float,disagreement:Float) {
        let v=[a,b,c], foreground=v.filter { $0>=0.5 }.count>=2
        let agreeing=v.filter { ($0>=0.5) == foreground }
        return (agreeing.reduce(0,+)/Float(agreeing.count), v.allSatisfy { ($0>=0.5) == (a>=0.5) } ? 0 : 1)
    }
    public static func combine(_ images:[CGImage],width:Int,height:Int)->(mask:CGImage,doubt:CGImage)? {
        guard images.count == 3 else { return nil }
        let s=images.map { DepthEffects.samples($0,width:width,height:height) }
        var mask=[Float](),doubt=[Float]()
        for i in 0..<(width*height) { let v=pixel(s[0][i],s[1][i],s[2][i]); mask.append(v.alpha); doubt.append(max(v.disagreement,Float(CutoutFinish.doubt(Double(v.alpha))))) }
        guard let m=DepthEffects.gray(mask,width:width,height:height),let d=DepthEffects.gray(doubt,width:width,height:height) else { return nil }
        return (m,d)
    }
    public static func regions(_ image:CGImage,grid:Int = 64)->[CGPoint] {
        let a=DepthEffects.samples(image,width:grid,height:grid)
        var seen=Set<Int>(), points=[CGPoint]()
        for start in a.indices where a[start]>0.16 && !seen.contains(start) {
            var queue=[start],head=0,sx=0,sy=0
            seen.insert(start)
            while head<queue.count {
                let i=queue[head]; head+=1; sx+=i%grid; sy+=i/grid
                for (x,y) in [(i%grid-1,i/grid),(i%grid+1,i/grid),(i%grid,i/grid-1),(i%grid,i/grid+1)] where x>=0 && y>=0 && x<grid && y<grid {
                    let n=y*grid+x
                    if a[n]>0.16 && seen.insert(n).inserted { queue.append(n) }
                }
            }
            points.append(CGPoint(x:(Double(sx)/Double(queue.count)+0.5)/Double(grid),y:(Double(sy)/Double(queue.count)+0.5)/Double(grid)))
        }
        return points
    }
}
