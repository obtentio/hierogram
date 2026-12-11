import AsciiCore
import SwiftUI

/// C2/C6 instruments: the scope (three artifact layers with plain
/// legends), the per-column tone waveform with a draggable cutoff,
/// and the tone ledger — what each band asked for versus what the
/// measured set actually delivered.
struct Instruments: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            scopeRow
            if !model.waveform.isEmpty {
                Waveform(model: model)
                    .frame(height: 84)
            }
            if !model.ledger.isEmpty {
                ledger
            }

        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func count(_ layer: ScopeLayer) -> Int {
        switch layer {
        case .clipping: return model.scopeCounts.clipping
        case .banding: return model.scopeCounts.banding
        case .peaking: return model.scopeCounts.peaking
        }
    }

    private var scopeRow: some View {
        HStack(spacing: 6) {
            Text("Scope").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(ScopeLayer.allCases, id: \.self) { layer in
                Chip(label: "\(layer.rawValue) \(count(layer))", selected: model.scopeLayers.contains(layer),
                     disabled: model.stats == nil) { model.scopeLayers.formSymmetricDifference([layer]) }
            }
            if let solo = model.bandSolo {
                Chip(label: "Solo: \(solo.rawValue) ✕", selected: true) { model.bandSolo = nil }
            }
            Spacer()
        }
    }

    private func toggleSolo(_ row: LedgerRow) {
        let band = Band.allCases.first { row.band.hasPrefix($0.rawValue) }
        model.bandSolo = model.bandSolo == band ? nil : band
    }

    private var ledger: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Tone Ledger")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
                GridRow {
                    ForEach(["Band", "Cells", "Intended", "Delivered", "Fee"], id: \.self) {
                        Text($0).font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                }
                ForEach(model.ledger) { row in
                    ledgerRow(row)
                        .contentShape(Rectangle()).focusable()
                        .accessibilityElement(children:.combine).accessibilityLabel(row.band)
                        .accessibilityAction { toggleSolo(row) }
                        .onKeyPress(.return) { toggleSolo(row); return .handled }
                        .onTapGesture { toggleSolo(row) }
                }
            }
        }
    }

    private func ledgerRow(_ row: LedgerRow) -> some View {
        GridRow {
            Text(row.band).font(.system(size: 11))
            Text("\(row.count) (\(String(format: "%.0f%%", row.share * 100)))").font(.system(size: 11)).monospacedDigit()
            Text(String(format: "%.3f", row.intended)).font(.system(size: 11)).monospacedDigit()
            Text(String(format: "%.3f", row.delivered)).font(.system(size: 11)).monospacedDigit()
            Text(String(format: "%+.3f", row.fee))
                .font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(abs(row.fee) > 0.08 ? Color(red: 0.85, green: 0.3, blue: 0.2) : Color.primary)
        }
    }
}

/// Per-column mean raw tone. The horizontal cutoff line is draggable:
/// dragging it selects Fixed binarization and sets the threshold —
/// the waveform becomes the control, not just a picture.
struct Waveform: View {
    @ObservedObject var model: Model
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in draw(ctx, size) }
                Text(String(format: "cutoff %.2f", model.settings.threshold))
                    .font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .offset(x: 4, y: max(0, (1 - CGFloat(model.settings.threshold)) * h - 12))
                Text("column tone →")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .offset(x: w - 78, y: h - 12)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        if !dragging {
                            dragging = true
                            if model.settings.binChoice != .fixed {
                                model.mutate { $0.binChoice = .fixed }
                                model.showToast("Cutoff drag selects Fixed binarization")
                            }
                        }
                        let v = min(0.95, max(0.05, 1 - Double(value.location.y / h)))
                        model.debounceNext = true
                        model.settings.threshold = v
                    }
                    .onEnded { _ in dragging = false }
            )
            .focusable().accessibilityLabel("Cutoff").accessibilityValue(String(format:"%.2f",model.settings.threshold))
            .accessibilityAdjustableAction { adjust($0 == .increment ? 0.01 : -0.01) }
            .onKeyPress(.upArrow) { adjust(0.01); return .handled }
            .onKeyPress(.downArrow) { adjust(-0.01); return .handled }
            .help("Drag to set the Fixed binarization cutoff")
        }
    }
    private func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        let n = model.waveform.count
        guard n > 0 else { return }
        var path = Path()
        path.addLines(model.waveform.enumerated().map { i, v in
            CGPoint(x: CGFloat(i) / CGFloat(max(n - 1, 1)) * size.width, y: (1 - CGFloat(v)) * size.height)
        })
        ctx.stroke(path, with: .color(.primary.opacity(0.7)), lineWidth: 1.2)
        var fill = path
        fill.addLine(to: CGPoint(x: size.width, y: size.height))
        fill.addLine(to: CGPoint(x: 0, y: size.height))
        fill.closeSubpath()
        ctx.fill(fill, with: .color(.primary.opacity(0.08)))
        let cutY = (1 - CGFloat(model.settings.threshold)) * size.height
        ctx.stroke(Path { $0.addLines([CGPoint(x: 0, y: cutY), CGPoint(x: size.width, y: cutY)]) },
                   with: .color(.primary.opacity(dragging ? 0.9 : 0.35)), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
    }

    private func adjust(_ delta:Double) {
        model.mutate { $0.binChoice = .fixed; $0.threshold = min(0.95,max(0.05,$0.threshold+delta)) }
    }

}