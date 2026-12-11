import AppKit
import AsciiCore
import SwiftUI

/// C10: Cmd-K fuzzy command palette. Every command shows its current
/// value where one exists, so the palette doubles as a status readout.
struct CommandPalette: View {
    @ObservedObject var model: Model
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    struct Command: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let action: () -> Void
    }

    private var commands: [Command] {
        var out: [Command] = []
        func add(_ title: String, _ subtitle: String = "", _ action: @escaping () -> Void) {
            out.append(Command(title: title, subtitle: subtitle, action: action))
        }
        func flag(_ title: String, _ kp: ReferenceWritableKeyPath<Model, Bool>) {
            add(title, model[keyPath: kp] ? "on" : "off") { model[keyPath: kp].toggle() }
        }
        func setting(_ title: String, _ kp: WritableKeyPath<Settings, Bool>) {
            add(title, model.settings[keyPath: kp] ? "on" : "off") { model.mutate { $0[keyPath: kp].toggle() } }
        }
        func choices<T: CaseIterable & Equatable & RawRepresentable>(_ prefix: String, _ kp: WritableKeyPath<Settings, T>,
                                                                    capitalized: Bool = false) where T.RawValue == String {
            for v in T.allCases {
                let name = capitalized ? v.rawValue.capitalized : v.rawValue
                add("\(prefix): \(name)", model.settings[keyPath: kp] == v ? "current" : "") { model.mutate { $0[keyPath: kp] = v } }
            }
        }
        let s = model.settings
        add("Toggle inspector", "Tab / ⌥⌘I") { model.inspectorOpen.toggle() }
        add("Toggle snapshots", "filmstrip") { model.snapshotsOpen.toggle() }
        add("Open image…", "⌘O") { model.openImage() }
        add("Undo", model.canUndo ? "available" : "nothing to undo") { model.undo() }
        add("Redo", model.canRedo ? "available" : "nothing to redo") { model.redo() }
        choices("Dialect", \.dialect)
        choices("Method", \.mode, capitalized: true)
        choices("Tone curve", \.toneMap, capitalized: true)
        choices("Dither", \.ditherChoice)
        choices("Colour", \.colour)

        for st in StageView.allCases {
            add("Stage: \(st.rawValue)", model.stage == st ? "current" : "") { model.stage = st }
        }
        setting("Toggle invert", \.invert)
        setting("Toggle fill channel", \.fill)
        add("Toggle dark substrate", s.dark ? "dark" : "paper") { model.mutate { $0.dark.toggle() } }
        flag("Toggle squint", \.squint)
        flag("Toggle workbench", \.workbenchOn)
        flag("Toggle trace", \.trace)
        flag("Toggle instruments", \.showWaveform)
        add("Toggle loupe pinning", model.loupePinning ? "on" : "off") {
            model.loupePinning.toggle()
            if !model.loupePinning { model.loupeRects = [] }
        }
        add("Clear spotlight, solo and golden diff", "Esc") {
            model.spotlight = nil
            model.bandSolo = nil
            model.goldenDiff = nil
        }
        for layer in ScopeLayer.allCases {
            add("Scope: \(layer.rawValue)", model.scopeLayers.contains(layer) ? "on" : "off") { model.scopeLayers.formSymmetricDifference([layer]) }
        }
        add("Zoom to fit", "⌘0") { model.zoomFit() }
        add("Zoom in", "⌘+") { model.zoomIn() }
        add("Zoom out", "⌘−") { model.zoomOut() }
        add("Take snapshot", "⌘B") { model.takeSnapshot() }
        add("Pin Compare A", "hold \\ to flicker") { model.pinCompareA() }
        add("Copy (smart — the destination decides)", "one click, right flavor") { model.copySmart() }
        add("Copy rich (text + RTF + HTML)", "⇧⌘C") { model.copyRich() }
        add("Copy plain text") { model.copyPlain() }
        add("Copy PNG") { model.copyPNG() }
        add("Copy for Discord", "desktop only") { model.copyDiscord() }
        add("Copy ANSI") { model.copyANSI() }
        add("Export Text File…", "⇧⌘S") { model.exportText() }
        add("Export PNG…", "⌘S") { model.exportPNG() }
        add("Export SVG (vector)…", "billboard sharp") { model.exportSVG() }
        add("Export PDF (Letter)…") { model.exportPDF(a4: false) }
        add("Export PDF (A4)…") { model.exportPDF(a4: true) }
        add("Export HTML…") { model.exportHTML() }
        add("Export RTF…") { model.exportRTF() }
        add("Export ANSI…") { model.exportANSI() }
        add("Export .ans (SAUCE)…") { model.exportANS() }
        add("Export GIF…", model.sourceIsAnimated ? "animated source" : "needs animated source") { model.exportGIF() }
        add("Batch convert folder…") { model.batchConvert() }
        add("Save Recipe…") { model.saveRecipe() }
        add("Open Recipe…", "⇧⌘O") { model.openRecipe() }
        add("Export proxy PNG…") { model.exportProxy() }
        add("Import proxy PNG…") { model.importProxy() }
        add("Export measured gauge…") { model.exportGauge() }
        add("Export calibration sheet…") { model.exportCalibrationSheet() }
        for wm in WorkspaceMode.allCases {
            add("Workspace: \(wm.rawValue)", model.workspaceMode == wm ? "current" : "") { model.setWorkspaceMode(wm) }
        }
        for m in MaskMode.allCases {
            add("Subject: \(m.rawValue)", model.maskMode == m ? "current" : "") { model.setMaskMode(m) }
        }
        add("Subject: Pick objects", model.pickTargetOn ? "picking" : "click objects on canvas") { model.togglePickTarget() }
        add("Subject: Detail brush (twigs / hair)", model.maskBrush == .detail ? "active" : "extract fine dark details from sky") { model.toggleMaskBrush(.detail) }
        add("Subject: Keep brush", model.maskBrush == .keep ? "active" : "paint to restore") { model.toggleMaskBrush(.keep) }
        add("Subject: Erase brush", model.maskBrush == .erase ? "active" : "paint to remove") { model.toggleMaskBrush(.erase) }
        add("Subject: Engine — Apple Vision", model.maskEngine == .vision ? "current" : "built-in") { model.setMaskEngine(.vision) }
        add("Subject: Engine — BiRefNet HD", model.maskEngine == .birefnet ? "current" : (model.coreMLModelName ?? "load .mlpackage")) { model.setMaskEngine(.birefnet) }
        for engine in model.availableEngines where engine == .rmbg || engine == .vote {
            add("Subject: Engine — " + engine.rawValue, model.maskEngine == engine ? "current" : "available") { model.setMaskEngine(engine) }
        }

        add("Subject: Auto-trim", model.autoTrim ? "on" : "off") { model.toggleAutoTrim() }
        add("Subject: Low light", model.maskBoost ? "on" : "auto") { model.toggleMaskBoost() }
        add("Subject: Defringe", String(format:"%.0f%%",model.cutoutFinish.halo*100)) { model.pushUndo(); model.cutoutFinish.halo = model.cutoutFinish.halo > 0 ? 0 : 0.5 }
        add("Subject: Smart brush snap", model.smartBrushSnap ? "on" : "off") { model.smartBrushSnap.toggle() }
        add("Batch cutout folder (transparent PNGs)…", "100% offline") { model.batchCutout() }
        add("Subject: Focus box (zoom BiRefNet HD)", model.maskFocusRect != nil ? "active" : "drag box around target") {
            model.focusBoxOn = true
            model.maskBrush = nil
            model.pickTargetOn = false
        }
        add("4-Up Style Contact Sheet", "compare 4 looks live") { model.openVariants() }
        add("Toggle Split-Wipe Curtain", model.splitWipeOn ? "on" : "off") { model.splitWipeOn.toggle() }
        add("Size: Poster (300 cols)", s.cols == 300 ? "current" : "") { model.mutate { $0.cols = 300 } }
        add("Size: Ultra (500 cols)", s.cols == 500 ? "current" : "") { model.mutate { $0.cols = 500 } }
        add("Fit to Discord", model.discordFit?.fits == false ? "over the cap" : "within the cap") { model.fitToDiscord() }
        add("Reveal in Finder") { model.revealInFinder() }
        return out
    }

    /// Subsequence fuzzy match: every query character must appear in
    /// order, case-insensitive. "dsc" finds "Discord".
    private func matches(_ title: String, _ query: String) -> Bool {
        if query.isEmpty { return true }
        var it = title.lowercased()[...]
        for ch in query.lowercased() {
            guard let i = it.firstIndex(of: ch) else { return false }
            it = it[it.index(after: i)...]
        }
        return true
    }

    private var filtered: [Command] {
        commands.filter { matches($0.title, query) }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
                .onTapGesture { model.paletteOpen = false }
            VStack(spacing: 0) {
                TextField("Type a command…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .padding(12)
                    .focused($focused).accessibilityLabel("Command")
                    .onChange(of: query) { selection = 0 }
                Divider()
                results

            }
            .frame(width: 480)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.2)))
            .shadow(radius: 18)
            .onKeyPress(.upArrow) {
                selection = max(0, selection - 1)
                return .handled
            }
            .onKeyPress(.downArrow) {
                selection = min(filtered.count - 1, selection + 1)
                return .handled
            }
            .onKeyPress(.return) {
                let items = filtered
                if items.indices.contains(selection) { run(items[selection]) }
                return .handled
            }
            .onKeyPress(.escape) {
                model.paletteOpen = false
                return .handled
            }
        }
        .onAppear { focused = true }
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    let items = filtered
                    if items.isEmpty {
                        Text("No command matches “\(query)”").font(.system(size: 12)).foregroundStyle(.secondary).padding(14)
                    }
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, cmd in
                        row(cmd, selected: i == selection).id(cmd.id)
                    }
                }
            }
            .frame(maxHeight: 320)
            .onChange(of: selection) {
                let items = filtered
                if items.indices.contains(selection) { proxy.scrollTo(items[selection].id, anchor: .center) }
            }
        }
    }

    private func row(_ cmd: Command, selected: Bool) -> some View {
        Button { run(cmd) } label: {
            HStack {
                Text(cmd.title).font(.system(size: 13))
                Spacer()
                if cmd.subtitle.contains("⌘") || ["on","off","current","auto","active"].contains(cmd.subtitle) {
                    Text(cmd.subtitle).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(selected ? Color.primary.opacity(0.12) : Color.clear)
            .contentShape(Rectangle())
        }.buttonStyle(PressStyle()).accessibilityLabel(cmd.title)
    }

    private func run(_ cmd: Command) {
        model.paletteOpen = false
        Telemetry.log("palette_run")
        cmd.action()
    }
}