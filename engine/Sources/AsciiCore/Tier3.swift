import CoreGraphics
import Foundation
import ImageIO

/// F10 - word mode: the letters of a word become the ink. Tone chooses
/// WHERE ink goes; the word flows across the inked cells in reading
/// order, cycling. (real-ascii's word_art, re-derived for a fixed grid;
/// proportional packing belongs to variable-advance renderers and is
/// out of scope here, stated plainly.)
public enum WordMode {
    public static func convert(url: URL, cols: Int, word: String, dic: GlyphDictionary,
                               inkCutoff: Float = 0.10, aspectOverride: Double? = nil) -> [String]? {
        guard let img = Converter.loadOrientedImage(url: url) else { return nil }
        return convert(image: img, cols: cols, word: word, dic: dic,
                       inkCutoff: inkCutoff, aspectOverride: aspectOverride)
    }

    public static func convert(image img: CGImage, cols: Int, word: String, dic: GlyphDictionary,
                               inkCutoff: Float = 0.10, aspectOverride: Double? = nil) -> [String]? {
        let letters = Array(TextHygiene.sanitize(word: word).filter { !$0.isWhitespace })
        guard !letters.isEmpty,
              let (res, _) = Converter.convertDetailed(image: img, cols: cols, mode: .tone, dic: dic,
                                                       aspectOverride: aspectOverride) else { return nil }
        var li = 0
        var lines: [String] = []
        for r in 0..<res.rows {
            var line = ""
            for c in 0..<cols {
                let g = res.chosen[r * cols + c]
                if dic.ink[g] > inkCutoff {
                    line.append(letters[li % letters.count])
                    li += 1
                } else {
                    line.append(" ")
                }
            }
            lines.append(line)
        }
        return lines
    }
}

/// F11 - bounded GIF: animated GIF in, animated ASCII GIF out.
/// The bound is the design: at most maxFrames frames. All frames share
/// ONE tone range (pooled percentiles), so brightness cannot flicker
/// between frames - the histogram-smoothing lesson from the field,
/// reduced to its honest core.
public enum GifConvert {
    public static func convert(url: URL, cols: Int, mode: ConvertMode, dic: GlyphDictionary,
                               maxFrames: Int = 30, colour: ColourMode? = nil,
                               renderFrame: ((CGImage) -> CGImage?)? = nil,
                               progress: ((Int, Int) -> Void)? = nil,
                               isCancelled: () -> Bool = { false }) -> Data? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let count = min(CGImageSourceGetCount(src), maxFrames)
        guard count > 0 else { return nil }
        var frames: [CGImage] = []
        var delays: [Double] = []
        for i in 0..<count {
            guard let img = CGImageSourceCreateImageAtIndex(src, i, nil) else { continue }
            frames.append(img)
            var delay = 0.1
            if let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any],
               let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any],
               let d = gif[kCGImagePropertyGIFDelayTime] as? Double {
                delay = max(d, 0.02)
            }
            delays.append(delay)
        }
        guard !frames.isEmpty else { return nil }

        // Pooled tone range: raw cell means from up to 5 sample frames.
        let sw = GlyphDictionary.subW, sh = GlyphDictionary.subH
        var pooled: [Float] = []
        let sampleIdx = Array(stride(from: 0, to: frames.count, by: max(1, frames.count / 5))).prefix(5)
        for idx in sampleIdx {
            guard let (grid, rows) = Converter.loadLinearGrid(image: frames[idx], cols: cols, aspect: dic.aspect) else { continue }
            let gw = cols * sw
            for r in 0..<rows {
                for c in 0..<cols {
                    var sum: Float = 0
                    for sy in 0..<sh {
                        let base = (r * sh + sy) * gw + c * sw
                        for sx in 0..<sw { sum += grid[base + sx] }
                    }
                    pooled.append(sum / Float(sw * sh))
                }
            }
        }
        var range: (lo: Float, hi: Float)?
        if !pooled.isEmpty {
            let sorted = pooled.sorted()
            range = (sorted[Int(0.02 * Double(pooled.count - 1))],
                     sorted[Int(0.995 * Double(pooled.count - 1))])
        }

        // Convert + render every frame.
        var rendered: [CGImage] = []
        var renderedDelays: [Double] = []
        for (i, frame) in frames.enumerated() {
            if isCancelled() { return nil }
            progress?(i, frames.count)
            if let renderFrame {
                if let image = renderFrame(frame) {rendered.append(image);renderedDelays.append(delays[i])}
                continue
            }
            guard let res = Converter.convert(image: frame, cols: cols, mode: mode, dic: dic, toneRange: range) else { continue }
            let png: Data?
            if let colour {
                let cells = ColourConverter.convert(image: frame, cols: cols, dic: dic, mode: colour, mono: res)
                png = cells.flatMap { Render.pngColour(cells: $0.cells, font: dic.font, pointSize: 10) }
            } else {
                png = Render.png(lines: res.lines, font: dic.font, pointSize: 10)
            }
            guard let png, let fsrc = CGImageSourceCreateWithData(png as CFData, nil),
                  let fimg = CGImageSourceCreateImageAtIndex(fsrc, 0, nil) else { continue }
            rendered.append(fimg)
            renderedDelays.append(delays[i])
        }
        if isCancelled() { return nil }
        progress?(frames.count, frames.count)
        guard !rendered.isEmpty else { return nil }

        // Write the animated GIF.
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "com.compuserve.gif" as CFString, rendered.count, nil) else { return nil }
        let fileProps: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
        for (i, fimg) in rendered.enumerated() {
            let frameProps: [CFString: Any] = [kCGImagePropertyGIFDictionary:
                [kCGImagePropertyGIFDelayTime: renderedDelays[i]]]
            CGImageDestinationAddImage(dest, fimg, frameProps as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
