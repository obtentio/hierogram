import AppKit
import AsciiCore
import SwiftUI
import UniformTypeIdentifiers
struct CanvasView: View {
    @ObservedObject var model: Model
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State private var pressStart = Date.distantPast
    @State private var pressLocation: CGPoint = .zero
    @State var liveStrokePoints: [CGPoint] = []
    @State var brushHoverPoint: CGPoint?
    @State var focusDragStart: CGPoint?
    @State var focusDragCurrent: CGPoint?
    @State var showMaskOverlay = true
    @State private var cellStroke = false
    @State private var lastPaintedCell: Int?
    var body: some View {
        VStack(spacing: 0) {
            artwork
                .overlay(alignment: .top) { toolHUD }
                .onDrag {
                    guard let data = model.exportImageData() else { return NSItemProvider() }
                    return NSItemProvider(item: data as NSData, typeIdentifier: UTType.png.identifier)
                }
                .overlay(alignment: .topLeading) { busyOverlay }
                .background {
                    CanvasGestures(onZoom: { model.zoomBy($0) },
                        onSmartZoom: { if model.zoom > 1.05 { model.zoomFit() } else { model.zoom = 2 } })
                }
            if model.workspaceMode == .glyphs, model.sourceURL != nil { ArtLibrary(model: model) }
            if model.showWaveform {
                Divider()
                if model.workspaceMode == .cutout { CutoutInstruments(model: model) } else { Instruments(model: model) }
            }
            if !model.loupeRects.isEmpty {
                Divider()
                loupeStrip
            }
        }.background(Color(nsColor: .windowBackgroundColor)).animation(.easeOut(duration: 0.18), value: model.showWaveform)
        .animation(.easeOut(duration: 0.18), value: model.workbenchOn).onChange(of: reduceMotion) { _, reduce in
            if !reduce { model.prepareSignaturePreview() }
        }
    }
    private var artwork: some View {
        GeometryReader { geo in
            if model.sourceURL == nil {
                Onboarding(model: model).frame(width: geo.size.width, height: geo.size.height)
            } else if model.variantsOpen {
                variantGrid
            } else if model.workspaceMode == .cutout {
                if let img = cutoutImage {
                    zoomedImage(img, in: geo.size, interactive: true, checkerboard: true)
                } else {
                    progress(Text(model.preparingModel ?? "Removing background…"))
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            } else if model.rawLines.isEmpty {
                emptyArtwork.frame(width: geo.size.width, height: geo.size.height)
            } else if model.stage != .result, let img = model.stageImages[model.stage] {
                zoomedImage(img, in: geo.size, interactive: false)
            } else if let img = model.showingA ? model.compareA?.image : model.displayImage {
                zoomedImage(img, in: geo.size, interactive: model.stage == .result && !model.showingA)
            } else {
                progress(Text("Rendering…")).frame(width: geo.size.width, height: geo.size.height)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var cutoutImage: NSImage? {
        if model.showingA { return model.compareA?.image }
        switch model.cutoutView {
        case .matte: return model.cutoutAlphaImage
        case .doubt: return model.cutoutDoubtImage
        default: return model.cutoutPreviewImage
        }
    }
    func interaction(size: CGSize) -> some View {
        Rectangle().fill(Color.clear)
            .contentShape(Rectangle()).frame(width: size.width, height: size.height)
            .onContinuousHover { hover($0, size: size) }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { dragChanged($0, size: size) }.onEnded { dragEnded($0, size: size) })
            .overlay(alignment: .topLeading) { loupeGuides(size: size) }
            .popover(item: $model.cellPing) { ping in PingView(model: model, ping: ping) }.contextMenu { brushMenu }
    }
    @ViewBuilder private var brushMenu: some View {
        if model.maskBrush != nil {
            Button("Detail brush (twigs / hair)") { model.maskBrush = .detail }
            Button("Keep brush") { model.maskBrush = .keep }
            Button("Erase brush") { model.maskBrush = .erase }
            Button(model.smartBrushSnap ? "Smart snap: On" : "Smart snap: Off") { toggleSmartSnap() }
            Divider()
            Button("Undo stroke") { model.undoMaskStroke() }.disabled(model.maskStrokes.isEmpty)
            Button("Clear strokes") { model.clearMaskStrokes() }.disabled(model.maskStrokes.isEmpty)
            Divider()
            Button("Done brushing") { model.maskBrush = nil }
        }
    }
    private func hover(_ phase: HoverPhase, size: CGSize) {
        switch phase {
        case .active(let location):
            brushHoverPoint = location
            if model.splitWipeOn { model.splitWipeX = min(1, max(0, location.x / max(1, size.width))) }
        case .ended: brushHoverPoint = nil
        }
    }
    private func dragChanged(_ value: DragGesture.Value, size: CGSize) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        if model.focusBoxOn, let point = normalized(value.location, size: size) {
            if focusDragStart == nil { focusDragStart = point }
            focusDragCurrent = point
            return
        }
        if model.maskBrush != nil, let point = normalized(value.location, size: size) {
            liveStrokePoints.append(point)
            return
        }
        if model.workbenchOn, model.workbenchTool == .brush || model.workbenchTool == .eraser {
            paintCell(at: value.location, size: size)
            return
        }
        if pressStart == Date.distantPast { pressStart = Date() }
        pressLocation = value.location
    }
    private func normalized(_ location: CGPoint, size: CGSize) -> CGPoint? {
        guard size.width > 0, size.height > 0 else { return nil }
        return CGPoint(x: min(max(location.x / size.width, 0), 1), y: min(max(location.y / size.height, 0), 1))
    }
    private func paintCell(at location: CGPoint, size: CGSize) {
        guard let idx = model.cellIndex(at: location, displayedSize: size), idx != lastPaintedCell else { return }
        if !cellStroke {
            model.pushUndo()
            cellStroke = true
        }
        model.workbenchClick(idx, recordUndo: false)
        lastPaintedCell = idx
    }
    private func dragEnded(_ value: DragGesture.Value, size: CGSize) {
        if model.focusBoxOn, let start = focusDragStart, let end = focusDragCurrent {
            focusDragStart = nil
            focusDragCurrent = nil
            let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
            if rect.width > 0.03 && rect.height > 0.03 { model.setFocusRect(rect) } else {
                model.showToast("Drag a larger box around the target")
            }
            return
        }
        if model.maskBrush != nil {
            let points = liveStrokePoints
            liveStrokePoints = []
            model.appendMaskStroke(points: points)
            return
        }
        if cellStroke {
            cellStroke = false
            lastPaintedCell = nil
            return
        }
        let held = Date().timeIntervalSince(pressStart)
        pressStart = Date.distantPast
        if model.pickTargetOn, size.width > 0, size.height > 0 {
            model.toggleInstance(at: CGPoint(x: value.location.x / size.width, y: value.location.y / size.height))
            return
        }
        if model.workspaceMode == .cutout, model.loupePinning {
            let point = CGPoint(x: value.location.x / size.width, y: value.location.y / size.height)
            model.loupeRects = [CGRect(x: max(0, point.x - 0.06), y: max(0, point.y - 0.06), width: 0.12, height: 0.12)]
            return
        }
        guard let idx = model.cellIndex(at: value.location, displayedSize: size) else { return }
        if model.loupePinning { pinLoupe(at: idx) }
        else if held >= 0.4 { model.ping(idx) }
        else if model.workbenchOn { model.workbenchClick(idx) }
    }
    private func pinLoupe(at idx: Int) {
        let cols = model.settings.cols
        let r = idx / cols
        let c = idx % cols
        let rect = CGRect(x: max(0, c - 1), y: max(0, r - 1), width: 3, height: 3)
        if model.loupeRects.count >= 2 { model.loupeRects.removeFirst() }
        model.loupeRects.append(rect)
        Telemetry.log("loupe_pin")
    }
    @ViewBuilder private var busyOverlay: some View {
        if model.preparingModel != nil || model.analyzingSubject || (model.busy && model.workspaceMode == .cutout) {
            Text(model.preparingModel ?? "Removing background…")
                .padding(8).background(Ink.window, in: RoundedRectangle(cornerRadius: 6)).padding(12)
        }
    }
    private func progress(_ message: Text) -> some View {
        VStack(spacing: 8) {
            GlyphSpinner()
            message.font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
    func toggleSmartSnap() {
        model.smartBrushSnap.toggle()
        model.refreshPickerOverlay()
        model.scheduleConvert()
    }
}
