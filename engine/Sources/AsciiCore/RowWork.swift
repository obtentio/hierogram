import Foundation
import CoreGraphics

/// Work is partitioned into a small number of contiguous bands. Each mutable
/// buffer is borrowed once; workers only write their own disjoint elements.
enum RowWork {
    /// The one sampler: draws `img` into a w x h sRGB premultiplied RGBA buffer.
    /// `white` starts from opaque white paper; `smooth: false` = nearest neighbour.
    static func rgba(_ img: CGImage, _ w: Int, _ h: Int, white: Bool = false, smooth: Bool = true) -> [UInt8]? {
        var px = [UInt8](repeating: white ? 255 : 0, count: w * h * 4)
        let drawn = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            if white { ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h)) }
            ctx.interpolationQuality = smooth ? .high : .none
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? px : nil
    }
    static func bands(_ count: Int, _ body: (Range<Int>) -> Void) {
        guard count > 0 else { return }
        let workers = min(8, max(1, ProcessInfo.processInfo.activeProcessorCount), count)
        if count < 32 || workers == 1 { body(0..<count); return }
        DispatchQueue.concurrentPerform(iterations: workers) { band in
            body((band * count / workers)..<((band + 1) * count / workers))
        }
    }
    static func map<T>(_ count: Int, _ body: (Int) -> T) -> [T] {
        guard count > 0 else {return []}
        let p = UnsafeMutablePointer<T>.allocate(capacity:count)
        defer { p.deinitialize(count:count); p.deallocate() }
        bands(count) { range in for i in range {p.advanced(by:i).initialize(to:body(i))} }
        return Array(UnsafeBufferPointer(start:p,count:count))
    }
}

/// Strongly retains immutable source images so pointer identities cannot be reused
/// while cached. Crop, orientation, mask and cutout operations produce new images.
/// LRU is bounded by both byte cost and entry count. No lock is held during work.
final class SamplingCache: @unchecked Sendable {
    static let shared = SamplingCache()
    struct Key: Hashable {
        let image: ObjectIdentifier
        let stage: String
        let values: [Double]
        init(_ image: CGImage, _ stage: String, _ values: [Double]) {
            self.image=ObjectIdentifier(image);self.stage=stage;self.values=values
        }
    }
    private struct Entry {let source:CGImage;let value:Any;let bytes:Int}
    private let lock=NSLock()
    private var entries=[Key:Entry](),order=[Key]()
    private var bytes=0
    let byteLimit=96*1024*1024, entryLimit=8
    func value<T>(for key:Key) -> T? {
        lock.lock();defer {lock.unlock()}
        guard let entry=entries[key] else {return nil}
        order.removeAll {$0==key};order.append(key)
        return entry.value as? T
    }
    func insert<T>(_ value:T, image:CGImage, key:Key, cost:Int) {
        // Conservatively charge the retained source for each entry as well.
        let cost=cost+image.bytesPerRow*image.height
        guard cost<=byteLimit else {return}
        lock.lock();defer {lock.unlock()}
        if let old=entries.removeValue(forKey:key) {bytes-=old.bytes}
        order.removeAll {$0==key}
        entries[key]=Entry(source:image,value:value,bytes:cost);order.append(key);bytes+=cost
        while bytes>byteLimit || entries.count>entryLimit {
            let first=order.removeFirst();bytes-=entries.removeValue(forKey:first)!.bytes
        }
    }
    func removeAll() {lock.lock();defer {lock.unlock()};entries.removeAll();order.removeAll();bytes=0}
    var usage:(entries:Int,bytes:Int) {lock.lock();defer {lock.unlock()};return(entries.count,bytes)}
}
