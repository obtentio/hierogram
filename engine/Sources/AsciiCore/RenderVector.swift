import CoreGraphics
import CoreText
import Foundation

extension Render {
    static func hex(_ c: (r: UInt8, g: UInt8, b: UInt8)) -> String {
        String(format: "#%02X%02X%02X", c.r, c.g, c.b)
    }
    private static func svgText(_ text: String, x: String, y: CGFloat, fill: String? = nil) -> String {
        let colour = fill.map { " fill=\"\($0)\"" } ?? ""
        return "<text x=\"\(x)\" y=\"\(String(format: "%.2f", y))\"\(colour)>\(xmlEscape(text))</text>\n"
    }

    private static func svgLayout(_ font: CTFont, _ size: CGFloat, _ cols: Int, _ rows: Int)
        -> (CGSize, CGFloat, CGFloat, CGFloat, CGFloat) {
        let f = CTFontCreateCopyWithAttributes(font, size, nil, nil)
        let (adv, lineH) = fontMetrics(f)
        return (adv, lineH, CTFontGetAscent(f), adv.width * CGFloat(cols), lineH * CGFloat(rows))
    }
    private static func svgHeader(_ w: CGFloat, _ h: CGFloat) -> String {
        "<svg xmlns=\"http://www.w3.org/2000/svg\" "
            + "viewBox=\"0 0 \(String(format: "%.1f", w)) \(String(format: "%.1f", h))\" "
            + "width=\"\(Int(ceil(w)))\" height=\"\(Int(ceil(h)))\">\n"
    }
    private static func colourRunEnd(_ row: [ColourCell], _ start: Int, background: Bool) -> Int {
        let colour = background ? row[start].bg : row[start].fg
        var end = start + 1
        while end < row.count, (background ? row[end].bg : row[end].fg) == colour { end += 1 }
        return end
    }

    static func xmlEscape(_ s: String, quotes: Bool = true) -> String {
        let escaped = s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return quotes ? escaped.replacingOccurrences(of: "\"", with: "&quot;") : escaped
    }

    /// Vector SVG: crisp at billboard size for 300-500+ col posters.
    public static func svg(lines: [String], font: CTFont, pointSize: CGFloat = 14, dark: Bool = false) -> String {
        let cols = lines.map(\.count).max() ?? 0
        let (_, lineH, ascent, w, h) = svgLayout(font, pointSize, cols, lines.count)
        let bg = dark ? "#0D0D0D" : "#FFFFFF"
        let fg = dark ? "#FFFFFF" : "#000000"
        var out = svgHeader(w, h)
        out += "<rect width=\"100%\" height=\"100%\" fill=\"\(bg)\"/>\n"
        out += "<g font-family=\"'SF Mono',Menlo,monospace\" font-size=\"\(String(format: "%.1f", pointSize))\" fill=\"\(fg)\" xml:space=\"preserve\">\n"
        for (i, line) in lines.enumerated() {
            let y = lineH * CGFloat(i) + ascent
            out += svgText(line, x: "0", y: y)
        }
        out += "</g>\n</svg>\n"
        return out
    }

    /// Vector colour SVG: per-cell background rects + merged fg text runs.
    public static func svgColour(cells: [[ColourCell]], font: CTFont, pointSize: CGFloat = 14) -> String {
        guard let first = cells.first, !first.isEmpty else { return "" }
        let (adv, lineH, ascent, w, h) = svgLayout(font, pointSize, first.count, cells.count)
        var out = svgHeader(w, h)
        for (r, row) in cells.enumerated() {
            let y = lineH * CGFloat(r)
            var c = 0
            while c < row.count {
                let end = colourRunEnd(row, c, background: true)
                out += "<rect x=\"\(String(format: "%.2f", adv.width * CGFloat(c)))\" y=\"\(String(format: "%.2f", y))\" width=\"\(String(format: "%.2f", adv.width * CGFloat(end - c)))\" height=\"\(String(format: "%.2f", lineH + 0.5))\" fill=\"\(hex(row[c].bg))\"/>\n"
                c = end
            }
        }
        out += "<g font-family=\"'SF Mono',Menlo,monospace\" font-size=\"\(String(format: "%.1f", pointSize))\" xml:space=\"preserve\">\n"
        for (r, row) in cells.enumerated() {
            let y = lineH * CGFloat(r) + ascent
            var c = 0
            while c < row.count {
                let end = colourRunEnd(row, c, background: false)
                let str = String(row[c..<end].map(\.glyph))
                out += svgText(str, x: String(format: "%.2f", adv.width * CGFloat(c)), y: y, fill: hex(row[c].fg))
                c = end
            }
        }
        out += "</g>\n</svg>\n"
        return out
    }
}
