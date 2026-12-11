import SwiftUI
import AsciiCore

private struct OpenSectionsKey: EnvironmentKey { static let defaultValue: Binding<Set<String>> = .constant([]) }
extension EnvironmentValues {
    var openSections: Binding<Set<String>> { get { self[OpenSectionsKey.self] } set { self[OpenSectionsKey.self] = newValue } }
}

struct InspectorSection<Content: View>: View {
    let title: String
    var changed = 0
    var reset: () -> Void = {}
    @ViewBuilder var content: Content
    @Environment(\.openSections) private var openSections
    private var open: Bool { openSections.wrappedValue.contains(title) }
    var body: some View {
        VStack(spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.16)) {
                if open { openSections.wrappedValue.remove(title) } else { openSections.wrappedValue.insert(title) }
            } } label: {
                HStack(spacing: 8) {
                    Text(title).fontWeight(.semibold)
                    Spacer()
                    if !open && changed > 0 { Text("\(changed)").foregroundStyle(Ink.muted).monospacedDigit() }
                    InkIcon(kind: .chevron).ink(size: 10, weight: 1.6)
                        .foregroundStyle(Ink.muted).rotationEffect(.degrees(open ? 0 : -90))
                }.padding(.vertical, 12).contentShape(Rectangle())
            }.buttonStyle(PressStyle()).accessibilityLabel(title).accessibilityValue(open ? "Expanded" : "Collapsed")
                .simultaneousGesture(TapGesture(count: 2).onEnded(reset))
            if open { VStack(alignment: .leading, spacing: 12) { content }.padding(.bottom, 16) }
        }.font(.system(size: 13)).overlay(alignment: .bottom) { Ink.line.frame(height: 1) }
    }
}

/// One chip draws the focus box; pressing it again clears the box. Ink and Cut share it.
struct BoxChip: View {
    @ObservedObject var model: Model
    var body: some View {
        Chip(label: "Box", selected: model.focusBoxOn || model.maskFocusRect != nil) {
            if model.maskFocusRect != nil { model.pushUndo(); model.setFocusRect(nil); model.focusBoxOn = false }
            else { model.focusBoxOn.toggle(); model.maskBrush = nil; model.pickTargetOn = false }
        }.help(model.maskFocusRect != nil ? "Clear Focus Box" : "Focus Box")
    }
}

struct CutoutInspector: View {
    @ObservedObject var model: Model
    private func finish<T>(_ kp: WritableKeyPath<CutoutFinish.Options,T>) -> Binding<T> {
        Binding(get: { model.cutoutFinish[keyPath: kp] }, set: { if !model.scrubbingCutout { model.pushUndo() }; model.cutoutFinish[keyPath: kp] = $0 })
    }
    private func direct<T>(_ kp: ReferenceWritableKeyPath<Model,T>) -> Binding<T> {
        Binding(get: { model[keyPath: kp] }, set: { if !model.scrubbingCutout { model.pushUndo() }; model[keyPath: kp] = $0 })
    }
    private func count(_ values: Bool...) -> Int { Ink.changedCount(values) }
    /// One control for "is the photo cut, and by what": Off shows the whole photo.
    private var engine: Binding<String> { Binding(get: { model.cutOn ? model.maskEngine.rawValue : "Off" }, set: { value in
        guard let e = MaskEngine(rawValue: value) else { if model.cutOn { model.toggleCut() }; return }
        if model.cutOn { model.pushUndo(); model.setMaskEngine(e) } else { model.setMaskEngine(e); model.toggleCut() }
    }) }
    private var boost: Binding<Bool> { Binding(get: { model.maskBoost || model.sourceHealth?.needsShadowSight == true }, set: { _ in model.pushUndo(); model.toggleMaskBoost() }) }
    private var trim: Binding<Bool> { Binding(get: { model.autoTrim }, set: { _ in model.pushUndo(); model.toggleAutoTrim() }) }
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                InspectorSection(title: "Subject", changed: count(model.maskEngine != .vision, model.maskBoost, model.maskFocusRect != nil, model.pickTargetOn), reset: {
                    model.pushUndo(); model.setFocusRect(nil); model.setMaskEngine(.vision); model.pickTargetOn = false
                    if model.maskBoost { model.toggleMaskBoost() }
                }) {
                    InkPicks(label: "", options: [("Off","Off")] + model.availableEngines.map { ($0.rawValue,$0.rawValue) }, selection: engine)
                    FlowChips {
                        Chip(label: "Pick", selected: model.pickTargetOn) { model.togglePickTarget() }.help("Pick Objects")
                        Chip(label: "All", selected: false) { model.pushUndo(); model.keepAllInstances() }.help("Keep All Objects")
                        BoxChip(model: model)
                        Chip(label: "Load Model…", selected: false) { model.installCoreMLModel() }.help("Subject slot: " + (model.subjectSlotName ?? "BiRefNet, bundled"))
                    }
                    Toggle("Low light", isOn: boost).toggleStyle(InkToggleStyle())
                }
                InspectorSection(title: "Edge", changed: count(model.cutoutView != .image, model.maskSharpness != 0.72, model.maskCutoff != 0.5, model.maskEdge != 0, model.maskFeather != 0, model.cutoutFinish.halo != 0.5), reset: {
                    model.pushUndo(); model.maskSharpness = 0.72; model.maskCutoff = 0.5; model.maskEdge = 0; model.maskFeather = 0; model.cutoutFinish.halo = 0.5
                }) {
                    InkPicks(label: "View", options: Model.CutoutView.allCases.map { ($0,$0.rawValue) }, selection: $model.cutoutView)
                    InkStrip(label: "Sharp", value: direct(\.maskSharpness), range: 0...1, format: "%.2f", baseline: 0.72, editing:model.setCutoutScrubbing)
                    InkStrip(label: "Threshold", value: direct(\.maskCutoff), range: 0.1...0.9, format: "%.2f", baseline: 0.5, editing:model.setCutoutScrubbing)
                    InkStrip(label: "Shift", value: direct(\.maskEdge), range: -1...1, format: "%+.2f", baseline: 0, editing:model.setCutoutScrubbing)
                    InkStrip(label: "Feather", value: direct(\.maskFeather), range: 0...6, format: "%.1f", baseline: 0, editing:model.setCutoutScrubbing)
                    InkStrip(label: "Defringe", value: finish(\.halo), range: 0...1, baseline: 0.5, editing:model.setCutoutScrubbing)
                }
                InspectorSection(title: "Depth", changed: model.depthSlice < 1 ? 1 : 0, reset:{ model.pushUndo(); model.depthSlice = 1 }) {
                    DepthSlotControls(model:model)
                    InkStrip(label: "Slice", value: direct(\.depthSlice), range: 0.05...1, editing:model.setCutoutScrubbing).disabled(model.depthMap == nil).opacity(model.depthMap == nil ? 0.3 : 1)
                }
                InspectorSection(title: "Brush", changed: count(model.maskBrush != nil, model.maskBrushSize != 0.04, !model.maskStrokes.isEmpty, !model.smartBrushSnap), reset: {
                    model.pushUndo(); model.maskBrush = nil; model.maskBrushSize = 0.04; model.smartBrushSnap = true; model.clearMaskStrokes()
                }) {
                    InkPicks(label: "", options: MaskBrushTool.allCases.map { ($0,$0.rawValue) }, selection: Binding(get: { model.maskBrush ?? .keep }, set: { model.toggleMaskBrush($0) }))
                    InkStrip(label: "Size", value: direct(\.maskBrushSize), range: 0.008...0.12, baseline: 0.04, editing:model.setCutoutScrubbing)
                    Toggle("Snap", isOn: direct(\.smartBrushSnap)).toggleStyle(InkToggleStyle())
                    FlowChips {
                        Chip(label: "Next Doubt", selected: false) { model.nextDoubt() }
                        Chip(label: "Undo Stroke", selected: false, disabled: model.maskStrokes.isEmpty) { model.pushUndo(); model.undoMaskStroke() }
                        Chip(label: "Clear", selected: false, disabled: model.maskStrokes.isEmpty) { model.clearMaskStrokes() }
                    }
                }
                InspectorSection(title: "Backdrop", changed: count(model.cutoutBackdrop != .checker, model.cutoutFinish.shadow != .contact, model.cutoutFinish.strength != 0, model.cutoutFinish.light != 30), reset: {
                    model.pushUndo(); model.cutoutBackdrop = .checker; model.cutoutFinish.shadow = .contact; model.cutoutFinish.strength = 0; model.cutoutFinish.light = 30
                }) {
                    InkPicks(label: "", options: CutoutBackdrop.allCases.map { ($0, $0 == .blur ? "Blur" : $0 == .glyphs ? "Ink" : $0.rawValue) }, selection: direct(\.cutoutBackdrop), disabled: model.depthMap == nil ? [.lens] : [], columns: 2)
                    InkPicks(label: "Shadow", options: CutoutFinish.Shadow.allCases.map { ($0,$0.rawValue) }, selection: finish(\.shadow))
                    InkStrip(label: "Opacity", value: finish(\.strength), range: 0...1, baseline: 0, editing:model.setCutoutScrubbing)
                    InkStrip(label: "Angle", value: finish(\.light), range: -60...60, format: "%.0f°", baseline: 30, editing:model.setCutoutScrubbing)
                    Chip(label: "Match Light", selected: false) { model.matchCutoutLight() }
                }
                InspectorSection(title: "Output", changed: count(!model.autoTrim, model.cutoutFinish.frame != .free, model.cutoutFinish.padding != 0, model.cutoutFinish.outline != 0), reset: {
                    model.pushUndo(); model.cutoutFinish.frame = .free; model.cutoutFinish.padding = 0; model.cutoutFinish.outline = 0; if !model.autoTrim { model.toggleAutoTrim() }
                }) {
                    Toggle("Trim", isOn: trim).toggleStyle(InkToggleStyle())
                    InkPicks(label: "Aspect", options: CutoutFinish.Frame.allCases.map { ($0,$0.rawValue) }, selection: finish(\.frame))
                    InkStrip(label: "Padding", value: finish(\.padding), range: 0...0.4, baseline: 0, editing:model.setCutoutScrubbing)
                    InkStrip(label: "Outline", value: finish(\.outline), range: 0...0.05, baseline: 0, editing:model.setCutoutScrubbing)
                }
            }.padding(.horizontal,16)
        }.frame(width: 304).background(Ink.panel).accessibilityLabel("Inspector")
    }
}
