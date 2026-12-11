import AppKit
import AsciiCore
import SwiftUI

struct WindowBar: View {
    @ObservedObject var model: Model
    @Binding var menu: String?
    @FocusState private var focusedRow: String?
    @State private var rowTitles: [String] = []
    @State private var naming: UUID?
    @State private var draft = ""
    @State private var alt = false
    @State private var exportOptions: String?
    @State private var pageSize = "Letter"
    @State private var sauce = false
    private var copyDisabled: Bool { cut ? model.cutoutPNGData == nil : model.rawLines.isEmpty }
    private var cut: Bool { model.workspaceMode == .cutout }
    private func icon(_ kind: InkIcon.Kind, _ label: String, active: Bool = false, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { InkIcon(kind: kind).ink()
            .foregroundStyle(active ? Ink.foreground : Ink.muted).frame(width: 28, height: 28).contentShape(RoundedRectangle(cornerRadius: 6)) }
            .buttonStyle(PressStyle()).disabled(disabled).opacity(disabled ? 0.3 : 1).help(label).accessibilityLabel(label)
    }
    private func show(_ name: String) { menu = menu == name ? nil : name; focusedRow = nil }
    private func move(_ delta: Int) {
        guard !rowTitles.isEmpty else { return }
        let i = focusedRow.flatMap { rowTitles.firstIndex(of: $0) } ?? (delta > 0 ? -1 : 0)
        focusedRow = rowTitles[(i+delta+rowTitles.count)%rowTitles.count]
    }
    var body: some View {
        HStack(spacing: 4) {
          // Nothing to act on before a photo: the bar is just the traffic lights.
          if model.sourceURL != nil {
            PageSwitch(model: model).padding(.trailing, 14)
            Spacer(minLength: 8)
            if !cut { icon(.pencil, "Edit Cells", active: model.workbenchOn) { model.workbenchOn.toggle() } }
            icon(.undo, "Undo", disabled: !model.canUndo) { model.undo() }
            icon(.redo, "Redo", disabled: !model.canRedo) { model.redo() }
            icon(.camera, "Snapshots") { show("Snapshots") }
            icon(.eye, "View") { show("View") }
            icon(.more, "File and Tools") { show("File") }
            icon(.inspector, "Inspector", active: model.inspectorOpen) { model.inspectorOpen.toggle() }
            HStack(spacing: 0) {
                Button { cut ? model.copyPNG() : model.copyPlain() } label: { Text("Copy").padding(.horizontal, 12).padding(.vertical, 5).contentShape(Rectangle()) }
                Rectangle().fill(Ink.window.opacity(0.25)).frame(width: 1, height: 20)
                Button { show("Copy") } label: { InkIcon(kind: .chevron).ink(size: 10, weight: 1.6).padding(.horizontal, 8).padding(.vertical, 7).contentShape(Rectangle()) }.accessibilityLabel("Copy and Export")
            }.fontWeight(.semibold).buttonStyle(PressStyle()).background(Ink.foreground, in: RoundedRectangle(cornerRadius: 6)).foregroundStyle(Ink.window)
                .disabled(copyDisabled).opacity(copyDisabled ? 0.25 : 1).padding(.leading, 6)
          } else { Spacer() }
        }.font(.system(size: 13)).padding(.leading, 84).padding(.trailing, 10).frame(height: WindowChrome.barHeight)
        // The document name sits centred like a window title, apart from the page switch.
        .overlay { Text(model.sourceURL?.lastPathComponent ?? "").font(.system(size: 12)).foregroundStyle(Color(white: 120/255))
            .lineLimit(1).truncationMode(.middle).frame(maxWidth: 220).allowsHitTesting(false) }
        .background(WindowChrome()).background(model.sourceURL == nil ? Color.clear : Ink.window)
            .overlay(alignment: .topTrailing) {
                if let menu {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            switch menu {
                            case "File": fileMenu
                            case "View": viewMenu
                            case "Snapshots": snapshotMenu
                            default: copyMenu
                            }
                        }.padding(4)
                    }.frame(width: 264).frame(maxHeight: 520).fixedSize(horizontal: false, vertical: true)
                        .background(Ink.window, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.line, lineWidth: 1))
                        .shadow(color: .black.opacity(0.35), radius: 12, x: 0, y: 8).offset(x: -10, y: 40)
                        .onPreferenceChange(MenuTitles.self) { rowTitles = $0; if focusedRow == nil { focusedRow = $0.first } }
                        .onKeyPress(.downArrow) { move(1); return .handled }
                        .onKeyPress(.upArrow) { move(-1); return .handled }
                        .onKeyPress(.escape) { self.menu = nil; return .handled }
                }
            }
            .sheet(isPresented: Binding(get: {naming != nil}, set: {if !$0 {naming = nil}})) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Rename Snapshot").fontWeight(.semibold)
                    TextField("Name", text: $draft).textFieldStyle(.plain).padding(8).background(Ink.window, in: RoundedRectangle(cornerRadius: 6)).accessibilityLabel("Snapshot Name")
                    HStack {
                        Chip(label:"Cancel", selected: false) { naming = nil }
                        Chip(label:"Save", selected: true) { if let id = naming { model.nameSnapshot(id, name: draft) }; naming = nil }
                    }
                }.padding(16).frame(width: 280).background(Ink.panel)
            }
            .onChange(of: model.snapshotsOpen) { _, open in if open { menu = "Snapshots"; model.snapshotsOpen = false } }
            .sheet(isPresented: Binding(get: {exportOptions != nil}, set: {if !$0 {exportOptions = nil}})) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(exportOptions == "PDF" ? "Export PDF" : "Export ANSI").font(.system(size: 15, weight: .semibold))
                    if exportOptions == "PDF" {InkPicks(label:"Paper size", options: ["Letter","A4"].map {($0, $0)}, selection: $pageSize)}
                    else {Toggle("Include SAUCE metadata", isOn: $sauce).toggleStyle(InkToggleStyle())}
                    HStack {
                        Chip(label:"Cancel", selected: false) {exportOptions = nil}
                        Spacer()
                        Chip(label:"Export…", selected: true) {
                            let type = exportOptions; exportOptions = nil
                            if type == "PDF" {model.exportPDF(a4: pageSize == "A4")}
                            else if sauce {model.exportANS()} else {model.exportANSI()}
                        }
                    }
                }.padding(20).frame(width: 300).background(Ink.panel)
            }
            .sheet(isPresented: $alt) {
                VStack { TextEditor(text: $model.altText).frame(width: 360, height: 160); Chip(label:"Done", selected: false) { alt = false } }.padding(16).background(Ink.panel)
            }
    }
    private func row(_ title: String, _ key: String = "", checked: Bool = false, disabled: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button { menu = nil; action() } label: {
            HStack(spacing: 8) {
                if checked { Circle().fill(Ink.foreground).frame(width: 5, height: 5) }
                Text(title).lineLimit(1).fixedSize(); Spacer(); Text(key).foregroundStyle(Ink.muted)
            }.padding(.horizontal, 8).padding(.vertical, 4).background(focusedRow == title ? Ink.panel : .clear, in: RoundedRectangle(cornerRadius: 4)).contentShape(RoundedRectangle(cornerRadius: 4))
        }.buttonStyle(MenuInkStyle()).focused($focusedRow, equals: title)
            .preference(key: MenuTitles.self, value: disabled ? [] : [title]).disabled(disabled).opacity(disabled ? 0.3 : 1).accessibilityLabel(title)
    }
    private func heading(_ name: String) -> some View { Text(name).font(.system(size: 11)).foregroundStyle(Ink.muted).padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 2) }
    private var rule: some View { Ink.line.frame(height: 1).padding(.horizontal, 6).padding(.vertical, 4) }
    @ViewBuilder private var fileMenu: some View {
        row("Open…","⌘O") { model.openImage() }
        row("Open Recipe…") { model.openRecipe() }
        row("Save Recipe…", disabled: model.sourceURL == nil) { model.saveRecipe() }
        rule
        row("Batch Convert Folder…") { model.batchConvert() }
        row("Batch Knockout Folder…") { model.batchCutout() }
        rule
        row("Export Measured Gauge…") { model.exportGauge() }
        row("Export Calibration Sheet…") { model.exportCalibrationSheet() }
        row("Export Proxy PNG…") { model.exportProxy() }
        row("Import Proxy PNG…") { model.importProxy() }
        rule
        row("Command Palette","⌘K") { model.paletteOpen = true }
    }
    @ViewBuilder private var viewMenu: some View {
        heading("Show")
        ForEach(StageView.allCases, id: \.self) { stage in row(stage.rawValue.capitalized, checked: model.stage == stage) { model.stage = stage } }
        rule; heading("Overlays")
        row("None", checked: model.scopeLayers.isEmpty) { model.scopeLayers = [] }
        ForEach(ScopeLayer.allCases, id: \.self) { layer in
            row(layer.rawValue, checked: model.scopeLayers.contains(layer)) {
                if model.scopeLayers.contains(layer) { model.scopeLayers.remove(layer) } else { model.scopeLayers.insert(layer) }
            }
        }
        rule
        row("Squint", checked: model.squint) { model.squint.toggle() }
        row("4-Up", checked: model.variantsOpen) { if model.variantsOpen { model.variantsOpen = false } else { model.openVariants() } }
        row("Trace Source", checked: model.trace) { model.trace.toggle() }
        row("Ink-Match Preview", checked: model.inkMatch) { model.inkMatch.toggle() }
        row("Pin Loupe", checked: model.loupePinning) { model.loupePinning.toggle() }
        row("Instruments", checked: model.showWaveform) { model.showWaveform.toggle() }
        row("Wipe", checked: model.splitWipeOn) { model.splitWipeOn.toggle() }
        rule
        row("Zoom In","⌘+") { model.zoomIn() }; row("Zoom Out","⌘−") { model.zoomOut() }; row("Zoom to Fit","⌘0") { model.zoomFit() }
    }
    @ViewBuilder private var snapshotMenu: some View {
        row("Take Snapshot","⌘B", disabled: model.sourceURL == nil) { model.takeSnapshot() }
        row("Pin as Compare A") { model.pinCompareA() }
        rule
        if model.snapshots.isEmpty { heading("No snapshots") }
        if !model.deletedSnapshots.isEmpty {
            heading("Deleted Snapshots")
            ForEach(model.deletedSnapshots) { snap in row("Restore " + (snap.name ?? "Snapshot")) { model.restoreDeletedSnapshot(snap.id) } }
            rule
        }
        ForEach(model.snapshots) { snap in
            row(snap.name ?? snap.date.formatted(date: .omitted, time: .shortened)) { model.restoreSnapshot(snap) }
            HStack {
                row("Rename…") { draft = snap.name ?? ""; naming = snap.id }
                row("Delete") { model.removeSnapshot(snap.id) }
            }
        }
    }
    @ViewBuilder private var copyMenu: some View {
        if cut {
            row("Copy PNG","⌘C") { model.copyPNG() }; rule
            row("Export PNG…","⌘S") { model.exportPNG() }
            row("Export Mask…") { model.exportMask() }
            row("Export Layered TIFF…") { model.exportLayeredTIFF() }
        } else {
            row("Copy Text","⌘C") { model.copyPlain() }
            row("Copy Rich Text","⇧⌘C") { model.copyRich() }
            row("Copy ANSI") { model.copyANSI() }
            row("Copy for Discord","⇧⌘D") { model.copyDiscord() }
            rule
            row("Export PNG…","⌘S") { model.exportPNG() }
            row("Export Knockout…","⌥⌘S") { model.exportArtKnockout() }
            row("Export Text File…","⇧⌘S") { model.exportText() }
            row("Export SVG…") { model.exportSVG() }
            row("Export PDF…") { exportOptions = "PDF" }
            row("Export HTML…") { model.exportHTML() }
            row("Export RTF…") { model.exportRTF() }
            row("Export ANSI…") { exportOptions = "ANSI" }
            row("Export Parallax Loop…", disabled: model.depthMap == nil) { model.exportParallaxLoop() }
            row("Export GIF…", disabled: !model.sourceIsAnimated && model.settings.art.ink != "Breathe") { model.exportGIF() }
            if model.settings.art.ink == "Breathe" {row("Export Breathe Loop…") {model.exportSignatureLoop()}}
            rule; heading("Carry")
            row("Export with Carry…") {model.exportCarry()}
            heading("Editions")
            ForEach(["Plotter SVG…","String Art Sheet…","Braille Embosser File…","Typewriter Score…","Stitch Chart…"], id: \.self) { item in row(item) {if let kind=Editions.Kind.allCases.first(where: {item.hasPrefix($0.rawValue)}) {model.exportEdition(kind)}} }
            rule
            row("Alt Text…") { alt = true }
        }
        rule
        row("Show Last Export in Finder", disabled: model.lastExportURL == nil) { model.revealInFinder() }
    }
}

private struct MenuInkStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(hovered || configuration.isPressed ? Ink.panel : .clear, in: RoundedRectangle(cornerRadius: 4)).onHover { hovered = $0 }
    }
}

private struct MenuTitles: PreferenceKey {
    static var defaultValue: [String] = []
    static func reduce(value: inout [String], nextValue: ()->[String]) { value += nextValue() }
}

/// The two workspaces as plain words in the bar: the current one in full ink,
/// the other dimmed. No capsule; brightness alone says where you are.
struct PageSwitch: View {
    @ObservedObject var model: Model
    @State private var hover: WorkspaceMode?
    var body: some View {
        HStack(spacing: 0) {
            ForEach(WorkspaceMode.allCases, id: \.self) { mode in
                let on = model.workspaceMode == mode
                Text(mode.rawValue)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(on ? Ink.foreground : hover == mode ? Ink.foreground.opacity(0.8) : Ink.muted)
                    .padding(.horizontal, 7).frame(height: WindowChrome.barHeight) // the whole bar height clicks
                    .contentShape(Rectangle())
                    .onHover { hover = $0 ? mode : nil }
                    .onTapGesture { model.setWorkspaceMode(mode) }
                    .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
    }
}
