import CoreGraphics
import Foundation

/// Big-endian baseline TIFF with Photoshop ImageSourceData (tag 37724).
/// Layer records follow Adobe's Photoshop File Formats Specification:
/// https://www.adobe.com/devnet-apps/photoshop/fileformatashtml/
public enum LayeredTIFF {
    public static func encode(photo: CGImage, mask: CGImage, preview: CGImage) -> Data? {
        let w = photo.width, h = photo.height, n = w*h
        guard w == mask.width, h == mask.height, w == preview.width, h == preview.height,
              w > 0, h > 0, n < 100_000_000 else { return nil }
        let p = CutoutFinish.rgba(photo,width:w,height:h)
        let m = CutoutFinish.rgba(mask,width:w,height:h)
        let merged = CutoutFinish.rgba(preview,width:w,height:h)
        func be(_ value: Int, _ bytes: Int = 4) -> Data {
            Data((0..<bytes).reversed().map { UInt8(truncatingIfNeeded: value >> ($0*8)) })
        }
        func channel(_ c: Int, _ mask: Bool = false) -> Data {
            var d = Data([0,0]) // raw, uncompressed planar samples
            for i in 0..<n {
                if mask { d.append(m[i*4]) }
                else {
                    let a = Int(p[i*4+3]); d.append(UInt8(min(255,a > 0 ? Int(p[i*4+c])*255/a : 0)))
                }
            }
            return d
        }
        // A hidden original and a visible photo with an editable user mask.
        var records = Data(), planes = Data()
        for (name, masked) in [("Subject",true),("Original",false)] {
            for v in [0,0,h,w] { records.append(be(v)) }
            let ids = masked ? [0,1,2,-2] : [0,1,2]
            records.append(be(ids.count,2))
            for id in ids { records.append(be(id,2)); records.append(be(n+2)); planes.append(channel(max(0,id),id == -2)) }
            records.append(Data("8BIMnorm".utf8)); records.append(contentsOf:[255,0,masked ? 0 : 2,0])
            var extra = Data()
            if masked {
                extra.append(be(20))
                for v in [0,0,h,w] { extra.append(be(v)) }
                extra.append(contentsOf:[0,0,0,0])
            } else { extra.append(be(0)) }
            extra.append(be(0)) // default blending ranges
            var pascal = Data([UInt8(name.utf8.count)]); pascal.append(Data(name.utf8))
            while pascal.count % 4 != 0 { pascal.append(0) }
            extra.append(pascal); records.append(be(extra.count)); records.append(extra)
        }
        var layers = be(2,2); layers.append(records); layers.append(planes)
        while layers.count % 4 != 0 { layers.append(0) }
        var source = Data("Adobe Photoshop Document Data Block\0".utf8)
        source.append(Data("8BIMLayr".utf8)); source.append(be(layers.count)); source.append(layers)
        // One chunky RGBA strip for readers that ignore Photoshop layer metadata.
        let tags = 12, ifdSize = 2+tags*12+4, bitsOffset = 8+ifdSize
        let pixelsOffset = bitsOffset+8, sourceOffset = pixelsOffset+n*4
        var out = Data([0x4d,0x4d,0,42]); out.append(be(8)); out.append(be(tags,2))
        func tag(_ id: Int, _ type: Int, _ count: Int, _ value: Int) {
            out.append(be(id,2)); out.append(be(type,2)); out.append(be(count))
            if type == 3 && count == 1 { out.append(be(value,2)); out.append(be(0,2)) }
            else { out.append(be(value)) }
        }
        tag(256,4,1,w); tag(257,4,1,h); tag(258,3,4,bitsOffset); tag(259,3,1,1)
        tag(262,3,1,2); tag(273,4,1,pixelsOffset); tag(277,3,1,4); tag(278,4,1,h)
        tag(279,4,1,n*4); tag(284,3,1,1); tag(338,3,1,1); tag(37724,7,source.count,sourceOffset)
        out.append(be(0)); for _ in 0..<4 { out.append(be(8,2)) }
        out.append(contentsOf:merged); out.append(source)
        return out
    }
}
