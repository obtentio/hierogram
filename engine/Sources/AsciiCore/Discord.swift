import Foundation

/// Discord ```ansi code-block export.
///
/// Provenance: the swatch values below are community-measured (public
/// gist thread on Discord's ansi highlighting, desktop client). They
/// are NOT Discord documentation — Discord publishes none. A live
/// paste verification on the owner's client is still queued; until
/// then these are the best measured values, and the export is labelled
/// "desktop only" everywhere it surfaces. Mobile clients render the
/// block as plain text.
public enum DiscordExport {
    public static let messageLimit = 2000
    public static func plainMessage(lines: [String], options: TextHygiene.Options = .init()) -> String {
        let body = TextHygiene.apply(lines:lines,options:options).replacingOccurrences(of:"```",with:"``\u{200B}`")
        return "```\n" + body + "\n```"
    }

    // SGR 30...37
    public static let fgSwatches: [(r: UInt8, g: UInt8, b: UInt8)] = [
        (0x4e, 0x50, 0x58), (0xdc, 0x32, 0x2f), (0x85, 0x99, 0x00), (0xb5, 0x89, 0x00),
        (0x26, 0x8b, 0xd2), (0xd3, 0x36, 0x82), (0x2a, 0xa1, 0x98), (0xff, 0xff, 0xff),
    ]
    // SGR 40...47
    public static let bgSwatches: [(r: UInt8, g: UInt8, b: UInt8)] = [
        (0x00, 0x2b, 0x36), (0xcb, 0x4b, 0x16), (0x58, 0x6e, 0x75), (0x65, 0x7b, 0x83),
        (0x83, 0x94, 0x96), (0x6c, 0x71, 0xc4), (0x93, 0xa1, 0xa1), (0xfd, 0xf6, 0xe3),
    ]

    static func nearest(_ c: (r: UInt8, g: UInt8, b: UInt8),
                        in swatches: [(r: UInt8, g: UInt8, b: UInt8)]) -> Int {
        let target = OKLab.fromSRGB(Double(c.r) / 255, Double(c.g) / 255, Double(c.b) / 255)
        var best = 0, bestD = Double.greatestFiniteMagnitude
        for (i, p) in swatches.enumerated() {
            let d = OKLab.distance2(target, OKLab.fromSRGB(Double(p.r) / 255, Double(p.g) / 255, Double(p.b) / 255))
            if d < bestD { bestD = d; best = i }
        }
        return best
    }

    /// Run-length SGR body, reset at the end of every line — Discord
    /// does not carry colour state across newlines.
    public static func ansiBody(cells: [[ColourCell]]) -> String {
        var rows: [String] = []
        for line in cells {
            var lastFg = -1, lastBg = -1
            var row = ""
            var hasInk = false
            for cell in line {
                let fi = nearest(cell.fg, in: fgSwatches)
                let bi = nearest(cell.bg, in: bgSwatches)
                if fi != lastFg { row += "\u{1B}[\(30 + fi)m"; lastFg = fi }
                if bi != lastBg { row += "\u{1B}[\(40 + bi)m"; lastBg = bi }
                row.append(cell.glyph)
                if cell.glyph != " " { hasInk = true }
            }
            while row.last == " " { row.removeLast() }
            rows.append(hasInk ? row + "\u{1B}[0m" : "")
        }
        while rows.last == "" { rows.removeLast() }
        return rows.joined(separator: "\n") + "\n"
    }

    /// The full paste-ready message: ```ansi fence + body + fence.
    public static func message(cells: [[ColourCell]]) -> String {
        "```ansi\n" + ansiBody(cells: cells) + "```"
    }

    /// Fit report for the current recipe. `suggestedCols` scales the
    /// grid by sqrt(limit/length) — escape overhead shrinks slower than
    /// area, so this is an estimate the caller re-runs and re-checks.
    public static func fit(cells: [[ColourCell]], cols: Int)
        -> (text: String, count: Int, fits: Bool, suggestedCols: Int?) {
        let text = message(cells: cells)
        let count = text.count
        if count <= messageLimit { return (text, count, true, nil) }
        let scaled = Double(cols) * (Double(messageLimit) / Double(count)).squareRoot()
        return (text, count, false, max(8, Int(scaled.rounded(.down))))
    }
}