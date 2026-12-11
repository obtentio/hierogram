import AppKit
import SwiftUI
extension CanvasView {
    var toolHUD: some View {
        VStack(spacing: 6) {
            if model.pickTargetOn { toolHUD { pickTargetRow } }
            if model.maskBrush != nil { toolHUD { maskBrushRow } }
            if model.workbenchOn { toolHUD { workbenchRow } }
            if model.gifProgress != nil || model.gifError != nil { toolHUD { gifRow } }
        }.padding(8)
    }
    private func toolTitle(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
    }
    private func toolHUD<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let row = content().padding(.horizontal, 14).padding(.vertical, 6)
        return ViewThatFits(in: .horizontal) {
            row.fixedSize(horizontal: true, vertical: false)
            ScrollView(.horizontal, showsIndicators: false) { row.fixedSize(horizontal: true, vertical: false) }
            .fixedSize(horizontal: false, vertical: true)
        }
        .background(Ink.window, in: RoundedRectangle(cornerRadius: 8))
        .shadow(color: .black.opacity(0.28), radius: 12).frame(maxWidth: 900)
    }
    private var pickTargetRow: some View {
        HStack(spacing: 8) {
            toolTitle("Objects")
            if let a = model.subjectAnalysis {
                Text("\(model.selectedInstances.count) / \(a.instanceIDs.count)")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                if model.selectedInstances.count < a.instanceIDs.count {
                    Chip(label: "Keep all", selected: false) { model.keepAllInstances() }
                }
            }
            Spacer()
            Chip(label: "Done", selected: false) { model.pickTargetOn = false }
        }
    }
    private var maskBrushRow: some View {
        HStack(spacing: 8) {
            toolTitle("Brush")
            Chip(label: "Refine", selected: model.maskBrush == .detail) { model.maskBrush = .detail }
                .help("Swipe over fine dark twigs, trees, birds or hair against sky — keeps details, drops clouds")
            Chip(label: "Keep", selected: model.maskBrush == .keep) { model.maskBrush = .keep }
            Chip(label: "Erase", selected: model.maskBrush == .erase) { model.maskBrush = .erase }
            InkStrip(label: "Size", value: $model.maskBrushSize, range: 0.008...0.12)
                .controlSize(.small).frame(width: 90).help("Brush size")
            Chip(label: showMaskOverlay ? "Overlay on" : "Overlay off", selected: showMaskOverlay) { showMaskOverlay.toggle() }
            .help("Toggle the photo mask preview while painting")
            Chip(label: "Smart snap", selected: model.smartBrushSnap) { toggleSmartSnap() }
            .help("Edge-aware Guided Filter magnetically snaps rough brush strokes to object edges")
            if !model.maskStrokes.isEmpty {
                Chip(label: "Undo", selected: false) { model.undoMaskStroke() }
                Chip(label: "Clear", selected: false) { model.clearMaskStrokes() }
            }
            Spacer()
            Chip(label: "Done", selected: false) { model.maskBrush = nil }
        }
    }
    private var workbenchRow: some View {
        HStack(spacing: 8) {
            toolTitle("Edit Cells")
            InkPicks(label: "", options: WorkbenchTool.allCases.map { ($0, $0.rawValue) }, selection: $model.workbenchTool)
                .frame(width: 280)
            if model.workbenchTool == .text {
                workbenchField("Label text", text: $model.benchText, width: 130,
                    help: "Click any cell to stamp this text onto the grid", label: "Stamp Text")
            } else {
                workbenchField("█", text: Binding(get: { String(model.brush) }, set: {
                    if let c = $0.last { model.brush = c }
                }), width: 34, help: "Brush glyph", label: "Brush Glyph")
            }
            Spacer()
        }
    }
    private func workbenchField(_ title: LocalizedStringKey, text: Binding<String>, width: CGFloat,
        help: LocalizedStringKey, label: LocalizedStringKey) -> some View {
        TextField(title, text: text)
            .textFieldStyle(.plain).padding(6).background(Ink.window, in: RoundedRectangle(cornerRadius: 6))
            .font(.system(size: 12)).monospacedDigit().frame(width: width)
            .help(help).accessibilityLabel(Text(label))
    }
    private var gifRow: some View {
        HStack(spacing: 8) {
            if let p = model.gifProgress {
                TickProgress(done: p.done, total: p.total).frame(width: 120)
                Text("GIF \(p.done) / \(p.total)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                Chip(label: "Cancel", selected: false) { model.cancelGif() }
            }
            if let err = model.gifError {
                Text(err).font(.system(size: 11)).foregroundStyle(Color(red: 0.85, green: 0.3, blue: 0.2))
                if model.gifProgress == nil {
                    Chip(label: "Dismiss", selected: false) { model.gifError = nil }
                }
            }
            Spacer()
        }
    }
}
struct PingView: View {
    @ObservedObject var model: Model
    let ping: Model.CellPing
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(String(ping.glyph)).font(.system(size: 20)).monospacedDigit()
                    .frame(width: 44, height: 44).background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Why this glyph?").font(.system(size: 12, weight: .semibold))
                    Text("row \(ping.row), column \(ping.col)")
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                metric("Patch tone", Text(String(format: "%.3f", ping.patchTone)))
                metric("Chosen ink", Text(String(format: "%.3f (cost %.3f)", ping.ink, ping.chosenCost)))
                if let runner = ping.runnerUp {
                    metric("Runner-up", Text("\(String(runner)) (cost \(String(format: "%.3f", ping.runnerUpCost)))"))
                }
            }
            HStack(spacing: 6) {
                glyphActions
                Chip(label: "Copy cell", selected: false) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(String(ping.glyph), forType: .string)
                    model.showToast("Copied \(ping.glyph)")
                }
            }
        }.padding(14).frame(width: 300)
    }
    private func metric(_ label: LocalizedStringKey, _ value: Text) -> some View {
        GridRow {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            value.font(.system(size: 11)).monospacedDigit()
        }
    }
    @ViewBuilder private var glyphActions: some View {
        if let g = model.dic.glyphs.firstIndex(of: ping.glyph) {
            Chip(label: "Spotlight glyph", selected: model.spotlight == g) { model.spotlight = model.spotlight == g ? nil : g }
            Chip(label: "Exclude glyph", selected: false) {
                model.excludeGlyph(g)
                model.cellPing = nil
            }
        }
    }
}
extension CanvasView {
    var loupeStrip: some View {
        HStack(spacing: 12) {
            Text("Loupe ×4").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(Array(model.loupeRects.enumerated()), id: \.offset) { i, rect in preview(rect, number: i + 1) }
            Spacer()
            Chip(label: "Clear loupes", selected: false) { model.loupeRects = [] }
        }.padding(.horizontal, 14).padding(.vertical, 8)
    }
    @ViewBuilder private func preview(_ rect: CGRect, number: Int) -> some View {
        if let crop = crop(rect) {
            VStack(spacing: 2) {
                Image(nsImage: NSImage(cgImage: crop, size: CGSize(width: crop.width, height: crop.height)))
                    .resizable().interpolation(.none).frame(width: 144, height: 144)
                    .border(Color.primary.opacity(0.2))
                Text("\(number)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.tertiary)
            }
        }
    }
    private func crop(_ rect: CGRect) -> CGImage? {
        let image = model.workspaceMode == .cutout ? model.cutoutPreviewImage : model.displayImage
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = model.workspaceMode == .cutout
            ? CGSize(width: cg.width, height: cg.height) : CGSize(width: model.cellAdvance, height: model.cellLineH)
        let pixels = CGRect(x: rect.minX * scale.width, y: rect.minY * scale.height,
            width: rect.width * scale.width, height: rect.height * scale.height)
        return cg.cropping(to: pixels)
    }
}
