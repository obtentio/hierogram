import Foundation

extension Render {
    public enum AnsiDepth: String, CaseIterable {
        case truecolor, ansi256, ansi16
    }

    /// ANSI colour text: SGR fg/bg per cell, run-length compressed.
    /// Depth quantizes through the same OKLab snap the converter uses,
    /// so what the terminal shows matches the palette the cells solved.
    public static func ansi(cells: [[ColourCell]], depth: AnsiDepth = .truecolor) -> String {
        func quantize(_ c: (r: UInt8, g: UInt8, b: UInt8)) -> (r: UInt8, g: UInt8, b: UInt8) {
            switch depth {
            case .truecolor: return c
            case .ansi256: return Palettes.snap(c, to: Palettes.ansi256)
            case .ansi16: return Palettes.snap(c, to: Palettes.ansi16)
            }
        }
        func esc(_ c: (r: UInt8, g: UInt8, b: UInt8), bg: Bool) -> String {
            switch depth {
            case .truecolor:
                return "\u{1B}[\(bg ? 48 : 38);2;\(c.r);\(c.g);\(c.b)m"
            case .ansi256:
                let idx = Palettes.ansi256.firstIndex { $0 == c } ?? 0
                return "\u{1B}[\(bg ? 48 : 38);5;\(idx)m"
            case .ansi16:
                let idx = Palettes.ansi16.firstIndex { $0 == c } ?? 0
                let base = (bg ? 40 : 30) + (idx < 8 ? idx : idx - 8 + 60)
                return "\u{1B}[\(base)m"
            }
        }
        var out = ""
        for line in cells {
            var lastFg: (r: UInt8, g: UInt8, b: UInt8)?
            var lastBg: (r: UInt8, g: UInt8, b: UInt8)?
            for cell in line {
                let fg = quantize(cell.fg), bg = quantize(cell.bg)
                if lastFg == nil || fg != lastFg! { out += esc(fg, bg: false); lastFg = fg }
                if lastBg == nil || bg != lastBg! { out += esc(bg, bg: true); lastBg = bg }
                out.append(cell.glyph)
            }
            out += "\u{1B}[0m\n"
        }
        return out
    }

    /// RTF with a colour table: pastes as coloured monospaced text into
    /// TextEdit, Mail, and anything that accepts rich text.
    public static func rtf(cells: [[ColourCell]], fontName: String = "Menlo", pointSize: Int = 12) -> String {
        var table: [(r: UInt8, g: UInt8, b: UInt8)] = []
        var index: [String: Int] = [:]
        func colorIndex(_ c: (r: UInt8, g: UInt8, b: UInt8)) -> Int {
            let key = "\(c.r),\(c.g),\(c.b)"
            if let i = index[key] { return i }
            table.append(c)
            index[key] = table.count   // RTF colour indexes are 1-based
            return table.count
        }
        var body = ""
        for line in cells {
            var lastFg = -1, lastBg = -1
            for cell in line {
                let fi = colorIndex(cell.fg), bi = colorIndex(cell.bg)
                if fi != lastFg { body += "\\cf\(fi)"; lastFg = fi }
                if bi != lastBg { body += "\\cb\(bi)\\highlight\(bi)"; lastBg = bi }
                let scalar = String(cell.glyph).unicodeScalars.first!.value
                if cell.glyph == "\\" || cell.glyph == "{" || cell.glyph == "}" {
                    body += "\\\(cell.glyph)"
                } else if scalar < 128 {
                    body.append(cell.glyph)
                } else {
                    // RTF \u takes a signed 16-bit value.
                    let v: Int = scalar > 0xFFFF ? 63 : (scalar > 32767 ? Int(scalar) - 65536 : Int(scalar))
                    body += "\\u\(v)?"
                }
            }
            body += "\\cf1\\cb1\\highlight1\\par\n"
        }
        let colorTable = table.map { "\\red\($0.r)\\green\($0.g)\\blue\($0.b);" }.joined()
        let escapedFont = fontName.replacingOccurrences(of: "\\", with: "\\\\")
        return "{\\rtf1\\ansi\\ansicpg1252\\cocoartf2761\n"
            + "{\\fonttbl\\f0\\fmodern\\fcharset0 \(escapedFont);}\n"
            + "{\\colortbl;\(colorTable)}\n"
            + "\\f0\\fs\(pointSize * 2) " + body + "}"
    }
    /// HTML with per-cell colour spans (runs merged).
    public static func htmlColour(cells: [[ColourCell]]) -> String {
        var body = ""
        for line in cells {
            var run = ""
            var runFg: (r: UInt8, g: UInt8, b: UInt8)?
            var runBg: (r: UInt8, g: UInt8, b: UInt8)?
            func flush() {
                guard let f = runFg, let b = runBg, !run.isEmpty else { return }
                let escaped = run.replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                body += "<span style=\"color:\(hex(f));background:\(hex(b))\">\(escaped)</span>"
                run = ""
            }
            for cell in line {
                if runFg == nil || cell.fg != runFg! || cell.bg != runBg! {
                    flush()
                    runFg = cell.fg; runBg = cell.bg
                }
                run.append(cell.glyph)
            }
            flush()
            body += "\n"
        }
        return "<!doctype html><meta charset=\"utf-8\"><title>ASCII art</title><pre role=\"img\" aria-label=\"ASCII art rendition of the source image\" style=\"font-family:ui-monospace,Menlo,monospace;line-height:1.0\">\(body)</pre>"
    }
    public static func html(lines: [String]) -> String {
        let body = lines.map { line in
            xmlEscape(line, quotes: false)
        }.joined(separator: "\n")
        return "<!doctype html><meta charset=\"utf-8\"><title>ASCII art</title><pre role=\"img\" aria-label=\"ASCII art rendition of the source image\" style=\"font-family:'SF Mono',monospace;line-height:1.0\">\(body)</pre>\n"
    }

}
