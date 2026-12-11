import SwiftUI

/// The sketch's neutral, dark-only surface colours.
enum Ink {
    static let window = Color(white: 22/255)
    static let panel = Color(white: 28/255)
    static let line = Color(white: 43/255)
    static let foreground = Color(white: 236/255)
    static let muted = Color(white: 154/255)
    static func changedCount(_ fields: [Bool]) -> Int { fields.filter { $0 }.count }
    static func word(_ raw: String) -> String {
        switch raw {
        case "ascii": return "ASCII"
        case "unified": return "Unicode"
        case "Standard": return "Off"
        case "scurve": return "S-curve"
        case "glyphInk": return "Ink"
        case "cellFill": return "Cell"
        case "Off": return "Mono"
        case "16": return "ANSI 16"
        case "256": return "ANSI 256"
        case "Duo": return "Duotone"
        case "Fenced": return "```"
        default: return raw.prefix(1).uppercased()+raw.dropFirst()
        }
    }
    static func value(_ value: Double, label: String, format: String) -> String {
        if label == "Slice" || label == "Depth Slice", value >= 1 { return "Off" }
        if label == "Wrap", value == 0 { return "Off" }
        if ["Strength", "Opacity", "Defringe", "Padding", "Outline", "Size", "Amount"].contains(label) {
            return String(format: label == "Outline" || label == "Size" ? "%.1f%%" : "%.0f%%", value * 100)
        }
        if label == "Light" { return String(format: "%.0f°", value) }
        return String(format: format, value)
    }
}

struct InkToggleStyle: ToggleStyle {
    var baseline = false
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack {
                configuration.label
                Spacer()
                Circle().fill(configuration.isOn ? Ink.foreground : .clear)
                    .overlay(Circle().stroke(configuration.isOn ? Ink.foreground : Ink.muted, lineWidth: 1.2))
                    .frame(width: 12, height: 12)
            }.padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
            .simultaneousGesture(TapGesture(count:2).onEnded {configuration.isOn = baseline})
            .accessibilityValue(configuration.isOn ? "On" : "Off")
            .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

struct InkStrip: View {
    let label: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var format = "%.0f"
    var baseline: Double? = nil
    var editing: (Bool) -> Void = { _ in }
    @FocusState private var focused: Bool
    @State private var start: Double?
    private var text: String { Ink.value(value, label: label, format: format) }
    private func set(_ v: Double) { value = max(range.lowerBound, min(range.upperBound, v)) }
    private func nudge(_ d: Double) { set(value + d * (range.upperBound-range.lowerBound)/100) }
    var body: some View {
        VStack(spacing: 4) {
            // Keyboard focus shows as the value lighting up: no ring, no outline.
            HStack { Text(label); Spacer(); Text(text).monospacedDigit().foregroundStyle(focused ? Ink.foreground : Ink.muted) }
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(0..<32) { i in
                        let u = Double(i)/31, v = (value-range.lowerBound)/(range.upperBound-range.lowerBound)
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Ink.foreground.opacity(u <= v ? 1 : 0.16))
                            .frame(width: 2, height: abs(u-v) < 0.017 ? 20 : 10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { p in
                        if start == nil { editing(true); start = value }; focused = true
                        set(range.lowerBound + min(1,max(0,p.location.x/max(1,geo.size.width))) * (range.upperBound-range.lowerBound))
                    }.onEnded { _ in start = nil; editing(false) })
            }.frame(height: 22)
        }.font(.system(size: 13)).focusable().focusEffectDisabled().focused($focused)
            .onKeyPress(.leftArrow) { nudge(-1); return .handled }
            .onKeyPress(.rightArrow) { nudge(1); return .handled }
            .onKeyPress(.upArrow) { nudge(1); return .handled }
            .onKeyPress(.downArrow) { nudge(-1); return .handled }
            .onTapGesture(count: 2) { if let baseline { set(baseline) } }
            .accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(text)
            .accessibilityAdjustableAction { nudge($0 == .increment ? 1 : -1) }
    }
}

struct InkPicks<T: Hashable>: View {
    let label: String
    let options: [(T, String)]
    @Binding var selection: T
    var disabled: Set<T> = []
    var columns = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !label.isEmpty { Text(label).font(.system(size: 11)).foregroundStyle(Ink.muted) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns > 0 ? columns : min(4, options.count)), spacing: 4) {
                ForEach(options, id: \.0) { option in
                    Button { selection = option.0 } label: { Text(option.1) }
                        .buttonStyle(PillStyle(selected: selection == option.0, wide: true))
                        .disabled(disabled.contains(option.0))
                        .opacity(disabled.contains(option.0) ? 0.3 : 1)
                        .accessibilityLabel(label.isEmpty ? option.1 : "\(label), \(option.1)")
                }
            }
        }
    }
}

/// Busy mark: one cell climbing the glyph density ramp and back down.
struct GlyphSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let ramp = Array(" .:-=+*#%@")
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.09)) { context in
            let n = Self.ramp.count, p = Int(context.date.timeIntervalSinceReferenceDate / 0.09) % (2 * n - 2)
            Text(String(reduceMotion ? "#" : Self.ramp[p < n ? p : 2 * n - 2 - p]))
                .font(.system(size: 20, weight: .medium, design: .monospaced)).frame(width: 20, height: 24)
        }
        .foregroundStyle(Ink.foreground).accessibilityLabel("Working")
    }
}

/// Progress as the inspector's slider ticks filling, the leading tick raised.
struct TickProgress: View {
    let done: Int
    let total: Int
    var ticks = 24
    var body: some View {
        let lit = Int((Double(done) / Double(max(total, 1)) * Double(ticks)).rounded())
        HStack(spacing: 0) {
            ForEach(0..<ticks, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Ink.foreground.opacity(i < lit ? 1 : 0.16))
                    .frame(width: 2, height: i == lit - 1 && lit < ticks ? 14 : 10)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 14)
        .accessibilityElement().accessibilityLabel("Progress").accessibilityValue("\(done) of \(total)")
    }
}
