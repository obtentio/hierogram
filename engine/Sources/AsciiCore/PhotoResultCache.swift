import Foundation
import CoreGraphics
import ImageIO

/// LRU in memory and on disk. Identity includes image bytes, model digest, and inference options.
public final class PhotoResultCache: @unchecked Sendable {
    public static let shared = PhotoResultCache()
    public let root: URL
    public let memoryLimit: Int
    public let diskLimit: Int
    private let lock = NSLock()
    private var entries: [String: (CGImage, Int)] = [:]
    private var order: [String] = []
    public init(root: URL = HierogramModels.support.appendingPathComponent("Cache"), memoryLimit: Int = 64*1024*1024, diskLimit: Int = 512*1024*1024) {
        self.root = root; self.memoryLimit = memoryLimit; self.diskLimit = diskLimit
    }
    public static func key(photo: String, engine: String, model: String, options: String = "") -> String {
        ModelHash.data((try? JSONEncoder().encode(["v2", photo, engine, model, options])) ?? Data())
    }
    public func image(for key: String) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        if let v = entries[key] { touch(key); return v.0 }
        let url = root.appendingPathComponent(key + ".png")
        guard let src = CGImageSourceCreateWithURL(url as CFURL,nil), let cg = CGImageSourceCreateImageAtIndex(src,0,nil) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate:Date()], ofItemAtPath:url.path)
        retain(cg, key)
        return cg
    }
    public func insert(_ image: CGImage, for key: String) {
        lock.lock(); defer { lock.unlock() }
        retain(image, key)
        let fm = FileManager.default
        try? fm.createDirectory(at:root,withIntermediateDirectories:true)
        if let data = CutoutFinish.png(image) { try? data.write(to:root.appendingPathComponent(key + ".png"),options:.atomic) }
        let files = ((try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.fileSizeKey,.contentModificationDateKey])) ?? []).filter { $0.pathExtension == "png" }
        let sorted = files.sorted { ((try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast) < ((try? $1.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        var size = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }
        for f in sorted where size > diskLimit { size -= (try? f.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0; try? fm.removeItem(at:f) }
    }
    private func touch(_ key: String) { order.removeAll { $0 == key }; order.append(key) }
    private func retain(_ image: CGImage, _ key: String) {
        entries[key] = (image,image.bytesPerRow*image.height); touch(key)
        while entries.values.reduce(0, { $0+$1.1 }) > memoryLimit, let first = order.first { entries.removeValue(forKey:first); order.removeFirst() }
    }
    public var memoryBytes: Int { lock.lock(); defer { lock.unlock() }; return entries.values.reduce(0) { $0+$1.1 } }
}
