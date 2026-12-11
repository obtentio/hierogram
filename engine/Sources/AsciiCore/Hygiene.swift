import Foundation

public enum TextHygiene {
    public enum LineEnding: String, CaseIterable {
        case lf, crlf
        var string: String { self == .lf ? "\n" : "\r\n" }
    }

    public struct Options {
        public var trimTrailingSpaces = true
        public var lineEnding: LineEnding = .lf
        public var wrapWidth = 0
        public var padBrailleBlank = false

        public init(trimTrailingSpaces: Bool = true,
                    lineEnding: LineEnding = .lf,
                    wrapWidth: Int = 0,
                    padBrailleBlank: Bool = false) {
            self.trimTrailingSpaces = trimTrailingSpaces
            self.lineEnding = lineEnding
            self.wrapWidth = wrapWidth
            self.padBrailleBlank = padBrailleBlank
        }
    }

    // Braille blanks collapse to nothing in some chat clients; U+2800 renders
    // blank but survives copy-paste. Only meaningful for braille dialects.
    public static func apply(lines: [String], options: Options = Options()) -> String {
        var out = lines
        if options.padBrailleBlank {
            out = out.map { line in
                String(line.map { $0 == " " ? "\u{2800}" : $0 })
            }
        }
        if options.wrapWidth > 0 {
            var wrapped: [String] = []
            for line in out {
                var rest = Substring(line)
                while rest.count > options.wrapWidth {
                    wrapped.append(String(rest.prefix(options.wrapWidth)))
                    rest = rest.dropFirst(options.wrapWidth)
                }
                wrapped.append(String(rest))
            }
            out = wrapped
        }
        if options.trimTrailingSpaces {
            out = out.map { line in
                var s = Substring(line)
                while let last = s.last, last == " " || last == "\u{2800}" {
                    s = s.dropLast()
                }
                return String(s)
            }
        }
        return out.joined(separator: options.lineEnding.string)
    }

    // Word-mode input: combining marks, ZWJ, variation selectors and controls
    // would silently corrupt cell measurement and paste fidelity.
    public static func sanitize(word: String) -> String {
        var scalars: [Unicode.Scalar] = []
        for scalar in word.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || (v >= 0x7F && v < 0xA0) { continue }
            if v == 0x200D || v == 0xFE0F || v == 0xFE0E { continue }
            if (0x0300...0x036F).contains(v) || (0x1AB0...0x1AFF).contains(v)
                || (0x20D0...0x20FF).contains(v) || (0xFE20...0xFE2F).contains(v) {
                continue
            }
            scalars.append(scalar)
        }
        return String(String.UnicodeScalarView(scalars))
    }

    // East Asian Width "Ambiguous" ranges that render double-width in CJK
    // terminal locales — block/shade glyphs live here.
    public static func ambiguousWidthCount(_ text: String) -> Int {
        var n = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x2500...0x257F).contains(v) || (0x2580...0x259F).contains(v)
                || (0x25A0...0x25FF).contains(v) {
                n += 1
            }
        }
        return n
    }
}