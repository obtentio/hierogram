import AppKit
import AsciiCore
import CoreText
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Every way out of the app. Exports are always clean renders of the
// recipe (plus workbench overrides). Dual-layer PNGs capture the composite
// display at its full pixel resolution.

extension Model {
    // MARK: Panels

    func savePanel(defaultName: String, contentType: UTType, write: @escaping (URL) -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultName
        panel.allowedContentTypes = [contentType]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            write(url)
        }
    }

    func noteExport(_ url: URL, kind: String) {
        lastExportURL = url
        Telemetry.log("export", ["kind": kind])
        showToast("Saved \(url.lastPathComponent)")
    }

    func openImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { load(url: url) }
    }

    func revealInFinder() {
        let url = lastExportURL ?? sourceURL
        guard let url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private var baseName: String {
        sourceURL?.deletingPathExtension().lastPathComponent ?? "hierogram"
    }

    // MARK: Text

    func exportText() {
        guard !lines.isEmpty else { return }
        let body = formattedText()
        savePanel(defaultName: baseName + ".txt", contentType: .plainText) { url in
            do {
                try (body + (self.settings.crlf ? "\r\n" : "\n")).write(to: url, atomically: true, encoding: .utf8)
                self.noteExport(url, kind: "text")
            } catch {
                self.showToast("Could not write the text file.")
            }
        }
    }

    func copyPlain() {
        guard !lines.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(artDepth == .stereogram ? lines.joined(separator:"\n") : formattedText(), forType: .string)
        Telemetry.log("export", ["kind": "copy-text"])
        showToast("Copied plain text")
    }

    /// A7 multi-flavor clipboard: plain text plus a monospace rich
    /// rendering in one copy. Mail/Notes/TextEdit/Pages take the rich
    /// flavor; terminals, Discord and code editors take the string.
    /// Chat color-via-RTF is unverified and never promised.
    func copyRich() {
        guard !lines.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.string, .rtf, .html], owner: nil)
        pb.setString(formattedText(), forType: .string)
        let rtf: Data?
        let html: String
        if !colourCells.isEmpty {
            rtf = Render.rtf(cells: colourCells, fontName: "Menlo", pointSize: 12).data(using: .utf8)
            html = Render.htmlColour(cells: colourCells)
        } else {
            let font = NSFont(name: "Menlo", size: 12) ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            let attr = NSAttributedString(string: text, attributes: [.font: font])
            rtf = try? attr.data(from: NSRange(location: 0, length: attr.length),
                                 documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            html = Render.html(lines: lines)
        }
        if let rtf { pb.setData(rtf, forType: .rtf) }
        pb.setString(html, forType: .html)
        Telemetry.log("export", ["kind": "copy-rich", "colour": "\(settings.colour != .off)"])
        showToast(colourCells.isEmpty
                  ? "Copied text + monospace rich text — Mail/Notes take the font, terminals take the text"
                  : "Copied text + coloured rich text — Mail/Notes take colour, terminals and chat take text")
    }

    // MARK: Discord

    func copyDiscord() {
        guard !lines.isEmpty else { return }
        let body: String
        if !colourCells.isEmpty {
            let fit = DiscordExport.fit(cells: colourCells, cols: settings.cols)
            guard fit.fits else {
                showToast("Over Discord's 2,000 characters — use Fit to Discord first")
                return
            }
            body = DiscordExport.message(cells: colourCells)
        } else {
            let fenced = DiscordExport.plainMessage(lines: lines, options: settings.hygiene)
            guard fenced.count <= DiscordExport.messageLimit else {
                showToast("Over Discord's 2,000 characters — use Fit to Discord first")
                return
            }
            body = fenced
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(body, forType: .string)
        Telemetry.log("export", ["kind": "copy-discord"])
        showToast("Copied for Discord — desktop clients only")
    }

    // MARK: Raster / print

    /// The clean export render for the current dialect and colour.
    func exportImageData(pointSize: CGFloat = 16) -> Data? {
        let png: Data?
        if workspaceMode == .cutout {
            guard let result = cutoutForExport(), let cutout = CutoutFinish.png(result.image) else { return nil }
            png = cutout
        } else if dualLayer != .off {
            guard let cg = displayImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        } else if let stats, settings.art.ink != "Type" || settings.art.second != nil || settings.art.paper != "Auto" || settings.art.clearPaper || !settings.art.inkHex.isEmpty || !settings.art.cellHex.isEmpty {
            png = ArtInk.render(stats:stats,cols:settings.cols,recipe:settings.art,text:settings.word,dark:settings.dark,cell:pointSize/2,lines:lines,mask:artMaskField,overrides:overrides,colours:colourCells,curve:settings.toneMap).flatMap { CutoutFinish.png($0) }
        } else if let kind = settings.dialect.kind {
            png = Render.subcellPNG(lines: lines, kind: kind, dot: 8, dark: settings.dark)
        } else if !colourCells.isEmpty {
            png = Render.pngColour(cells: colourCells, font: dic.font, pointSize: pointSize)
        } else {
            png = Render.png(lines: lines, font: dic.font, pointSize: pointSize, dark: settings.dark)
        }
        guard let png, let recipe = recipeDragData() else { return nil }
        return PNGRecipe.embed(json: recipe, in: png)
    }

    func copyPNG() {
        guard let data = exportImageData() else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(data, forType: .png)
        Telemetry.log("export", ["kind": "copy-png"])
        showToast("Copied PNG")
    }

    func exportArtKnockout() {
        guard let stats else { showToast("Choose a glyph ink to export a knockout."); return }
        var art = settings.art; art.clearPaper = true
        guard let image = ArtInk.render(stats:stats,cols:settings.cols,recipe:art,text:settings.word,dark:settings.dark,lines:lines,mask:artMaskField,overrides:overrides,colours:colourCells,curve:settings.toneMap), let png = CutoutFinish.png(image) else { return }
        var replay = settings;replay.art = art
        let encoder = JSONEncoder();encoder.dateEncodingStrategy = .iso8601
        guard let json = try? encoder.encode(RecipeFile(name:recipeName ?? baseName,settings:replay,cutout:cutoutState)),let data = PNGRecipe.embed(json:json,in:png) else {return}
        savePanel(defaultName:baseName+"-knockout.png",contentType:.png) { url in
            do {try data.write(to:url); self.noteExport(url,kind:"knockout")} catch {self.showToast("Could not write knockout PNG.")}
        }
    }

    var usesArtDrawing: Bool { settings.art.ink != "Type" || settings.art.second != nil || settings.art.paper != "Auto" || settings.art.clearPaper || !settings.art.inkHex.isEmpty || !settings.art.cellHex.isEmpty }

    func exportPNG() {
        guard let data = exportImageData() else { return }
        savePanel(defaultName: baseName + ".png", contentType: .png) { url in
            do {
                try data.write(to: url)
                self.noteExport(url, kind: "png")
            } catch {
                self.showToast("Could not write the PNG.")
            }
        }
    }

    func exportPDF(a4: Bool = false) {
        guard !lines.isEmpty else { return }
        let page = a4 ? CGSize(width: 595, height: 842) : CGSize(width: 612, height: 792)
        let data: Data?
        if usesArtDrawing,dualLayer == .off,workspaceMode == .glyphs,let stats {
            let buffer=NSMutableData();var box=CGRect(origin:.zero,size:page)
            if let consumer=CGDataConsumer(data:buffer),let g=CGContext(consumer:consumer,mediaBox:&box,nil) {
                g.beginPDFPage(nil);let width=Double(settings.cols*8),height=Double(rows*16),scale=min((page.width-48)/width,(page.height-48)/height)
                g.translateBy(x:(page.width-width*scale)/2,y:(page.height-height*scale)/2);g.scaleBy(x:scale,y:scale)
                ArtInk.draw(stats:stats,cols:settings.cols,recipe:settings.art,text:settings.word,dark:settings.dark,in:g,lines:lines,mask:artMaskField,overrides:overrides,colours:colourCells,curve:settings.toneMap)
                g.endPDFPage();g.closePDF();data=buffer as Data
            } else {data=nil}
        } else if usesArtDrawing, let png = exportImageData(), let source = CGImageSourceCreateWithData(png as CFData,nil), let image = CGImageSourceCreateImageAtIndex(source,0,nil) {
            let buffer = NSMutableData()
            var box = CGRect(origin:.zero,size:page)
            if let consumer = CGDataConsumer(data:buffer), let context = CGContext(consumer:consumer,mediaBox:&box,nil) {
                context.beginPDFPage(nil)
                let scale = min((page.width-48)/CGFloat(image.width),(page.height-48)/CGFloat(image.height))
                let size = CGSize(width:CGFloat(image.width)*scale,height:CGFloat(image.height)*scale)
                context.draw(image,in:CGRect(x:(page.width-size.width)/2,y:(page.height-size.height)/2,width:size.width,height:size.height))
                context.endPDFPage();context.closePDF();data = buffer as Data
            } else {data = nil}
        } else {data = Render.pdf(lines:lines,font:dic.font,page:page,dark:settings.dark)}
        guard let data else { return }
        savePanel(defaultName: baseName + ".pdf", contentType: .pdf) { url in
            do {
                try data.write(to: url)
                self.noteExport(url, kind: "pdf")
            } catch {
                self.showToast("Could not write the PDF.")
            }
        }
    }

    func exportHTML() {
        guard !lines.isEmpty else { return }
        let body: String
        if usesArtDrawing, let png = exportImageData() {body = "<!doctype html><meta charset=\"utf-8\"><img alt=\"Hierogram artwork\" style=\"max-width:100%;height:auto\" src=\"data:image/png;base64,"+png.base64EncodedString()+"\">"}
        else { body = colourCells.isEmpty ? Render.html(lines:lines) : Render.htmlColour(cells:colourCells) }
        savePanel(defaultName: baseName + ".html", contentType: .html) { url in
            do {
                try body.write(to: url, atomically: true, encoding: .utf8)
                self.noteExport(url, kind: "html")
            } catch {
                self.showToast("Could not write the HTML.")
            }
        }
    }

    func exportSVG() {
        guard !lines.isEmpty else { return }
        let body: String
        if dualLayer == .off,let stats,[settings.art.ink,settings.art.second ?? ""].contains(where:{SignatureInk.names.contains($0)}) {
            body=SignatureInk.sceneSVG(stats:stats,cols:settings.cols,recipe:settings.art,text:settings.word,dark:settings.dark,lines:lines,mask:artMaskField,overrides:overrides,colours:colourCells,curve:settings.toneMap)
        }
        else if usesArtDrawing, let png = exportImageData() {body = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(settings.cols*8)\" height=\"\(rows*16)\"><image width=\"100%\" height=\"100%\" href=\"data:image/png;base64,"+png.base64EncodedString()+"\"/></svg>"}
        else {body = colourCells.isEmpty ? Render.svg(lines:lines,font:dic.font,pointSize:14,dark:settings.dark) : Render.svgColour(cells:colourCells,font:dic.font,pointSize:14)}
        savePanel(defaultName: baseName + ".svg", contentType: .svg) { url in
            do {
                try body.write(to: url, atomically: true, encoding: .utf8)
                self.noteExport(url, kind: "svg")
            } catch {
                self.showToast("Could not write the SVG.")
            }
        }
    }

    func exportRTF() {
        let body: String
        if colourCells.isEmpty {
            let attr = NSAttributedString(string:formattedText(),attributes:[.font:NSFont.monospacedSystemFont(ofSize:12,weight:.regular)])
            guard let data = try? attr.data(from:NSRange(location:0,length:attr.length),documentAttributes:[.documentType:NSAttributedString.DocumentType.rtf]), let rtf = String(data:data,encoding:.ascii) else {return}
            body = rtf
        } else {body = Render.rtf(cells:colourCells,fontName:"SF Mono",pointSize:12)}
        savePanel(defaultName: baseName + ".rtf", contentType: .rtf) { url in
            do {
                try body.write(to: url, atomically: true, encoding: .utf8)
                self.noteExport(url, kind: "rtf")
            } catch {
                self.showToast("Could not write the RTF.")
            }
        }
    }

    // MARK: Terminal / scene

    func exportANSI() {
        guard !colourCells.isEmpty else {
            showToast("ANSI export needs a colour mode")
            return
        }
        let body = Render.ansi(cells: colourCells, depth: settings.destination.ansiDepth)
        savePanel(defaultName: baseName + ".ans.txt", contentType: .plainText) { url in
            do {
                try body.write(to: url, atomically: true, encoding: .utf8)
                self.noteExport(url, kind: "ansi-\(self.settings.destination.ansiDepth)")
            } catch {
                self.showToast("Could not write the ANSI file.")
            }
        }
    }

    func copyANSI() {
        guard !colourCells.isEmpty else {
            showToast("ANSI copy needs a colour mode")
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(Render.ansi(cells: colourCells, depth: settings.destination.ansiDepth), forType: .string)
        Telemetry.log("export", ["kind": "copy-ansi"])
        showToast("Copied ANSI — cat it in a terminal")
    }

    func exportANS() {
        guard !colourCells.isEmpty else {
            showToast("Scene .ans export needs a colour mode")
            return
        }
        let cells = colourCells
        let title = baseName
        savePanel(defaultName: baseName + ".ans", contentType: UTType(filenameExtension: "ans") ?? .data) { url in
            let data = SceneExport.ansFile(cells: cells, title: title, author: "", group: "")
            do {
                try data.write(to: url)
                self.noteExport(url, kind: "ans-sauce")
            } catch {
                self.showToast("Could not write the .ans file.")
            }
        }
    }

    // MARK: GIF (progress + cancel, bounded frames)

    var sourceIsAnimated: Bool {
        guard let url = sourceURL,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(src) > 1
    }

    func exportGIF() {
        if settings.art.ink == "Breathe" {exportSignatureGIF();return}
        guard let url = sourceURL, sourceIsAnimated else {
            showToast("The source is a still image — drop an animated GIF")
            return
        }
        let s = settings
        let dic = self.dic
        let edits = overrides, artMask = artMaskField
        let flag = CancelFlag()
        gifFlag = flag
        gifError = nil
        gifProgress = (0, 1)
        Telemetry.log("export", ["kind": "gif-start"])
        Task {
            let data = await Task.detached(priority: .userInitiated) {
                GifConvert.convert(url: url, cols: s.cols, mode: s.mode, dic: dic, maxFrames: 30,
                                   colour: s.colour.mode == .palette ? .source : s.colour.mode,
                                   renderFrame: s.art == ArtRecipe() ? nil : { frame in
                                       let result = Model.runPipeline(url:url,image:frame,s:s,dic:dic,aspect:s.aspectOverride(sourceW:frame.width,sourceH:frame.height,fontAspect:dic.aspect))
                                       let png:Data?
                                       if let stats = result.stats {
                                           return ArtInk.render(stats:stats,cols:s.cols,recipe:s.art,text:s.word,dark:s.dark,cell:5,lines:result.lines,mask:artMask,overrides:edits,colours:result.colourCells,curve:s.toneMap)
                                       } else if let kind = s.dialect.kind {png = Render.subcellPNG(lines:result.lines,kind:kind,dot:5,dark:s.dark)}
                                       else {png = Render.png(lines:result.lines,font:dic.font,pointSize:10,dark:s.dark)}
                                       return png.flatMap {CGImageSourceCreateWithData($0 as CFData,nil)}.flatMap {CGImageSourceCreateImageAtIndex($0,0,nil)}
                                   },
                                   progress: { done, total in
                                       Task { @MainActor in self.gifProgress = (done, total) }
                                   },
                                   isCancelled: { flag.isSet })
            }.value
            gifProgress = nil
            if flag.isSet {
                showToast("GIF export cancelled")
                return
            }
            guard let data else {
                gifError = "The GIF could not be converted."
                return
            }
            Telemetry.log("export", ["kind": "gif"])
            savePanel(defaultName: baseName + "-ascii.gif", contentType: .gif) { out in
                do {
                    try data.write(to: out)
                    self.noteExport(out, kind: "gif")
                } catch {
                    self.gifError = "Could not write the GIF."
                }
            }
        }
    }

    // MARK: Batch (A8 workflow: a folder in, a family of .txt out)

    func batchConvert() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Convert Folder"
        panel.message = "Every image in the folder becomes a .txt in a Hierogram subfolder, all in the current recipe."
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let exts: Set<String> = ["png", "jpg", "jpeg", "heic", "tif", "tiff", "gif", "bmp", "webp"]
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            showToast("No images in that folder")
            return
        }
        let outDir = dir.appendingPathComponent("Hierogram", isDirectory: true)
        var s = settings
        s.rows = 0   // one recipe, per-image aspect: the family stays honest per picture
        let dic = self.dic
        batchProgress = (0, files.count)
        Telemetry.log("batch_start", ["n": "\(files.count)"])
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (done: Int, failed: [String]) in
                try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                var done = 0
                var failed: [String] = []
                for (i, file) in files.enumerated() {
                    let out = Model.runPipeline(url: file, s: s, dic: dic, aspect: nil)
                    if out.ok {
                        let body = TextHygiene.apply(lines: out.lines, options: s.hygiene)
                        let dest = outDir.appendingPathComponent(file.deletingPathExtension().lastPathComponent + ".txt")
                        do {
                            try (body + "\n").write(to: dest, atomically: true, encoding: .utf8)
                            done += 1
                        } catch {
                            failed.append(file.lastPathComponent)
                        }
                    } else {
                        failed.append(file.lastPathComponent)
                    }
                    let n = i + 1
                    Task { @MainActor in self.batchProgress = (n, files.count) }
                }
                return (done, failed)
            }.value
            batchProgress = nil
            lastExportURL = outDir
            Telemetry.log("batch_done", ["done": "\(result.done)", "failed": "\(result.failed.count)"])
            showToast(result.failed.isEmpty
                      ? "Batch done — \(result.done) text files in Hierogram/"
                      : "Batch done — \(result.done) saved, \(result.failed.count) failed")
        }
    }

    /// Standalone offline batch cutout: folder of photos in → folder of transparent PNGs out.
    func batchCutout() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Remove Backgrounds"
        panel.message = "Every image in the folder becomes a transparent PNG in Hierogram-Cutouts/ (100% offline)."
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let exts: Set<String> = ["png", "jpg", "jpeg", "heic", "tif", "tiff", "bmp", "webp"]
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            showToast("No images in that folder")
            return
        }
        let outDir = dir.appendingPathComponent("Hierogram-Cutouts", isDirectory: true)
        let engine = maskEngine
        let boost = maskBoost
        let edge = maskEdge
        let feather = maskFeather
        let autoTrim = self.autoTrim
        let finish = cutoutFinish
        let cutoff = maskCutoff
        let sharpness = maskSharpness
        batchProgress = (0, files.count)
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (done: Int, failed: [String]) in
                try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

                var done = 0
                var failed: [String] = []
                for (i, file) in files.enumerated() {
                    if let cg = Converter.loadOrientedImage(url: file) {
                        let mask = try? PhotoInference.shared.mask(image:cg,photo:ModelHash.data(Data(contentsOf:file)),engine:engine.rawValue,boost:boost).0
                        if let mask {
                            let crop = autoTrim ? SubjectIsolate.maskBounds(mask) : nil
                            if let tr = CutoutFinish.render(image:cg,mask:mask,crop:crop,options:finish,edge:edge,feather:feather,cutoff:cutoff,sharp:sharpness), let data = CutoutFinish.png(tr.image) {
                                let dest = outDir.appendingPathComponent(file.deletingPathExtension().lastPathComponent + "-cutout.png")
                                do {
                                    try data.write(to: dest)
                                    done += 1
                                } catch {
                                    failed.append(file.lastPathComponent)
                                }
                            } else {
                                failed.append(file.lastPathComponent)
                            }
                        } else {
                            failed.append(file.lastPathComponent)
                        }
                    } else {
                        failed.append(file.lastPathComponent)
                    }
                    let n = i + 1
                    Task { @MainActor in self.batchProgress = (n, files.count) }
                }
                return (done, failed)
            }.value
            batchProgress = nil
            lastExportURL = outDir
            showToast(result.failed.isEmpty
                      ? "Batch cutout done — \(result.done) transparent PNGs in Hierogram-Cutouts/"
                      : "Batch cutout: \(result.done) saved, \(result.failed.count) failed")
        }
    }

    // MARK: Recipes (C7: typed JSON, lineage, drag-in/out)

    static func peekRecipe(url: URL) -> RecipeFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let recipe = try? dec.decode(RecipeFile.self, from: data),
              ["hierogram-recipe", "glyphpress-recipe"].contains(recipe.format) else { return nil }
        return recipe
    }

    func saveRecipe() {
        let settings = self.settings
        let parent = recipeName
        savePanel(defaultName: (recipeName ?? baseName) + ".hierogram.json", contentType: .json) { url in
            let recipe = RecipeFile(name: url.deletingPathExtension().lastPathComponent,
                                    parent: parent, settings: settings, cutout: self.cutoutState)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            enc.dateEncodingStrategy = .iso8601
            do {
                try enc.encode(recipe).write(to: url)
                self.recipeName = recipe.name
                self.recipeParent = parent
                self.noteExport(url, kind: "recipe")
            } catch {
                self.showToast("Could not write the recipe.")
            }
        }
    }

    func loadRecipe(url: URL) {
        guard let recipe = Self.peekRecipe(url: url) else {
            showToast("That file is not a Hierogram recipe")
            return
        }
        pushUndo()
        applyRecipe(recipe)
        Telemetry.log("recipe_load", ["name": recipe.name])
        showToast("Recipe “\(recipe.name)” applied")
    }

    func applyRecipe(_ recipe: RecipeFile) {
        recipeParent = recipe.parent
        recipeName = recipe.name
        settings = recipe.settings
        if let cut = recipe.cutout { restoreCutout(cut) }
    }

    static func extractRecipeFromPNG(data: Data) -> RecipeFile? {
        guard let json = PNGRecipe.extract(from: data) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let recipe = try? decoder.decode(RecipeFile.self, from: json),
              ["hierogram-recipe", "glyphpress-recipe"].contains(recipe.format) else { return nil }
        return recipe
    }

    func openRecipe() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { loadRecipe(url: url) }
    }

    /// Drag-out payload: the current recipe as a promised file.
    func recipeDragData() -> Data? {
        let recipe = RecipeFile(name: recipeName ?? baseName, parent: recipeParent, settings: settings, cutout: cutoutState)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try? enc.encode(recipe)
    }

    // MARK: Golden baseline (C4: accept a grid as truth, diff against it)

    private var goldenURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hierogram", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("golden.json")
    }

    struct Golden: Codable {
        var cols: Int
        var rows: Int
        var lines: [String]
    }

    func saveGolden() {
        guard !lines.isEmpty else { return }
        let enc = JSONEncoder()
        do {
            try enc.encode(Golden(cols: settings.cols, rows: rows, lines: lines)).write(to: goldenURL)
            goldenDiff = nil
            Telemetry.log("golden_accept")
            showToast("Golden baseline accepted — future grids diff against this one")
        } catch {
            showToast("Could not save the golden baseline.")
        }
    }

    func showGoldenDiff() {
        guard let data = try? Data(contentsOf: goldenURL),
              let golden = try? JSONDecoder().decode(Golden.self, from: data) else {
            showToast("No golden baseline yet — accept one first")
            return
        }
        guard golden.cols == settings.cols, golden.rows == rows else {
            showToast("Golden is \(golden.cols)×\(golden.rows), current grid differs — diff needs the same shape")
            return
        }
        var diff: [Int] = []
        for r in 0..<rows {
            let a = Array(golden.lines[r]), b = Array(lines[r])
            for c in 0..<min(settings.cols, min(a.count, b.count)) where a[c] != b[c] {
                diff.append(r * settings.cols + c)
            }
        }
        goldenDiff = diff
        Telemetry.log("golden_diff", ["n": "\(diff.count)"])
        showToast(diff.isEmpty ? "Identical to the golden baseline" : "\(diff.count) cells differ from golden (purple)")
    }

    func clearGolden() {
        try? FileManager.default.removeItem(at: goldenURL)
        goldenDiff = nil
        showToast("Golden baseline cleared")
    }

    // MARK: Raster proxy (A6: exact round-trip for binary dialects)

    func exportProxy() {
        guard let kind = settings.dialect.kind else {
            showToast("Proxy export works on Braille, Half, Quad and Sextant")
            return
        }
        guard let data = SubCell.proxyPNG(lines: lines, kind: kind, dot: 8) else {
            showToast("The grid could not be rendered as a proxy")
            return
        }
        savePanel(defaultName: baseName + "-proxy.png", contentType: .png) { url in
            do {
                try data.write(to: url)
                self.noteExport(url, kind: "proxy")
            } catch {
                self.showToast("Could not write the proxy PNG.")
            }
        }
    }

    func importProxy() {
        guard let kind = settings.dialect.kind else {
            showToast("Proxy import works on Braille, Half, Quad and Sextant")
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png]
        panel.allowsMultipleSelection = false
        panel.message = "Import an edited proxy at the current grid shape (\(settings.cols)×\(rows))."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let imported = SubCell.fromProxy(url: url, kind: kind, cols: settings.cols, rows: rows) else {
            showToast("That PNG could not be read as a proxy")
            return
        }
        applyImportedGrid(imported)
    }

    // MARK: Metrology exports (C11: the gauge and the calibration sheet)

    /// The measured ramp as a swatch sheet: every glyph in the active
    /// dictionary at its CoreText-measured luminance, sorted dark→light.
    func gaugePNG() -> Data? {
        let order = dic.glyphs.indices.sorted { dic.perceivedLum[$0] < dic.perceivedLum[$1] }
        let perRow = 24
        let cellW: CGFloat = 44, cellH: CGFloat = 62
        let rowsN = (order.count + perRow - 1) / perRow
        let W = Int(cellW) * perRow, H = Int(cellH) * rowsN + 44
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        let title = NSAttributedString(string: "Measured ramp — \(dic.fontName), \(order.count) glyphs, dark to light",
                                       attributes: [.font: NSFont.systemFont(ofSize: 13),
                                                    .foregroundColor: NSColor.black])
        let titleLine = CTLineCreateWithAttributedString(title)
        ctx.textPosition = CGPoint(x: 10, y: CGFloat(H) - 26)
        CTLineDraw(titleLine, ctx)
        let glyphFont = CTFontCreateCopyWithAttributes(dic.font, 24, nil, nil)
        let labelFont = NSFont.monospacedSystemFont(ofSize: 8, weight: .regular)
        for (i, g) in order.enumerated() {
            let r = i / perRow, c = i % perRow
            let x = CGFloat(c) * cellW
            let yTop = CGFloat(H) - 44 - CGFloat(r + 1) * cellH
            let glyph = NSAttributedString(string: String(dic.glyphs[g]),
                                           attributes: [.font: glyphFont, .foregroundColor: NSColor.black.cgColor])
            let line = CTLineCreateWithAttributedString(glyph)
            ctx.textPosition = CGPoint(x: x + 10, y: yTop + 24)
            CTLineDraw(line, ctx)
            let label = NSAttributedString(string: String(format: "%.3f", dic.perceivedLum[g]),
                                           attributes: [.font: labelFont, .foregroundColor: NSColor.darkGray])
            let ll = CTLineCreateWithAttributedString(label)
            ctx.textPosition = CGPoint(x: x + 6, y: yTop + 8)
            CTLineDraw(ll, ctx)
        }
        guard let img = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
    }

    func exportGauge() {
        guard let data = gaugePNG() else { return }
        savePanel(defaultName: "hierogram-gauge.png", contentType: .png) { url in
            do {
                try data.write(to: url)
                self.noteExport(url, kind: "gauge")
            } catch {
                self.showToast("Could not write the gauge.")
            }
        }
    }

    /// The photographable sheet for measure-back calibration: absolute
    /// gray patches plus the glyph ramp at three real point sizes.
    /// Print at 100%, photograph in even light, and the measured deltas
    /// become the calibration curve. (Owner photo still queued.)
    func exportCalibrationSheet() {
        let W = 1240, H = 1754   // A4 at 150 dpi
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        func drawText(_ s: String, x: CGFloat, y: CGFloat, size: CGFloat, mono: Bool = false) {
            let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                            : NSFont.systemFont(ofSize: size)
            let attr = NSAttributedString(string: s, attributes: [.font: font,
                                                                  .foregroundColor: NSColor.black])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, ctx)
        }
        drawText("Hierogram calibration sheet — print at 100%, no scaling, photograph in even light",
                 x: 40, y: CGFloat(H) - 50, size: 16)
        drawText("Absolute gray patches (sRGB values, not perceptual):", x: 40, y: CGFloat(H) - 90, size: 12)
        let patchW: CGFloat = 100
        for i in 0...10 {
            let v = CGFloat(i) / 10
            let x = 40 + CGFloat(i) * (patchW + 8)
            let y = CGFloat(H) - 220
            ctx.setFillColor(gray: v, alpha: 1)
            ctx.fill(CGRect(x: x, y: y, width: patchW, height: 100))
            ctx.setStrokeColor(gray: 0.7, alpha: 1)
            ctx.stroke(CGRect(x: x, y: y, width: patchW, height: 100))
            drawText(String(format: "%.1f", v), x: x + 34, y: y - 18, size: 11, mono: true)
        }
        let order = dic.glyphs.indices.sorted { dic.perceivedLum[$0] < dic.perceivedLum[$1] }
        var y = CGFloat(H) - 300
        for pt in [9.0, 12.0, 16.0] as [CGFloat] {
            drawText("Glyph ramp at \(Int(pt)) pt (\(dic.fontName), measured order):", x: 40, y: y, size: 12)
            y -= 14
            let f = CTFontCreateCopyWithAttributes(dic.font, pt, nil, nil)
            var glyphM: CGGlyph = 0
            var adv = CGSize.zero
            CTFontGetGlyphsForCharacters(f, [UniChar(UnicodeScalar("M").value)], &glyphM, 1)
            CTFontGetAdvancesForGlyphs(f, .default, &glyphM, &adv, 1)
            let lineH = CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f)
            let perRow = Int((CGFloat(W) - 80) / adv.width)
            var i = 0
            while i < order.count {
                y -= lineH
                for c in 0..<perRow where i < order.count {
                    let attr = NSAttributedString(string: String(dic.glyphs[order[i]]),
                                                  attributes: [.font: f, .foregroundColor: NSColor.black.cgColor])
                    let line = CTLineCreateWithAttributedString(attr)
                    ctx.textPosition = CGPoint(x: 40 + CGFloat(c) * adv.width, y: y + CTFontGetDescent(f))
                    CTLineDraw(line, ctx)
                    i += 1
                }
            }
            y -= 40
        }
        drawText("Tone patches and ramps are the ground truth; the photograph measures delivery, not the recipe.",
                 x: 40, y: 40, size: 11)
        guard let img = ctx.makeImage(),
              let data = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) else { return }
        savePanel(defaultName: "hierogram-calibration.png", contentType: .png) { url in
            do {
                try data.write(to: url)
                self.noteExport(url, kind: "calibration-sheet")
            } catch {
                self.showToast("Could not write the calibration sheet.")
            }
        }
    }
}
extension Model {
    func exportMask() {
        guard let result = cutoutForExport(), let data = CutoutFinish.png(result.matte) else { showToast("No Mask"); return }
        savePanel(defaultName:baseName+"-mask.png",contentType:.png) { url in
            do { try data.write(to:url); self.noteExport(url,kind:"mask") } catch { self.showToast("Can't Export Mask") }
        }
    }
    func exportLayeredTIFF() {
        guard let result = cutoutForExport(),
              let data = LayeredTIFF.encode(photo:result.photo,mask:result.matte,preview:result.image) else { showToast("No Cutout"); return }
        savePanel(defaultName:baseName+".tiff",contentType:.tiff) { url in
            do { try data.write(to:url); self.noteExport(url,kind:"layered-tiff") } catch { self.showToast("Can't Export TIFF") }
        }
    }
}
