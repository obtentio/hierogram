import Foundation
import CoreGraphics

/// Serializes model handles; cache access and inference never run on the UI thread.
public final class PhotoInference: @unchecked Sendable {
    public static let shared = PhotoInference()
    private let lock = NSLock()
    public let slots: ModelSlots
    public let cache: PhotoResultCache
    private var subject: (String,CoreMLMatting)?
    private var bundled: CoreMLMatting?
    private let bundledURL: URL?
    private var depth: (String,DepthModel)?
    public init(slots:ModelSlots = ModelSlots(),cache:PhotoResultCache = .shared,bundledURL:URL? = nil) { self.slots=slots; self.cache=cache; self.bundledURL=bundledURL }
    public func mask(image:CGImage,photo:String,engine:String,boost:Bool = false,focus:CGRect? = nil) throws -> (CGImage,CGImage?) {
        // Vision must never wait for Core ML compilation, warmup, or depth inference.
        if engine == "Vision" {
            let key = PhotoResultCache.key(photo:photo,engine:engine,model:"apple-vision-v1",options:"\(boost)|\(focus?.debugDescription ?? "")")
            if let mask = cache.image(for:key) { return (mask,nil) }
            guard let a = SubjectIsolate.analyze(image:image,boost:boost),
                  let mask = a.softMask(for:Set(a.instanceIDs)) else { throw ModelRefusal("No foreground objects detected.") }
            cache.insert(mask,for:key)
            return (mask,nil)
        }
        lock.lock(); defer { lock.unlock() }
        return try maskLocked(image:image,photo:photo,engine:engine,boost:boost,focus:focus)
    }
    private func maskLocked(image:CGImage,photo:String,engine:String,boost:Bool,focus:CGRect?) throws -> (CGImage,CGImage?) {
        var identity="apple-vision-v1"
        var model:CoreMLMatting?
        if engine == "RMBG" || engine == "Vote" {
            guard let url=try slots.verifiedURL(.subject),let record=slots.record(.subject) else { throw ModelRefusal("Load an RMBG/BiRefNet model into Subject first.") }
            identity=record.compiledHash
            if subject?.0 != identity { subject=(identity,try CoreMLMatting(compiledURL:url)) }
            model=subject?.1
        }
        if engine == "BiRefNet" || engine == "Vote" {
            guard let url=bundledURL ?? CoreMLMatting.discoverModelURL() else { throw ModelRefusal("Bundled BiRefNet model is missing.") }
            let digest=try ModelHash.file(url)
            identity += digest
            if bundled == nil { bundled=try CoreMLMatting(compiledURL:url) }
            if engine == "BiRefNet" { model=bundled }
        }
        let key=PhotoResultCache.key(photo:photo,engine:engine,model:identity,options:"\(boost)|\(focus?.debugDescription ?? "")")
        if let m=cache.image(for:key), engine != "Vote" { return (m,nil) }
        if engine == "Vote",let m=cache.image(for:key),let d=cache.image(for:key+"-doubt") { return (m,d) }
        let mask:CGImage
        var doubt:CGImage?
        if engine == "Vote" {
            let a=try maskLocked(image:image,photo:photo,engine:"Vision",boost:boost,focus:focus).0
            let b=try maskLocked(image:image,photo:photo,engine:"BiRefNet",boost:boost,focus:focus).0
            let c=try maskLocked(image:image,photo:photo,engine:"RMBG",boost:boost,focus:focus).0
            guard let v=MaskVote.combine([a,b,c],width:image.width,height:image.height) else { throw ModelRefusal("Vote could not combine three masks.") }
            mask=v.mask; doubt=v.doubt
        } else if let model {
            guard let m=model.predictMask(for:image,boost:boost,focusRect:focus) else { throw ModelRefusal("\(engine) could not generate a mask.") }; mask=m
        } else {
            guard let a=SubjectIsolate.analyze(image:image,boost:boost),let m=a.softMask(for:Set(a.instanceIDs)) else { throw ModelRefusal("No foreground objects detected.") }; mask=m
        }
        cache.insert(mask,for:key)
        if let doubt { cache.insert(doubt,for:key+"-doubt") }
        return (mask,doubt)
    }
    /// Called on a background-priority worker once at launch. No download, no UI wait.
    public func warmSubject() {
        lock.lock(); defer { lock.unlock() }
        if let url = try? slots.verifiedURL(.subject), let record = slots.record(.subject),
           let model = try? CoreMLMatting(compiledURL:url) {
            subject = (record.compiledHash,model)
            if let image = Self.warmImage() { _ = model.predictMask(for:image) }
        } else if let model = CoreMLMatting.loadAvailable() {
            bundled = model
            if let image = Self.warmImage() { _ = model.predictMask(for:image) }
        }
    }
    private static func warmImage() -> CGImage? {
        CGContext(data:nil,width:32,height:32,bitsPerComponent:8,bytesPerRow:128,
                  space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }
    public func depthMap(image:CGImage,photo:String) throws -> CGImage {
        lock.lock(); defer { lock.unlock() }
        guard let url=try slots.verifiedURL(.depth),let record=slots.record(.depth) else { throw ModelRefusal("Load a Depth model first.") }
        let key=PhotoResultCache.key(photo:photo,engine:"Depth",model:record.compiledHash)
        if let m=cache.image(for:key) { return m }
        if depth?.0 != record.compiledHash { depth=(record.compiledHash,try DepthModel(compiledURL:url)) }
        let m=try depth!.1.predict(image); cache.insert(m,for:key); return m
    }
}
