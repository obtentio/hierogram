import Foundation
import CoreGraphics
import CoreImage
import ImageIO

extension Converter {
    static func srgbToLinear(_ x: Double) -> Double {
        x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }
    static func linearToSrgb(_ x: Double) -> Double {
        let v = min(max(x, 0), 1)
        return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    /// Load an image file as linear-light luminance, resampled to the
    /// hi-res sampling grid (cols*subW x rows*subH floats).
    /// weights: per-channel luminance weights (F5 channel mix).
    /// paper: luminance that transparent pixels composite over (F5 alpha).
    /// unsharp: amount of unsharp masking on the sampling grid (F5).
    /// Read a source's EXIF orientation (1 = as stored).
    public static func exifOrientation(_ src: CGImageSource, index: Int = 0) -> Int32 {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any],
              let o = props[kCGImagePropertyOrientation] as? NSNumber else { return 1 }
        return o.int32Value
    }

    /// Bake EXIF orientation into the pixels. ImageIO hands back the
    /// stored pixel order untouched, so without this an iPhone photo
    /// converts sideways (proven: a 200x100 file tagged orientation 6
    /// converted at landscape rows). CoreImage owns the 8-case table.
    public static func oriented(_ img: CGImage, orientation: Int32) -> CGImage {
        if orientation == 1 { return img }
        let ci = CIImage(cgImage: img).oriented(forExifOrientation: orientation)
        guard let out = CIContext().createCGImage(ci, from: ci.extent) else { return img }
        return out
    }

    /// Decode and EXIF-orient an image once (SourceNode cache for live preview).
    public static func loadOrientedImage(url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return oriented(raw, orientation: exifOrientation(src))
    }

    static func loadLinearGrid(url: URL, cols: Int, aspect: Double,
                               weights: (r: Double, g: Double, b: Double) = (0.2126, 0.7152, 0.0722),
                               paper: Double = 0,
                               unsharp: Float = 0,
                               invert: Bool = false) -> (grid: [Float], rows: Int)? {
        guard let img = loadOrientedImage(url: url) else { return nil }
        return loadLinearGrid(image: img, cols: cols, aspect: aspect,
                              weights: weights, paper: paper, unsharp: unsharp, invert: invert)
    }

    /// Direct cell-resolution sampling for tone-only high-res grids: skips
    /// allocating a 10x20 subgrid (200x less memory & resample work at 300x200+).
    static func loadCellMeans(image img: CGImage, cols: Int, aspect: Double,
                              weights: (r: Double, g: Double, b: Double) = (0.2126, 0.7152, 0.0722),
                              paper: Double = 0,
                              invert: Bool = false) -> (means: [Float], rows: Int)? {
        let w = img.width, h = img.height
        let rows = max(1, Int((Double(cols) * (Double(h) / Double(w)) / aspect).rounded()))
        let key=SamplingCache.Key(img,"cell",[Double(cols),aspect,weights.r,weights.g,weights.b,paper])
        if let cached:[Float]=SamplingCache.shared.value(for:key) {
            return (invert ? RowWork.map(cached.count) {1-cached[$0]} : cached,rows)
        }
        guard let px = RowWork.rgba(img, cols, rows) else { return nil }
        let means = linearSamples(px, count: cols * rows, weights: weights, paper: paper)
        SamplingCache.shared.insert(means,image:img,key:key,cost:means.count*4)
        return (invert ? RowWork.map(means.count) {1-means[$0]} : means, rows)
    }

    static func loadLinearGrid(image img: CGImage, cols: Int, aspect: Double,
                               weights: (r: Double, g: Double, b: Double) = (0.2126, 0.7152, 0.0722),
                               paper: Double = 0,
                               unsharp: Float = 0,
                               invert: Bool = false) -> (grid: [Float], rows: Int)? {
        let w = img.width, h = img.height
        let rows = max(1, Int((Double(cols) * (Double(h) / Double(w)) / aspect).rounded()))
        let gw = cols * GlyphDictionary.subW, gh = rows * GlyphDictionary.subH
        let key = SamplingCache.Key(img,"linear",[Double(cols),aspect,weights.r,weights.g,weights.b,paper])
        if var cached: [Float] = SamplingCache.shared.value(for:key) {
            if invert { cached = RowWork.map(cached.count) { 1-cached[$0] } }
            if unsharp > 0 {cached=unsharpMask(cached,width:gw,height:gh,amount:unsharp)}
            return (cached,rows)
        }
        guard let px = RowWork.rgba(img, gw, gh) else { return nil }
        var grid = linearSamples(px, count: gw * gh, weights: weights, paper: paper)
        SamplingCache.shared.insert(grid,image:img,key:key,cost:grid.count*4)
        // Source polarity: invert before any sharpening, so the negative
        // is what every later stage sees. For binary dialects this is an
        // exact ink/paper swap (proven by test); for letters it is a new
        // source, not a colour swap - the gamut is asymmetric.
        if invert {grid=RowWork.map(grid.count) {1-grid[$0]}}
        if unsharp > 0 {
            grid = unsharpMask(grid, width: gw, height: gh, amount: unsharp)
        }
        return (grid, rows)
    }

    static func linearSamples(_ px: [UInt8], count: Int,
                              weights: (r: Double, g: Double, b: Double), paper: Double) -> [Float] {
        let wsum = weights.r + weights.g + weights.b
        return RowWork.map(count) { i in
            let a = Double(px[i * 4 + 3]) / 255
            let r = Double(px[i * 4]) / 255, g = Double(px[i * 4 + 1]) / 255, b = Double(px[i * 4 + 2]) / 255
            // Premultiplied storage: unpremultiply, mix channels, then
            // composite over the paper colour by remaining transparency.
            let lum = a > 0.001
                ? (weights.r * (r / a) + weights.g * (g / a) + weights.b * (b / a)) / wsum
                : 0
            return Float(srgbToLinear(min(max(lum * a + paper * (1 - a), 0), 1)))
        }
    }

    /// grid + amount * (grid - boxBlur(grid, radius 2)).
    static func unsharpMask(_ grid: [Float], width: Int, height: Int, amount: Float) -> [Float] {
        let radius = 2
        let blur: [Float] = RowWork.map(grid.count) { i in
                let y=i/width,x=i%width
                var sum: Float = 0, count: Float = 0
                for dy in -radius...radius {
                    let yy = min(max(y + dy, 0), height - 1)
                    for dx in -radius...radius {
                        let xx = min(max(x + dx, 0), width - 1)
                        sum += grid[yy * width + xx]
                        count += 1
                    }
                }
                return sum / count
        }
        return RowWork.map(grid.count) {grid[$0]+amount*(grid[$0]-blur[$0])}
    }
}
