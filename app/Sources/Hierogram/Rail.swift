import AppKit
import AsciiCore
import SwiftUI
import UniformTypeIdentifiers

/// Art keeps the working conversion controls during the phase-one shell migration.
struct Rail: View {
    @ObservedObject var model: Model
    @State private var recipeText = ""
    @State private var randLocks: Set<String> = []
    private var s: Settings { model.settings }
    private func changed(_ keys: [String]) -> Int {
        let changedKeys = Set(s.changedFields().map(\.key))
        return changedKeys.intersection(keys).count
    }
    private func reset(_ keys: [String]) {
        model.mutate { s in keys.forEach { s.resetField($0) } }
    }
    private func section<C: View>(_ title: String, _ keys: [String], @ViewBuilder content: () -> C) -> some View {
        InspectorSection(title: title, changed: changed(keys), reset: { reset(keys) }, content: content)
    }
    private func field(_ title: String, _ text: Binding<String>, axis: Axis = .horizontal) -> some View {
        TextField(title, text: text, axis: axis).textFieldStyle(.plain).padding(8)
            .background(Ink.window, in: RoundedRectangle(cornerRadius: 6)).accessibilityLabel(title)
    }
    private func surprise() {
        let range = [Job.poster: 160...300, .banner: 60...100, .reaction: 30...60][s.job] ?? 40...200
        model.mutate {
            if !randLocks.contains("Columns") { $0.cols = Int.random(in: range) }
            if !randLocks.contains("Dither") { $0.ditherChoice = DitherChoice.allCases.randomElement()! }
            if !randLocks.contains("Curve") { $0.toneMap = ToneMap.allCases.randomElement()! }
            if !randLocks.contains("Sharpen") { $0.unsharp = Double.random(in: 0...1.2) }
            $0.seed = Int.random(in: 0...9999)
        }
    }
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                section("Image", ["art.exposure","art.contrast","art.gamma","cols","rows","toneMap","channel","unsharp","invert","mode"]) {
                    NumericScrubber(label:"Columns", value: model.bind(\.cols), range: 24...500)
                    NumericScrubber(label:"Rows", value: model.bind(\.rows), range: 0...300, zeroLabel:"Auto")
                    InkStrip(label:"Exposure", value: model.bindArt(\.exposure), range: -1...1, format:"%+.2f", baseline: 0)
                    InkStrip(label:"Contrast", value: model.bindArt(\.contrast), range: 0.4...2.5, format:"%.2f", baseline: 1)
                    InkStrip(label:"Gamma", value: model.bindArt(\.gamma), range: 0.4...2.5, format:"%.2f", baseline: 1)
                    PickerRow(label:"Curve", selection: model.bind(\.toneMap)).onTapGesture(count: 2) {reset(["toneMap"])}
                    PickerRow(label:"Channel", selection: model.bind(\.channel)).onTapGesture(count: 2) {reset(["channel"])}
                    ValueSlider(label:"Sharpen", value: model.bind(\.unsharp), range: 0...1.5, format:"%.2f")
                    Toggle("Invert", isOn: model.bind(\.invert)).toggleStyle(InkToggleStyle())
                    PickerRow(label:"Method", selection: model.bind(\.mode)).onTapGesture(count: 2) {reset(["mode"])}
                }
                section("Text", ["word","art.textSource","art.language","art.offset"]) {
                    InkPicks(label:"", options: ["Caption","Verse","Custom"].map {($0, $0)}, selection: Binding(get: {s.art.textSource}, set: {model.chooseTextSource($0)})).onTapGesture(count: 2) {model.chooseTextSource("Custom")}
                    field("Custom text", model.bind(\.word), axis: .vertical).onTapGesture(count: 2) {reset(["word"])}
                    InkPicks(label:"Translate", options: ["en","es","fr","de"].map {($0, $0.uppercased())}, selection: Binding(get: {s.art.language}, set: {model.translateArt(to: $0)})).onTapGesture(count: 2) {model.translateArt(to:"en")}
                    NumericScrubber(label:"Offset", value: model.bindArt(\.offset), range: 0...9999)
                    Chip(label:"Shuffle  R", selected: false) {model.mutate {$0.art.offset = Int.random(in: 0...9999)}}
                }
                section("Paper", ["art.paper","art.clearPaper","dark","paper"]) {
                    InkPicks(label:"", options: ["Auto","White","Black","Grey"].map {($0, $0)}, selection: Binding(get: {s.art.paper}, set: {value in model.mutate { $0.art.paper = value; $0.dark = value == "Black" }})).onTapGesture(count: 2) {reset(["art.paper","dark"])}
                    Toggle("Clear paper", isOn: model.bindArt(\.clearPaper)).toggleStyle(InkToggleStyle())
                    ValueSlider(label:"Paper", value: model.bind(\.paper), range: 0...1, format:"%.2f")
                }
                InspectorSection(title:"Mask", changed: model.subjectChangedCount, reset: {model.pushUndo(); model.resetSubjectControls()}) {
                    InkPicks(label:"Engine", options: model.availableEngines.map { ($0.rawValue, $0.rawValue) }, selection: Binding(get: {model.maskEngine.rawValue}, set: { model.pushUndo(); model.setMaskEngine(MaskEngine(rawValue: $0) ?? .vision) })).onTapGesture(count: 2) {model.pushUndo();model.setMaskEngine(.vision)}
                    InkPicks(label:"Mode", options: MaskMode.allCases.map { ($0, $0.rawValue) }, selection: Binding(get: {model.maskMode}, set: {model.pushUndo(); model.setMaskMode($0)})).onTapGesture(count: 2) {model.pushUndo();model.setMaskMode(.off)}
                    Toggle("Words on subject", isOn: Binding(get: {s.art.second == "Words" && s.art.mix == .mask}, set: {on in model.mutate { if on {if $0.art.ink == "Words" {$0.art.ink = "Engraving"};$0.art.second = "Words";$0.art.mix = .mask;$0.art.amount = 0.5} else {$0.art.second = nil} };if on {model.prepareArtMixMask()} })).toggleStyle(InkToggleStyle())
                    InkPicks(label:"Layers", options: DualLayerMode.allCases.map { ($0, $0 == .off ? "Normal" : $0 == .subjectAscii ? "Subject glyphs" : "Knockout") }, selection: Binding(get: {model.dualLayer}, set: {model.pushUndo(); model.dualLayer = $0}), columns: 1).onTapGesture(count: 2) {model.pushUndo();model.dualLayer = .off}
                    Toggle("Clear Paper", isOn: model.bindArtState(\.transparentDualPaper)).toggleStyle(InkToggleStyle(baseline: true))
                    Toggle("Auto-trim", isOn: Binding(get: {model.autoTrim}, set: { _ in model.pushUndo(); model.toggleAutoTrim() })).toggleStyle(InkToggleStyle())
                    Toggle("Low light", isOn: Binding(get: {model.maskBoost}, set: { _ in model.pushUndo(); model.toggleMaskBoost() })).toggleStyle(InkToggleStyle())
                    ValueSlider(label:"Defringe", value: model.bindArtState(\.cutoutFinish.halo), range: 0...1)
                    ValueSlider(label:"Sharp", value: model.bindArtState(\.maskSharpness), range: 0...1, format:"%.2f")
                    ValueSlider(label:"Threshold", value: model.bindArtState(\.maskCutoff), range: 0.1...0.9, format:"%.2f")
                    ValueSlider(label:"Edge", value: model.bindArtState(\.maskEdge), range: -1...1, format:"%+.2f")
                    ValueSlider(label:"Feather", value: model.bindArtState(\.maskFeather), range: 0...6, format:"%.1f")
                    FlowChips {
                        Chip(label:"Pick Objects", selected: model.pickTargetOn) { model.togglePickTarget() }
                        Chip(label:"Keep All", selected: false) { model.keepAllInstances() }
                        BoxChip(model: model)
                        Chip(label:"Load Model…", selected: false) { model.installCoreMLModel() }
                        ForEach(MaskBrushTool.allCases, id: \.self) { tool in Chip(label: tool.rawValue, selected: model.maskBrush == tool) { model.toggleMaskBrush(tool) } }
                    }
                }
                InspectorSection(title:"Depth", changed: model.artDepth == .off ? 0 : 1, reset: { model.setArtDepth(.off) }) {
                    InkPicks(label:"Mode", options: Model.ArtDepth.allCases.map { ($0, $0.rawValue) }, selection: Binding(get: {model.artDepth}, set: {model.setArtDepth($0)}), disabled: model.depthMap == nil ? [.stereogram, .parallax] : [])
                    DepthSlotControls(model: model)
                }
                section("Dither", ["ditherChoice","ditherAmount","seed"]) {
                    PickerRow(label:"", selection: model.bind(\.ditherChoice)).onTapGesture(count: 2) {reset(["ditherChoice"])}
                    ValueSlider(label:"Amount", value: model.bind(\.ditherAmount), range: 0...1)
                    NumericScrubber(label:"Seed", value: model.bind(\.seed), range: 0...9999)
                }
                section("Glyphs", ["dialect","binChoice","delivery","dictKind","alphabet","fill","budget","threshold"]) {
                    PickerRow(label:"Cell encoding", selection: model.bind(\.dialect)).onTapGesture(count: 2) {reset(["dialect"])}
                    PickerRow(label:"Set", selection: model.bind(\.dictKind)).onTapGesture(count: 2) {reset(["dictKind"])}
                    field("Custom Set", model.bind(\.alphabet)).onTapGesture(count: 2) {reset(["alphabet"])}
                    PickerRow(label:"Binarize", selection: model.bind(\.binChoice)).onTapGesture(count: 2) {reset(["binChoice"])}
                    PickerRow(label:"Delivery", selection: model.bind(\.delivery)).onTapGesture(count: 2) {reset(["delivery"])}
                    Toggle("Fill Channel", isOn: model.bind(\.fill)).toggleStyle(InkToggleStyle())
                    ValueSlider(label:"Budget", value: model.bindInt(\.budget), range: 0...2000)
                    ValueSlider(label:"Cutoff", value: model.bind(\.threshold), range: 0.05...0.95, format:"%.2f")
                }
                section("Colour", ["colour","colourStyle","paletteHex","art.inkHex","art.cellHex"]) {
                    PickerRow(label:"", selection: model.bind(\.colour)).onTapGesture(count: 2) {reset(["colour"])}
                    PickerRow(label:"Fill", selection: model.bind(\.colourStyle)).onTapGesture(count: 2) {reset(["colourStyle"])}
                    HStack(spacing: 12) {
                        ArtColourWell(label:"Glyph ink", hex: model.bindArt(\.inkHex), fallback: s.dark ? 1 : 0) {model.sampleArtColour(cell: false)}
                        ArtColourWell(label:"Cell fill", hex: model.bindArt(\.cellHex), fallback: s.dark ? 0 : 1) {model.sampleArtColour(cell: true)}
                    }
                    field("Palette", model.bind(\.paletteHex)).onTapGesture(count: 2) {reset(["paletteHex"])}
                    Chip(label:"Load Lospec Palette…", selected: false) { loadLospec() }
                }
                section("Text File", ["wrapWidth","textFormat","trimSpaces","crlf","padBraille"]) {
                    Text("Wrap 0 = no hard wrap.").font(.system(size: 11)).foregroundStyle(Ink.muted)
                    ValueSlider(label:"Wrap", value: model.bindInt(\.wrapWidth), range: 0...200)
                    PickerRow(label:"Format", selection: model.bind(\.textFormat)).onTapGesture(count: 2) {reset(["textFormat"])}
                    Toggle("Trim trailing spaces", isOn: model.bind(\.trimSpaces)).toggleStyle(InkToggleStyle(baseline: true))
                    Toggle("CRLF", isOn: model.bind(\.crlf)).toggleStyle(InkToggleStyle())
                    Toggle("Pad blank Braille", isOn: model.bind(\.padBraille)).toggleStyle(InkToggleStyle())
                }
                InspectorSection(title:"Play") {
                    Chip(label:"Surprise Me", selected: false, action: surprise)
                    ForEach(["Columns","Dither","Curve","Sharpen"], id: \.self) { key in
                        Toggle("Lock "+key, isOn: Binding(get: {randLocks.contains(key)}, set: { if $0 {randLocks.insert(key)} else {randLocks.remove(key)} })).toggleStyle(InkToggleStyle())
                    }
                    Chip(label:"Pin A", selected: model.morphOn) { model.morphAnchor = s; model.morphOn = true }
                    ForEach(model.snapshots) { snap in
                        Chip(label: snap.name ?? "B from Snapshot", selected: model.morphB == snap.settings) { model.morphB = snap.settings; model.morphOn = true }
                    }
                    ValueSlider(label:"Morph", value: model.bindArtState(\.morphT), range: 0...1, format:"%.2f")
                    field("Recipe", $recipeText).onSubmit { _ = model.applyDescription(recipeText) }
                }
                Chip(label:"Reset all", selected: false) { model.resetArt() }
                    .padding(.vertical, 12)
            }.padding(.horizontal, 16)
        }.frame(width: 304).background(Ink.panel).accessibilityLabel("Inspector")
    }
    private func loadLospec() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url), let colours = Palettes.parseLospec(json: data) else { model.showToast("Can't Open Palette"); return }
        model.mutate { $0.paletteHex = colours.map { String(format:"#%02x%02x%02x", $0.r, $0.g, $0.b) }.joined(separator:", ") }
    }
}
