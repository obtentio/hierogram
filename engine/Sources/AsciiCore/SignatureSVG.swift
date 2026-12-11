import Foundation
import CoreGraphics

extension SignatureInk {
    public static let names:Set<String> = ["Flow","Spiral","Breathe","Micrography","Thread","Spiral line"]
    /// Signature layers remain outlined vectors in mixes. Other procedural inks and
    /// cell edits retain the existing raster representation over those paths.
    public static func sceneSVG(stats:CellStats,cols:Int,recipe:ArtRecipe,text:String,dark:Bool,lines:[String]? = nil,mask:[Float]? = nil,overrides:[Int:Character] = [:],colours:[[ColourCell]] = [],curve:ToneMap = .stretch) -> String {
        let w=cols*8,h=stats.rows*16
        let bg:CGFloat=recipe.paper == "Grey" ? 0.5 : recipe.paper == "Black" || recipe.paper == "Auto" && dark ? 0.05 : 1
        func css(_ color:CGColor)->String {
            let c=color.converted(to:CGColorSpaceCreateDeviceRGB(),intent:.defaultIntent,options:nil)?.components ?? [0,0,0,1]
            return String(format:"#%02x%02x%02x",Int((c[0]*255).rounded()),Int((c[1]*255).rounded()),Int((c[2]*255).rounded()))
        }
        let ink=css(ArtInk.colour(recipe.inkHex,fallback:bg<0.3 ? 1 : 0)),paper=recipe.clearPaper ? nil : css(ArtInk.colour(recipe.cellHex,fallback:bg))
        var body=paper.map {"<rect width=\"100%\" height=\"100%\" fill=\"\($0)\"/>"} ?? ""
        let words=lines?.map(Array.init) ?? []
        for (layer,name) in [recipe.ink,recipe.second].enumerated() {
            guard let name,names.contains(name) else {continue}
            var r=recipe;r.ink=name;r.second=nil
            let geometry=layout(stats:stats,cols:cols,recipe:r,dark:dark,cell:8,curve:curve)
            var rectangles=""
            for y in 0..<stats.rows {for x in 0..<cols {
                let i=y*cols+x,k=ArtInk.darkness(stats:stats,index:i,recipe:recipe,dark:dark,curve:curve)
                if y<words.count,x<words[y].count,words[y][x]==" " {continue}
                let shares=ArtInk.share(mode:recipe.mix,amount:recipe.amount,x:x,y:y,darkness:k,edge:Double(stats.edges[i]),mask:mask.flatMap {i<$0.count ? Double($0[i]) : nil} ?? 0)
                if recipe.second == nil || (layer==0 ? shares.0 : shares.1)>0 {rectangles += "<rect x=\"\(x*8)\" y=\"\(y*16)\" width=\"8\" height=\"16\"/>"}
            }}
            let shares=ArtInk.share(mode:.layer,amount:recipe.amount,x:0,y:0,darkness:0,edge:0,mask:0)
            let opacity=recipe.second != nil && recipe.mix == .layer ? (layer==0 ? shares.0 : shares.1) : 1
            body += "<defs><clipPath id=\"layer\(layer)\">\(rectangles)</clipPath></defs><g clip-path=\"url(#layer\(layer))\" opacity=\"\(opacity)\">"+svg(geometry,width:Double(w),height:Double(h),text:text,offset:recipe.offset,ink:ink)+"</g>"
        }
        if !overrides.isEmpty || !names.contains(recipe.ink) || recipe.second.map({!names.contains($0)}) == true {
            var r=recipe;r.clearPaper=true
            if let image=ArtInk.render(stats:stats,cols:cols,recipe:r,text:text,dark:dark,lines:lines,mask:mask,overrides:overrides,colours:colours,curve:curve,includeSignatures:false),let data=CutoutFinish.png(image) {
                body += "<image width=\"\(w)\" height=\"\(h)\" href=\"data:image/png;base64,\(data.base64EncodedString())\"/>"
            }
        }
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(w)\" height=\"\(h)\" viewBox=\"0 0 \(w) \(h)\">\(body)</svg>"
    }
}
