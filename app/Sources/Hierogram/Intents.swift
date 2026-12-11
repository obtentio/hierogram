import AppIntents
import AppKit
import AsciiCore
import Foundation
import UniformTypeIdentifiers

// A8: the headless door. Three thin wrappers over the same pipeline
// the window uses — Shortcuts can batch a folder of logos into a
// family of .txt banners without opening a window, and Spotlight/Siri
// get verbs. Deterministic: same image + same recipe = same bytes.

private func tempURL(ext: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("hierogram-intent-\(UUID().uuidString).\(ext)")
}

private func settingsFor(dialect: String?, columns: Int?) -> Settings {
    var s = Settings()
    if let columns { s.cols = max(8, min(400, columns)) }
    if let dialect {
        let map = ["glyphs": DialectChoice.glyphs, "braille": .braille, "half": .half,
                   "quad": .quad, "sextant": .sextant, "word": .word]
        if let d = map[dialect.lowercased()] { s.dialect = d }
    }
    return s
}

struct ConvertImageIntent: AppIntent {
    static var title: LocalizedStringResource = "Convert Image to ASCII"
    static var description = IntentDescription("Converts an image to measured ASCII text with Hierogram.")

    @Parameter(title: "Image") var image: IntentFile
    @Parameter(title: "Columns", default: 100) var columns: Int
    @Parameter(title: "Dialect", default: "glyphs") var dialect: String

    static var parameterSummary: some ParameterSummary {
        Summary("Convert \(\.$image) at \(\.$columns) columns")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let url = tempURL(ext: image.fileURL?.pathExtension ?? "png")
        try image.data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = settingsFor(dialect: dialect, columns: columns)
        let dic = GlyphDictionary.sfMono(kind: s.dictKind)
        let out = Model.runPipeline(url: url, s: s, dic: dic, aspect: nil)
        guard out.ok else {
            throw IntentError(message: "Hierogram could not read that image.")
        }
        let body = TextHygiene.apply(lines: out.lines, options: s.hygiene) + "\n"
        let name = (image.filename as NSString).deletingPathExtension + ".txt"
        return .result(value: IntentFile(data: Data(body.utf8), filename: name, type: .plainText))
    }
}

struct ApplyRecipeIntent: AppIntent {
    static var title: LocalizedStringResource = "Apply Hierogram Recipe"
    static var description = IntentDescription("Converts an image with a saved .hierogram.json recipe, byte-deterministic.")

    @Parameter(title: "Image") var image: IntentFile
    @Parameter(title: "Recipe", supportedTypeIdentifiers: ["public.json"]) var recipe: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Convert \(\.$image) with recipe \(\.$recipe)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let file = try? dec.decode(RecipeFile.self, from: recipe.data),
              ["hierogram-recipe", "glyphpress-recipe"].contains(file.format) else {
            throw IntentError(message: "That file is not a Hierogram recipe.")
        }
        let url = tempURL(ext: image.fileURL?.pathExtension ?? "png")
        try image.data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = file.settings
        let dic = s.dictKind == .braille ? GlyphDictionary.brailleFallback()
                                         : GlyphDictionary.sfMono(kind: s.dictKind)
        let out = Model.runPipeline(url: url, s: s, dic: dic, aspect: nil)
        guard out.ok else {
            throw IntentError(message: "Hierogram could not read that image.")
        }
        let body = TextHygiene.apply(lines: out.lines, options: s.hygiene) + "\n"
        let name = (image.filename as NSString).deletingPathExtension + ".txt"
        return .result(value: IntentFile(data: Data(body.utf8), filename: name, type: .plainText))
    }
}

struct OpenInHierogramIntent: AppIntent {
    static var title: LocalizedStringResource = "Open in Hierogram"
    static var description = IntentDescription("Opens an image in the Hierogram window.")
    static var openAppWhenRun = true

    @Parameter(title: "Image") var image: IntentFile

    func perform() async throws -> some IntentResult {
        let url = tempURL(ext: image.fileURL?.pathExtension ?? "png")
        try image.data.write(to: url)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: Bundle.main.bundleURL, configuration: config)
        return .result()
    }
}

struct IntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

struct HierogramShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ConvertImageIntent(),
                    phrases: ["Convert \(\.$image) with \(.applicationName)",
                              "Make ASCII with \(.applicationName)"],
                    shortTitle: "Convert Image",
                    systemImageName: "textformat")
        AppShortcut(intent: ApplyRecipeIntent(),
                    phrases: ["Apply a recipe with \(.applicationName)"],
                    shortTitle: "Apply Recipe",
                    systemImageName: "slider.horizontal.3")
        AppShortcut(intent: RemoveBackgroundIntent(),
                    phrases: ["Remove Background with \(.applicationName)"],
                    shortTitle: "Remove Background",
                    systemImageName: "person.crop.rectangle")
        AppShortcut(intent: OpenInHierogramIntent(),
                    phrases: ["Open \(\.$image) in \(.applicationName)"],
                    shortTitle: "Open Image",
                    systemImageName: "photo")
    }
}
struct RemoveBackgroundIntent: AppIntent {
    static var title: LocalizedStringResource = "Remove Background"
    static var description = IntentDescription("Removes image backgrounds offline and returns transparent PNGs. Use with Get Contents of Folder in a Finder Quick Action.")
    @Parameter(title:"Images") var images: [IntentFile]
    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> {
        var results: [IntentFile] = []
        let ml = CoreMLMatting.loadAvailable()
        for image in images {
            let url = tempURL(ext:image.fileURL?.pathExtension ?? "png")
            try image.data.write(to:url)
            defer { try? FileManager.default.removeItem(at:url) }
            guard let cg = Converter.loadOrientedImage(url:url) else { throw IntentError(message:"Can't Open Image") }
            let mask = ml?.predictMask(for:cg) ?? SubjectIsolate.analyze(image:cg).flatMap { $0.softMask(for:Set($0.instanceIDs)) }
            guard let mask, let output = SubjectIsolate.transparentCutout(image:cg,mask:mask) else { throw IntentError(message:"Can't Remove Background") }
            results.append(IntentFile(data:output.pngData,filename:(image.filename as NSString).deletingPathExtension+"-cutout.png",type:.png))
        }
        return .result(value:results)
    }
}
