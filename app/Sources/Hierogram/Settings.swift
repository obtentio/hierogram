import AsciiCore
import Foundation

// The Recipe is one value: every decision the pipeline makes lives here,
// Codable so it can be saved, shared and replayed byte-for-byte. View
// state (zoom, stage, compare slots) is deliberately NOT in here.

enum Job: String, Codable, CaseIterable {
    case poster = "Poster", banner = "Banner", reaction = "Reaction", custom = "Custom"
}

enum DitherChoice: String, CaseIterable, Codable {
    case standard = "Standard", fs = "Floyd–Steinberg", atkinson = "Atkinson",
         sierra = "Sierra", jjn = "Jarvis", stucki = "Stucki", bayer = "Bayer 4",
         noise = "Blue noise", green = "Green noise", riemersma = "Riemersma"
    func dither(amount: Float, seed: Int) -> Dither? {
        switch self {
        case .riemersma: return .riemersma(amount: amount)
        case .standard: return Dither.none
        case .fs: return .diffusion(kernel: .floydSteinberg, amount: amount, serpentine: true)
        case .atkinson: return .diffusion(kernel: .atkinson, amount: amount, serpentine: true)
        case .sierra: return .diffusion(kernel: .sierra, amount: amount, serpentine: true)
        case .jjn: return .diffusion(kernel: .jarvisJudiceNinke, amount: amount, serpentine: true)
        case .stucki: return .diffusion(kernel: .stucki, amount: amount, serpentine: true)
        case .bayer: return .ordered(size: 4, amount: amount)
        case .noise: return .blueNoise(amount: amount * 0.5, seed: seed)
        case .green: return .greenNoise(amount: amount * 0.5, seed: seed)
        }
    }
}

enum DialectChoice: String, CaseIterable, Codable {
    case glyphs = "Glyphs", braille = "Braille", half = "Half", quad = "Quad",
         sextant = "Sextant", octant = "Octant", word = "Word"
    var kind: SubCellKind? {
        switch self {
        case .glyphs, .word: return nil
        case .braille: return .braille
        case .half: return .half
        case .quad: return .quad
        case .sextant: return .sextant
        case .octant: return .octant
        }
    }
    var isSubCell: Bool { kind != nil }
}

enum BinChoice: String, CaseIterable, Codable {
    case otsu = "Otsu", fixed = "Fixed", fs = "Floyd–Steinberg", atkinson = "Atkinson", stucki = "Stucki"
    case riemersma = "Riemersma", blueNoise = "Blue noise"
    func binarize(threshold: Float) -> Binarize {
        switch self {
        case .otsu: return .otsu
        case .fixed: return .fixed(threshold)
        case .fs: return .floydSteinberg
        case .atkinson: return .atkinson
        case .stucki: return .stucki
        case .riemersma: return .riemersma
        case .blueNoise: return .blueNoise
        }
    }
}

enum ColourChoice: String, CaseIterable, Codable {
    case off = "Off", source = "Source", ansi16 = "16", ansi256 = "256", duotone = "Duo", palette = "Palette"
    var mode: ColourMode? {
        switch self {
        case .off: return nil
        case .source: return .source
        case .ansi16: return .ansi16
        case .ansi256: return .ansi256
        case .duotone: return .duotone
        case .palette: return .palette
        }
    }
}

enum TextFormat: String, CaseIterable, Codable {
    case raw = "Raw", fenced = "Fenced", slashes = "//", hash = "#"
}

enum ChannelChoice: String, CaseIterable, Codable {
    case luma = "Luma", red = "Red", green = "Green", blue = "Blue"
    var weights: (r: Double, g: Double, b: Double) {
        switch self {
        case .luma: return (0.2126, 0.7152, 0.0722)
        case .red: return (1, 0, 0)
        case .green: return (0, 1, 0)
        case .blue: return (0, 0, 1)
        }
    }
}

/// Where the text is going. A destination is a measured constraint set,
/// not a theme: it presets delivery, hygiene and format, and filters
/// exports to the legal ones.
enum Destination: String, CaseIterable, Codable {
    case any = "Anywhere", discord = "Discord", terminal = "Terminal", ghostty = "Ghostty",
         markdown = "Markdown", print = "Print", scene = "Scene"

    var delivery: SubCell.Delivery? {
        switch self {
        case .terminal: return .terminal
        case .ghostty: return .ghostty
        case .any, .discord, .markdown, .print, .scene: return nil
        }
    }
    var format: TextFormat? {
        switch self {
        case .markdown, .discord: return .fenced
        case .any, .terminal, .ghostty, .print, .scene: return nil
        }
    }
    var ansiDepth: Render.AnsiDepth {
        switch self {
        // Terminal.app has no truecolor; 256 is the honest depth there.
        case .terminal, .scene: return .ansi256
        case .any, .discord, .ghostty, .markdown, .print: return .truecolor
        }
    }
    var note: String {
        switch self {
        case .any: return "No destination constraints."
        case .discord: return "2,000-character message cap; ansi colour block, desktop only."
        case .terminal: return "Delivery ratio 1.0; Terminal.app has no truecolor — 256-colour export."
        case .ghostty: return "Measured braille delivery ratio 0.749."
        case .markdown: return "Fenced block, trailing spaces trimmed, LF endings."
        case .print: return "PDF at page size; dot-gain proofing lives in the tone curve."
        case .scene: return "CP437 .ans with SAUCE metadata, CRLF, iCE colours."
        }
    }
}

extension ConvertMode: @retroactive Codable {}
extension ToneMap: @retroactive Codable {}
extension DictKind: @retroactive Codable {}
extension SubCell.Delivery: @retroactive Codable {}
extension ColourStyle: @retroactive Codable {}

struct Settings: Codable, Hashable {
    var art = ArtRecipe()
    var job: Job = .custom
    var mode: ConvertMode = .tone
    var cols: Int = 100
    var rows: Int = 0                       // 0 = derived from the font aspect
    var toneMap: ToneMap = .stretch
    var invert = false
    var fill = false
    var budget: Int = 0
    var ditherChoice: DitherChoice = .standard
    var ditherAmount: Double = 1.0
    var seed: Int = 0
    var dialect: DialectChoice = .glyphs
    var binChoice: BinChoice = .fs
    var threshold: Double = 0.5
    var delivery: SubCell.Delivery = .coreText
    var word: String = "LOOM"
    var dictKind: DictKind = .ascii
    var alphabet: String = ""               // custom set; empty = curated
    var channel: ChannelChoice = .luma
    var unsharp: Double = 0
    var paper: Double = 0
    var dark = false
    var colour: ColourChoice = .off
    var colourStyle: ColourStyle = .glyphInk
    var paletteHex: String = ""
    var trimSpaces = true
    var crlf = false
    var wrapWidth: Int = 0
    var padBraille = false
    var textFormat: TextFormat = .raw
    var destination: Destination = .any

    enum CodingKeys: String, CodingKey { case art, job, mode, cols, rows, toneMap, invert, fill, budget, ditherChoice, ditherAmount, seed, dialect, binChoice, threshold, delivery, word, dictKind, alphabet, channel, unsharp, paper, dark, colour, colourStyle, paletteHex, trimSpaces, crlf, wrapWidth, padBraille, textFormat, destination }
    init() {}
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        art = try c.decodeIfPresent(type(of: art), forKey: .art) ?? art
        job = try c.decodeIfPresent(type(of: job), forKey: .job) ?? job
        mode = try c.decodeIfPresent(type(of: mode), forKey: .mode) ?? mode
        cols = try c.decodeIfPresent(type(of: cols), forKey: .cols) ?? cols
        rows = try c.decodeIfPresent(type(of: rows), forKey: .rows) ?? rows
        toneMap = try c.decodeIfPresent(type(of: toneMap), forKey: .toneMap) ?? toneMap
        invert = try c.decodeIfPresent(type(of: invert), forKey: .invert) ?? invert
        fill = try c.decodeIfPresent(type(of: fill), forKey: .fill) ?? fill
        budget = try c.decodeIfPresent(type(of: budget), forKey: .budget) ?? budget
        ditherChoice = try c.decodeIfPresent(type(of: ditherChoice), forKey: .ditherChoice) ?? ditherChoice
        ditherAmount = try c.decodeIfPresent(type(of: ditherAmount), forKey: .ditherAmount) ?? ditherAmount
        seed = try c.decodeIfPresent(type(of: seed), forKey: .seed) ?? seed
        dialect = try c.decodeIfPresent(type(of: dialect), forKey: .dialect) ?? dialect
        binChoice = try c.decodeIfPresent(type(of: binChoice), forKey: .binChoice) ?? binChoice
        threshold = try c.decodeIfPresent(type(of: threshold), forKey: .threshold) ?? threshold
        delivery = try c.decodeIfPresent(type(of: delivery), forKey: .delivery) ?? delivery
        word = try c.decodeIfPresent(type(of: word), forKey: .word) ?? word
        dictKind = try c.decodeIfPresent(type(of: dictKind), forKey: .dictKind) ?? dictKind
        alphabet = try c.decodeIfPresent(type(of: alphabet), forKey: .alphabet) ?? alphabet
        channel = try c.decodeIfPresent(type(of: channel), forKey: .channel) ?? channel
        unsharp = try c.decodeIfPresent(type(of: unsharp), forKey: .unsharp) ?? unsharp
        paper = try c.decodeIfPresent(type(of: paper), forKey: .paper) ?? paper
        dark = try c.decodeIfPresent(type(of: dark), forKey: .dark) ?? dark
        colour = try c.decodeIfPresent(type(of: colour), forKey: .colour) ?? colour
        colourStyle = try c.decodeIfPresent(type(of: colourStyle), forKey: .colourStyle) ?? colourStyle
        paletteHex = try c.decodeIfPresent(type(of: paletteHex), forKey: .paletteHex) ?? paletteHex
        trimSpaces = try c.decodeIfPresent(type(of: trimSpaces), forKey: .trimSpaces) ?? trimSpaces
        crlf = try c.decodeIfPresent(type(of: crlf), forKey: .crlf) ?? crlf
        wrapWidth = try c.decodeIfPresent(type(of: wrapWidth), forKey: .wrapWidth) ?? wrapWidth
        padBraille = try c.decodeIfPresent(type(of: padBraille), forKey: .padBraille) ?? padBraille
        textFormat = try c.decodeIfPresent(type(of: textFormat), forKey: .textFormat) ?? textFormat
        destination = try c.decodeIfPresent(type(of: destination), forKey: .destination) ?? destination
    }

    static let engineDefault = Settings()

    static let poster: Settings = {
        var s = Settings()
        s.job = .poster
        s.mode = .full
        s.cols = 220
        s.dictKind = .unified
        s.colour = .source
        s.destination = .print
        return s
    }()
    static let banner: Settings = {
        var s = Settings()
        s.job = .banner
        s.mode = .tone
        s.cols = 80
        s.dialect = .quad
        s.colour = .off
        s.destination = .terminal
        s.delivery = .terminal
        s.trimSpaces = true
        return s
    }()
    static let reaction: Settings = {
        var s = Settings()
        s.job = .reaction
        s.mode = .full
        s.cols = 48
        s.toneMap = .clip
        s.dialect = .glyphs
        s.colour = .off
        s.destination = .discord
        return s
    }()

    static func defaults(for job: Job) -> Settings {
        switch job {
        case .poster: return .poster
        case .banner: return .banner
        case .reaction: return .reaction
        case .custom: return .engineDefault
        }
    }

    /// Field-by-field deviation from the active job's defaults — the
    /// Changed level and the "Banner · 3 changes" status read this.
    func changedFields() -> [(key: String, label: String)] {
        let base = Settings.defaults(for: job)
        var out: [(String, String)] = []
        func cmp<T: Equatable>(_ key: String, _ label: String, _ a: T, _ b: T) {
            if a != b { out.append((key, label)) }
        }
        for (key,value) in artFields { if value != base.artFields[key] {out.append(("art."+key,key.prefix(1).uppercased()+key.dropFirst()))} }
        cmp("mode", "Method", mode, base.mode)
        cmp("cols", "Columns", cols, base.cols)
        cmp("rows", "Rows", rows, base.rows)
        cmp("toneMap", "Tone curve", toneMap, base.toneMap)
        cmp("invert", "Invert", invert, base.invert)
        cmp("fill", "Fill channel", fill, base.fill)
        cmp("budget", "Glyph budget", budget, base.budget)
        cmp("ditherChoice", "Dither", ditherChoice, base.ditherChoice)
        cmp("ditherAmount", "Dither amount", ditherAmount, base.ditherAmount)
        cmp("seed", "Seed", seed, base.seed)
        cmp("dialect", "Dialect", dialect, base.dialect)
        cmp("binChoice", "Binarize", binChoice, base.binChoice)
        cmp("threshold", "Cutoff", threshold, base.threshold)
        cmp("delivery", "Delivery", delivery, base.delivery)
        cmp("word", "Word", word, base.word)
        cmp("dictKind", "Dictionary", dictKind, base.dictKind)
        cmp("alphabet", "Custom set", alphabet, base.alphabet)
        cmp("channel", "Channel", channel, base.channel)
        cmp("unsharp", "Sharpen", unsharp, base.unsharp)
        cmp("paper", "Paper", paper, base.paper)
        cmp("dark", "Dark substrate", dark, base.dark)
        cmp("colour", "Colour", colour, base.colour)
        cmp("colourStyle", "Colour style", colourStyle, base.colourStyle)
        cmp("paletteHex", "Palette", paletteHex, base.paletteHex)
        cmp("trimSpaces", "Trim spaces", trimSpaces, base.trimSpaces)
        cmp("crlf", "CRLF", crlf, base.crlf)
        cmp("wrapWidth", "Wrap", wrapWidth, base.wrapWidth)
        cmp("padBraille", "Braille padding", padBraille, base.padBraille)
        cmp("textFormat", "Text format", textFormat, base.textFormat)
        cmp("destination", "Destination", destination, base.destination)
        return out
    }

    var artFields: [String:String] { [
        "ink": String(describing:art.ink),
        "second": String(describing:art.second),
        "mix": String(describing:art.mix),
        "amount": String(describing:art.amount),
        "exposure": String(describing:art.exposure),
        "contrast": String(describing:art.contrast),
        "gamma": String(describing:art.gamma),
        "textSource": String(describing:art.textSource),
        "language": String(describing:art.language),
        "offset": String(describing:art.offset),
        "paper": String(describing:art.paper),
        "clearPaper": String(describing:art.clearPaper),
        "inkHex": String(describing:art.inkHex),
        "cellHex": String(describing:art.cellHex)
    ] }

    mutating func resetField(_ key: String) {
        let base = Settings.defaults(for: job)
        switch key {
        case "art.ink": art.ink = base.art.ink
        case "art.second": art.second = base.art.second
        case "art.mix": art.mix = base.art.mix
        case "art.amount": art.amount = base.art.amount
        case "art.exposure": art.exposure = base.art.exposure
        case "art.contrast": art.contrast = base.art.contrast
        case "art.gamma": art.gamma = base.art.gamma
        case "art.textSource": art.textSource = base.art.textSource
        case "art.language": art.language = base.art.language
        case "art.offset": art.offset = base.art.offset
        case "art.paper": art.paper = base.art.paper
        case "art.clearPaper": art.clearPaper = base.art.clearPaper
        case "art.inkHex": art.inkHex = base.art.inkHex
        case "art.cellHex": art.cellHex = base.art.cellHex
        case "art": art = base.art
        case "mode": mode = base.mode
        case "cols": cols = base.cols
        case "rows": rows = base.rows
        case "toneMap": toneMap = base.toneMap
        case "invert": invert = base.invert
        case "fill": fill = base.fill
        case "budget": budget = base.budget
        case "ditherChoice": ditherChoice = base.ditherChoice
        case "ditherAmount": ditherAmount = base.ditherAmount
        case "seed": seed = base.seed
        case "dialect": dialect = base.dialect
        case "binChoice": binChoice = base.binChoice
        case "threshold": threshold = base.threshold
        case "delivery": delivery = base.delivery
        case "word": word = base.word
        case "dictKind": dictKind = base.dictKind
        case "alphabet": alphabet = base.alphabet
        case "channel": channel = base.channel
        case "unsharp": unsharp = base.unsharp
        case "paper": paper = base.paper
        case "dark": dark = base.dark
        case "colour": colour = base.colour
        case "colourStyle": colourStyle = base.colourStyle
        case "paletteHex": paletteHex = base.paletteHex
        case "trimSpaces": trimSpaces = base.trimSpaces
        case "crlf": crlf = base.crlf
        case "wrapWidth": wrapWidth = base.wrapWidth
        case "padBraille": padBraille = base.padBraille
        case "textFormat": textFormat = base.textFormat
        case "destination": destination = base.destination
        default: break
        }
    }

    /// A10 morph: numerics interpolate, enums flip at the midpoint.
    /// The flips are stated in the UI, never faked as continuity.
    static func morph(_ a: Settings, _ b: Settings, t: Double) -> Settings {
        var s = t < 0.5 ? a : b
        func lerp(_ x: Double, _ y: Double) -> Double { x + (y - x) * t }
        func lerpI(_ x: Int, _ y: Int) -> Int { Int((Double(x) + (Double(y) - Double(x)) * t).rounded()) }
        s.job = .custom
        s.cols = lerpI(a.cols, b.cols)
        s.rows = lerpI(a.rows, b.rows)
        s.art.amount = lerp(a.art.amount,b.art.amount)
        s.art.exposure = lerp(a.art.exposure,b.art.exposure)
        s.art.contrast = lerp(a.art.contrast,b.art.contrast)
        s.art.gamma = lerp(a.art.gamma,b.art.gamma)
        s.art.offset = lerpI(a.art.offset,b.art.offset)
        s.ditherAmount = lerp(a.ditherAmount, b.ditherAmount)
        s.threshold = lerp(a.threshold, b.threshold)
        s.unsharp = lerp(a.unsharp, b.unsharp)
        s.paper = lerp(a.paper, b.paper)
        s.budget = lerpI(a.budget, b.budget)
        s.wrapWidth = lerpI(a.wrapWidth, b.wrapWidth)
        return s
    }

    var hygiene: TextHygiene.Options {
        TextHygiene.Options(trimTrailingSpaces: trimSpaces,
                            lineEnding: crlf ? .crlf : .lf,
                            wrapWidth: wrapWidth,
                            padBrailleBlank: padBraille)
    }

    /// Rows override expressed as the aspect the grid solver consumes.
    func aspectOverride(sourceW: Int, sourceH: Int, fontAspect: Double) -> Double? {
        guard rows > 0, sourceW > 0, sourceH > 0 else { return nil }
        return Double(cols) * (Double(sourceH) / Double(sourceW)) / Double(rows)
    }
}

/// C7 recipe file: plain typed JSON, diffable, git-able, with lineage.
struct RecipeFile: Codable {
    var format = "hierogram-recipe"
    var version = 1
    var name: String
    var parent: String?
    var created = Date()
    var settings: Settings
    var cutout: Model.CutoutState? = nil
}