import AppKit
import AsciiCore
import SwiftUI
import Vision
import Translation
import FoundationModels

extension Model {
    func bindArtState<T>(_ key: ReferenceWritableKeyPath<Model,T>) -> Binding<T> {
        Binding(get:{self[keyPath:key]},set:{self.captureSettingsUndo(key:key,continuous:T.self == Double.self || T.self == Int.self || T.self == String.self);self[keyPath:key] = $0;self.scheduleSessionSave()})
    }
    func resetArt() {
        pushUndo();settings = Settings();overrides = [:];resetSubjectControls();scheduleSessionSave()
    }
    func bindArt<T>(_ key: WritableKeyPath<ArtRecipe,T>) -> Binding<T> {
        Binding(get:{self.settings.art[keyPath:key]},set:{ value in
            self.captureSettingsUndo(key:key,continuous:T.self == Double.self || T.self == Int.self || T.self == String.self); self.debounceNext = true; self.settings.art[keyPath:key] = value
        })
    }
    func selectInk(_ ink: String, mixing: Bool = false) {
        guard !ArtInk.deferred.contains(ink) else { return }
        mutate { s in
            if mixing && ink != s.art.ink { s.art.second = s.art.second == ink ? nil : ink }
            else {
                s.art.ink = ink; s.art.second = nil
                s.dialect = ["Braille":.braille,"Half":.half,"Quad":.quad,"Blocks":.quad,"Sextant":.sextant,"Octant":.octant][ink] ?? .glyphs
            }
        }
    }
    func stepInk(_ delta: Int) {
        let all = ArtInk.all.filter { !ArtInk.deferred.contains($0) }
        let index = all.firstIndex(of:settings.art.ink) ?? 0
        selectInk(all[(index+delta+all.count)%all.count])
    }
    func makeInkThumbnails() async {
        try? await Task.sleep(nanoseconds:120_000_000)
        guard !Task.isCancelled, let image = sourceCGImage else { return }
        let s = settings, dic = dic, generation = photoGeneration
        // Sample once, then keep at most three thumbnail workers in flight.
        let stats = await Task.detached(priority:.utility) {
            Converter.convertDetailed(image:image,cols:36,mode:.tone,dic:dic,toneMap:s.toneMap,art:s.art)?.stats
        }.value
        guard let stats else { return }
        guard !Task.isCancelled, generation == photoGeneration else {return}
        let allNames=ArtInk.all.filter {!ArtInk.deferred.contains($0)}
        let recipes=allNames.map {name in var recipe=s.art;recipe.ink=name;recipe.second=nil;return recipe}
        let batch=await Task.detached(priority:.utility) {
            MetalPreview.shared.renderBatch(stats:stats,cols:36,recipes:recipes.filter {MetalPreviewPolicy.thumbnailInks.contains($0.ink)},text:s.word,dark:s.dark,cell:3,curve:s.toneMap)
        }.value
        guard !Task.isCancelled,generation == photoGeneration else {return}
        for (name,frame) in batch {inkThumbnails[name]=NSImage(cgImage:frame.image,size:.zero)}
        let names=allNames.filter {batch[$0] == nil}
        await withTaskGroup(of:(String,CGImage?).self) { group in
            var next=0
            func enqueue(_ name:String) {
                var recipe=s.art;recipe.ink=name;recipe.second=nil
                let renderRecipe=recipe
                group.addTask(priority:.utility) {
                    guard !Task.isCancelled else {return(name,nil)}
                    return (name,ArtInk.render(stats:stats,cols:36,recipe:renderRecipe,text:s.word,dark:s.dark,cell:3,curve:s.toneMap))
                }
            }
            while next<min(3,names.count) {enqueue(names[next]);next+=1}
            for await (name,result) in group {
                guard !Task.isCancelled, generation == photoGeneration else {group.cancelAll();return}
                if let result {inkThumbnails[name]=NSImage(cgImage:result,size:.zero)}
                if next<names.count {enqueue(names[next]);next+=1}
            }
        }
    }

    func chooseTextSource(_ source: String) {
        captionTask?.cancel()
        mutate { $0.art.textSource = source; $0.art.language = "en" }
        guard source != "Custom", let image = sourceCGImage else { return }
        let generation = photoGeneration
        captionTask = Task {
            let labels = await Task.detached(priority:.utility) { () -> String in
                let request = VNClassifyImageRequest()
                try? VNImageRequestHandler(cgImage:image).perform([request])
                let found = (request.results ?? []).filter { $0.confidence > 0.1 }.prefix(6).map { $0.identifier.replacingOccurrences(of:"_",with:" ") }
                return found.isEmpty ? "light and shadow in a photograph" : found.joined(separator:", ")
            }.value
            var text = labels
            if #available(macOS 26.0,*), SystemLanguageModel.default.isAvailable {
                let session = LanguageModelSession(instructions:"Describe only the supplied image labels. Return plain text, no headings.")
                if let response = try? await session.respond(to:source == "Verse" ? "Write a short verse about: \(labels)" : "Write one concise photo caption from these labels: \(labels)") { text = response.content }
            } else if source == "Verse" { text = "\(labels)\nlight rests on the page\nshadows leave their words" }
            guard !Task.isCancelled, generation == photoGeneration, settings.art.textSource == source else { return }
            // Async result is its own undoable action; it cannot overwrite a different photo.
            mutate { $0.word = text }
        }
    }
    func translateArt(to language: String) {
        guard language != settings.art.language else { return }
        captionTask?.cancel()
        let source = settings.art.language, text = settings.word, generation = photoGeneration
        captionTask = Task {
            if #available(macOS 26.0,*) {
                let from = Locale.Language(identifier:source), to = Locale.Language(identifier:language)
                let availability = await LanguageAvailability().status(from:from,to:to)
                guard availability == .installed else { showToast("Install the \(source.uppercased())–\(language.uppercased()) language pack in Apple Translate, then try again."); return }
                do {
                    let response = try await TranslationSession(installedSource:from,target:to).translate(text)
                    guard !Task.isCancelled, generation == photoGeneration, settings.word == text else { return }
                    mutate { $0.word = response.targetText; $0.art.language = language }
                } catch { showToast("Translation unavailable. Check the installed language pack.") }
            } else { showToast("On-device translation requires macOS 26 or later.") }
        }
    }
    func sampleArtColour(cell: Bool) {
        guard let image = sourceCGImage else { return }
        let s = settings
        Task {
            let hex = await Task.detached(priority:.utility) { () -> String in
                var pixels = [UInt8](repeating:0,count:32*32*4)
                pixels.withUnsafeMutableBytes { bytes in
                    if let c = CGContext(data:bytes.baseAddress,width:32,height:32,bitsPerComponent:8,bytesPerRow:128,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) {c.draw(image,in:CGRect(x:0,y:0,width:32,height:32))}
                }
                let indices = (0..<1024).sorted { a,b in
                    func lum(_ i:Int) -> Int {Int(pixels[i*4])*3+Int(pixels[i*4+1])*6+Int(pixels[i*4+2])}
                    return lum(a)<lum(b)
                }
                let p = indices[cell ? 900 : 100]*4
                return String(format:"#%02x%02x%02x",pixels[p],pixels[p+1],pixels[p+2])
            }.value
            guard settings == s else { return }
            mutate { if cell {$0.art.cellHex = hex} else {$0.art.inkHex = hex} }
        }
    }
}

struct ArtLibrary: View {
    @ObservedObject var model: Model
    @State private var family = "All"
    private var names: [String] { family == "All" ? ArtInk.all : ArtInk.families.first { $0.0 == family }?.1 ?? [] }
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:4) {
                    ForEach(["All"]+ArtInk.families.map(\.0),id:\.self) { name in
                        Chip(label:name,selected:family == name) {family = name}
                    }
                }
            }
            if model.settings.art.second != nil {
                HStack(spacing:8) {
                    Text("Blend").foregroundStyle(Ink.muted)
                    InkPicks(label:"",options:InkMixMode.allCases.map {($0,$0.rawValue)},selection:Binding(get:{model.settings.art.mix},set:{mode in model.mutate {$0.art.mix = mode}; if mode == .mask {model.prepareArtMixMask()} }),columns:5).onTapGesture(count:2) {model.mutate {$0.art.mix = .weave}}.frame(maxWidth:400)
                    InkStrip(label:"Amount",value:model.bindArt(\.amount),range:0...1,baseline:0.5).frame(width:130)
                    Chip(label:"Remove",selected:false) {model.mutate {$0.art.second = nil}}
                }
            }
            ScrollView(.horizontal,showsIndicators:false) {
                LazyHStack(spacing:8) {
                    ForEach(names,id:\.self) { name in
                        Button { model.selectInk(name,mixing:NSEvent.modifierFlags.contains(.shift)) } label: {
                            VStack(alignment:.leading,spacing:4) {
                                Group {
                                    if let image = model.inkThumbnails[name] {Image(nsImage:image).resizable().scaledToFill()}
                                    else {Ink.line.overlay(Text(ArtInk.deferred.contains(name) ? "Soon" : "…").foregroundStyle(Ink.muted))}
                                }.frame(width:112,height:64).clipped().clipShape(RoundedRectangle(cornerRadius:6))
                                Text(name).font(.system(size:11)).foregroundStyle(model.settings.art.ink == name || model.settings.art.second == name ? Ink.foreground : Ink.muted)
                            }.padding(4).background(model.settings.art.ink == name || model.settings.art.second == name ? Ink.line : .clear,in:RoundedRectangle(cornerRadius:6)).contentShape(RoundedRectangle(cornerRadius:6))
                        }.buttonStyle(PressStyle()).disabled(ArtInk.deferred.contains(name)).help("\(name) — Shift-click to blend").accessibilityLabel(name)
                    }
                }
            }.frame(height:90)
        }.padding(12).background(Ink.panel)
        .task(id:"\(model.sourceURL?.path ?? "")|\(model.settings.hashValue)") { await model.makeInkThumbnails() }
    }
}

struct ArtColourWell: View {
    let label:String
    @Binding var hex:String
    var fallback:CGFloat
    var sample:()->Void
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Button(action:sample) {
                HStack(spacing:6) {
                    RoundedRectangle(cornerRadius:4).fill(Color(cgColor:ArtInk.colour(hex,fallback:fallback))).frame(width:20,height:20)
                        .overlay(RoundedRectangle(cornerRadius:4).stroke(Ink.muted.opacity(0.4),lineWidth:1))
                    Text(label).font(.system(size:13))
                }.contentShape(Rectangle())
            }.buttonStyle(PressStyle()).help("Sample \(label.lowercased()) from the photo").accessibilityLabel("Sample \(label.lowercased())")
            TextField(fallback < 0.5 ? "#000000" : "#ffffff",text:$hex).textFieldStyle(.plain).font(.system(size:13)).padding(6).background(Ink.window,in:RoundedRectangle(cornerRadius:6)).accessibilityLabel("\(label) hex").onTapGesture(count:2) {hex = ""}
        }
    }
}
