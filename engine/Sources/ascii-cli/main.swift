import AsciiCore
import CoreImage
import CoreText
import Foundation
import ImageIO
import Vision

// ascii-cli convert <image> --cols N --mode ramp|tone|noise|diffuse|full|lines [--kernel K] [--damount A]
//                 [--ordered 2|4|8] [--noise-amount A] [--green-noise A] [--seed S] [--weights r,g,b] [--paper 0..1] [--unsharp A]
//                 [--tone stretch|scurve|clip|linear] [--invert] [--fill] [--budget N] [--alphabet CHARS]
//                 [--no-trim] [--crlf] [--wrap N] [--pad-braille]
// ascii-cli subcell <image> --cols N --kind braille|half|quad|sextant [--bin fixed|otsu|fs|atkinson|stucki] [--threshold T] [--invert] [--proxy f.png]
// ascii-cli unproxy <proxy.png> --kind K --cols N --rows N [--out f.txt]
// ascii-cli convert <image> --cols N --mode ramp|tone|noise|diffuse|full [--exponent E] [--out file.txt] [--render file.png]
// ascii-cli stages  <image> --cols N --mode M --outdir dir   (tone/edge/glyph x-rays)
// ascii-cli calibrate-sheet <out.png> <out.json>              (perception calibration sheet)
// ascii-cli dict [--exponent E]                               (print the measured dictionary)
// ascii-cli colour <image> --cols N --cmode source|ansi16|ansi256|duotone|palette [--palette HEXES|--palette-file f.json]
//                 [--style glyphInk|cellFill] [--depth truecolor|ansi256|ansi16] [--rtf f.rtf] [--ans f.ans]
// ascii-cli discord <image> --cols N [--out f.txt]            (```ansi block + 2000-char fit report)
// ascii-cli batch <dir> --outdir D --cols N --mode M          (whole folder, one recipe)
// ascii-cli census <image> --cols N                           (glyph histogram + clipping/banding/peaking witnesses)
// ascii-cli osc52 <file.txt>                                  (terminal clipboard escape, base64)

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    FileHandle.standardError.write("usage: ascii-cli convert|stages|calibrate-sheet|dict|colour|discord|batch|census|osc52|subcell|unproxy ...\n".data(using: .utf8)!)
    exit(2)
}

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let exponent = option("--exponent").flatMap(Double.init) ?? 1.0
let dictKind = option("--dict").flatMap(DictKind.init(rawValue:)) ?? .ascii
let dic: GlyphDictionary = {
    if let alphabet = option("--alphabet"), !alphabet.isEmpty {
        return GlyphDictionary(font: GlyphDictionary.sfMonoFont(), glyphs: Array(alphabet), transferExponent: exponent)
    }
    return dictKind == .braille
        ? GlyphDictionary.brailleFallback(transferExponent: exponent)
        : GlyphDictionary.sfMono(transferExponent: exponent, kind: dictKind)
}()

func hygieneOptions() -> TextHygiene.Options {
    TextHygiene.Options(trimTrailingSpaces: option("--no-trim") == nil,
                        lineEnding: option("--crlf") != nil ? .crlf : .lf,
                        wrapWidth: option("--wrap").flatMap(Int.init) ?? 0,
                        padBrailleBlank: option("--pad-braille") != nil)
}

if cmd == "dict" {
    print("font \(dic.fontName) aspect \(String(format: "%.4f", dic.aspect)) subgrid \(GlyphDictionary.subW)x\(GlyphDictionary.subH) exponent \(exponent)")
    for (i, ch) in dic.glyphs.enumerated() {
        print("\(ch)\tink \(String(format: "%.4f", dic.ink[i]))\tlum \(String(format: "%.4f", dic.lum[i]))\tperceived \(String(format: "%.4f", dic.perceivedLum[i]))")
    }
    exit(0)
}

if cmd == "calibrate-sheet" {
    guard args.count >= 3, let sheet = Render.calibrationSheet(dic: dic) else {
        FileHandle.standardError.write("usage: ascii-cli calibrate-sheet <out.png> <out.json>\n".data(using: .utf8)!)
        exit(2)
    }
    try! sheet.png.write(to: URL(fileURLWithPath: args[1]))
    try! sheet.spec.write(toFile: args[2], atomically: true, encoding: .utf8)
    print("sheet written: \(args[1]) + \(args[2])")
    exit(0)
}

if cmd == "colour" {
    guard args.count >= 2 else {
        FileHandle.standardError.write("usage: ascii-cli colour <image> --cols N --cmode source|ansi16|ansi256|duotone|palette [--palette HEXES|--palette-file f.json] [--style glyphInk|cellFill] [--depth truecolor|ansi256|ansi16] [--out f.txt] [--html f.html] [--render f.png] [--rtf f.rtf] [--ans f.ans]\n".data(using: .utf8)!)
        exit(2)
    }
    let cols = option("--cols").flatMap(Int.init) ?? 100
    let cmode = option("--cmode").flatMap(ColourMode.init(rawValue:)) ?? .source
    let style = option("--style").flatMap(ColourStyle.init(rawValue:)) ?? .glyphInk
    var palette: [(r: UInt8, g: UInt8, b: UInt8)]?
    if let hexes = option("--palette") {
        palette = Palettes.parse(hexList: hexes)
    } else if let path = option("--palette-file"), let data = FileManager.default.contents(atPath: path) {
        palette = Palettes.parseLospec(json: data) ?? Palettes.parse(hexList: String(decoding: data, as: UTF8.self))
    }
    if cmode == .palette && palette == nil {
        FileHandle.standardError.write("error: --cmode palette needs --palette or --palette-file with valid colours\n".data(using: .utf8)!)
        exit(2)
    }
    guard let result = ColourConverter.convert(url: URL(fileURLWithPath: args[1]), cols: cols,
                                               dic: dic, mode: cmode,
                                               duotone: ((35, 32, 30), (245, 242, 235)),
                                               palette: palette, style: style) else {
        FileHandle.standardError.write("error: could not load \(args[1])\n".data(using: .utf8)!)
        exit(1)
    }
    let depth = option("--depth").flatMap(Render.AnsiDepth.init(rawValue:)) ?? .truecolor
    if let outPath = option("--out") {
        try! Render.ansi(cells: result.cells, depth: depth).write(toFile: outPath, atomically: true, encoding: .utf8)
    }
    if let ansPath = option("--ans") {
        let data = SceneExport.ansFile(cells: result.cells,
                                       title: option("--title") ?? "Hierogram conversion",
                                       author: option("--author") ?? "",
                                       group: option("--group") ?? "",
                                       squarePixels: option("--legacy-aspect") == nil)
        try! data.write(to: URL(fileURLWithPath: ansPath))
    }
    if let htmlPath = option("--html") {
        try! Render.htmlColour(cells: result.cells).write(toFile: htmlPath, atomically: true, encoding: .utf8)
    }
    if let rtfPath = option("--rtf") {
        try! Render.rtf(cells: result.cells).write(toFile: rtfPath, atomically: true, encoding: .utf8)
    }
    if let renderPath = option("--render"), let data = Render.pngColour(cells: result.cells, font: dic.font) {
        try! data.write(to: URL(fileURLWithPath: renderPath))
    }
    print("colour \(cmode.rawValue) \(style.rawValue) \(cols)x\(result.rows)")
    exit(0)
}

if cmd == "discord" {
    guard args.count >= 2 else {
        FileHandle.standardError.write("usage: ascii-cli discord <image> --cols N [--out f.txt]\n".data(using: .utf8)!)
        exit(2)
    }
    let cols = option("--cols").flatMap(Int.init) ?? 60
    guard let result = ColourConverter.convert(url: URL(fileURLWithPath: args[1]), cols: cols,
                                               dic: dic, mode: .source) else {
        FileHandle.standardError.write("error: could not load \(args[1])\n".data(using: .utf8)!)
        exit(1)
    }
    let fit = DiscordExport.fit(cells: result.cells, cols: cols)
    if let outPath = option("--out") {
        try! fit.text.write(toFile: outPath, atomically: true, encoding: .utf8)
    }
    if fit.fits {
        print("discord \(cols)x\(result.rows): \(fit.count)/\(DiscordExport.messageLimit) chars — fits (desktop only; mobile shows plain text)")
    } else if let suggested = fit.suggestedCols {
        print("discord \(cols)x\(result.rows): \(fit.count)/\(DiscordExport.messageLimit) chars — OVER LIMIT; try --cols \(suggested)")
    }
    exit(fit.fits ? 0 : 1)
}

if cmd == "census" {
    guard args.count >= 2 else {
        FileHandle.standardError.write("usage: ascii-cli census <image> --cols N [--mode M] [--tone T]\n".data(using: .utf8)!)
        exit(2)
    }
    let cols = option("--cols").flatMap(Int.init) ?? 100
    let mode = option("--mode").flatMap(ConvertMode.init(rawValue:)) ?? .full
    let toneMap = option("--tone").flatMap(ToneMap.init(rawValue:)) ?? .stretch
    guard let (res, stats) = Converter.convertDetailed(url: URL(fileURLWithPath: args[1]), cols: cols,
                                                       mode: mode, dic: dic, toneMap: toneMap,
                                                       invert: option("--invert") != nil) else {
        FileHandle.standardError.write("error: could not load \(args[1])\n".data(using: .utf8)!)
        exit(1)
    }
    var hist: [Int: Int] = [:]
    for g in res.chosen { hist[g, default: 0] += 1 }
    let witnesses = Converter.scope(stats: stats, chosen: res.chosen, cols: cols, toneMap: toneMap)
    let n = Float(res.chosen.count)
    print("census \(cols)x\(res.rows) mode \(mode.rawValue) tone \(toneMap.rawValue)")
    for (g, count) in hist.sorted(by: { $0.value > $1.value }) {
        print("\(dic.glyphs[g])\t\(count)\t\(String(format: "%.1f%%", 100 * Float(count) / n))")
    }
    let clip = witnesses.clipping.filter { $0 > 0 }.count
    let band = witnesses.banding.filter { $0 > 0 }.count
    let peak = witnesses.peaking.filter { $0 > 0 }.count
    print(String(format: "clipping %d cells (%.1f%%)  banding %d (%.1f%%)  peaking %d (%.1f%%)",
                 clip, 100 * Float(clip) / n, band, 100 * Float(band) / n, peak, 100 * Float(peak) / n))
    let ambiguous = TextHygiene.ambiguousWidthCount(res.lines.joined())
    if ambiguous > 0 {
        print("warning: \(ambiguous) cells use East-Asian-Ambiguous-width glyphs; CJK terminal locales may render them double-width")
    }
    exit(0)
}

if cmd == "osc52" {
    guard args.count >= 2, let data = FileManager.default.contents(atPath: args[1]) else {
        FileHandle.standardError.write("usage: ascii-cli osc52 <file.txt>\n".data(using: .utf8)!)
        exit(2)
    }
    // Most terminals cap OSC 52 payloads around 74994 base64 chars
    // (tmux default); larger pastes are silently dropped by some.
    let b64 = data.base64EncodedString()
    if b64.count > 74994 {
        FileHandle.standardError.write("warning: payload \(b64.count) base64 chars exceeds the common 74994 OSC 52 cap; some terminals will drop it\n".data(using: .utf8)!)
    }
    print("\u{1B}]52;c;\(b64)\u{07}", terminator: "")
    exit(0)
}

if cmd == "batch" {
    guard args.count >= 2, let outdir = option("--outdir") else {
        FileHandle.standardError.write("usage: ascii-cli batch <dir> --outdir D --cols N [--mode M] [--render]\n".data(using: .utf8)!)
        exit(2)
    }
    let cols = option("--cols").flatMap(Int.init) ?? 100
    let mode = option("--mode").flatMap(ConvertMode.init(rawValue:)) ?? .full
    let toneMap = option("--tone").flatMap(ToneMap.init(rawValue:)) ?? .stretch
    let exts: Set<String> = ["png", "jpg", "jpeg", "heic", "tif", "tiff", "bmp", "gif", "webp"]
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(atPath: args[1]) else {
        FileHandle.standardError.write("error: cannot read \(args[1])\n".data(using: .utf8)!)
        exit(1)
    }
    try! fm.createDirectory(atPath: outdir, withIntermediateDirectories: true)
    var done = 0, failed = 0
    for name in entries.sorted() {
        guard exts.contains((name as NSString).pathExtension.lowercased()) else { continue }
        let src = URL(fileURLWithPath: args[1]).appendingPathComponent(name)
        let stem = (name as NSString).deletingPathExtension
        guard let res = Converter.convert(url: src, cols: cols, mode: mode, dic: dic,
                                          toneMap: toneMap, invert: option("--invert") != nil) else {
            FileHandle.standardError.write("skip (unreadable): \(name)\n".data(using: .utf8)!)
            failed += 1
            continue
        }
        let text = TextHygiene.apply(lines: res.lines, options: hygieneOptions())
        try! text.write(toFile: outdir + "/" + stem + ".txt", atomically: true, encoding: .utf8)
        if option("--render") != nil, let png = Render.png(lines: res.lines, font: dic.font) {
            try! png.write(to: URL(fileURLWithPath: outdir + "/" + stem + ".png"))
        }
        done += 1
        print("\(name) -> \(stem).txt (\(res.cols)x\(res.rows))")
    }
    print("batch: \(done) converted, \(failed) failed")
    exit(done > 0 ? 0 : 1)
}

if cmd == "word" {
    guard args.count >= 2, let word = option("--word") else {
        FileHandle.standardError.write("usage: ascii-cli word <image> --word TEXT --cols N [--out f.txt] [--render f.png]\n".data(using: .utf8)!)
        exit(2)
    }
    let cols = option("--cols").flatMap(Int.init) ?? 80
    guard let lines = WordMode.convert(url: URL(fileURLWithPath: args[1]), cols: cols, word: word, dic: dic,
                                       inkCutoff: option("--ink").flatMap(Float.init) ?? 0.10) else {
        FileHandle.standardError.write("error: could not load \(args[1])\n".data(using: .utf8)!)
        exit(1)
    }
    if let outPath = option("--out") {
        let text = TextHygiene.apply(lines: lines, options: hygieneOptions())
        try! text.write(toFile: outPath, atomically: true, encoding: .utf8)
    }
    if let renderPath = option("--render"), let data = Render.png(lines: lines, font: dic.font) {
        try! data.write(to: URL(fileURLWithPath: renderPath))
    }
    print("word \(cols)x\(lines.count)")
    exit(0)
}

if cmd == "gif" {
    guard args.count >= 3 else {
        FileHandle.standardError.write("usage: ascii-cli gif <in.gif> <out.gif> --cols N [--mode M] [--colour]\n".data(using: .utf8)!)
        exit(2)
    }
    let cols = option("--cols").flatMap(Int.init) ?? 60
    let mode = option("--mode").flatMap(ConvertMode.init(rawValue:)) ?? .tone
    let colour: ColourMode? = option("--colour") != nil ? .source : nil
    guard let data = GifConvert.convert(url: URL(fileURLWithPath: args[1]), cols: cols,
                                        mode: mode, dic: dic, colour: colour) else {
        FileHandle.standardError.write("error: could not convert \(args[1])\n".data(using: .utf8)!)
        exit(1)
    }
    try! data.write(to: URL(fileURLWithPath: args[2]))
    print("gif written: \(args[2]) (\(data.count) bytes)")
    exit(0)
}

if cmd == "bounds" {
    // NOTE: the shared `url` global is declared further down (top-level
    // order) - referencing it here bridges a zeroed URL and segfaults.
    // Every early command builds its own, like isolate does.
    guard args.count >= 2 else {
        FileHandle.standardError.write("usage: ascii-cli bounds <image>\n".data(using: .utf8)!)
        exit(2)
    }
    guard let b = SubjectIsolate.subjectBounds(url: URL(fileURLWithPath: args[1])) else {
        FileHandle.standardError.write("no subject found\n".data(using: .utf8)!)
        exit(1)
    }
    print(String(format: "bounds x %.3f y %.3f w %.3f h %.3f", b.minX, b.minY, b.width, b.height))
    exit(0)
}

if cmd == "isolate" {
    // F5 - subject isolation via the system Vision foreground mask:
    // subject kept, everything else becomes paper white. Output feeds
    // any other command. macOS 14+.
    guard args.count >= 3 else {
        FileHandle.standardError.write("usage: ascii-cli isolate <image> <out.png>\n".data(using: .utf8)!)
        exit(2)
    }
    guard #available(macOS 14.0, *) else {
        FileHandle.standardError.write("isolate needs macOS 14+\n".data(using: .utf8)!)
        exit(1)
    }
    let srcURL = URL(fileURLWithPath: args[1]) as CFURL
    guard let src = CGImageSourceCreateWithURL(srcURL, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        FileHandle.standardError.write("error: could not load \(args[1])\n".data(using: .utf8)!)
        exit(1)
    }
    let request = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cgImage: cg)
    do {
        try handler.perform([request])
        guard let obs = request.results?.first else {
            FileHandle.standardError.write("error: no foreground subject found\n".data(using: .utf8)!)
            exit(1)
        }
        let buffer = try obs.generateMaskedImage(ofInstances: obs.allInstances,
                                                 from: handler,
                                                 croppedToInstancesExtent: false)
        let ci = CIImage(cvPixelBuffer: buffer)
        // Composite over white paper: masked image has transparency outside subject.
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: ci.extent)
        let composited = ci.composited(over: white)
        let context = CIContext()
        guard let outCG = context.createCGImage(composited, from: ci.extent) else {
            FileHandle.standardError.write("error: render failed\n".data(using: .utf8)!)
            exit(1)
        }
        let outURL = URL(fileURLWithPath: args[2]) as CFURL
        let dest = CGImageDestinationCreateWithURL(outURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, outCG, nil)
        guard CGImageDestinationFinalize(dest) else {
            FileHandle.standardError.write("error: write failed\n".data(using: .utf8)!)
            exit(1)
        }
        print("isolated subject written: \(args[2])")
        exit(0)
    } catch {
        FileHandle.standardError.write("error: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
}

if cmd == "subcell" {
    guard args.count >= 2 else {
        FileHandle.standardError.write("usage: ascii-cli subcell <image> --cols N --kind braille|half|quad|sextant [--bin fixed|otsu|fs|atkinson|stucki] [--threshold T] [--delivery coreText|terminal|ghostty] [--invert] [--out f.txt] [--render f.png] [--proxy f.png] [--geometric]\n".data(using: .utf8)!)
        exit(2)
    }
    let cols = option("--cols").flatMap(Int.init) ?? 80
    let kind = option("--kind").flatMap(SubCellKind.init(rawValue:)) ?? .braille
    let threshold = option("--threshold").flatMap(Float.init) ?? 0.5
    let bin: Binarize
    switch option("--bin") ?? "fs" {
    case "fixed": bin = .fixed(threshold)
    case "fs": bin = .floydSteinberg
    case "atkinson": bin = .atkinson
    case "stucki": bin = .stucki
    default: bin = .otsu
    }
    let delivery = option("--delivery").flatMap(SubCell.Delivery.init(rawValue:)) ?? .coreText
    guard let lines = SubCell.convert(url: URL(fileURLWithPath: args[1]), cols: cols,
                                      kind: kind, binarize: bin, aspect: dic.aspect,
                                      delivery: delivery.ratio, invert: option("--invert") != nil) else {
        FileHandle.standardError.write("error: could not load \(args[1])\n".data(using: .utf8)!)
        exit(1)
    }
    if let outPath = option("--out") {
        let text = TextHygiene.apply(lines: lines, options: hygieneOptions())
        try! text.write(toFile: outPath, atomically: true, encoding: .utf8)
    }
    if let proxyPath = option("--proxy"), let data = SubCell.proxyPNG(lines: lines, kind: kind) {
        try! data.write(to: URL(fileURLWithPath: proxyPath))
    }
    if let renderPath = option("--render") {
        // Sextants are absent from most mono fonts: their preview must
        // be geometric or it is tofu. Other kinds default to the real
        // font (the honest delivery proof); --geometric forces shapes.
        let data = (kind == .sextant || option("--geometric") != nil)
            ? Render.subcellPNG(lines: lines, kind: kind)
            : Render.png(lines: lines, font: dic.font)
        if let data { try! data.write(to: URL(fileURLWithPath: renderPath)) }
    }
    print("subcell \(kind.rawValue) \(cols)x\(lines.count)")
    exit(0)
}

if cmd == "unproxy" {
    guard args.count >= 2 else {
        FileHandle.standardError.write("usage: ascii-cli unproxy <proxy.png> --kind braille|half|quad|sextant --cols N --rows N [--out f.txt]\n".data(using: .utf8)!)
        exit(2)
    }
    guard let kind = option("--kind").flatMap(SubCellKind.init(rawValue:)),
          let cols = option("--cols").flatMap(Int.init),
          let rows = option("--rows").flatMap(Int.init) else {
        FileHandle.standardError.write("unproxy needs --kind, --cols and --rows (the proxy's cell grid)\n".data(using: .utf8)!)
        exit(2)
    }
    guard let lines = SubCell.fromProxy(url: URL(fileURLWithPath: args[1]), kind: kind, cols: cols, rows: rows) else {
        FileHandle.standardError.write("error: could not load \(args[1])\n".data(using: .utf8)!)
        exit(1)
    }
    if let outPath = option("--out") {
        try! (lines.joined(separator: "\n") + "\n").write(toFile: outPath, atomically: true, encoding: .utf8)
    } else {
        print(lines.joined(separator: "\n"))
    }
    exit(0)
}

guard (cmd == "convert" || cmd == "stages"), args.count >= 2 else {
    FileHandle.standardError.write("usage: ascii-cli convert|stages <image> --cols N --mode M ...\n".data(using: .utf8)!)
    exit(2)
}
let imagePath = args[1]
let cols = option("--cols").flatMap(Int.init) ?? 100
let mode = option("--mode").flatMap(ConvertMode.init(rawValue:)) ?? .full
let url = URL(fileURLWithPath: imagePath)

// Optional dither override (F2): any dither flag switches from the
// mode's legacy default to the explicit shelf setting.
var dither: Dither?
if let k = option("--kernel").flatMap(DiffusionKernel.init(rawValue:)) {
    dither = .diffusion(kernel: k, amount: option("--damount").flatMap(Float.init) ?? 1,
                        serpentine: option("--nserpentine") == nil)
} else if let size = option("--ordered").flatMap(Int.init) {
    dither = .ordered(size: size, amount: option("--damount").flatMap(Float.init) ?? 1)
} else if option("--green-noise") != nil {
    dither = .greenNoise(amount: option("--green-noise").flatMap(Float.init) ?? 0.5,
                         seed: option("--seed").flatMap(Int.init) ?? 0)
} else if option("--noise-amount") != nil || option("--seed") != nil {
    dither = .blueNoise(amount: option("--noise-amount").flatMap(Float.init) ?? 0.5,
                        seed: option("--seed").flatMap(Int.init) ?? 0)
}
var weights: (r: Double, g: Double, b: Double) = (0.2126, 0.7152, 0.0722)
if let w = option("--weights") {
    let parts = w.split(separator: ",").compactMap { Double($0) }
    if parts.count == 3 { weights = (parts[0], parts[1], parts[2]) }
}
let paper = option("--paper").flatMap(Double.init) ?? 0
let unsharp = option("--unsharp").flatMap(Float.init) ?? 0
let toneMap = option("--tone").flatMap(ToneMap.init(rawValue:)) ?? .stretch
let invert = option("--invert") != nil
let fill = option("--fill") != nil
let budget = option("--budget").flatMap(Int.init) ?? 0

if cmd == "stages" {
    guard let outdir = option("--outdir") else {
        FileHandle.standardError.write("stages needs --outdir dir\n".data(using: .utf8)!)
        exit(2)
    }
    guard let s = Converter.stages(url: url, cols: cols, mode: mode, dic: dic,
                                   dither: dither, weights: weights, paper: paper, unsharp: unsharp,
                                   dark: option("--dark") != nil, toneMap: toneMap, invert: invert,
                                   fill: fill, budget: budget) else {
        FileHandle.standardError.write("error: could not load \(imagePath)\n".data(using: .utf8)!)
        exit(1)
    }
    try! FileManager.default.createDirectory(atPath: outdir, withIntermediateDirectories: true)
    try! s.toneField.write(to: URL(fileURLWithPath: outdir + "/tone.png"))
    try! s.edgeMap.write(to: URL(fileURLWithPath: outdir + "/edges.png"))
    try! s.glyphMap.write(to: URL(fileURLWithPath: outdir + "/glyphs.png"))
    print("stages written to \(outdir)")
    exit(0)
}

let start = Date()
guard let result = Converter.convert(url: url, cols: cols, mode: mode, dic: dic,
                                     dither: dither, weights: weights, paper: paper, unsharp: unsharp,
                                     dark: option("--dark") != nil, toneMap: toneMap, invert: invert,
                                     fill: fill, budget: budget) else {
    FileHandle.standardError.write("error: could not load \(imagePath)\n".data(using: .utf8)!)
    exit(1)
}
let elapsed = Date().timeIntervalSince(start)
if let outPath = option("--out") {
    let text = TextHygiene.apply(lines: result.lines, options: hygieneOptions())
    try! text.write(toFile: outPath, atomically: true, encoding: .utf8)
}
if let pdfPath = option("--pdf") {
    if let data = Render.pdf(lines: result.lines, font: dic.font, dark: option("--dark") != nil) {
        try! data.write(to: URL(fileURLWithPath: pdfPath))
    }
}
if let renderPath = option("--render") {
    if let data = Render.png(lines: result.lines, font: dic.font, dark: option("--dark") != nil) {
        try! data.write(to: URL(fileURLWithPath: renderPath))
    }
}
print("\(mode.rawValue) \(result.cols)x\(result.rows) in \(String(format: "%.2f", elapsed))s")
