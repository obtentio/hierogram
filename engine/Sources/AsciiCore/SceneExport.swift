import Foundation

/// F7 - scene export: the masters' native format. A colour conversion
/// (ANSI-16 snapped) written as a CP437 .ans file: SGR colour changes,
/// CRLF line ends, a Ctrl-Z EOF marker, and a 128-byte SAUCE metadata
/// record (title / author / group / date / dimensions). This is the
/// format the mined packs are made of - Hierogram output can now sit
/// inside one.
public enum SceneExport {
    /// Unicode -> CP437 for the glyphs that exist there. Anything else
    /// becomes '?' - the format's honest limit, stated not hidden.
    static let cp437: [Character: UInt8] = {
        var m: [Character: UInt8] = [:]
        for i in 32...126 {
            let c = Character(UnicodeScalar(i)!)
            m[c] = UInt8(i)
        }
        let extra: [(Character, UInt8)] = [
            ("█", 0xDB), ("▀", 0xDF), ("▄", 0xDC), ("▌", 0xDD), ("▐", 0xDE),
            ("░", 0xB0), ("▒", 0xB1), ("▓", 0xB2),
            ("─", 0xC4), ("│", 0xB3), ("┌", 0xDA), ("┐", 0xBF), ("└", 0xC0), ("┘", 0xD9),
            ("├", 0xC3), ("┤", 0xB4), ("┬", 0xC2), ("┴", 0xC1), ("┼", 0xC5),
            ("═", 0xCD), ("║", 0xBA), ("╔", 0xC9), ("╗", 0xBB), ("╚", 0xC8), ("╝", 0xBC),
            ("╠", 0xCC), ("╣", 0xB9), ("╦", 0xCB), ("╩", 0xCA), ("╬", 0xCE),
            ("·", 0xF9), ("°", 0xF8), ("√", 0xFB), ("∞", 0xEC), ("≤", 0xF3), ("≥", 0xF2),
            ("π", 0xE3), ("Σ", 0xE4), ("÷", 0xF6), ("≈", 0xF7), ("⌐", 0xA9), ("¬", 0xAA),
            ("¡", 0xAD), ("¿", 0xA8), ("«", 0xAE), ("»", 0xAF), ("α", 0xE0), ("ß", 0xE1),
            ("Γ", 0xE2), ("σ", 0xE5), ("µ", 0xE6), ("τ", 0xE7), ("Φ", 0xE8), ("Θ", 0xE9),
            ("Ω", 0xEA), ("δ", 0xEB), ("φ", 0xED), ("ε", 0xEE), ("∩", 0xEF), ("≡", 0xF0),
            ("±", 0xF1), ("⌠", 0xF4), ("⌡", 0xF5), ("■", 0xFE),
        ]
        for (c, b) in extra { m[c] = b }
        return m
    }()

    static func sgr(fg: (r: UInt8, g: UInt8, b: UInt8), bg: (r: UInt8, g: UInt8, b: UInt8),
                    palette: [(r: UInt8, g: UInt8, b: UInt8)]) -> String {
        func idx(_ c: (r: UInt8, g: UInt8, b: UInt8)) -> Int {
            palette.firstIndex { $0 == c } ?? 7
        }
        let f = idx(fg), b = idx(bg)
        let fgCode = f < 8 ? 30 + f : 90 + (f - 8)
        let bgCode = b < 8 ? 40 + b : 100 + (b - 8)
        return "\u{1B}[\(fgCode);\(bgCode)m"
    }

    /// Build the .ans file bytes from colour cells (colours are first
    /// snapped to the ANSI-16 palette - the scene's colour depth).
    /// SAUCE ANSiFlags (acid.org SAUCE spec, byte 105): bit 0 = iCE
    /// colours (bright backgrounds instead of blink — required for the
    /// 100-107 codes this writer emits), bits 3-4 = aspect (01 = square
    /// pixels, which is what the CoreText-measured grid actually is).
    public static func ansFile(cells: [[ColourCell]], title: String, author: String,
                               group: String, date: Date = Date(),
                               squarePixels: Bool = true, iceColors: Bool = true) -> Data {
        var out = Data()
        let palette = Palettes.ansi16
        for line in cells {
            // Explicit colour at the start of every row: some viewers
            // do not carry SGR state across newlines.
            var lastFg: (r: UInt8, g: UInt8, b: UInt8)?
            var lastBg: (r: UInt8, g: UInt8, b: UInt8)?
            for cell in line {
                let fg = Palettes.snap(cell.fg, to: palette)
                let bg = Palettes.snap(cell.bg, to: palette)
                if lastFg == nil || fg != lastFg! || bg != lastBg! {
                    out.append(sgr(fg: fg, bg: bg, palette: palette).data(using: .ascii)!)
                    lastFg = fg; lastBg = bg
                }
                out.append(cp437[cell.glyph] ?? 0x3F)
            }
            out.append(contentsOf: [0x0D, 0x0A])
        }
        out.append(contentsOf: [0x1A])  // Ctrl-Z EOF, the scene convention
        // SAUCE record: exactly 128 bytes.
        var sauce = [UInt8](repeating: 0, count: 128)
        func put(_ s: String, at offset: Int, maxLen: Int) {
            for (i, byte) in s.utf8.prefix(maxLen).enumerated() { sauce[offset + i] = byte }
        }
        put("SAUCE00", at: 0, maxLen: 7)
        put(title, at: 7, maxLen: 35)
        put(author, at: 42, maxLen: 20)
        put(group, at: 62, maxLen: 20)
        let cal = Calendar(identifier: .gregorian)
        let y = cal.component(.year, from: date), mo = cal.component(.month, from: date), d = cal.component(.day, from: date)
        put(String(format: "%04d%02d%02d", y, mo, d), at: 82, maxLen: 8)
        // FileSize (bytes before SAUCE), little-endian UInt32 at 90.
        let size = UInt32(out.count)
        sauce[90] = UInt8(size & 0xFF)
        sauce[91] = UInt8((size >> 8) & 0xFF)
        sauce[92] = UInt8((size >> 16) & 0xFF)
        sauce[93] = UInt8((size >> 24) & 0xFF)
        sauce[94] = 1  // DataType: Character
        sauce[95] = 1  // FileType: ANSi
        let cols = cells.first?.count ?? 0
        let rows = cells.count
        sauce[96] = UInt8(cols & 0xFF); sauce[97] = UInt8((cols >> 8) & 0xFF)   // TInfo1 = width
        sauce[98] = UInt8(rows & 0xFF); sauce[99] = UInt8((rows >> 8) & 0xFF)   // TInfo2 = rows
        sauce[105] = UInt8((iceColors ? 1 : 0) | (squarePixels ? 1 << 3 : 0))   // TFlags
        out.append(contentsOf: sauce)
        return out
    }
}
