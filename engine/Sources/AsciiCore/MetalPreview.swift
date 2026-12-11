import Foundation
import CoreGraphics
import CoreText
@preconcurrency import Metal
import os.log

/// Preview-only resources. Exporters must continue to call ArtInk.render/draw.
/// A completed frame owns its texture, so publishing a later frame cannot mutate it.
public final class MetalPreviewFrame: @unchecked Sendable {
    public let texture: MTLTexture
    // Read back only when a snapshot, loupe or thumbnail actually asks for pixels.
    private let releaseTexture: (MTLTexture)->Void
    deinit {releaseTexture(texture)}
    private let imageLock = NSLock()
    private var cachedImage: CGImage?
    public var hasReadback: Bool { imageLock.lock(); defer {imageLock.unlock()}; return cachedImage != nil }
    public var image: CGImage {
        imageLock.lock(); defer {imageLock.unlock()}
        if let cachedImage {return cachedImage}
        let w=texture.width,h=texture.height
        var bytes=[UInt8](repeating:0,count:w*h*4)
        texture.getBytes(&bytes,bytesPerRow:w*4,from:MTLRegionMake2D(0,0,w,h),mipmapLevel:0)
        let provider=CGDataProvider(data:Data(bytes) as CFData)!
        let result=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
        cachedImage=result
        return result
    }
    public let gpuSeconds: Double
    public let preparationSeconds: Double
    public let selectedIndices: [UInt32]
    public let referenceIndices: [UInt32]
    init(texture: MTLTexture, gpuSeconds: Double, preparationSeconds: Double, selected: [UInt32], reference: [UInt32], releaseTexture:@escaping (MTLTexture)->Void) {
        self.releaseTexture=releaseTexture
        self.texture = texture; self.gpuSeconds = gpuSeconds; self.preparationSeconds=preparationSeconds
        selectedIndices = selected; referenceIndices = reference
    }
}

/// One command queue and bounded, device-local glyph atlas cache. The lock protects
/// encoders/cache lifetime only on background workers; no UI or export uses this lock.
public final class MetalPreview: @unchecked Sendable {
    public static let shared = MetalPreview()
    public static let cpuOnly: Set<String> = ["Flow", "Spiral", "Thread", "Breathe", "Micrography", "Spiral line", "Mosaic"]
    /// Includes the eleven text inks rejected by the p4b3 M4 fidelity evidence.
    /// CG rasterizes these transforms and paths with device-specific coverage.
    /// Filtering a coverage atlas or a distance field does not preserve that result.
    public static let textFallbacks: Set<String> = ["Typewriter","Kana","Words","Code","Type","Binary","Face-true","Calligram","Runes","Contour","Ogham"]
    public static let thumbnailCandidates: Set<String> = ["ANSI","Blocks","Box","Breed","Half","Moji-e","PETSCII","Quad","Sextant","Woodcut"]
    public static let fidelityFallbacks: Set<String> = ["Typewriter","Kana","Words","Code","Type","Binary","Face-true","Calligram","Runes","Contour","Ogham","Zoomorphic","Weight","Wide","Braille","Stipple","Pointillism","Scribble","Knit","Needlepoint"]
    public static var supportedInks: [String] { ArtInk.all.filter { !cpuOnly.contains($0) && !fidelityFallbacks.contains($0) } }
    public let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let compute: MTLComputePipelineState?
    private let pipeline: MTLRenderPipelineState?
    private let geometryCompute: MTLComputePipelineState?
    private let lock = NSRecursiveLock()
    private var emptyAtlas: MTLTexture?
    private var atlases: [AtlasKey: AtlasStore] = [:]
    private var order: [AtlasKey] = []
    private let atlasLimit = 4
    var atlasUsage: (textures:Int,glyphs:Int) {
        lock.lock();defer {lock.unlock()}
        return (atlases.count,atlases.values.reduce(0) {$0+$1.slots.count})
    }
    public let initializationError: String?
    public var available: Bool { device != nil && queue != nil && compute != nil && geometryCompute != nil && pipeline != nil }

    /// Injectable nil device is also the deterministic fallback/failure test seam.
    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), shaderSource: String? = nil) {
        self.device = device
        queue = device?.makeCommandQueue()
        let options=MTLCompileOptions();options.fastMathEnabled=false
        var library: MTLLibrary?, computeState: MTLComputePipelineState?, geometryState: MTLComputePipelineState?, renderState: MTLRenderPipelineState?
        var failure: String?
        if let device {
            do {
                library = try device.makeLibrary(source: shaderSource ?? Self.shader, options: options)
                guard let choose=library?.makeFunction(name:"choose"),
                      let geometry=library?.makeFunction(name:"prepareGeometry"),
                      let vertex=library?.makeFunction(name:"quadVertex"),
                      let fragment=library?.makeFunction(name:"ink") else {
                    throw NSError(domain:"MetalPreview",code:1,userInfo:[NSLocalizedDescriptionKey:"Missing choose, quadVertex or ink shader entry point"])
                }
                computeState = try device.makeComputePipelineState(function:choose)
                geometryState = try device.makeComputePipelineState(function:geometry)
                let desc=MTLRenderPipelineDescriptor()
                desc.vertexFunction=vertex;desc.fragmentFunction=fragment
                let colour=desc.colorAttachments[0]!
                colour.pixelFormat = .rgba8Unorm;colour.isBlendingEnabled=true
                colour.sourceRGBBlendFactor = .one;colour.destinationRGBBlendFactor = .oneMinusSourceAlpha
                colour.sourceAlphaBlendFactor = .one;colour.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                renderState = try device.makeRenderPipelineState(descriptor:desc)
            } catch {
                failure=String(describing:error)
                os_log("Metal preview initialization failed: %{public}@",log:.default,type:.error,failure!)
            }
        }
        if device != nil && queue == nil {failure="Metal device could not create a command queue"}
        compute=computeState;geometryCompute=geometryState;pipeline=renderState;initializationError=failure
    }

    private func completed(_ command:MTLCommandBuffer)->Bool {
        if let error=command.error {os_log("Metal preview command failed: %{public}@",log:.default,type:.error,String(describing:error))}
        return command.status == .completed && command.error == nil
    }
    public func renderOrCPU(stats: CellStats, cols: Int, recipe: ArtRecipe, text: String, dark: Bool,
                            cell: CGFloat = 8, lines: [String]? = nil, mask: [Float]? = nil,
                            overrides: [Int: Character] = [:], colours: [[ColourCell]] = [], curve: ToneMap = .stretch) -> CGImage? {
        render(stats: stats, cols: cols, recipe: recipe, text: text, dark: dark, cell: cell, lines: lines,
               mask: mask, overrides: overrides, colours: colours, curve: curve)?.image
        ?? ArtInk.render(stats: stats, cols: cols, recipe: recipe, text: text, dark: dark, cell: cell,
                         lines: lines, mask: mask, overrides: overrides, colours: colours, curve: curve)
    }

    private func locked<T>(_ body:()->T)->T {lock.lock();defer {lock.unlock()};return body()}
    private var freeTextures: [MTLTexture] = []
    private var freeBuffers: [MTLBuffer] = []
    private var encodingBuffers: [MTLBuffer] = []
    private func target(width:Int,height:Int)->MTLTexture? {
        if let index=freeTextures.firstIndex(where: {$0.width==width && $0.height==height}) {return freeTextures.remove(at:index)}
        let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba8Unorm,width:width,height:height,mipmapped:false)
        desc.usage=[.renderTarget,.shaderRead];desc.storageMode = .shared
        return device?.makeTexture(descriptor:desc)
    }
    private func release(_ texture:MTLTexture) {
        locked {
            if freeTextures.count<6 && freeTextures.reduce(texture.width*texture.height*4,{$0+$1.width*$1.height*4})<=64*1024*1024 {freeTextures.append(texture)}
        }
    }
    private func buffer(length:Int) -> MTLBuffer? {
        let size=max(16,length)
        let result:MTLBuffer?
        if let index=freeBuffers.firstIndex(where: {$0.length>=size && $0.length<=max(4096,size*2)}) {result=freeBuffers.remove(at:index)}
        else {result=device?.makeBuffer(length:size,options:.storageModeShared)}
        if let result {encodingBuffers.append(result)}
        return result
    }
    private func buffer<T>(_ values:[T]) -> MTLBuffer? {
        guard let result=buffer(length:values.count*MemoryLayout<T>.stride) else {return nil}
        values.withUnsafeBytes {if let base=$0.baseAddress,!$0.isEmpty {memcpy(result.contents(),base,$0.count)}}
        return result
    }
    private func recycle(_ buffers:[MTLBuffer]) {
        lock.lock();defer {lock.unlock()}
        freeBuffers.append(contentsOf:buffers)
        // Bounded even after unusually large frames or thumbnail batches.
        var bytes=0
        freeBuffers=freeBuffers.filter {bytes += $0.length;return bytes<=96*1024*1024}
    }
    /// Uses a measured, compiled-in allowlist. Unknown recipes stay on the CPU
    /// until the external fidelity and CPU/GPU wall-time comparison passes.
    public static func stageEligible(_ recipe:ArtRecipe,cols:Int) -> Bool {
        [120,160,320].contains(cols) && recipe.second == nil && supportedInks.contains(recipe.ink) && MetalPreviewPolicy.stageInks.contains(recipe.ink)
    }
    public func renderAsync(stats:CellStats,cols:Int,recipe:ArtRecipe,text:String,dark:Bool,cell:CGFloat=8,lines:[String]?=nil,mask:[Float]?=nil,overrides:[Int:Character]=[:],colours:[[ColourCell]]=[],curve:ToneMap = .stretch) async -> MetalPreviewFrame? {
        let start=ProcessInfo.processInfo.systemUptime
        let submission: (MTLCommandBuffer,PendingFrame,[MTLBuffer])? = locked {
            guard let command=queue?.makeCommandBuffer() else {return nil}
            encodingBuffers=[]
            let pending=encode(stats:stats,cols:cols,recipe:recipe,text:text,dark:dark,cell:cell,lines:lines,mask:mask,overrides:overrides,colours:colours,curve:curve,command:command)
            let buffers=encodingBuffers;encodingBuffers=[]
            guard let pending else {recycle(buffers);return nil}
            return (command,pending,buffers)
        }
        guard let (command,pending,buffers)=submission else {return nil}
        let preparation=ProcessInfo.processInfo.systemUptime-start
        return await withCheckedContinuation { continuation in
            command.addCompletedHandler { [self] command in
                let frame=command.status == .completed && command.error == nil ? finish(pending,seconds:max(0,command.gpuEndTime-command.gpuStartTime),preparation:preparation) : nil
                if let error=command.error {os_log("Metal preview command failed: %{public}@",log:.default,type:.error,String(describing:error))}
                recycle(buffers)
                continuation.resume(returning:frame)
            }
            command.commit()
        }
    }

    private struct AtlasKey:Hashable {
        let cell:CGFloat
        let font:String
        let size:CGFloat
        let baseline:CGFloat
    }
    private final class AtlasStore {
        let texture: MTLTexture
        let side: Int
        let across: Int
        var slots: [Face:Int] = [:]
        var widths: [Face:CGFloat] = [:]
        init(texture: MTLTexture, side: Int, across: Int) {
            self.texture=texture;self.side=side;self.across=across
        }
    }
    private struct Atlas {
        let texture: MTLTexture
        let rects: [SIMD4<Float>]
        let widths: [CGFloat]
        let side: Int
    }
    private struct Face: Hashable {
        let glyph: String
        let name: String
        let stroke: Int
        let ink: SIMD4<Float>
        let weight: Int // -1 for mono; 0...8 for the variable system face
        var key: String { "\(glyph)|\(name)|\(stroke)|\(weight)" }
    }
    // All layouts are SIMD4-based, with identical Swift/Metal alignment.
    private struct LookupKey:Hashable {
        let name:String
        let stroke:Int
        let weight:Int
        let band:Int
        let options:[Character]
        let ink:SIMD4<Float>
    }
    private struct Cell {
        var tone: SIMD4<Float> // raw, exact darkness, edge, angle
        var selection: SIMD4<UInt32> // rule, candidate start, candidate count, CPU boundary reference
        var info: SIMD4<UInt32> // glyph lookup start, unused, unused, unused
    }
    private struct Mark {
        var rect: SIMD4<Float> // centre x/y in CG coordinates; half width/height
        var uv: SIMD4<Float>
        var colour: SIMD4<Float>
        var shape: SIMD4<Float> // kind (0 atlas, 1 ellipse, 2 rectangle, 4 stroke outline), angle, alpha, alpha law
        var meta: SIMD4<UInt32> // cell, glyph lookup start (or UINT_MAX for fixed), polygon start, fixed face / polygon count
    }
    private struct GeometryMark {
        let centre: SIMD2<Float>
        let half: SIMD2<Float>
        let kind: Float
        let angle: Float
        let opacity: Float
        let paper: Bool
        let points: [SIMD2<Float>]
    }
    private struct Parameters {
        var size: SIMD4<Float> // width, height, toneLo, toneHi
        var tone: SIMD4<Float> // contrast, exposure, gamma, dark
        var count: SIMD4<UInt32> // cells, curve, face coverage count, reserved
    }
    private func rgba(_ colour: CGColor) -> SIMD4<Float> {
        let c = colour.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)?.components ?? [0,0,0,1]
        return SIMD4(Float(c[0]), Float(c[1]), Float(c[2]), Float(c[3]))
    }
    /// Core Text modulates font coverage by foreground luminance. A white
    /// grayscale mask is not a reusable mask for dark or coloured text.
    static func glyphCoverage(glyph:String,font:CTFont,stroke:Int,ink:CGColor,context:CGContext,side:Int,baseline:CGFloat) -> (bytes:[UInt8],width:CGFloat) {
        var attrs:[NSAttributedString.Key:Any]=[NSAttributedString.Key(kCTFontAttributeName as String):font,NSAttributedString.Key(kCTForegroundColorAttributeName as String):ink]
        if stroke>=0 {
            attrs[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = -18*Double(stroke)/16
            attrs[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = ink
        }
        let line=CTLineCreateWithAttributedString(NSAttributedString(string:glyph,attributes:attrs))
        let width=CGFloat(CTLineGetTypographicBounds(line,nil,nil,nil))
        context.clear(CGRect(x:0,y:0,width:side,height:side))
        context.textPosition=CGPoint(x:CGFloat(side)/2-width/2,y:floor(CGFloat(side)/2)+baseline)
        CTLineDraw(line,context)
        return withExtendedLifetime(context) {
            let pixels=context.data!.assumingMemoryBound(to:UInt8.self)
            return ((0..<(side*side)).map {pixels[($0/side)*context.bytesPerRow+($0%side)*4+3]},width)
        }
    }
    private func atlas(faces: [Face], cell: CGFloat, nativeFont:CTFont? = nil, baseline:CGFloat? = nil) -> Atlas? {
        guard let device, !faces.isEmpty else { return nil }
        let side = max(16, Int(ceil(cell*8))) + (Int(cell)%2), across = min(64,max(1,4096/side))
        let w=across*side,h=w
        let key=AtlasKey(cell:cell,font:nativeFont.map {CTFontCopyPostScriptName($0) as String} ?? "",size:nativeFont.map {CTFontGetSize($0)} ?? 0,baseline:baseline ?? -cell*0.65)
        let storage: AtlasStore
        if let cached=atlases[key], cached.slots.count + Set(faces).subtracting(cached.slots.keys).count <= across*across {storage=cached;order.removeAll {$0==key}}
        else {
            // A run of colour edits must not permanently exhaust this atlas.
            // Replace the store rather than mutating slots read by in-flight work.
            order.removeAll {$0==key};atlases.removeValue(forKey:key)
            let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.r8Unorm,width:w,height:h,mipmapped:false)
            desc.usage = .shaderRead;desc.storageMode = .shared
            guard let texture=device.makeTexture(descriptor:desc) else {return nil}
            storage=AtlasStore(texture:texture,side:side,across:across)
            while order.count>=atlasLimit {atlases.removeValue(forKey:order.removeFirst())}
            atlases[key]=storage
        }
        order.append(key)
        // Append only unseen (glyph, font, weight, stroke) entries. Tone edits and
        // repeated colours never re-rasterize an existing entry or replace the texture.
        var context:CGContext?
        func rasterContext() -> CGContext? {
            if let context {return context}
            context=CGContext(data:nil,width:side,height:side,bitsPerComponent:8,bytesPerRow:side*4,
                                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
            return context
        }
        var rects = [SIMD4<Float>](), widths = [CGFloat]()
        for face in faces {
            let slot: Int, width: CGFloat
            if let existing=storage.slots[face],let cachedWidth=storage.widths[face] {slot=existing;width=cachedWidth}
            else {
                slot=storage.slots.count
                guard slot<across*across else {return nil}
                guard let context=rasterContext() else {return nil}
                let font=nativeFont ?? (face.weight>=0 ? ArtInk.weightFont(size:cell*1.6,tier:face.weight) : ArtInk.typeFont(size:cell*1.6,name:face.name))
                let ink=CGColor(red:CGFloat(face.ink.x),green:CGFloat(face.ink.y),blue:CGFloat(face.ink.z),alpha:1)
                let tile=Self.glyphCoverage(glyph:face.glyph,font:font,stroke:face.stroke,ink:ink,context:context,side:side,baseline:baseline ?? -cell*0.65)
                width=tile.width
                tile.bytes.withUnsafeBytes {storage.texture.replace(region:MTLRegionMake2D((slot%across)*side,(slot/across)*side,side,side),mipmapLevel:0,withBytes:$0.baseAddress!,bytesPerRow:side)}
                storage.slots[face]=slot;storage.widths[face]=width
            }
            let x=(slot%across)*side,top=(slot/across)*side
            rects.append(SIMD4(Float(x)/Float(w),Float(top)/Float(h),Float(side)/Float(w),Float(side)/Float(h)))
            widths.append(width)
        }
        return Atlas(texture:storage.texture,rects:rects,widths:widths,side:side)
    }

    /// Returns nil on unsupported recipes, resource pressure, compiler/command failure,
    /// or device loss. Callers then use the untouched CPU implementation.
    public func render(stats: CellStats, cols: Int, recipe: ArtRecipe, text: String, dark: Bool,
                       cell: CGFloat = 8, lines: [String]? = nil, mask: [Float]? = nil,
                       overrides: [Int:Character] = [:], colours: [[ColourCell]] = [], curve: ToneMap = .stretch) -> MetalPreviewFrame? {
        let start=ProcessInfo.processInfo.systemUptime
        lock.lock();defer {recycle(encodingBuffers);encodingBuffers=[];lock.unlock()}
        guard let command=queue?.makeCommandBuffer(),
              let pending=encode(stats:stats,cols:cols,recipe:recipe,text:text,dark:dark,cell:cell,lines:lines,mask:mask,overrides:overrides,colours:colours,curve:curve,command:command) else {return nil}
        let preparation=ProcessInfo.processInfo.systemUptime-start
        command.commit();command.waitUntilCompleted()
        guard completed(command) else {return nil}
        return finish(pending,seconds:max(0,command.gpuEndTime-command.gpuStartTime),preparation:preparation)
    }

    /// Batches independent look-strip draws into one command buffer. Nil entries
    /// are deliberately returned to the caller's existing CPU thumbnail workers.
    public func renderBatch(stats:CellStats,cols:Int,recipes:[ArtRecipe],text:String,dark:Bool,cell:CGFloat=3,curve:ToneMap = .stretch) -> [String:MetalPreviewFrame] {
        lock.lock();defer {recycle(encodingBuffers);encodingBuffers=[];lock.unlock()}
        guard available,let command=queue?.makeCommandBuffer() else {return [:]}
        var pending=[(String,PendingFrame)]()
        for recipe in recipes {
            if Task.isCancelled {return [:]}
            if let frame=encode(stats:stats,cols:cols,recipe:recipe,text:text,dark:dark,cell:cell,curve:curve,command:command) {pending.append((recipe.ink,frame))}
        }
        guard !pending.isEmpty else {return [:]}
        command.commit();command.waitUntilCompleted()
        guard completed(command) else {return [:]}
        var frames=[String:MetalPreviewFrame]()
        for (name,frame) in pending {frames[name]=finish(frame,seconds:max(0,command.gpuEndTime-command.gpuStartTime))}
        return frames
    }
    /// Unstyled Type preview, preserving the converter's already-chosen glyphs
    /// and its actual dictionary font, advance, line height and descent.
    public func renderText(lines:[String],font:CTFont,advance:CGFloat,lineHeight:CGFloat,descent:CGFloat,dark:Bool) -> MetalPreviewFrame? {
        // CTFontDrawGlyphs at fractional advances/baselines is not equivalent to
        // CTLineDraw followed by texture filtering. Use the original CPU renderer.
        return nil
    }
    private struct PendingFrame {
        let texture:MTLTexture
        let selected:MTLBuffer
        let reference:[UInt32]
    }
    private func encode(stats: CellStats, cols: Int, recipe: ArtRecipe, text: String, dark: Bool,
                       cell: CGFloat = 8, lines: [String]? = nil, mask: [Float]? = nil,
                       overrides: [Int:Character] = [:], colours: [[ColourCell]] = [], curve: ToneMap = .stretch, command: MTLCommandBuffer) -> PendingFrame? {
        guard available, (cell.rounded() == cell || (Self.geometric.contains(recipe.ink) && (recipe.second.map {Self.geometric.contains($0)} ?? true) && overrides.isEmpty)), cols > 0, cols <= 16384, stats.rows > 0, stats.rows <= 16384, cell >= 1, cell <= 32,
              max(0,recipe.offset) <= Int(UInt32.max)-stats.rawMeans.count,
              !text.unicodeScalars.contains(where: {$0.properties.isEmojiPresentation}),
              !overrides.values.contains(where: {$0.unicodeScalars.contains(where: {$0.properties.isEmojiPresentation})}),
              stats.rawMeans.count == cols*stats.rows, stats.edges.count == cols*stats.rows,
              stats.gradX.count == cols*stats.rows, stats.gradY.count == cols*stats.rows,
              Self.supportedInks.contains(recipe.ink), recipe.second.map({ Self.supportedInks.contains($0) }) ?? true,
              let pipeline, let compute else { return nil }
        let w = Int(CGFloat(cols)*cell), h = Int(CGFloat(stats.rows)*cell*2)
        guard w>0, h>0, w<=16384, h<=16384, w*h <= 32*1024*1024 else { return nil }
        let bg: CGFloat = recipe.paper == "Grey" ? 0.5 : recipe.paper == "Black" || (recipe.paper == "Auto" && dark) ? 0.05 : 1
        let paper = rgba(ArtInk.colour(recipe.cellHex,fallback:bg))
        let foreground = rgba(ArtInk.colour(recipe.inkHex,fallback:bg<0.3 ? 1 : 0))
        if cell != 3, Self.gpuGeometry.contains(recipe.ink), recipe.second == nil, overrides.isEmpty {
            return encodeGeometry(stats:stats,cols:cols,recipe:recipe,text:text,dark:dark,cell:cell,lines:lines,colours:colours,curve:curve,paper:paper,foreground:foreground,command:command)
        }
        let words = lines?.map(Array.init) ?? []
        var faces = [Face](), faceIndices = [Face:Int]()
        var cells = [Cell](), candidates = [UInt32](), lookup = [UInt32](), marks = [Mark](), reference = [UInt32]()
        var fixedSpans=[String:UInt32]()
        var candidateSpans=[[Character]:UInt32](),lookupSpans=[LookupKey:UInt32]()
        var glyphIDs = [Character:UInt32](), faceCoverage = [Float](), polygons = [SIMD2<Float>]()
        func id(_ ch: Character) -> UInt32 {
            if let n = glyphIDs[ch] { return n }
            let n = UInt32(glyphIDs.count); glyphIDs[ch] = n; return n
        }
        func face(_ ch: Character, _ name: String, _ k: Double, _ ink:SIMD4<Float>) -> Int {
            let weightName = name == "Contour" ? "SFMono-Semibold" : name == "Typewriter" ? "SFMono-Light" : ["Words","Weight","Runes","Code","Kana","Moji-e"].contains(name) ? (k>0.66 ? "SFMono-Heavy" : k>0.33 ? "SFMono-Medium" : "SFMono-Light") : "SFMono-Regular"
            let f = Face(glyph:String(ch),name:weightName,stroke:ArtInk.toneInks.contains(name) && name != "Weight" ? Int((k*16).rounded()) : -1,ink:ink,weight:name == "Weight" ? Int((k*8).rounded()) : -1)
            if let n = faceIndices[f] { return n }
            let n = faces.count; faces.append(f); faceIndices[f] = n; return n
        }
        // Faces are collected deterministically in cell order. Cached atlas entries
        // include glyph/font/stroke, ink luminance and size, never the source image.
        func add(_ index: Int, _ centre: SIMD2<Float>, _ half: SIMD2<Float>, _ colour: SIMD4<Float>,
                 _ kind: Float, _ angle: Float = 0, _ alpha: Float = 1, _ width: Float = 0,
                 _ glyphLookup: UInt32 = .max, _ law: UInt32 = 0, _ fixedFace: Int? = nil) {
            marks.append(Mark(rect:SIMD4(centre.x,centre.y,half.x,half.y),uv:SIMD4(repeating:0),colour:colour,
                              shape:SIMD4(kind,angle,alpha,Float(law)),meta:SIMD4(UInt32(index),glyphLookup,law,UInt32(fixedFace ?? 0))))
        }
        let prepared=RowWork.map(stats.rawMeans.count) { i -> (Double,Double,Double,Character,Character?) in
            let k=ArtInk.darkness(stats:stats,index:i,recipe:recipe,dark:dark,curve:curve)
            let edge=Double(stats.edges[i]),angle=atan2(Double(stats.gradY[i]),Double(stats.gradX[i]))
            func chosen(_ name:String)->Character {
                if let ramp=Self.rampCharacters[name] ?? (Self.geometric.contains(name) && name != "Morse" && name != "Braille text" ? Self.defaultCharacters : nil) {
                    return ramp[min(ramp.count-1,max(0,Int((k*Double(ramp.count-1)).rounded())))]
                }
                return ArtInk.glyph(ink:name,darkness:k,index:i+max(0,recipe.offset),text:name == "Weight" ? "a" : text,angle:angle,edge:edge)
            }
            return (k,edge,angle,chosen(recipe.ink),recipe.second.map(chosen))
        }
        // Build independent geometry in parallel; workers never touch atlas/cache,
        // Metal encoders, or another row's instance/polygon arrays.
        let geometryRows=RowWork.map(stats.rows) { y -> [[[GeometryMark]]] in
            (0..<cols).map { x in
                let i=y*cols+x,field=prepared[i]
                return [recipe.ink,recipe.second].map { name -> [GeometryMark] in
                    guard let name,Self.geometric.contains(name) else {return []}
                    var result=[GeometryMark]()
                    Self.geometry(name:name,stats:stats,index:i,x:x,y:y,cell:Float(cell),k:field.0,edge:field.1,angle:field.2,words:words,recipe:recipe,text:text,add:{centre,half,kind,angle,opacity,_ in
                        result.append(GeometryMark(centre:centre,half:half,kind:kind,angle:angle,opacity:opacity,paper:false,points:[]))
                    },polygon:{points,opacity in
                        guard !points.isEmpty else {return}
                        let lo=points.reduce(SIMD2<Float>(repeating:Float.infinity)) {SIMD2(min($0.x,$1.x),min($0.y,$1.y))}
                        let hi=points.reduce(SIMD2<Float>(repeating:-Float.infinity)) {SIMD2(max($0.x,$1.x),max($0.y,$1.y))}
                        let centre=(lo+hi)/2
                        result.append(GeometryMark(centre:centre,half:(hi-lo)/2,kind:4,angle:0,opacity:opacity,paper:false,points:points.map {$0-centre}))
                    },paper:paper,addPaper:{centre,half,kind in
                        result.append(GeometryMark(centre:centre,half:half,kind:kind,angle:0,opacity:Float(ArtInk.toneInks.contains(name) ? field.0 : 1),paper:true,points:[]))
                    })
                    return result
                }
            }
        }
        for y in 0..<stats.rows { for x in 0..<cols {
            let i=y*cols+x,field=prepared[i],k=field.0,edge=field.1,angle=field.2
            let X = Float(CGFloat(x)*cell), Y = Float(CGFloat(stats.rows-1-y)*cell*2), c = Float(cell)
            let cx = X+c/2, cy = Y+c
            let colour: SIMD4<Float>
            if recipe.inkHex.isEmpty, y<colours.count, x<colours[y].count {
                let rgb = colours[y][x].fg; colour = SIMD4(Float(rgb.r)/255,Float(rgb.g)/255,Float(rgb.b)/255,1)
            } else { colour = foreground }
            let offset = i+max(0,recipe.offset)
            // Glyph selection is independent from raster geometry. Candidate IDs are
            // stable within a frame and include Unicode grapheme clusters intact.
            func recordCell(_ name:String)->(Int,[Character]) {
                let chosen = name == recipe.ink ? field.3 : (field.4 ?? field.3)
                let ref = id(chosen)
                var rule: UInt32 = 0
    
                var choices: [Character]
                if name == "Face-true" {
                    rule = 3; choices = ArtInk.measuredFace.glyphs
                    if faceCoverage.isEmpty { faceCoverage = ArtInk.measuredFace.ink }
                } else if name == "Binary" { rule = 2; choices = [" ","0","1"] }
                else if name == "Contour" {
                    rule = 4; choices = [" ",ArtInk.glyph(ink:name,darkness:1,index:offset,text:text,angle:angle,edge:edge)]
                } else if Self.ramps[name] != nil {
                    // Derive the exact ramp once from its evenly spaced selection law.
    
                    choices = Self.rampCharacters[name]!
                } else if ["Words","Weight","Calligram","Runes","Ogham","Kana","Code","Morse","Braille text","Wide"].contains(name) {
                    rule = 1; choices = [" ",ArtInk.glyph(ink:name,darkness:1,index:offset,text:text,angle:angle,edge:edge)]
                } else { choices = Self.defaultCharacters }
                let start:UInt32
                if let cached=fixedSpans[name] {start=cached}
                else if let cached=candidateSpans[choices] {start=cached}
                else {start=UInt32(candidates.count);candidateSpans[choices]=start;candidates.append(contentsOf:choices.map {id($0)})}
                if rule == 0 {fixedSpans[name]=start}
                reference.append(ref)
                cells.append(Cell(tone:SIMD4(stats.rawMeans[i],Float(k),Float(edge),Float(angle)),selection:SIMD4(rule,start,UInt32(choices.count),ref),info:SIMD4(UInt32(lookup.count),UInt32(offset),0,0)))
                return (cells.count-1,choices)
            }
            let (primaryIndex,choices)=recordCell(recipe.ink)
            if let override = overrides[i] {
                let f = face(override,"Override",1,colour)
                // Overrides use a left-aligned baseline in the legacy path.
                add(primaryIndex,SIMD2(cx,cy),SIMD2(repeating:0),colour,0,0,1,0,.max,0,f)
                continue
            }
            if y<words.count, x<words[y].count, words[y][x] == " " { continue }
            let shares = ArtInk.share(mode:recipe.mix,amount:recipe.amount,x:x,y:y,darkness:k,edge:edge,mask:mask.flatMap { i<$0.count ? Double($0[i]) : nil } ?? 0)
            for (layer,n) in [recipe.ink,recipe.second].enumerated() {
                guard let n else { continue }
                let a = Float(recipe.second == nil ? 1 : layer == 0 ? shares.0 : shares.1)
                guard a>0 else { continue }
                let (activeIndex,layerChoices)=layer == 0 ? (primaryIndex,choices) : recordCell(n)
                if Self.geometric.contains(n) {
                    for shape in geometryRows[y][x][layer] {
                        let toned=ArtInk.toneInks.contains(n) && n != "Ben-Day"
                        let factor=toned && k>0 ? shape.opacity/Float(k) : shape.opacity
                        let base=UInt32(polygons.count)
                        polygons.append(contentsOf:shape.points)
                        add(activeIndex,shape.centre,shape.half,shape.paper ? paper : colour,shape.kind,shape.angle,a*factor,0,.max,toned ? 1 : 0)
                        if !shape.points.isEmpty {marks[marks.count-1].meta.z=base;marks[marks.count-1].meta.w=UInt32(shape.points.count)}
                    }
                } else {
                    var options=layerChoices
                    if n == "Weight" { options = [ArtInk.glyph(ink:n,darkness:k,index:offset,text:"a",angle:angle,edge:edge)] }
                    if n == "Type", y<words.count, x<words[y].count { options = [words[y][x]] }
                    let dynamic = options == layerChoices
                    let key=LookupKey(name:n,stroke:ArtInk.toneInks.contains(n) ? Int((k*16).rounded()) : -1,weight:n == "Weight" ? Int((k*8).rounded()) : -1,band:["Words","Runes","Code","Kana","Moji-e"].contains(n) ? (k>0.66 ? 2 : k>0.33 ? 1 : 0) : 0,options:options,ink:colour)
                    let base:UInt32
                    if let cached=lookupSpans[key] {base=cached}
                    else {base=UInt32(lookup.count);lookupSpans[key]=base;lookup.append(contentsOf:options.map {UInt32(face($0,n,k,colour))})}
                    let opacity=a
                    let alphaLaw:UInt32=ArtInk.toneInks.contains(n) ? 1 : ["Moji-e","Zoomorphic","Wide","Ogham"].contains(n) ? 2 : 0
                    if n == "Calligram", k<0.25 {continue}
                    // Rotation/scale are applied to the whole padded glyph quad.
                    let rotation = n == "Zoomorphic" ? Float(-angle) : 0
                    add(activeIndex,SIMD2(cx,cy),SIMD2(n == "Weight" ? 1.15 : n == "Wide" ? 1.65 : 1,n == "Weight" ? 1.65 : n == "Wide" ? 0.72 : 1),colour,0,rotation,opacity,0,dynamic ? base : .max,alphaLaw,Int(lookup[Int(base)]))
                    if n == "Typewriter", k>0.45 {
                        add(activeIndex,SIMD2(cx+c*0.09,cy+c*0.03),SIMD2(1,1),colour,0,rotation,opacity,0,dynamic ? base : .max,alphaLaw,Int(lookup[Int(base)]))
                    }
                }
            }
        }}
        // No glyphs is a valid all-geometric frame; provide a transparent dummy.
        let atlas:Atlas
        if faces.isEmpty {
            if emptyAtlas == nil {
                let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.r8Unorm,width:1,height:1,mipmapped:false)
                desc.usage = .shaderRead;desc.storageMode = .shared
                emptyAtlas=device?.makeTexture(descriptor:desc)
                var zero:UInt8=0
                emptyAtlas?.replace(region:MTLRegionMake2D(0,0,1,1),mipmapLevel:0,withBytes:&zero,bytesPerRow:1)
            }
            guard let texture=emptyAtlas else {return nil}
            atlas=Atlas(texture:texture,rects:[],widths:[],side:1)
        } else {
            guard let glyphAtlas=self.atlas(faces:faces,cell:cell) else {return nil}
            atlas=glyphAtlas
        }
        for j in marks.indices where marks[j].shape.x == 0 {
            let f = Int(marks[j].meta.w)
            marks[j].uv = atlas.rects[f]
            if marks[j].rect.z == 0 {
                marks[j].rect.x += Float(atlas.widths[f]/2-cell/2)
                marks[j].rect.z = 1; marks[j].rect.w = 1
            }
            marks[j].rect.y += Float(atlas.side%2)/2
            marks[j].rect.z *= Float(atlas.side)/2; marks[j].rect.w *= Float(atlas.side)/2
        }
        guard let cellBuffer=buffer(cells),let candidateBuffer=buffer(candidates),let lookupBuffer=buffer(lookup),
              let markBuffer=buffer(marks),let rectBuffer=buffer(atlas.rects),let coverageBuffer=buffer(faceCoverage),let polygonBuffer=buffer(polygons),
              let selectedBuffer=buffer(length:cells.count*4),let toneBuffer=buffer(length:cells.count*4),
              let encoder=command.makeComputeCommandEncoder() else {return nil}
        var parameters = Parameters(size:SIMD4(Float(w),Float(h),stats.toneLo,stats.toneHi),tone:SIMD4(Float(recipe.contrast),Float(recipe.exposure),Float(recipe.gamma),dark ? 1 : 0),count:SIMD4(UInt32(cells.count),curve == .linear ? 0 : curve == .scurve ? 2 : 1,UInt32(faceCoverage.count),0))
        encoder.setComputePipelineState(compute)
        for (i,b) in [cellBuffer,candidateBuffer,selectedBuffer,coverageBuffer].enumerated() {encoder.setBuffer(b,offset:0,index:i)}
        encoder.setBytes(&parameters,length:MemoryLayout<Parameters>.stride,index:4)
        encoder.setBuffer(toneBuffer,offset:0,index:5)
        encoder.dispatchThreads(MTLSize(width:cells.count,height:1,depth:1),threadsPerThreadgroup:MTLSize(width:min(256,compute.maxTotalThreadsPerThreadgroup),height:1,depth:1))
        encoder.endEncoding()
        guard let texture=target(width:w,height:h) else {return nil}
        let pass=MTLRenderPassDescriptor();pass.colorAttachments[0].texture=texture
        pass.colorAttachments[0].loadAction = .clear;pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = recipe.clearPaper ? MTLClearColorMake(0,0,0,0) : MTLClearColorMake(Double(paper.x),Double(paper.y),Double(paper.z),Double(paper.w))
        guard let render=command.makeRenderCommandEncoder(descriptor:pass) else {return nil}
        render.setRenderPipelineState(pipeline)
        for (i,b) in [markBuffer,cellBuffer,selectedBuffer,candidateBuffer,lookupBuffer,rectBuffer].enumerated() {render.setVertexBuffer(b,offset:0,index:i)}
        render.setVertexBytes(&parameters,length:MemoryLayout<Parameters>.stride,index:6)
        render.setVertexBuffer(toneBuffer,offset:0,index:7)
        render.setFragmentTexture(atlas.texture,index:0)
        render.setFragmentBuffer(polygonBuffer,offset:0,index:0)
        if !marks.isEmpty {render.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:6,instanceCount:marks.count)}
        render.endEncoding()
        return PendingFrame(texture:texture,selected:selectedBuffer,reference:reference)
    }
    // Fixed, cell-major slots preserve CG painter order, including paper highlights.
    // Instances and polygon storage come from the in-flight-safe persistent pool.
    private static let gpuGeometry = ["Blocks","Half","Quad","Sextant","Octant","Braille text","Morse","Halftone","Ben-Day","Beads","Riso","Crosshatch","Cross-stitch","Single line","Flow lines","Engraving","Woodcut","Waves","Weave"]
    private struct GeometryParameters {
        var size: SIMD4<Float>
        var tone: SIMD4<Float>
        var grid: SIMD4<UInt32>
        var levels: SIMD4<Float>
        var foreground: SIMD4<Float>
        var paper: SIMD4<Float>
    }
    private struct GeometrySource {
        var field: SIMD4<Float>
        var patches0: SIMD4<Float>
        var patches1: SIMD4<Float>
    }
    private struct GeometryAux {
        var colour: SIMD4<Float>
        var data: SIMD4<UInt32> // diffusion mask, hidden, exact reference, symbol
    }
    private var geometrySource: (stats:CellStats, cols:Int, nx:Int, ny:Int, buffer:MTLBuffer)?
    private func encodeGeometry(stats:CellStats,cols:Int,recipe:ArtRecipe,text:String,dark:Bool,cell:CGFloat,lines:[String]?,colours:[[ColourCell]],curve:ToneMap,paper:SIMD4<Float>,foreground:SIMD4<Float>,command:MTLCommandBuffer) -> PendingFrame? {
        guard let geometryCompute,let pipeline,let kind=Self.gpuGeometry.firstIndex(of:recipe.ink) else {return nil}
        let count=stats.rawMeans.count,nx=recipe.ink == "Half" ? 1 : 2
        let ny=["Half","Quad","Blocks"].contains(recipe.ink) ? 2 : recipe.ink == "Sextant" ? 3 : 4
        func same(_ a:[Float],_ b:[Float])->Bool {a.withUnsafeBufferPointer {ap in b.withUnsafeBufferPointer {bp in ap.baseAddress==bp.baseAddress && ap.count==bp.count}}}
        let source:MTLBuffer
        if let cached=geometrySource,cached.cols==cols,cached.nx==nx,cached.ny==ny,
           same(cached.stats.rawMeans,stats.rawMeans),same(cached.stats.edges,stats.edges),same(cached.stats.gradX,stats.gradX),same(cached.stats.gradY,stats.gradY),
           cached.stats.inkPatches.withUnsafeBufferPointer({a in stats.inkPatches.withUnsafeBufferPointer {b in a.baseAddress==b.baseAddress}}) {
            source=cached.buffer
        } else {
            guard let fresh=device?.makeBuffer(length:count*MemoryLayout<GeometrySource>.stride,options:.storageModeShared) else {return nil}
            let ptr=fresh.contents().assumingMemoryBound(to:GeometrySource.self)
            RowWork.bands(count) {range in for i in range {
                var patches=[Float](repeating:-1,count:8)
                if i<stats.inkPatches.count {
                    let patch=stats.inkPatches[i]
                    for sy in 0..<ny {for sx in 0..<nx {
                        var sum:Float=0,n=0
                        for py in (sy*20/ny)..<((sy+1)*20/ny) {for px in (sx*10/nx)..<((sx+1)*10/nx) {let j=py*10+px;if j<patch.count {sum+=patch[j];n+=1}}}
                        if n>0 {patches[sy*nx+sx]=sum/Float(n)}
                    }}
                }
                ptr[i]=GeometrySource(field:SIMD4(stats.rawMeans[i],stats.edges[i],stats.gradX[i],stats.gradY[i]),patches0:SIMD4(patches[0],patches[1],patches[2],patches[3]),patches1:SIMD4(patches[4],patches[5],patches[6],patches[7]))
            }}
            geometrySource=(stats,cols,nx,ny,fresh);source=fresh
        }
        // Retain cached immutable uploads until this command completes, even if
        // another source replaces the single-entry cache while work is in flight.
        command.addCompletedHandler {_ in withExtendedLifetime(source) {}}
        guard let aux=buffer(length:count*MemoryLayout<GeometryAux>.stride),let marks=buffer(length:count*8*MemoryLayout<Mark>.stride),let polygons=buffer(length:count*64*MemoryLayout<SIMD2<Float>>.stride),let selected=buffer(length:count*4) else {return nil}
        let words=lines?.map(Array.init) ?? [],ptr=aux.contents().assumingMemoryBound(to:GeometryAux.self)
        let alphabet=Array("abcdefghijklmnopqrstuvwxyz"),message=Array(text.isEmpty ? " " : text)
        let morse=[".-","-...","-.-.","-..",".","..-.","--.","....","..",".---","-.-",".-..","--","-.","---",".--.","--.-",".-.","...","-","..-","...-",".--","-..-","-.--","--.."]
        let masks=[1,3,9,25,17,11,27,19,10,26,5,7,13,29,21,15,31,23,14,30,37,39,58,45,61,53]
        let symbols:[UInt32]
        if kind==6 {symbols=message.map {ch in alphabet.firstIndex(of:Character(String(ch).lowercased())).map {morse[$0]} ?? " "}.joined(separator:" ").unicodeScalars.map(\.value)}
        else if kind==5 {symbols=message.map {ch in alphabet.firstIndex(of:Character(String(ch).lowercased())).map {UInt32(0x2800+masks[$0])} ?? 32}}
        else {symbols=[32]}
        var reference=[UInt32](repeating:0,count:count)
        let ramp=Self.rampCharacters[recipe.ink] ?? Self.defaultCharacters
        reference.withUnsafeMutableBufferPointer {refs in
            RowWork.bands(count) {range in for i in range {
                let x=i%cols,y=i/cols,k=ArtInk.darkness(stats:stats,index:i,recipe:recipe,dark:dark,curve:curve)
                let scalar:UInt32=symbols[(i+max(0,recipe.offset))%symbols.count]
                let ref:UInt32=(kind==5 || kind==6) ? (k<0.06 ? 32 : scalar) : UInt32(min(ramp.count-1,max(0,Int((k*Double(ramp.count-1)).rounded()))))
                refs[i]=ref
                var bits:UInt32 = .max,hidden:UInt32=0
                if y<words.count,x<words[y].count {
                    hidden=words[y][x] == " " ? 1 : 0
                    if kind<5 {let sub:SubCellKind=kind==1 ? .half : kind==3 ? .sextant : kind==4 ? .octant : .quad
                        if let mask=SubCell.mask(of:words[y][x],kind:sub) {
                            bits=0
                            for sy in 0..<ny {for sx in 0..<nx where SubCell.inked(kind:sub,mask:mask,sx:sx,sy:sy) {bits |= 1 << (sy*nx+sx)}}
                        }
                    }
                }
                var colour=foreground
                if recipe.inkHex.isEmpty,y<colours.count,x<colours[y].count {let rgb=colours[y][x].fg;colour=SIMD4(Float(rgb.r)/255,Float(rgb.g)/255,Float(rgb.b)/255,1)}
                ptr[i]=GeometryAux(colour:colour,data:SIMD4(bits,hidden,ref,scalar))
            }}
        }
        let w=Int(CGFloat(cols)*cell),h=Int(CGFloat(stats.rows)*cell*2)
        var p=GeometryParameters(size:SIMD4(Float(w),Float(h),Float(cell),0),tone:SIMD4(Float(recipe.contrast),Float(recipe.exposure),Float(recipe.gamma),dark ? 1 : 0),grid:SIMD4(UInt32(cols),UInt32(stats.rows),UInt32(kind),UInt32(ramp.count)),levels:SIMD4(stats.toneLo,stats.toneHi,curve == .linear ? 0 : curve == .scurve ? 2 : 1,0),foreground:foreground,paper:paper)
        guard let encoder=command.makeComputeCommandEncoder() else {return nil}
        encoder.setComputePipelineState(geometryCompute)
        for (i,b) in [source,aux,marks,polygons,selected].enumerated() {encoder.setBuffer(b,offset:0,index:i)}
        encoder.setBytes(&p,length:MemoryLayout<GeometryParameters>.stride,index:5)
        encoder.dispatchThreads(MTLSize(width:count,height:1,depth:1),threadsPerThreadgroup:MTLSize(width:min(128,geometryCompute.maxTotalThreadsPerThreadgroup),height:1,depth:1));encoder.endEncoding()
        guard let texture=target(width:w,height:h) else {return nil}
        let pass=MTLRenderPassDescriptor();pass.colorAttachments[0].texture=texture;pass.colorAttachments[0].loadAction = .clear;pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor=recipe.clearPaper ? MTLClearColorMake(0,0,0,0) : MTLClearColorMake(Double(paper.x),Double(paper.y),Double(paper.z),Double(paper.w))
        guard let render=command.makeRenderCommandEncoder(descriptor:pass) else {return nil}
        render.setRenderPipelineState(pipeline)
        // Geometric marks have no atlas lookup or alpha law; only the instance buffer
        // and dimensions are consumed by quadVertex. Bind valid dummy buffers too.
        for i in 0..<8 {render.setVertexBuffer(marks,offset:0,index:i)}
        var dimensions=Parameters(size:SIMD4(Float(w),Float(h),0,1),tone:.zero,count:.zero)
        render.setVertexBytes(&dimensions,length:MemoryLayout<Parameters>.stride,index:6)
        if emptyAtlas == nil {
            let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.r8Unorm,width:1,height:1,mipmapped:false)
            desc.usage = .shaderRead;desc.storageMode = .shared
            emptyAtlas=device?.makeTexture(descriptor:desc)
            var zero:UInt8=0
            emptyAtlas?.replace(region:MTLRegionMake2D(0,0,1,1),mipmapLevel:0,withBytes:&zero,bytesPerRow:1)
        }
        render.setFragmentTexture(emptyAtlas,index:0)
        render.setFragmentBuffer(polygons,offset:0,index:0)
        render.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:6,instanceCount:count*8);render.endEncoding()
        return PendingFrame(texture:texture,selected:selected,reference:reference)
    }

    private func finish(_ pending:PendingFrame,seconds:Double,preparation:Double=0) -> MetalPreviewFrame? {
        let selected=Array(UnsafeBufferPointer(start:pending.selected.contents().assumingMemoryBound(to:UInt32.self),count:pending.reference.count))
        return MetalPreviewFrame(texture:pending.texture,gpuSeconds:seconds,preparationSeconds:preparation,selected:selected,reference:pending.reference,releaseTexture:{[self] in release($0)})
    }
}

extension MetalPreview {
    private static let ramps: [String:String] = ["Type":" .`^,:;Il!><~+_-?][}{1)(|\\/tfjrxnuvczXYUJCLQ0OZmwqpdbkhao*#MW&8%B@$", "Typewriter":" .:-+oxOXM@", "Zoomorphic":" ﹏くへと犬鳥魚龍", "Moji-e":" 一二三川山木林森黒", "Blocks":" ░▒▓█", "Quad":" ░▒▓█", "ANSI":" ░▒▓█", "Half":" ▄▀█", "Sextant":" 🬀🬄🬔🬞🬭█", "Octant":" ▖▚▞▙▓█", "Braille":" ⠁⠃⠇⠏⠟⠿⡿⣿", "PETSCII":" .╱╲┼▚▒█", "Box":" ─│┌┼╬█", "Breed":" .⠁:░+▒#▓█"]
    private static let defaultCharacters=Array(" .`^,:;Il!><~+_-?][}{1)(|\\/tfjrxnuvczXYUJCLQ0OZmwqpdbkhao*#MW&8%B@$")
    private static let rampCharacters=ramps.mapValues(Array.init)
    private static let geometric: Set<String> = ["Blocks","Braille","Half","Quad","Sextant","Octant","Braille text","Morse","Halftone","Ben-Day","Beads","Stipple","Pointillism","Riso","Crosshatch","Cross-stitch","Needlepoint","Single line","Flow lines","Engraving","Woodcut","Waves","Scribble","Knit","Weave"]
    private static func geometry(name:String, stats:CellStats,index i:Int,x:Int,y:Int,cell c:Float,k:Double,edge:Double,angle:Double,words:[[Character]],recipe:ArtRecipe,text:String,
                                 add:(SIMD2<Float>,SIMD2<Float>,Float,Float,Float,Float)->Void,polygon:([SIMD2<Float>],Float)->Void,paper:SIMD4<Float>,addPaper:(SIMD2<Float>,SIMD2<Float>,Float)->Void) {
        let X=Float(x)*c,Y=Float(stats.rows-1-y)*c*2,cx=X+c/2,cy=Y+c
        let coverage=Float(ArtInk.toneInks.contains(name) ? ArtInk.deposition(k) : 1)
        func dot(_ px:Float,_ py:Float,_ r:Float,_ opacity:Float? = nil) {
            if r>0.1 {add(SIMD2(px,py),SIMD2(r,r),1,0,opacity ?? coverage,0)}
        }
        func rect(_ x:Float,_ y:Float,_ w:Float,_ h:Float,_ opacity:Float? = nil) {add(SIMD2(x+w/2,y+h/2),SIMD2(w/2,h/2),2,0,opacity ?? coverage,0)}
        func line(_ points:[SIMD2<Float>],_ width:Float) {
            guard points.count>1 else{return}
            func unit(_ p:SIMD2<Float>)->SIMD2<Float> {let len=max(0.00001,sqrt(p.x*p.x+p.y*p.y));return p/len}
            var left=[SIMD2<Float>](),right=[SIMD2<Float>]()
            for j in points.indices {
                let before=unit(j==0 ? points[1]-points[0] : points[j]-points[j-1])
                let after=unit(j==points.count-1 ? before : points[j+1]-points[j])
                let n0=SIMD2(-before.y,before.x),n1=SIMD2(-after.y,after.x)
                let miter=unit(n0+n1),denominator=miter.x*n1.x+miter.y*n1.y
                let distance=abs(denominator)>0.00001 ? width/2/denominator : width/2
                if abs(distance)<=width*5 {left.append(points[j]+miter*distance);right.append(points[j]-miter*distance)}
                else { // CG default miter limit 10 switches to a bevel.
                    left.append(points[j]+n0*width/2);left.append(points[j]+n1*width/2)
                    right.append(points[j]-n0*width/2);right.append(points[j]-n1*width/2)
                }
            }
            polygon(left+right.reversed(),coverage)
        }

        func noise(_ x:Int,_ y:Int,_ seed:Int)->Float {
            var v=UInt32(truncatingIfNeeded:x &* 374761393 &+ y &* 668265263 &+ seed &* 982451653)
            v=(v ^ (v>>13)) &* 1274126177
            return Float(Double(v ^ (v>>16))/4294967296)
        }
        let q=Float(k)
        switch name {
        case "Blocks","Braille","Half","Quad","Sextant","Octant":
            let nx=name == "Half" ? 1 : 2,ny=["Half","Quad","Blocks"].contains(name) ? 2 : name == "Sextant" ? 3 : 4
            let patch=i<stats.inkPatches.count ? stats.inkPatches[i] : []
            for sy in 0..<ny {for sx in 0..<nx {
                var sum:Float=0,n=0
                for py in (sy*20/ny)..<((sy+1)*20/ny) {for px in (sx*10/nx)..<((sx+1)*10/nx) {let j=py*10+px;if j<patch.count {sum+=patch[j];n+=1}}}
                let v=n>0 ? Double(sum)/Double(n) : k
                var filled=v>ArtInk.bayer[((y*ny+sy)&3)*4+((x*nx+sx)&3)]
                if recipe.second == nil,y<words.count,x<words[y].count {
                    let kind:SubCellKind=name == "Half" ? .half : name == "Braille" ? .braille : name == "Sextant" ? .sextant : name == "Octant" ? .octant : .quad
                    if let bits=SubCell.mask(of:words[y][x],kind:kind) {filled=SubCell.inked(kind:kind,mask:bits,sx:sx,sy:sy)}
                }
                if filled {
                    if name == "Braille" {dot(X+c*(0.28+Float(sx)*0.44),Y+c*2*(0.86-Float(sy)*0.24),c*0.25)}
                    else {rect(X+Float(sx)*c/Float(nx),Y+Float(ny-1-sy)*c*2/Float(ny),c/Float(nx)+0.2,c*2/Float(ny)+0.2)}
                }
            }}
        case "Braille text":
            let symbol=ArtInk.glyph(ink:name,darkness:k,index:i+max(0,recipe.offset),text:text,angle:angle,edge:edge)
            if let scalar=symbol.unicodeScalars.first,(0x2800...0x28ff).contains(scalar.value) {
                let bits=Int(scalar.value-0x2800)
                for j in 0..<6 where bits & (1<<j) != 0 {dot(X+c*(j<3 ? 0.25 : 0.75),Y+c*(1.65-Float(j%3)*0.65),c*(0.17+0.19*q))}
            }
        case "Morse":
            let symbol=ArtInk.glyph(ink:name,darkness:k,index:i+max(0,recipe.offset),text:text,angle:angle,edge:edge)
            for dy:Float in [-0.65,0,0.65] {
                if symbol == "." {dot(cx,cy+c*dy,c*(0.15+0.3*q))}
                else if symbol == "-" {line([SIMD2(X,cy+c*dy),SIMD2(X+c,cy+c*dy)],c*(0.12+0.45*q))}
            }
        case "Halftone": for dy:Float in [-0.5,0.5] {dot(cx,cy+c*dy,sqrt(q)*c*0.71)}
        case "Ben-Day": for sy in 0..<2 {if q>noise(x,y*2+sy,97) {dot(X+c*(sy == 0 ? 0.3 : 0.7),Y+c*(0.5+Float(sy)),c*0.55,1)}}
        case "Beads": if k>0.08 {
            let r=sqrt(q)*c*0.55
            add(SIMD2(cx,cy),SIMD2(r,r*1.9),1,0,coverage,0)
            addPaper(SIMD2(cx-c*0.1,cy+c*0.19),SIMD2(c*0.08,c*0.08*1.9),1)
        }
        case "Stipple","Pointillism": for j in 0..<Int((k*18).rounded()) {dot(X+noise(x,y,j)*c,Y+noise(y,x,j+31)*c*2,c*(name == "Stipple" ? 0.2 : 0.24))}
        case "Riso": dot(X+c*0.4,Y+c*0.55,sqrt(q)*c*0.75,coverage*0.85);dot(X+c*0.62,Y+c*1.4,sqrt(q)*c*0.75,coverage*0.85)
        case "Crosshatch","Cross-stitch","Needlepoint": if k>0.03 {
            let s=c*0.5,width=c*(0.08+0.32*q)
            line([SIMD2(cx-s,Y),SIMD2(cx+s,Y+c*2)],width)
            if name == "Needlepoint" {line([SIMD2(X,Y+c),SIMD2(X+c,Y+c*3)],width)}
            if name != "Needlepoint" && (k>0.32 || name != "Crosshatch") {line([SIMD2(cx-s,Y+c*2),SIMD2(cx+s,Y)],width)}
            if k>0.6 && name != "Needlepoint" {line([SIMD2(X,cy),SIMD2(X+c,cy)],width)}
            if k>0.8 && name == "Crosshatch" {line([SIMD2(cx,Y),SIMD2(cx,Y+c*2)],width)}
        }
        case "Single line": if k>0.08 {line([SIMD2(X,cy+q*c),SIMD2(X+c,cy-q*c)],max(0.4,c*q*1.1))}
        case "Flow lines": if k>0.08 {
            let a=Float(angle+Double.pi/2),l=c*(0.3+q)
            line([SIMD2(cx-cos(a)*l,cy-sin(a)*l),SIMD2(cx+cos(a)*l,cy+sin(a)*l)],max(0.4,c*q*1.1))
        }
        case "Engraving": if k>0.05 {
            let a=Float(edge>0.12 ? angle+Double.pi/2 : 0),l=c*1.24
            line([SIMD2(cx-cos(a)*l,cy-sin(a)*l),SIMD2(cx+cos(a)*l,cy+sin(a)*l)],max(0.35,q*c*0.55))
        }
        case "Woodcut": if k>0.28 {let height=c*2*min(1,0.2+0.85*(q-0.28)/0.72);rect(X,cy-height/2,c+0.4,height)}
        case "Waves","Scribble","Knit","Weave": if k>0.03 {
            var points=[SIMD2<Float>]()
            for j in 0...8 {
                let px=X+c*Float(j)/8
                let phase=name == "Scribble" ? noise(x,y,j)*6.28 : name == "Knit" ? Float(j)/8 * .pi*2+Float(y%2) * .pi : px * .pi*2/(c*2.2)
                points.append(SIMD2(px,cy+sin(phase)*c*0.96*q))
            }
            line(points,max(0.4,c*(ArtInk.toneInks.contains(name) ? 0.04+q*0.85 : 0.08+q*0.1)))
            if name == "Weave" {line([SIMD2(cx,Y),SIMD2(cx,Y+c*2)],c*q*0.7)}
        }
        default: break
        }
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Cell { float4 tone; uint4 selection; uint4 info; };
    struct Mark { float4 rect; float4 uv; float4 colour; float4 shape; uint4 meta; };
    struct Parameters { float4 size; float4 tone; uint4 count; };
    kernel void choose(device const Cell *cells [[buffer(0)]], device const uint *candidates [[buffer(1)]],
                       device uint *selected [[buffer(2)]], device const float *coverage [[buffer(3)]],
                       constant Parameters &p [[buffer(4)]],device float *tones [[buffer(5)]], uint i [[thread_position_in_grid]]) {
        if(i>=p.count.x) return;
        Cell c=cells[i];
        float v=p.count.y==0 ? c.tone.x : clamp((c.tone.x-p.size.z)/max(0.000001f,p.size.w-p.size.z),0.f,1.f);
        if(p.count.y==2) v=v*v*(3.f-2.f*v);
        float k=p.tone.w>0 ? v : 1.f-v;
        k=pow(clamp((k-0.5f)*p.tone.x+0.5f+(p.tone.w>0 ? 1.f : -1.f)*p.tone.y*0.5f,0.f,1.f),1.f/max(0.01f,p.tone.z));
        // CPU uses Double; protect only decision boundaries against Float/fast-math
        // rounding. Interior choices are made independently by this kernel.
        uint n=c.selection.z, q=0, rule=c.selection.x; bool boundary=false;
        if(rule==0) {float pos=k*float(n-1);q=min(n-1,uint(floor(pos+0.5f)));boundary=abs(fract(pos)-0.5f)<0.0001f;}
        else if(rule==1) {q=k<0.06f ? 0 : 1;boundary=abs(k-0.06f)<0.00001f;}
        else if(rule==2) {float t=float((c.info.y*7)%17)/17.f;q=k<0.08f ? 0 : t<k ? 2 : 1;boundary=abs(k-0.08f)<0.00001f || abs(k-t)<0.00001f;}
        else if(rule==3) {
            float hi=0;for(uint j=0;j<p.count.z;j++) hi=max(hi,coverage[j]);
            float target=k*hi,best=INFINITY,second=INFINITY;
            for(uint j=0;j<n;j++) {float error=abs(coverage[j]-target);if(error<best){second=best;best=error;q=j;}else{second=min(second,error);}}
            boundary=abs(second-best)<0.00001f;
        } else {q=c.tone.z<0.035f && k<0.08f ? 0 : 1;boundary=abs(k-0.08f)<0.00001f;}
        boundary=boundary || abs(k-c.tone.y)>0.000001f;
        selected[i]=boundary ? c.selection.w : candidates[c.selection.y+q];
        tones[i]=k;
    }
    struct GeometrySource {float4 field;float4 patches0;float4 patches1;};
    struct GeometryAux {float4 colour;uint4 data;};
    struct GeometryParameters {float4 size;float4 tone;uint4 grid;float4 levels;float4 foreground;float4 paper;};
    struct Builder {
        device Mark *marks;device float2 *polygons;
        uint slot,point;float4 colour;float alpha;
        void add(float2 centre,float2 halfSize,float kind,float opacity,float4 ink) {
            if(slot>=8) return;
            Mark m;m.rect=float4(centre,halfSize);m.uv=0;m.colour=ink;m.shape=float4(kind,0,opacity,0);m.meta=uint4(0,0xffffffffu,0,0);marks[slot++]=m;
        }
        void dot(float2 centre,float radius) {if(radius>0.1f)add(centre,float2(radius),1,alpha,colour);}
        void rect(float x,float y,float w,float h) {add(float2(x+w/2,y+h/2),float2(w,h)/2,2,alpha,colour);}
        void line(thread float2 *pts,uint n,float width) {
            float2 left[20],right[20];uint nl=0,nr=0;
            for(uint j=0;j<n;j++) {
                float2 before=j==0 ? pts[1]-pts[0] : pts[j]-pts[j-1];before/=max(0.00001f,length(before));
                float2 after=j==n-1 ? before : pts[j+1]-pts[j];after/=max(0.00001f,length(after));
                float2 n0=float2(-before.y,before.x),n1=float2(-after.y,after.x),miter=n0+n1;miter/=max(0.00001f,length(miter));
                float denominator=metal::dot(miter,n1),distance=abs(denominator)>0.00001f ? width/2/denominator : width/2;
                if(abs(distance)<=width*5) {left[nl++]=pts[j]+miter*distance;right[nr++]=pts[j]-miter*distance;}
                else {left[nl++]=pts[j]+n0*width/2;left[nl++]=pts[j]+n1*width/2;right[nr++]=pts[j]-n0*width/2;right[nr++]=pts[j]-n1*width/2;}
            }
            float2 lo=INFINITY,hi=-INFINITY;
            for(uint j=0;j<nl;j++){lo=min(lo,left[j]);hi=max(hi,left[j]);}
            for(uint j=0;j<nr;j++){lo=min(lo,right[j]);hi=max(hi,right[j]);}
            float2 centre=(lo+hi)/2;uint base=point;
            for(uint j=0;j<nl;j++)polygons[point++]=left[j]-centre;
            for(uint j=0;j<nr;j++)polygons[point++]=right[nr-1-j]-centre;
            add(centre,(hi-lo)/2,4,alpha,colour);marks[slot-1].meta.z=base;marks[slot-1].meta.w=nl+nr;
        }
        void segment(float2 a,float2 b,float width) {float2 pts[2]={a,b};line(pts,2,width);}
    };
    float cellNoise(uint x,uint y,uint seed) {uint v=x*374761393u+y*668265263u+seed*982451653u;v=(v^(v>>13))*1274126177u;return float(v^(v>>16))/4294967296.f;}
    kernel void prepareGeometry(device const GeometrySource *source [[buffer(0)]],device const GeometryAux *aux [[buffer(1)]],device Mark *marks [[buffer(2)]],device float2 *polygons [[buffer(3)]],device uint *selected [[buffer(4)]],constant GeometryParameters &p [[buffer(5)]],uint i [[thread_position_in_grid]]) {
        if(i>=p.grid.x*p.grid.y)return;
        GeometrySource s=source[i];GeometryAux a=aux[i];uint kind=p.grid.z,x=i%p.grid.x,y=i/p.grid.x;
        float v=p.levels.z==0 ? s.field.x : clamp((s.field.x-p.levels.x)/max(0.000001f,p.levels.y-p.levels.x),0.f,1.f);
        if(p.levels.z==2)v=v*v*(3-2*v);
        float k=p.tone.w>0 ? v : 1-v;
        k=pow(clamp((k-0.5f)*p.tone.x+0.5f+(p.tone.w>0 ? 1.f : -1.f)*p.tone.y*0.5f,0.f,1.f),1/max(0.01f,p.tone.z));
        float pos=k*float(p.grid.w-1);uint q=min(p.grid.w-1,uint(floor(pos+0.5f)));
        // CPU reference only resolves exact Double/Float ramp midpoints.
        if(kind==5 || kind==6)selected[i]=abs(k-0.06f)<0.00001f ? a.data.z : k<0.06f ? 32 : a.data.w;
        else selected[i]=abs(fract(pos)-0.5f)<0.0001f ? a.data.z : q;
        uint symbol=selected[i];
        Builder b;b.marks=marks+i*8;b.polygons=polygons;b.slot=0;b.point=i*64;b.colour=a.colour;
        b.alpha=(kind>=5 && kind!=8 && kind!=15 && kind!=16) ? k : 1;
        for(uint j=0;j<8;j++) {Mark m;m.rect=0;m.uv=0;m.colour=0;m.shape=float4(2,0,0,0);m.meta=uint4(0,0xffffffffu,0,0);b.marks[j]=m;}
        if(a.data.y)return;
        float c=p.size.z,X=float(x)*c,Y=float(p.grid.y-1-y)*c*2,cx=X+c/2,cy=Y+c;
        if(kind<5) {
            uint nx=kind==1 ? 1 : 2,ny=kind<=2 ? 2 : kind==3 ? 3 : 4;
            const float bayer[16]={0.f/16,8.f/16,2.f/16,10.f/16,12.f/16,4.f/16,14.f/16,6.f/16,3.f/16,11.f/16,1.f/16,9.f/16,15.f/16,7.f/16,13.f/16,5.f/16};
            for(uint sy=0;sy<ny;sy++)for(uint sx=0;sx<nx;sx++) {
                uint j=sy*nx+sx;float patch=j<4 ? s.patches0[j] : s.patches1[j-4];
                bool filled=a.data.x!=0xffffffffu ? (a.data.x & (1u<<j))!=0 : (patch<0 ? k : patch)>(bayer[((y*ny+sy)&3)*4+((x*nx+sx)&3)]+0.5f/16);
                if(filled)b.rect(X+float(sx)*c/float(nx),Y+float(ny-1-sy)*c*2/float(ny),c/float(nx)+0.2f,c*2/float(ny)+0.2f);
            }
        } else if(kind==5) {
            uint bits=symbol>=0x2800 && symbol<=0x28ff ? symbol-0x2800 : 0;
            for(uint j=0;j<6;j++)if(bits&(1u<<j))b.dot(float2(X+c*(j<3 ? 0.25f : 0.75f),Y+c*(1.65f-float(j%3)*0.65f)),c*(0.17f+0.19f*k));
        } else if(kind==6) {
            for(int j=-1;j<=1;j++) {float yy=cy+c*float(j)*0.65f;if(symbol==46)b.dot(float2(cx,yy),c*(0.15f+0.3f*k));else if(symbol==45)b.segment(float2(X,yy),float2(X+c,yy),c*(0.12f+0.45f*k));}
        } else if(kind==7) {b.dot(float2(cx,cy-c*0.5f),sqrt(k)*c*0.71f);b.dot(float2(cx,cy+c*0.5f),sqrt(k)*c*0.71f);}
        else if(kind==8) {for(uint sy=0;sy<2;sy++)if(k>cellNoise(x,y*2+sy,97))b.dot(float2(X+c*(sy==0 ? 0.3f : 0.7f),Y+c*(0.5f+float(sy))),c*0.55f);}
        else if(kind==9 && k>0.08f) {float r=sqrt(k)*c*0.55f;b.add(float2(cx,cy),float2(r,r*1.9f),1,k,b.colour);b.add(float2(cx-c*0.1f,cy+c*0.19f),float2(c*0.08f,c*0.08f*1.9f),1,k,p.paper);}
        else if(kind==10) {b.alpha=k*0.85f;b.dot(float2(X+c*0.4f,Y+c*0.55f),sqrt(k)*c*0.75f);b.dot(float2(X+c*0.62f,Y+c*1.4f),sqrt(k)*c*0.75f);}
        else if((kind==11 || kind==12) && k>0.03f) {
            float width=c*(0.08f+0.32f*k);b.segment(float2(X,Y),float2(X+c,Y+c*2),width);
            if(k>0.32f || kind==12)b.segment(float2(X,Y+c*2),float2(X+c,Y),width);
            if(k>0.6f)b.segment(float2(X,cy),float2(X+c,cy),width);
            if(k>0.8f && kind==11)b.segment(float2(cx,Y),float2(cx,Y+c*2),width);
        } else if(kind==13 && k>0.08f)b.segment(float2(X,cy+k*c),float2(X+c,cy-k*c),max(0.4f,c*k*1.1f));
        else if((kind==14 && k>0.08f) || (kind==15 && k>0.05f)) {
            float angle=(kind==14 || s.field.y>0.12f) ? atan2(s.field.w,s.field.z)+M_PI_F/2 : 0;
            float l=c*(kind==14 ? 0.3f+k : 1.24f);float2 d=float2(cos(angle),sin(angle))*l;
            b.segment(float2(cx,cy)-d,float2(cx,cy)+d,kind==14 ? max(0.4f,c*k*1.1f) : max(0.35f,k*c*0.55f));
        } else if(kind==16 && k>0.28f) {float h=c*2*min(1.f,0.2f+0.85f*(k-0.28f)/0.72f);b.rect(X,cy-h/2,c+0.4f,h);}
        else if((kind==17 || kind==18) && k>0.03f) {
            float2 pts[9];for(uint j=0;j<=8;j++){float px=X+c*float(j)/8;pts[j]=float2(px,cy+sin(px*M_PI_F*2/(c*2.2f))*c*0.96f*k);}
            b.line(pts,9,max(0.4f,c*(0.04f+k*0.85f)));
            if(kind==18)b.segment(float2(cx,Y),float2(cx,Y+c*2),c*k*0.7f);
        }
    }

    struct Out {
        float4 position [[position]];
        float2 local; float2 uv; float4 colour;
        float4 shape [[flat]]; float2 halfSize [[flat]]; uint2 polygon [[flat]];
    };
    vertex Out quadVertex(uint vid [[vertex_id]],uint instance [[instance_id]],
                    device const Mark *marks [[buffer(0)]],device const Cell *cells [[buffer(1)]],
                    device const uint *selected [[buffer(2)]],device const uint *candidates [[buffer(3)]],
                    device const uint *lookup [[buffer(4)]],device const float4 *rects [[buffer(5)]],
                    constant Parameters &p [[buffer(6)]],device const float *tones [[buffer(7)]]) {
        const float2 points[6]={float2(-1,-1),float2(1,-1),float2(-1,1),float2(-1,1),float2(1,-1),float2(1,1)};
        Mark m=marks[instance];float4 uv=m.uv;
        float k=m.shape.w==0.f ? 0.f : tones[m.meta.x];
        if(m.shape.w==1.f) m.shape.z*=k;
        else if(m.shape.w==2.f) m.shape.z*=0.1f+0.9f*k;
        if(m.shape.x==0 && m.meta.y!=0xffffffffu){
            Cell c=cells[m.meta.x];uint q=0;
            for(uint j=0;j<c.selection.z;j++) if(candidates[c.selection.y+j]==selected[m.meta.x]){q=j;break;}
            uv=rects[lookup[m.meta.y+q]];
        }
        float2 halfSize=m.rect.zw;
        float2 corner=points[vid];
        // One-pixel fringe for analytic coverage. Atlas has its own transparent padding.
        float2 local=corner*(halfSize+(m.shape.x==0 ? 0.f : 1.f));
        float sn=sin(m.shape.y),cs=cos(m.shape.y);
        float2 xy=m.rect.xy+float2(cs*local.x-sn*local.y,sn*local.x+cs*local.y);
        Out o;o.position=float4(xy.x/p.size.x*2.f-1.f,xy.y/p.size.y*2.f-1.f,0,1);
        o.local=local;o.halfSize=halfSize;o.uv=uv.xy+float2((corner.x+1.f)*0.5f,(1.f-corner.y)*0.5f)*uv.zw;
        o.colour=m.colour;o.shape=m.shape;o.polygon=m.meta.zw;return o;
    }
    fragment float4 ink(Out in [[stage_in]],texture2d<float> atlas [[texture(0)]],device const float2 *points [[buffer(0)]]) {
        constexpr sampler sample(coord::normalized,address::clamp_to_edge,filter::nearest);
        float coverage;
        if(in.shape.x==0) coverage=atlas.sample(sample,in.uv).r;
        else {
            float d;
            if(in.shape.x==4){
                float dist=INFINITY;int winding=0;uint n=in.polygon.y,start=in.polygon.x;
                for(uint i=0,j=n-1;i<n;j=i++){
                    float2 a=points[start+j],b=points[start+i],edge=b-a,w=in.local-a;
                    float2 nearest=w-edge*clamp(dot(w,edge)/max(dot(edge,edge),0.000001f),0.f,1.f);
                    dist=min(dist,length(nearest));
                    float cross=edge.x*w.y-edge.y*w.x;
                    if(a.y<=in.local.y && b.y>in.local.y && cross>0.f) winding++;
                    else if(a.y>in.local.y && b.y<=in.local.y && cross<0.f) winding--;
                }
                d=winding!=0 ? -dist : dist;
            }
            else if(in.shape.x==1){float2 q=in.local/max(in.halfSize,float2(0.0001));float len=length(q);float gradient=length(q/max(in.halfSize,float2(0.0001)))/max(len,0.0001f);d=(len-1.f)/max(gradient,0.0001f);}
            else {float2 q=abs(in.local)-in.halfSize;d=length(max(q,0.f))+min(max(q.x,q.y),0.f);}
            coverage=clamp(0.5f-d,0.f,1.f);
        }
        float a=coverage*in.shape.z*in.colour.a;
        return float4(in.colour.rgb*a,a);
    }
    """
}
