import Foundation
import CoreGraphics
import CoreText

/// Geometry shared by raster, outlined SVG and PDF. Coordinates are image-space (top down).
public enum SignatureInk {
    public struct Field {
        public let width:Int, height:Int
        public let tone:[Double], angle:[Double]
        public func index(_ p:CGPoint, width:Double, height:Double) -> Int {
            min(self.height-1,max(0,Int(p.y/height*Double(self.height))))*self.width+min(self.width-1,max(0,Int(p.x/width*Double(self.width))))
        }
    }
    public struct Letter { public let point:CGPoint; public let angle:Double, tone:Double, size:Double; public let index:Int }
    public struct Stroke { public let points:[CGPoint]; public let width:Double, alpha:Double }
    public struct Geometry {
        public var letters:[Letter] = []
        public var strokes:[Stroke] = []
        public var pins:[CGPoint] = []
        public var sequence:[Int] = []
        public init() {}
    }
    static func blur(_ a:[Double],_ w:Int,_ h:Int,_ r:Int) -> [Double] {
        var t=a, out=a
        for y in 0..<h { var sum=0.0;for x in -r...r {sum += a[y*w+min(w-1,max(0,x))]}
            for x in 0..<w {t[y*w+x]=sum/Double(2*r+1);sum += a[y*w+min(w-1,x+r+1)]-a[y*w+max(0,x-r)]} }
        for x in 0..<w {var sum=0.0;for y in -r...r {sum += t[min(h-1,max(0,y))*w+x]}
            for y in 0..<h {out[y*w+x]=sum/Double(2*r+1);sum += t[min(h-1,y+r+1)*w+x]-t[max(0,y-r)*w+x]} }
        return out
    }
    public static func field(stats:CellStats,cols:Int,recipe:ArtRecipe,dark:Bool,curve:ToneMap) -> Field {
        let w=min(300,max(8,cols*3)),h=max(8,Int((Double(w)*Double(stats.rows)*2/Double(cols)).rounded())),n=w*h
        var k=[Double](repeating:0,count:n)
        for y in 0..<h {for x in 0..<w {
            let fx=(Double(x)+0.5)/Double(w)*Double(cols),fy=(Double(y)+0.5)/Double(h)*Double(stats.rows)
            let cx=min(cols-1,Int(fx)),cy=min(stats.rows-1,Int(fy)),i=cy*cols+cx
            if i<stats.inkPatches.count,stats.inkPatches[i].count==200 {
                let sx=min(9,Int((fx-Double(cx))*10)),sy=min(19,Int((fy-Double(cy))*20)),v=Double(stats.inkPatches[i][sy*10+sx]),raw=dark ? v : 1-v
                var value=curve == .linear ? raw : min(1,max(0,(raw-Double(stats.toneLo))/max(0.000001,Double(stats.toneHi-stats.toneLo))))
                if curve == .scurve {value=value*value*(3-2*value)};value=recipe.tone(value,dark:dark)
                k[y*w+x]=dark ? value : 1-value
            } else {k[y*w+x]=ArtInk.darkness(stats:stats,index:i,recipe:recipe,dark:dark,curve:curve)}
        }}
        let b=blur(blur(k,w,h,max(4,w/16)),w,h,max(4,w/16))
        for i in 0..<n {k[i]=min(1,max(0,k[i]+0.9*(k[i]-b[i])))}
        func at(_ x:Int,_ y:Int)->Double {k[min(h-1,max(0,y))*w+min(w-1,max(0,x))]}
        var e=k,f=k,g=k
        for y in 0..<h {for x in 0..<w {let dx=at(x+1,y-1)+2*at(x+1,y)+at(x+1,y+1)-at(x-1,y-1)-2*at(x-1,y)-at(x-1,y+1)
            let dy=(at(x-1,y+1)+2*at(x,y+1)+at(x+1,y+1)-at(x-1,y-1)-2*at(x,y-1)-at(x+1,y-1))
            let i=y*w+x;e[i]=dx*dx;f[i]=dx*dy;g[i]=dy*dy}}
        for _ in 0..<2 {e=blur(e,w,h,4);f=blur(f,w,h,4);g=blur(g,w,h,4)}
        return Field(width:w,height:h,tone:k,angle:(0..<n).map {0.5*atan2(2*f[$0],e[$0]-g[$0]-0.0006)+Double.pi/2})
    }
    public static func streamlines(field:Field,width:Double,height:Double,spacing d:Double) -> [[CGPoint]] {
        let step=min(1.5,d/4),gw=Int(ceil(width/d))+1,gh=Int(ceil(height/d))+1
        struct Mark {let p:CGPoint;let line:Int;let k:Int}
        var grid=[[Mark]](repeating:[],count:gw*gh),lid=0,result=[[CGPoint]]()
        let win=Int(ceil(d*3/step))
        func near(_ p:CGPoint,_ r:Double,_ k:Int)->Bool {
            let gx=Int(p.x/d),gy=Int(p.y/d)
            for y in max(0,gy-1)...min(gh-1,gy+1) {for x in max(0,gx-1)...min(gw-1,gx+1) {for m in grid[y*gw+x] {
                if m.line==lid && abs(m.k-k)<win {continue}
                if hypot(m.p.x-p.x,m.p.y-p.y)<r {return true}
            }}};return false
        }
        func trace(_ seed:CGPoint,_ dir:Int)->[CGPoint] {
            var p=seed,pts=[CGPoint](),a=field.angle[field.index(seed,width:width,height:height)]
            var px=cos(a)*Double(dir),py=sin(a)*Double(dir)
            for s in 1...3000 {a=field.angle[field.index(p,width:width,height:height)];var vx=cos(a),vy=sin(a)
                if vx*px+vy*py<0 {vx = -vx;vy = -vy};p.x += vx*step;p.y += vy*step;px=vx;py=vy
                if p.x<0 || p.y<0 || p.x>=width || p.y>=height || near(p,d*0.55,dir*s) {break}
                pts.append(p);grid[Int(p.y/d)*gw+Int(p.x/d)].append(Mark(p:p,line:lid,k:dir*s))
            };return pts
        }
        var seeds=[(CGPoint,UInt32)]()
        for y in stride(from:d/2,to:height,by:d*0.7) {for x in stride(from:d/2,to:width,by:d*0.7) {
            var hash=UInt32(truncatingIfNeeded:Int(x*31)+Int(y*131));hash=(hash ^ (hash>>13)) &* 1274126177
            seeds.append((CGPoint(x:x,y:y),hash))
        }}
        for (p,_) in seeds.sorted(by:{$0.1<$1.1}) {lid += 1;if near(p,d*0.95,Int.max/2) {continue}
            var line=Array(trace(p,-1).reversed())+[p]+trace(p,1)
            if Double(line.count)*step<d*2.5 {continue};if line.last!.x<line.first!.x {line.reverse()};result.append(line)
        }
        return result.sorted {min($0.first!.y,$0.last!.y)<min($1.first!.y,$1.last!.y)}
    }
    public static func spiral(width:Double,height:Double,spacing:Double) -> [[CGPoint]] {
        let cx=width/2,cy=height/2,b=spacing/(2*Double.pi),radius=hypot(cx,cy)
        var theta=2*Double.pi,paths=[[CGPoint]](),pts=[CGPoint]()
        while b*theta<radius {let r=b*theta,p=CGPoint(x:cx+r*cos(theta),y:cy+r*sin(theta));theta += min(0.2,1.2/r)
            if p.x>=0 && p.y>=0 && p.x<width && p.y<height {pts.append(p)} else if !pts.isEmpty {paths.append(pts);pts=[]}
        };if !pts.isEmpty {paths.append(pts)};return paths
    }
    public static func layout(stats:CellStats,cols:Int,recipe:ArtRecipe,dark:Bool,cell:Double,curve:ToneMap = .stretch) -> Geometry {
        let w=Double(cols)*cell,h=Double(stats.rows)*cell*2,d=cell*1.35,ff=field(stats:stats,cols:cols,recipe:recipe,dark:dark,curve:curve)
        if recipe.ink == "Thread" {return thread(field:ff,width:w,height:h)}
        let paths = ["Spiral","Spiral line"].contains(recipe.ink) ? spiral(width:w,height:h,spacing:d) : streamlines(field:ff,width:w,height:h,spacing:recipe.ink == "Micrography" ? d*0.65 : d)
        var out=Geometry()
        for path in paths {
            var acc=0.0,next=0.0
            for j in 1..<max(1,path.count) {let p=path[j-1],q=path[j],seg=hypot(q.x-p.x,q.y-p.y);guard seg>0 else {continue}
                if recipe.ink == "Spiral line" {let k=ff.tone[ff.index(q,width:w,height:h)];out.strokes.append(Stroke(points:[p,q],width:max(0.15,d*k*0.65),alpha:1));continue}
                while next<=acc+seg {let t=(next-acc)/seg,point=CGPoint(x:p.x+(q.x-p.x)*t,y:p.y+(q.y-p.y)*t),k=ff.tone[ff.index(point,width:w,height:h)],sz=d*(0.62+0.6*k)
                    out.letters.append(Letter(point:point,angle:atan2(q.y-p.y,q.x-p.x),tone:k,size:sz,index:out.letters.count));next += sz*0.6}
                acc += seg
            }
        };return out
    }
    public static func thread(field:Field,width:Double,height:Double,count:Int = 2600) -> Geometry {
        let n=200,p=200,diameter=min(width,height)*0.96,ox=(width-diameter)/2,oy=(height-diameter)/2
        let pins=(0..<p).map {i in CGPoint(x:Double(n)/2+Double(n/2-1)*cos(Double(i)/Double(p)*2*Double.pi),y:Double(n)/2+Double(n/2-1)*sin(Double(i)/Double(p)*2*Double.pi))}
        var r=(0..<n*n).map {i in pow(field.tone[field.index(CGPoint(x:(width-min(width,height))/2+Double(i%n)/Double(n)*min(width,height),y:(height-min(width,height))/2+Double(i/n)/Double(n)*min(width,height)),width:width,height:height)],1.3)}
        // Cache the exact candidate pixel lists once; greedy residual updates match the design page.
        var chords=[[Int]](repeating:[],count:p*p)
        for a in 0..<p {for b in (a+1)..<p where min(b-a,p-(b-a))>=14 {let u=pins[a],v=pins[b],m=Int(ceil(hypot(v.x-u.x,v.y-u.y)))
            let indices=(0..<m).map {j -> Int in let t=Double(j)/Double(m);return min(n-1,max(0,Int(u.y+(v.y-u.y)*t)))*n+min(n-1,max(0,Int(u.x+(v.x-u.x)*t)))}
            chords[a*p+b]=indices;chords[b*p+a]=indices}}
        var out=Geometry();out.pins=pins.map {CGPoint(x:ox+$0.x/Double(n)*diameter,y:oy+$0.y/Double(n)*diameter)};out.sequence=[0]
        var current=0
        for _ in 0..<count {var best = -1,score = -Double.infinity
            for q in 0..<p {let indices=chords[current*p+q];if indices.isEmpty {continue};let s=indices.reduce(0.0){$0+r[$1]}/Double(indices.count);if s>score {score=s;best=q}}
            guard best>=0 else {break}
            // The preview's half-point thread deposits less ink than a full simulation pixel.
            // Calibrate subtraction to that footprint so all 2600 strokes retain the portrait.
            for i in chords[current*p+best] {r[i] -= 0.05}
            out.strokes.append(Stroke(points:[out.pins[current],out.pins[best]],width:0.5,alpha:0.26));out.sequence.append(best);current=best
        };return out
    }
    public static func outlines(_ geometry:Geometry,text:String,offset:Int = 0) -> [(CGPath,Double)] {
        let chars=Array(text.isEmpty ? " " : text.replacingOccurrences(of:"\n",with:" "))
        let weights:[Double] = [-0.8,-0.6,-0.4,0,0.23,0.3,0.4,0.56,0.62]
        var cache=[String:CGPath](),out=[(CGPath,Double)]()
        for q in geometry.letters {let ch=String(chars[(q.index+max(0,offset))%chars.count]);if ch==" " {continue}
            let tier=min(8,max(0,Int((q.tone*8).rounded()))),size=(q.size*2).rounded()/2,key="\(ch)|\(tier)|\(size)"
            let path:CGPath
            if let p=cache[key] {path=p} else {
                let desc=CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute:".AppleSystemUIFont",kCTFontTraitsAttribute:[kCTFontWeightTrait:weights[tier]]] as CFDictionary)
                let font=CTFontCreateWithFontDescriptor(desc,size,nil),line=CTLineCreateWithAttributedString(NSAttributedString(string:ch,attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font]))
                let combined=CGMutablePath()
                for obj in CTLineGetGlyphRuns(line) as NSArray {let run=obj as! CTRun,n=CTRunGetGlyphCount(run);var glyphs=[CGGlyph](repeating:0,count:n),pos=[CGPoint](repeating:.zero,count:n);CTRunGetGlyphs(run,CFRange(location:0,length:0),&glyphs);CTRunGetPositions(run,CFRange(location:0,length:0),&pos)
                    let runFont=(CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
                    for i in 0..<n {if let p=CTFontCreatePathForGlyph(runFont,glyphs[i],nil) {combined.addPath(p,transform:CGAffineTransform(translationX:pos[i].x,y:pos[i].y))}}
                };path=combined;cache[key]=path
            }
            let box=path.boundingBox
            var transform=CGAffineTransform(translationX:q.point.x,y:q.point.y).rotated(by:q.angle).scaledBy(x:1,y:-1).translatedBy(x:-box.midX,y:-box.midY)
            if let p=path.copy(using:&transform) {out.append((p,0.03+0.97*pow(q.tone,1.6)))}
        };return out
    }
    public static func draw(_ geometry:Geometry,in g:CGContext,height:Double,text:String,offset:Int = 0,progress:Double = 1) {
        g.saveGState();g.translateBy(x:0,y:height);g.scaleBy(x:1,y:-1)
        for (path,alpha) in outlines(geometry,text:text,offset:offset) {g.setAlpha(alpha);g.addPath(path);g.fillPath()}
        for s in geometry.strokes.prefix(Int(Double(geometry.strokes.count)*min(1,max(0,progress)))) {guard let p=s.points.first else {continue};g.setAlpha(s.alpha);g.setLineWidth(s.width);g.beginPath();g.move(to:p);for q in s.points.dropFirst() {g.addLine(to:q)};g.strokePath()}
        g.restoreGState()
    }
    public static func svg(_ geometry:Geometry,width:Double,height:Double,text:String,offset:Int = 0,ink:String = "black",paper:String? = nil) -> String {
        func safe(_ colour:String)->String {if colour == "white" || colour == "black" {return colour};let hex=colour.trimmingCharacters(in:CharacterSet(charactersIn:"#"));return hex.count==6 && UInt32(hex,radix:16) != nil ? "#"+hex : "black"}
        let ink=safe(ink)
        var body=paper.map {"<rect width=\"100%\" height=\"100%\" fill=\"\(safe($0))\"/>\n"} ?? ""
        func data(_ path:CGPath)->String {var s="";path.applyWithBlock {e in let p=e.pointee.points;switch e.pointee.type {case .moveToPoint:s += "M\(p[0].x),\(p[0].y)";case .addLineToPoint:s += "L\(p[0].x),\(p[0].y)";case .addQuadCurveToPoint:s += "Q\(p[0].x),\(p[0].y) \(p[1].x),\(p[1].y)";case .addCurveToPoint:s += "C\(p[0].x),\(p[0].y) \(p[1].x),\(p[1].y) \(p[2].x),\(p[2].y)";case .closeSubpath:s += "Z";@unknown default:break}};return s}
        for (p,a) in outlines(geometry,text:text,offset:offset) {body += "<path fill=\"\(ink)\" opacity=\"\(a)\" d=\"\(data(p))\"/>\n"}
        for s in geometry.strokes {let p=CGMutablePath();if let q=s.points.first {p.move(to:q);for q in s.points.dropFirst() {p.addLine(to:q)}};body += "<path fill=\"none\" stroke=\"\(ink)\" stroke-width=\"\(s.width)\" opacity=\"\(s.alpha)\" d=\"\(data(p))\"/>\n"}
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(width)\" height=\"\(height)\" viewBox=\"0 0 \(width) \(height)\">\n\(body)</svg>"
    }
}
