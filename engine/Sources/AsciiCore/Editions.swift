import Foundation
import CoreGraphics
import CoreText

public enum Editions {
    public enum Kind:String,CaseIterable {case plotter = "Plotter SVG",thread = "String Art Sheet",braille = "Braille Embosser File",typewriter = "Typewriter Score",stitch = "Stitch Chart"}
    public struct File {public let name:String;public let data:Data}
    /// Open strokes, ordered by nearest endpoint with reversible pen direction.
    public static func penOrder(_ input:[[CGPoint]]) -> [[CGPoint]] {
        var paths=input.filter {!$0.isEmpty},out=[[CGPoint]](),current=CGPoint.zero
        while !paths.isEmpty {var best=0,reverse=false,d=Double.infinity
            for (i,p) in paths.enumerated() {for (q,r) in [(p.first!,false),(p.last!,true)] {let v=hypot(q.x-current.x,q.y-current.y);if v<d {d=v;best=i;reverse=r}}}
            var p=paths.remove(at:best);if reverse {p.reverse()};out.append(p);current=p.last!
        };return out
    }
    public static func pdf(pages:[[String]],title:String,pageSize:CGSize = CGSize(width:612,height:792),draw:((CGContext,Int)->Void)? = nil) throws -> Data {
        let data=NSMutableData();var box=CGRect(origin:.zero,size:pageSize)
        guard let consumer=CGDataConsumer(data:data),let g=CGContext(consumer:consumer,mediaBox:&box,[kCGPDFContextTitle:title] as CFDictionary) else {throw ModelRefusal("Edition PDF could not be made.")}
        let font=ArtInk.typeFont(size:9)
        for (page,lines) in pages.enumerated() {g.beginPDFPage(nil);g.setFillColor(gray:1,alpha:1);g.fill(box);g.setFillColor(gray:0,alpha:1);g.setStrokeColor(gray:0,alpha:1)
            for (i,line) in lines.enumerated() {let ct=CTLineCreateWithAttributedString(NSAttributedString(string:line,attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font]));g.textPosition=CGPoint(x:32,y:760-Double(i)*12);CTLineDraw(ct,g)}
            draw?(g,page);g.endPDFPage()}
        g.closePDF();return data as Data
    }
    public static func signaturePDF(geometry:SignatureInk.Geometry,width:Double,height:Double,text:String,offset:Int,page:CGSize = CGSize(width:612,height:792),ink:CGColor = CGColor(gray:0,alpha:1),paper:CGColor? = CGColor(gray:1,alpha:1)) throws -> Data {
        let buffer=NSMutableData();var box=CGRect(origin:.zero,size:page)
        guard let consumer=CGDataConsumer(data:buffer),let g=CGContext(consumer:consumer,mediaBox:&box,nil) else {throw ModelRefusal("Signature PDF could not be made.")}
        g.beginPDFPage(nil)
        if let paper {g.setFillColor(paper);g.fill(box)}
        let scale=min((page.width-64)/width,(page.height-64)/height)
        g.translateBy(x:(page.width-width*scale)/2,y:(page.height-height*scale)/2);g.scaleBy(x:scale,y:scale)
        g.setFillColor(ink);g.setStrokeColor(ink);SignatureInk.draw(geometry,in:g,height:height,text:text,offset:offset)
        g.endPDFPage();g.closePDF();return buffer as Data
    }
    public static func write(_ kind:Kind,stats:CellStats,cols:Int,recipe:ArtRecipe,text:String,dark:Bool) throws -> [File] {
        let tones=(0..<cols*stats.rows).map {ArtInk.darkness(stats:stats,index:$0,recipe:recipe,dark:dark)}
        func file(_ name:String,_ data:Data)->File {File(name:name,data:data)}
        func pages(_ lines:[String])->[[String]] {stride(from:0,to:lines.count,by:58).map {Array(lines[$0..<min(lines.count,$0+58)])}}
        switch kind {
        case .plotter:
            // Parallel single-stroke hatch cells, one pen, no filled outlines or raster images.
            var strokes=[[CGPoint]]()
            for y in 0..<stats.rows {for x in 0..<cols {let k=tones[y*cols+x],n=Int((k*4).rounded());for j in 0..<n {let yy=Double(y)*8+Double(j+1)*8/Double(n+1);strokes.append([CGPoint(x:Double(x)*4,y:yy),CGPoint(x:Double(x+1)*4,y:yy)])}}}
            let ordered=penOrder(strokes),body=ordered.map {p in "M\(p[0].x),\(p[0].y)L\(p[1].x),\(p[1].y)"}.joined(separator:" ")
            let svg="<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(cols*4)mm\" height=\"\(stats.rows*8)mm\" viewBox=\"0 0 \(cols*4) \(stats.rows*8)\"><path fill=\"none\" stroke=\"black\" stroke-width=\"0.3\" stroke-linecap=\"round\" d=\"\(body)\"/></svg>"
            return [file("plotter.svg",Data(svg.utf8))]
        case .thread:
            var r=recipe;r.ink="Thread";let geometry=SignatureInk.layout(stats:stats,cols:cols,recipe:r,dark:dark,cell:8)
            let rows=stride(from:0,to:geometry.sequence.count,by:16).map {i in "\(i): "+geometry.sequence[i..<min(i+16,geometry.sequence.count)].map(String.init).joined(separator:" ")}
            let document=try pdf(pages:[["String art — 200 pins / \(geometry.strokes.count) threads","Pins numbered clockwise from 0 at the right. Start at pin 0.","Wind each next pin in the printed sequence; do not cut the string."]]+pages(rows),title:"String art sheet") {g,page in
                if page==0 {let center=CGPoint(x:306,y:360),radius=235.0;g.setLineWidth(0.3);g.strokeEllipse(in:CGRect(x:71,y:125,width:470,height:470))
                    for i in 0..<200 {let a=Double(i)/200*2*Double.pi,p=CGPoint(x:center.x+radius*cos(a),y:center.y-radius*sin(a));g.fillEllipse(in:CGRect(x:p.x-1,y:p.y-1,width:2,height:2))
                        let ct=CTLineCreateWithAttributedString(NSAttributedString(string:String(i),attributes:[NSAttributedString.Key(kCTFontAttributeName as String):ArtInk.typeFont(size:4.5)]));g.textPosition=CGPoint(x:center.x+(radius+9+Double(i%2)*10)*cos(a)-4,y:center.y-(radius+9+Double(i%2)*10)*sin(a));CTLineDraw(ct,g)}
                }}
            return [file("string-art.pdf",document),file("pin-sequence.txt",Data(geometry.sequence.map(String.init).joined(separator:"\n").utf8))]
        case .braille:
            // Six-dot braille, US Braille ASCII; 40 cells × 25 lines per embosser page.
            let asciiMasks=[0,46,16,60,43,41,47,4,55,62,33,44,32,36,40,12,52,2,6,18,50,34,22,54,38,20,49,48,35,63,28,57,8,1,3,9,25,17,11,27,19,10,26,5,7,13,29,21,15,31,23,14,30,37,39,58,45,61,53,42,51,59,24,56]
            var ascii=[Character](repeating:" ",count:64)
            for (i,mask) in asciiMasks.enumerated() {ascii[mask]=Character(UnicodeScalar(32+i)!)}
            var lines=[String](),masks=[[Int]]()
            for y in stride(from:0,to:stats.rows,by:3) {var row="",mm=[Int]();for x in stride(from:0,to:cols,by:2) {var mask=0
                for dy in 0..<3 {for dx in 0..<2 where y+dy<stats.rows && x+dx<cols {if tones[(y+dy)*cols+x+dx]>ArtInk.bayer[((y+dy)&3)*4+((x+dx)&3)] {mask |= 1 << (dx*3+dy)}}}
                mm.append(mask);row.append(ascii[mask])};lines.append(row);masks.append(mm)}
            var brf="",printPages=[[String]](),slices=[(Int,Int)]()
            for y in stride(from:0,to:lines.count,by:25) {for x in stride(from:0,to:max(1,masks.first?.count ?? 1),by:40) {if !brf.isEmpty {brf += "\u{c}"};for row in lines[y..<min(y+25,lines.count)] {brf += String(row.dropFirst(x).prefix(40))+"\r\n"};printPages.append([]);slices.append((x,y))}}
            let doc=try pdf(pages:printPages,title:"Six-dot Braille embossing master",pageSize:CGSize(width:828,height:792)) {g,page in let (sx,sy)=slices[page];for y in sy..<min(sy+25,masks.count) {for x in sx..<min(sx+40,masks[y].count) {let mask=masks[y][x];for bit in 0..<6 where mask & (1<<bit) != 0 {let px=36.0+Double(x-sx)*17.57+Double(bit/3)*7.09,py=758.0-Double(y-sy)*28.35-Double(bit%3)*7.09;g.fillEllipse(in:CGRect(x:px,y:py,width:4.2,height:4.2))}}}}
            return [file("braille.brf",Data(brf.utf8)),file("braille.pdf",doc)]
        case .typewriter:
            let ramp=Array(" .:-=+oxO#@"),passes=[" ",".",":","-","=","+","o","x","O","#","@"]
            var plan=["Typewriter score", "Fixed pitch. Strike each row, return carriage; overstrike marked cells."]
            for y in 0..<stats.rows {let k=Array(tones[y*cols..<(y+1)*cols]);let row=String(k.map {ramp[min(10,Int($0*10))]});let over=String(k.map {$0>0.72 ? passes[10].first! : " "})
                for x in stride(from:0,to:cols,by:90) {plan += ["Line \(y+1), columns \(x+1)–\(min(cols,x+90))",String(row.dropFirst(x).prefix(90)),"Return + overstrike:",String(over.dropFirst(x).prefix(90))]}}
            return [file("typewriter-score.pdf",try pdf(pages:pages(plan),title:"Typewriter score"))]
        case .stitch:
            let symbols=Array(" .+X#"),tile=40
            var sheets=[[String]](),origins=[(Int,Int)]()
            for y in stride(from:0,to:stats.rows,by:tile) {for x in stride(from:0,to:cols,by:tile) {sheets.append(["Stitch / bead chart — one cell = one stitch or bead","Legend: blank white / . light grey / + grey / X dark grey / # black","Columns \(x+1)–\(min(cols,x+tile)), rows \(y+1)–\(min(stats.rows,y+tile))"]);origins.append((x,y))}}
            let doc=try pdf(pages:sheets,title:"Stitch and bead chart") {g,page in let (sx,sy)=origins[page];for y in sy..<min(sy+tile,stats.rows) {for x in sx..<min(sx+tile,cols) {let tier=min(4,Int((tones[y*cols+x]*4).rounded())),xx=32.0+Double(x-sx)*13,yy=680.0-Double(y-sy)*13;g.setStrokeColor(gray:0.65,alpha:1);g.setLineWidth(0.3);g.stroke(CGRect(x:xx,y:yy,width:13,height:13));let ct=CTLineCreateWithAttributedString(NSAttributedString(string:String(symbols[tier]),attributes:[NSAttributedString.Key(kCTFontAttributeName as String):ArtInk.typeFont(size:9)]));g.textPosition=CGPoint(x:xx+3,y:yy+3);CTLineDraw(ct,g)}}}
            return [file("stitch-chart.pdf",doc)]
        }
    }
}
