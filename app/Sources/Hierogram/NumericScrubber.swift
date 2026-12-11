import AppKit
import SwiftUI

/// Click the number to type it; drag sideways to scrub (the whole range in
/// about 300 pt). Double-click the label to reset. Shift coarse, Option fine.
struct NumericScrubber: View {
    let label: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step: Double = 1
    var zeroLabel: String? = nil
    var baseline: Int? = nil
    var onBegin: () -> Void = {}
    var onEnd: () -> Void = {}
    @State private var origin: Int?
    @State private var editing = false
    @State private var hovering = false
    @State private var pushed = false // the resize cursor is on the stack
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var text: String { value == 0 ? (zeroLabel ?? "0") : "\(value)" }
    /// Units per point of drag: wide ranges move fast, small ones need 4 pt a step.
    var unitsPerPoint: Double { max(0.25, Double(range.upperBound - range.lowerBound) / 300) * step }
    private func set(_ v: Int) { value = min(range.upperBound, max(range.lowerBound, v)) }
    private func commit(_ v: Int) { onBegin(); set(v); onEnd() }
    private func reset() { onBegin(); value = baseline ?? (label == "Columns" ? 100 : 0); onEnd() }

    var body: some View {
        HStack {
            Text(label).contentShape(Rectangle()).onTapGesture(count: 2, perform: reset)
            Spacer()
            Group {
                if editing { editor } else { Text(text).monospacedDigit() }
            }
            .frame(width: 70, height: 24)
            .background(editing ? Ink.window : Ink.foreground.opacity(hovering ? 0.14 : 0.07), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .onHover { on in hovering = on; cursor(on && !editing) }
            .onDisappear { cursor(false) }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard !editing, abs(drag.translation.width) >= 3 || origin != nil else { return }
                    if origin == nil { origin = value; onBegin() }
                    let flags = NSEvent.modifierFlags
                    let multiplier = flags.contains(.option) ? 0.2 : flags.contains(.shift) ? 5.0 : 1.0
                    set((origin ?? value) + Int((Double(drag.translation.width) * unitsPerPoint * multiplier).rounded()))
                }
                .onEnded { _ in
                    if origin != nil { origin = nil; onEnd() }
                    else if !editing { begin() } // a click, not a drag: type it
                })
            .focusable(!editing)
            .onKeyPress(.rightArrow) { commit(value + 1); return .handled }
            .onKeyPress(.leftArrow) { commit(value - 1); return .handled }
            .onKeyPress(.return) { begin(); return .handled }
            .accessibilityLabel(label)
            .accessibilityValue(text)
            .accessibilityAdjustableAction { commit(value + ($0 == .increment ? 1 : -1)) }
            .help("Drag or type · ⇧ coarse · ⌥ fine")
        }
        .font(.system(size: 13))
    }

    private var editor: some View {
        TextField("", text: $draft)
            .textFieldStyle(.plain).multilineTextAlignment(.center)
            .focused($focused)
            .onSubmit { finish() }
            .onChange(of: focused) { _, active in if !active { finish() } }
            .onKeyPress(.escape) { editing = false; return .handled }
    }

    private func begin() {
        cursor(false)
        draft = text; editing = true; focused = true
    }
    private func cursor(_ want: Bool) {
        guard want != pushed else { return }
        if want { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        pushed = want
    }
    private func finish() {
        guard editing else { return }
        let typed = draft.trimmingCharacters(in: .whitespaces)
        if let number = Int(typed) { commit(number) }
        else if let zero = zeroLabel, typed.isEmpty || typed.lowercased() == zero.lowercased() {
            onBegin(); value = 0; onEnd()
        }
        editing = false
    }
}

/// Compact rows that wrap at the inspector's available width.
struct FlowChips: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? 240).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrange(subviews, width: bounds.width)
        for (index, point) in layout.points.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        var points: [CGPoint] = []
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                y += rowHeight + spacing; x = 0; rowHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (CGSize(width: width, height: y + rowHeight), points)
    }
}
