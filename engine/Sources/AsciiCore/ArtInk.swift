import Foundation
import CoreGraphics
import CoreText

public enum InkMixMode: String, Codable, CaseIterable { case mask = "Mask", luma = "Luma", edges = "Edges", weave = "Weave", layer = "Layer" }
public struct ArtRecipe: Codable, Hashable {
    public var ink = "Type"
    public var second: String? = nil
    public var mix: InkMixMode = .weave
    public var amount = 0.5
    public var exposure = 0.0
    public var contrast = 1.0
    public var gamma = 1.0
    public var textSource = "Custom"
    public var language = "en"
    public var offset = 0
    public var paper = "Auto"
    public var clearPaper = false
    public var inkHex = ""
    public var cellHex = ""
    public init() {}
    public func tone(_ value: Double, dark: Bool = false) -> Double {
        var k = dark ? value : 1-value
        k = (k-0.5)*contrast+0.5+(dark ? 1 : -1)*exposure*0.5
        k = pow(min(1,max(0,k)),1/max(0.01,gamma))
        return dark ? k : 1-k
    }
}

public enum ArtInk {
    public static let families: [(String,[String])] = [
        ("Writing",["Words","Flow","Spiral","Breathe","Runes","Code","Binary","Calligram","Micrography","Moji-e","Zoomorphic","Morse","Ogham","Braille text","Kana"]),
        ("Type",["Type","Typewriter","Contour","Weight","Face-true","Wide"]),
        ("Screen",["Blocks","Braille","Half","Quad","Sextant","Octant","PETSCII","ANSI","Box"]),
        ("Dot",["Halftone","Stipple","Riso","Ben-Day","Pointillism"]),
        ("Line",["Engraving","Crosshatch","Woodcut","Waves","Spiral line","Single line","Scribble","Flow lines"]),
        ("Craft",["Thread","Cross-stitch","Mosaic","Needlepoint","Knit","Beads","Weave"]), ("Mix",["Breed"])]
    public static let shortcuts = ["Type","Words","Runes","Code","Binary","Braille","Blocks","Halftone","Stipple"]
    public static let all = families.flatMap { $0.1 }
    public static let deferred: Set<String> = []
    public static let measuredFace = GlyphDictionary.sfMono()
    static let monoDescriptors = (CTFontManagerCreateFontDescriptorsFromURL(URL(fileURLWithPath:"/System/Library/Fonts/SFNSMono.ttf") as CFURL) as? [CTFontDescriptor]) ?? []
    public static func typeFont(size:CGFloat,name:String = "SFMono-Regular") -> CTFont {
        let suffix=name.replacingOccurrences(of:"SFMono-",with:"")
        let target=["Ultralight":"Light","Thin":"Light","Heavy":"Bold","Medium":"Medium" ][suffix] ?? suffix
        if let descriptor=monoDescriptors.first(where:{(CTFontDescriptorCopyAttribute($0,kCTFontNameAttribute) as? String)?.hasSuffix("-"+target) == true}) {return CTFontCreateWithFontDescriptor(descriptor,size,nil)}
        return CTFontCreateCopyWithAttributes(measuredFace.font,size,nil,nil)
    }
    public static func weightFont(size:CGFloat,tier:Int) -> CTFont {
        let weights:[Double]=[-0.8,-0.6,-0.4,0,0.23,0.3,0.4,0.56,0.62]
        let descriptor=CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute:".AppleSystemUIFont",kCTFontTraitsAttribute:[kCTFontWeightTrait:weights[min(8,max(0,tier))]]] as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor,size,nil)
    }

    public static let bayer: [Double] = [0,8,2,10,12,4,14,6,3,11,1,9,15,7,13,5].map { (Double($0)+0.5)/16 }
    public static func share(mode: InkMixMode, amount: Double, x: Int, y: Int, darkness: Double, edge: Double, mask: Double) -> (Double,Double) {
        let t = min(1,max(0,amount))
        let b: Bool
        switch mode {
        case .layer: return (min(1,2-2*t),min(1,2*t))
        case .weave: b = bayer[(y&3)*4+(x&3)] < t
        case .luma: b = darkness > 1-t
        case .edges: b = edge > 1-t*0.9
        case .mask: b = mask > 1-t
        }
        return b ? (0,1) : (1,0)
    }
    public static func glyph(ink: String, darkness k: Double, index: Int, text: String, angle: Double = 0, edge: Double = 0) -> Character {
        let index = max(0,index)
        let words = Array(text.isEmpty ? " " : text)
        let ramp: String
        switch ink {
        case "Face-true":
            let target=Float(k)*(measuredFace.ink.max() ?? 1)
            let n=measuredFace.ink.indices.min {abs(measuredFace.ink[$0]-target)<abs(measuredFace.ink[$1]-target)} ?? 0
            return measuredFace.glyphs[n]
        case "Wide":
            guard k>=0.06 else {return " "};let ch=words[index % words.count]
            if let v=ch.unicodeScalars.first,ch.unicodeScalars.count==1,(0x21...0x7e).contains(v.value) {return Character(UnicodeScalar(v.value+0xfee0)!)};return ch
        case "Words","Weight","Calligram","Micrography": return k < 0.06 ? " " : words[index % words.count]
        case "Runes","Ogham","Kana":
            if k < 0.06 {return " "}
            let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
            let ch = Character(String(words[index % words.count]).lowercased())
            guard let n = alphabet.firstIndex(of:ch) else {return ch}
            let symbols = Array(ink == "Runes" ? "ᚨᛒᚲᛞᛖᚠᚷᚺᛁᛃᚲᛚᛗᚾᛟᛈᚲᚱᛊᛏᚢᚹᚹᛉᛁᛉ" : ink == "Ogham" ? "ᚐᚁᚉᚇᚓᚃᚌᚆᚔᚔᚊᚂᚋᚅᚑᚚᚊᚏᚄᚈᚒᚃᚃᚎᚘᚎ" : "アイウエオカキクケコサシスセソタチツテトナニヌネノハ")
            return symbols[n % symbols.count]
        case "Code": let code = Array("for(const px of photo){ink+=px.dark?1:0;} "); return k < 0.06 ? " " : code[index % code.count]
        case "Binary": return k < 0.08 ? " " : (Double((index*7)%17)/17 < k ? "1" : "0")
        case "Morse":
            if k < 0.06 {return " "}
            let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
            let codes = [".-","-...","-.-.","-..",".","..-.","--.","....","..",".---","-.-",".-..","--","-.","---",".--.","--.-",".-.","...","-","..-","...-",".--","-..-","-.--","--.."]
            let message = words.map { c in alphabet.firstIndex(of:Character(String(c).lowercased())).map {codes[$0]} ?? " " }.joined(separator:" ")
            let chars = Array(message);return chars[index % max(1,chars.count)]
        case "Braille text":
            if k < 0.06 {return " "}
            let alphabet=Array("abcdefghijklmnopqrstuvwxyz"), masks=[1,3,9,25,17,11,27,19,10,26,5,7,13,29,21,15,31,23,14,30,37,39,58,45,61,53]
            guard let n=alphabet.firstIndex(of:Character(String(words[index % words.count]).lowercased())) else {return " "}
            return Character(UnicodeScalar(0x2800+masks[n])!)
        case "Zoomorphic": ramp = " ﹏くへと犬鳥魚龍"
        case "Moji-e": ramp = " 一二三川山木林森黒"
        case "Contour":
            if edge < 0.035 && k < 0.08 { return " " }
            let a = (angle + Double.pi*2.5).truncatingRemainder(dividingBy:Double.pi)
            return Array("-\\|/")[Int((a/(Double.pi/4)).rounded()) % 4]
        case "Blocks","Quad","ANSI": ramp = " ░▒▓█"
        case "Half": ramp = " ▄▀█"
        case "Sextant": ramp = " 🬀🬄🬔🬞🬭█"
        case "Octant": ramp = " ▖▚▞▙▓█"
        case "Braille": ramp = " ⠁⠃⠇⠏⠟⠿⡿⣿"
        case "PETSCII": ramp = " .╱╲┼▚▒█"
        case "Box": ramp = " ─│┌┼╬█"
        case "Typewriter": ramp = " .:-+oxOXM@"
        case "Breed": ramp = " .⠁:░+▒#▓█"
        default: ramp = " .`^,:;Il!><~+_-?][}{1)(|\\/tfjrxnuvczXYUJCLQ0OZmwqpdbkhao*#MW&8%B@$"
        }
        let chars = Array(ramp)
        return chars[min(chars.count-1,max(0,Int((k*Double(chars.count-1)).rounded())))]
    }
    public static func lines(stats:CellStats,cols:Int,recipe:ArtRecipe,text:String,dark:Bool,curve:ToneMap = .stretch,mask:[Float]? = nil) -> [String] {
        RowWork.map(stats.rows) { y in String((0..<cols).map { x in
            let i=y*cols+x, k=darkness(stats:stats,index:y*cols+x,recipe:recipe,dark:dark,curve:curve)
            let weights=share(mode:recipe.mix,amount:recipe.amount,x:x,y:y,darkness:k,edge:Double(stats.edges[i]),mask:mask.flatMap {i < $0.count ? Double($0[i]) : nil} ?? 0)
            let name=recipe.second != nil && weights.1 > weights.0 ? recipe.second! : recipe.ink
            return glyph(ink:name,darkness:k,index:i+max(0,recipe.offset),text:text,angle:atan2(Double(stats.gradY[i]),Double(stats.gradX[i])),edge:Double(stats.edges[i]))
        }) }
    }
    public static func darkness(stats:CellStats,index:Int,recipe:ArtRecipe,dark:Bool,curve:ToneMap = .stretch) -> Double {
        let raw = Double(stats.rawMeans[index])
        var value = curve == .linear ? raw : min(1,max(0,(raw-Double(stats.toneLo))/max(0.000001,Double(stats.toneHi-stats.toneLo))))
        if curve == .scurve {value = value*value*(3-2*value)}
        value = recipe.tone(value,dark:dark)
        return dark ? value : 1-value
    }
    // Sparse marks need a common deposition curve as well as input levels. Applying
    // tone to opacity removes the fixed light-grey floor of constant-width marks;
    // geometry below supplies enough ink at the dark end. Keep established inks intact.
    static let toneInks: Set<String> = ["Words","Calligram","Kana","Wide","Runes","Code","Binary","Morse","Ogham","Braille text","Type","Typewriter","Contour","Weight","Face-true","Braille","Halftone","Stipple","Riso","Ben-Day","Pointillism","Crosshatch","Waves","Single line","Cross-stitch","Needlepoint","Knit","Beads","Weave","Flow lines"]
    static func deposition(_ darkness: Double) -> Double {
        min(1, max(0, darkness))
    }
    public static func colour(_ hex: String, fallback: CGFloat) -> CGColor {
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard clean.count == 6, let v = UInt32(clean,radix:16) else { return CGColor(gray:fallback,alpha:1) }
        return CGColor(red:CGFloat((v>>16)&255)/255,green:CGFloat((v>>8)&255)/255,blue:CGFloat(v&255)/255,alpha:1)
    }
    public static func maskField(_ image: CGImage, cols: Int, rows: Int) -> [Float] {
        var bytes = [UInt8](repeating:0,count:cols*rows)
        bytes.withUnsafeMutableBytes { p in
            if let g = CGContext(data:p.baseAddress,width:cols,height:rows,bitsPerComponent:8,bytesPerRow:cols,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0) { g.draw(image,in:CGRect(x:0,y:0,width:cols,height:rows)) }
        }
        return bytes.map {Float($0)/255}
    }
    /// A single CPU drawing path for the stage, progressive previews and PNG export.
    public static func render(stats: CellStats, cols: Int, recipe: ArtRecipe, text: String, dark: Bool, cell: CGFloat = 8, lines: [String]? = nil, mask: [Float]? = nil, overrides: [Int:Character] = [:], colours: [[ColourCell]] = [], curve: ToneMap = .stretch, includeSignatures:Bool = true) -> CGImage? {
        let w=Int(CGFloat(cols)*cell),h=Int(CGFloat(stats.rows)*cell*2)
        guard w>0,h>0,let g=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {return nil}
        let fields=prepareCells(stats:stats,recipe:recipe,text:text,dark:dark,curve:curve)
        // Opaque rectangular cell fills are deterministic across contexts. Core Graphics
        // alpha-fill/curve/glyph rasterization showed intermittent pixel differences when
        // concurrent, even with full, unclipped contexts; keep those calls serial.
        let rectangular:Set<String>=["Blocks","Half","Quad","Sextant","Octant","Woodcut"]
        let canBand = (recipe.second == nil || recipe.mix != .layer) && rectangular.contains(recipe.ink) && (recipe.second == nil || rectangular.contains(recipe.second!)) && overrides.isEmpty && w*h*4*4 <= 64*1024*1024 && stats.rows >= 32 && cell.rounded() == cell && cell >= 2
        if canBand,let data=g.data {
            // Each worker draws into a private full-coordinate context. A clip at
            // the output band boundary changes CG curve/glyph rasterization by one
            // level, so render a halo and copy only the interior (no compositing).
            let bands=min(4,ProcessInfo.processInfo.activeProcessorCount)
            let stride=g.bytesPerRow,space=g.colorSpace!,info=g.bitmapInfo.rawValue
            let succeeded=UnsafeMutablePointer<Bool>.allocate(capacity:bands)
            succeeded.initialize(repeating:false,count:bands)
            defer {succeeded.deinitialize(count:bands);succeeded.deallocate()}
            let renderBand: (Int)->Void = { band in
                let lo=band*h/bands,hi=(band+1)*h/bands
                guard let context=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:stride,space:space,bitmapInfo:info) else {return}
                // Include adjacent cells whose rectangles cross the band edge.
                let start=max(0,stats.rows-Int(ceil(CGFloat(hi)/(cell*2)))-2)
                let end=min(stats.rows,stats.rows-Int(floor(CGFloat(lo)/(cell*2)))+2)
                drawRows(stats:stats,cols:cols,recipe:recipe,text:text,dark:dark,in:context,cell:cell,lines:lines,mask:mask,overrides:overrides,colours:colours,curve:curve,includeSignatures:includeSignatures,rowRange:start..<end,fields:fields)
                // CGContext owns this pointer. Keep the owner alive through the
                // copy; Swift may otherwise release it immediately after drawing.
                context.flush()
                withExtendedLifetime(context) {
                    let offset=(h-hi)*stride
                    if let source=context.data {
                        memcpy(data.advanced(by:offset),source.advanced(by:offset),(hi-lo)*stride)
                        succeeded[band]=true
                    }
                }
            }
            DispatchQueue.concurrentPerform(iterations:bands,execute:renderBand)
            if (0..<bands).contains(where:{!succeeded[$0]}) {
                g.clear(CGRect(x:0,y:0,width:w,height:h))
                drawRows(stats:stats,cols:cols,recipe:recipe,text:text,dark:dark,in:g,cell:cell,lines:lines,mask:mask,overrides:overrides,colours:colours,curve:curve,includeSignatures:includeSignatures,fields:fields)
            }
        } else {
            drawRows(stats:stats,cols:cols,recipe:recipe,text:text,dark:dark,in:g,cell:cell,lines:lines,mask:mask,overrides:overrides,colours:colours,curve:curve,includeSignatures:includeSignatures,fields:fields)
        }
        return g.makeImage()
    }
    /// Draws the same paths directly into a PDF or bitmap context.
    public static func draw(stats:CellStats,cols:Int,recipe:ArtRecipe,text:String,dark:Bool,in g:CGContext,cell:CGFloat = 8,lines:[String]? = nil,mask:[Float]? = nil,overrides:[Int:Character] = [:],colours:[[ColourCell]] = [],curve:ToneMap = .stretch,includeSignatures:Bool = true) {
        drawRows(stats:stats,cols:cols,recipe:recipe,text:text,dark:dark,in:g,cell:cell,lines:lines,mask:mask,overrides:overrides,colours:colours,curve:curve,includeSignatures:includeSignatures)
    }
    private struct DrawCell {
        let darkness:Double
        let edge:Double
        let angle:Double
        let first:Character?
        let second:Character?
    }
    private static let drawnMarks:Set<String>=["Blocks","Braille","Half","Quad","Sextant","Octant","Halftone","Ben-Day","Beads","Stipple","Pointillism","Riso","Crosshatch","Cross-stitch","Needlepoint","Single line","Flow lines","Engraving","Woodcut","Waves","Scribble","Knit","Weave","Mosaic","Flow","Spiral","Thread","Breathe","Micrography","Spiral line"]
    private static func prepareCells(stats:CellStats,recipe:ArtRecipe,text:String,dark:Bool,curve:ToneMap) -> [DrawCell] {
        RowWork.map(stats.means.count) {i in
            let k=darkness(stats:stats,index:i,recipe:recipe,dark:dark,curve:curve)
            let edge=Double(stats.edges[i]),angle=atan2(Double(stats.gradY[i]),Double(stats.gradX[i]))
            func character(_ name:String?) -> Character? {
                guard let name,!drawnMarks.contains(name) else {return nil}
                return glyph(ink:name,darkness:k,index:i+max(0,recipe.offset),text:name == "Weight" ? "a" : text,angle:angle,edge:edge)
            }
            return DrawCell(darkness:k,edge:edge,angle:angle,first:character(recipe.ink),second:character(recipe.second))
        }
    }
    private static func drawRows(stats:CellStats,cols:Int,recipe:ArtRecipe,text:String,dark:Bool,in g:CGContext,cell:CGFloat = 8,lines:[String]? = nil,mask:[Float]? = nil,overrides:[Int:Character] = [:],colours:[[ColourCell]] = [],curve:ToneMap = .stretch,includeSignatures:Bool = true, rowRange:Range<Int>? = nil,fields:[DrawCell]? = nil) {
        let rows=stats.rows,w=Int(CGFloat(cols)*cell),h=Int(CGFloat(rows)*cell*2)
        let bg: CGFloat = recipe.paper == "Grey" ? 0.5 : recipe.paper == "Black" || (recipe.paper == "Auto" && dark) ? 0.05 : 1
        if !recipe.clearPaper { g.setFillColor(colour(recipe.cellHex,fallback:bg)); g.fill(CGRect(x:0,y:0,width:w,height:h)) }
        let defaultInk = colour(recipe.inkHex,fallback:bg < 0.3 ? 1 : 0)
        let words = Array(lines?.map(Array.init) ?? [])
        let signatureNames:Set<String> = ["Flow","Spiral","Thread","Breathe","Micrography","Spiral line"]
        for (layer,name) in [recipe.ink,recipe.second].enumerated() {
            guard includeSignatures,let name,signatureNames.contains(name) else {continue}
            var r=recipe;r.ink=name;r.second=nil
            let geometry=SignatureInk.layout(stats:stats,cols:cols,recipe:r,dark:dark,cell:Double(cell),curve:curve)
            g.saveGState()
            if recipe.second != nil || lines != nil {
                let clip=CGMutablePath()
                for y in 0..<rows {for x in 0..<cols {let i=y*cols+x,k=darkness(stats:stats,index:i,recipe:recipe,dark:dark,curve:curve)
                    if y<words.count,x<words[y].count,words[y][x]==" " {continue}
                    let shares=share(mode:recipe.mix,amount:recipe.amount,x:x,y:y,darkness:k,edge:Double(stats.edges[i]),mask:mask.flatMap {i<$0.count ? Double($0[i]) : nil} ?? 0)
                    if recipe.second == nil || (layer == 0 ? shares.0 : shares.1)>0 {clip.addRect(CGRect(x:CGFloat(x)*cell,y:CGFloat(rows-1-y)*cell*2,width:cell,height:cell*2))}
                }};g.addPath(clip);g.clip()
            }
            g.setFillColor(defaultInk);g.setStrokeColor(defaultInk)
            if recipe.second != nil && recipe.mix == .layer {let shares=share(mode:.layer,amount:recipe.amount,x:0,y:0,darkness:0,edge:0,mask:0);g.setAlpha(layer == 0 ? shares.0 : shares.1)}
            g.beginTransparencyLayer(auxiliaryInfo:nil)
            SignatureInk.draw(geometry,in:g,height:Double(h),text:text,offset:recipe.offset)
            g.endTransparencyLayer()
            g.restoreGState()
        }
        let prepared=fields ?? prepareCells(stats:stats,recipe:recipe,text:text,dark:dark,curve:curve)
        var textCache: [String:CTLine] = [:]
        let font = typeFont(size:cell*1.6)
        func line(_ points: [CGPoint], _ width: CGFloat) { guard let p = points.first else { return }; g.setLineWidth(width); g.beginPath(); g.move(to:p); for p in points.dropFirst() {g.addLine(to:p)}; g.strokePath() }
        func noise(_ x: Int,_ y: Int,_ seed: Int) -> Double { var v = UInt32(truncatingIfNeeded:x &* 374761393 &+ y &* 668265263 &+ seed &* 982451653); v = (v ^ (v>>13)) &* 1274126177; return Double(v ^ (v>>16))/4294967296 }
        for y in rowRange ?? 0..<rows {
            for x in 0..<cols {
            let i = y*cols+x
            guard i < stats.means.count else { continue }
            if overrides[i] == nil, y < words.count, x < words[y].count, words[y][x] == " " { continue }
            let field=prepared[i],k=field.darkness,edge=field.edge,angle=field.angle
            let shares = share(mode:recipe.mix,amount:recipe.amount,x:x,y:y,darkness:k,edge:edge,mask:mask.flatMap { i < $0.count ? Double($0[i]) : nil } ?? 0)
            let X = CGFloat(x)*cell, Y = CGFloat(rows-1-y)*cell*2, cx = X+cell/2, cy = Y+cell
            let ink:CGColor
            if recipe.inkHex.isEmpty, y < colours.count, x < colours[y].count {
                let c = colours[y][x].fg
                ink = CGColor(red:CGFloat(c.r)/255,green:CGFloat(c.g)/255,blue:CGFloat(c.b)/255,alpha:1)
            } else { ink = defaultInk }
            if let override = overrides[i] {
                let ct = CTLineCreateWithAttributedString(NSAttributedString(string:String(override),attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font,NSAttributedString.Key(kCTForegroundColorAttributeName as String):ink]))
                g.textPosition = CGPoint(x:X,y:Y+cell*0.35); CTLineDraw(ct,g); continue
            }
            for (name,alpha) in [(recipe.ink,recipe.second == nil ? 1 : shares.0),(recipe.second ?? recipe.ink,recipe.second == nil ? 0 : shares.1)] where alpha > 0 {
                if signatureNames.contains(name) {continue}
                g.saveGState()
                let toned = Self.toneInks.contains(name)
                let coverage = toned ? deposition(k) : 1
                g.setAlpha(alpha*coverage); g.setFillColor(ink); g.setStrokeColor(ink)
                func dot(_ px:CGFloat,_ py:CGFloat,_ r:CGFloat) { if r > 0.1 {g.fillEllipse(in:CGRect(x:px-r,y:py-r,width:r*2,height:r*2))} }
                switch name {
                case "Blocks","Braille","Half","Quad","Sextant","Octant":
                    let nx = name == "Half" ? 1 : 2
                    let ny = name == "Half" || name == "Quad" || name == "Blocks" ? 2 : name == "Sextant" ? 3 : 4
                    let patch = i < stats.inkPatches.count ? stats.inkPatches[i] : []
                    for sy in 0..<ny { for sx in 0..<nx {
                        var sum:Float = 0; var n = 0
                        for py in (sy*20/ny)..<((sy+1)*20/ny) { for px in (sx*10/nx)..<((sx+1)*10/nx) {let j=py*10+px; if j < patch.count {sum += patch[j]; n += 1}} }
                        let v = n > 0 ? Double(sum)/Double(n) : k
                        var filled = v > bayer[((y*ny+sy)&3)*4+((x*nx+sx)&3)]
                        if recipe.second == nil, y < words.count,x < words[y].count {
                            let kind:SubCellKind = name == "Half" ? .half : name == "Braille" ? .braille : name == "Sextant" ? .sextant : name == "Octant" ? .octant : .quad
                            if let bits=SubCell.mask(of:words[y][x],kind:kind) {filled=SubCell.inked(kind:kind,mask:bits,sx:sx,sy:sy)}
                        }
                        if filled {
                            if name == "Braille" {dot(X+cell*(0.28+CGFloat(sx)*0.44),Y+cell*2*(0.86-CGFloat(sy)*0.24),cell*0.25)}
                            else {g.fill(CGRect(x:X+CGFloat(sx)*cell/CGFloat(nx),y:Y+CGFloat(ny-1-sy)*cell*2/CGFloat(ny),width:cell/CGFloat(nx)+0.2,height:cell*2/CGFloat(ny)+0.2))}
                        }
                    }}
                case "Braille text":
                    let symbol=(name == recipe.ink ? field.first : field.second) ?? " "
                    if let scalar=symbol.unicodeScalars.first, (0x2800...0x28ff).contains(scalar.value) {
                        let bits=Int(scalar.value-0x2800)
                        for j in 0..<6 where bits & (1<<j) != 0 {
                            dot(X+cell*(j<3 ? 0.25 : 0.75),Y+cell*(1.65-Double(j%3)*0.65),cell*(0.17+0.19*k))
                        }
                    }
                case "Morse":
                    let symbol=(name == recipe.ink ? field.first : field.second) ?? " "
                    // Repeat the real Morse symbol on three tracks; tone controls its
                    // dot/dash footprint, never replaces the message with a ramp.
                    for dy in [-0.65,0,0.65] {
                        if symbol == "." {dot(cx,cy+cell*dy,cell*(0.15+0.3*k))}
                        else if symbol == "-" {line([CGPoint(x:X,y:cy+cell*dy),CGPoint(x:X+cell,y:cy+cell*dy)],cell*(0.12+0.45*k))}
                    }
                case "Halftone":
                    for dy in [-0.5,0.5] {dot(cx,cy+cell*dy,sqrt(k)*cell*0.71)}
                case "Ben-Day":
                    // A two-dimensional, staggered comic screen avoids Bayer columns
                    // locking to the portrait grid at contact-sheet scale.
                    g.setAlpha(alpha)
                    for sy in 0..<2 {if k > noise(x,y*2+sy,97) {dot(X+cell*(sy == 0 ? 0.3 : 0.7),Y+cell*(0.5+Double(sy)),cell*0.55)}}
                case "Beads": if k > 0.08 {g.saveGState();g.translateBy(x:cx,y:cy);g.scaleBy(x:1,y:1.9);g.translateBy(x:-cx,y:-cy);dot(cx,cy,sqrt(k)*cell*0.55);g.setFillColor(colour(recipe.cellHex,fallback:bg));dot(cx-cell*0.1,cy+cell*0.1,cell*0.08);g.restoreGState()}
                case "Stipple","Pointillism": for j in 0..<Int((k*18).rounded()) { dot(X+noise(x,y,j)*cell,Y+noise(y,x,j+31)*cell*2,cell*(name == "Stipple" ? 0.2 : 0.24)) }
                case "Riso": g.setAlpha(alpha*coverage*0.85); dot(X+cell*0.4,Y+cell*0.55,sqrt(k)*cell*0.75); dot(X+cell*0.62,Y+cell*1.4,sqrt(k)*cell*0.75)
                case "Crosshatch","Cross-stitch","Needlepoint":
                    if k > 0.03 {
                        let s = cell*0.5
                        let width = cell*(0.08+0.32*k)
                        line([CGPoint(x:cx-s,y:Y),CGPoint(x:cx+s,y:Y+cell*2)],width)
                        if name == "Needlepoint" {
                            line([CGPoint(x:X,y:Y+cell),CGPoint(x:X+cell,y:Y+cell*3)],width)
                        }
                        if name != "Needlepoint" && (k > 0.32 || name != "Crosshatch") {line([CGPoint(x:cx-s,y:Y+cell*2),CGPoint(x:cx+s,y:Y)],width)}
                        if k > 0.6 && name != "Needlepoint" {line([CGPoint(x:X,y:cy),CGPoint(x:X+cell,y:cy)],width)}
                        if k > 0.8 && name == "Crosshatch" {line([CGPoint(x:cx,y:Y),CGPoint(x:cx,y:Y+cell*2)],width)}
                    }
                case "Single line": if k > 0.08 {line([CGPoint(x:X,y:cy+k*cell),CGPoint(x:X+cell,y:cy-k*cell)],max(0.4,cell*k*1.1))}
                case "Flow lines": if k > 0.08 {let a=angle+Double.pi/2;let l=cell*(0.3+k);line([CGPoint(x:cx-cos(a)*l,y:cy-sin(a)*l),CGPoint(x:cx+cos(a)*l,y:cy+sin(a)*l)],max(0.4,cell*k*1.1))}
                case "Engraving":
                    if k > 0.05 {let a = edge > 0.12 ? angle + .pi/2 : 0, l = cell*1.24; line([CGPoint(x:cx-cos(a)*l,y:cy-sin(a)*l),CGPoint(x:cx+cos(a)*l,y:cy+sin(a)*l)],max(0.35,k*cell*0.55))}
                case "Woodcut": if k > 0.28 { let ht = cell*2*min(1,0.2+0.85*(k-0.28)/0.72);g.fill(CGRect(x:X,y:cy-ht/2,width:cell+0.4,height:ht)) }
                case "Spiral line":
                    if k > 0.03 { let points = (0...20).map {j -> CGPoint in let a = Double(j)/20*Double.pi*4, r = cell*CGFloat(j)/40*k; return CGPoint(x:cx+cos(a)*r,y:cy+sin(a)*r*2)};line(points,max(0.3,cell*k*0.1)) }
                case "Waves","Scribble","Knit","Weave":
                    if k > 0.03 { var points:[CGPoint] = []; for j in 0...8 {let px = X+cell*CGFloat(j)/8; let phase = name == "Scribble" ? noise(x,y,j)*6.28 : name == "Knit" ? Double(j)/8 * .pi*2+Double(y%2) * .pi : px * .pi*2/(cell*2.2); points.append(CGPoint(x:px,y:cy+sin(phase)*cell*0.96*k))}; line(points,max(0.4,cell*(toned ? 0.04+k*0.85 : 0.08+k*0.1))); if name == "Weave" {line([CGPoint(x:cx,y:Y),CGPoint(x:cx,y:Y+cell*2)],cell*k*0.7)} }
                case "Mosaic": if k > 0.04 {g.setAlpha(alpha*k);g.fill(CGRect(x:X+cell*0.12,y:Y+cell*0.12,width:cell*0.76,height:cell*1.76))}
                default:
                    let ch = (name == recipe.ink ? field.first : field.second) ?? " "
                    let str = y < words.count && x < words[y].count && name == "Type" ? String(words[y][x]) : String(ch)
                    let weightName = name == "Weight" ? ["SFMono-Ultralight","SFMono-Thin","SFMono-Light","SFMono-Regular","SFMono-Medium","SFMono-Semibold","SFMono-Bold","SFMono-Heavy","SFMono-Heavy"][min(8,Int(k*8))] : name == "Contour" ? "SFMono-Semibold" : name == "Typewriter" ? "SFMono-Light" : ["Words","Weight","Runes","Code","Kana","Moji-e"].contains(name) ? (k > 0.66 ? "SFMono-Heavy" : k > 0.33 ? "SFMono-Medium" : "SFMono-Light") : "SFMono-Regular"
                    let key = str + weightName + (name == "Weight" ? String(Int((k*8).rounded())) : "") + (toned ? String(Int((k*16).rounded())) : "") + String(describing:ink)
                    let ct:CTLine
                    if let cached = textCache[key] { ct = cached }
                    else { let face = name == "Weight" ? weightFont(size:cell*1.6,tier:Int((k*8).rounded())) : typeFont(size:cell*1.6,name:weightName); var attributes:[NSAttributedString.Key:Any] = [NSAttributedString.Key(kCTFontAttributeName as String):face,NSAttributedString.Key(kCTForegroundColorAttributeName as String):ink]
                        if toned && name != "Weight" {
                            attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -18*Double(Int((k*16).rounded()))/16
                            attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = ink
                        }
                        ct = CTLineCreateWithAttributedString(NSAttributedString(string:str,attributes:attributes)); textCache[key] = ct }
                    if ["Words","Runes","Code","Kana","Moji-e","Zoomorphic","Wide","Binary","Morse","Ogham","Braille text"].contains(name) {g.setAlpha(alpha*(0.1+0.9*k))}
                    if toned {
                        g.setAlpha(alpha*coverage)
                    }
                    if name == "Weight" {g.translateBy(x:cx,y:cy);g.scaleBy(x:1.15,y:1.65);g.translateBy(x:-cx,y:-cy)}
                    if name == "Wide" {g.translateBy(x:cx,y:cy);g.scaleBy(x:1.65,y:0.72);g.translateBy(x:-cx,y:-cy)}

                    if name == "Zoomorphic" {g.translateBy(x:cx,y:cy);g.rotate(by:-angle);g.translateBy(x:-cx,y:-cy)}
                    if name == "Calligram", k < 0.25 {g.restoreGState();continue}
                    g.textPosition = CGPoint(x:cx-CGFloat(CTLineGetTypographicBounds(ct,nil,nil,nil))/2,y:Y+cell*0.35); CTLineDraw(ct,g)
                    if name == "Typewriter", k > 0.45 {
                        g.textPosition = CGPoint(x:cx-CGFloat(CTLineGetTypographicBounds(ct,nil,nil,nil))/2+cell*0.09,y:Y+cell*0.38)
                        CTLineDraw(ct,g)
                    }
                }
                g.restoreGState()
            }
        }}

    }
}
