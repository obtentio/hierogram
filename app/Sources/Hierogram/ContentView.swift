import AppKit
import AsciiCore
import CoreText
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var dropTargeted = false
    @State private var shellMenu: String?

    var body: some View {
        VStack(spacing: 0) {
            if model.sourceURL != nil {
                WindowBar(model: model,menu:$shellMenu).zIndex(100)
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            }
            HStack(spacing: 0) {
                CanvasView(model: model)
                if model.sourceURL != nil && model.inspectorOpen {
                    Group {
                        if model.workspaceMode == .cutout { CutoutInspector(model: model) }
                        else { Rail(model: model) }
                    }.frame(width:304).background(Ink.panel)
                        .environment(\.openSections, Binding(get: { model.openSections[model.workspaceMode] ?? [] },
                                                              set: { model.openSections[model.workspaceMode] = $0 }))
                        .transition(.move(edge:.trailing).combined(with:.opacity))
                }
            }.simultaneousGesture(TapGesture().onEnded { shellMenu = nil })
        }
        // Before a photo the stage runs to the top edge; the bar floats clear over it.
        .overlay(alignment: .top) { if model.sourceURL == nil { WindowBar(model: model,menu:$shellMenu) } }
        .background(Ink.window)
        .focusEffectDisabled() // the system's blue focus ring is a stock look
        .foregroundStyle(Ink.foreground)
        .buttonStyle(PressStyle())
        .tint(.primary)
        .animation(.easeOut(duration: 0.2), value: model.inspectorOpen)
        .ignoresSafeArea(.container, edges: .top).frame(minWidth: 900, minHeight: 620)
        .animation(.easeOut(duration: 0.2), value: model.sourceURL == nil)
        .onChange(of: dropTargeted) { _, on in model.dropHover = on }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                HStack(spacing:8) {
                    Text(toast)
                    if model.canUndo {
                        Button { model.undo(); model.toast = nil } label: { Text("Undo").padding(6).contentShape(Rectangle()) }.buttonStyle(PressStyle()).foregroundStyle(Ink.muted)
                    }
                }
                    .font(.system(size: 13))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Ink.window, in: RoundedRectangle(cornerRadius:6))
                    .shadow(color:.black.opacity(0.35),radius:12,x:0,y:8)
                    .foregroundStyle(Ink.foreground)
                    .padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityLabel(toast)
            }
        }
        .animation(.easeOut(duration: 0.18), value: model.toast)
        .overlay {
            if model.paletteOpen {
                CommandPalette(model: model)
            }
        }
        .background {
            ZStack {
                FlickerKeys { held in
                    if model.compareA != nil { model.flickerHeld = held }
                }
                CanvasKeys(onKey: { key in
                    if key == "\u{1b}", model.variantsOpen { model.variantsOpen = false; return true }
                    if model.workspaceMode == .glyphs, model.sourceURL != nil {
                        if let n = Int(key), (1...9).contains(n) { model.selectInk(ArtInk.shortcuts[n-1]); return true }
                        if key == "r" { model.mutate { $0.art.offset = Int.random(in:0...9999) }; return true }
                    }
                    if key == "s", model.sourceURL != nil { model.toggleMaskBrush(.keep); return true }
                    if key == "e", model.workspaceMode == .glyphs { model.workbenchOn.toggle(); return true }
                    guard model.maskBrush != nil else { return false }
                    switch key {
                    case "[": model.maskBrushSize = max(0.008, model.maskBrushSize - 0.008)
                    case "]": model.maskBrushSize = min(0.12, model.maskBrushSize + 0.008)
                    case "x": model.maskBrush = model.maskBrush == .keep ? .erase : .keep
                    default: return false
                    }
                    return true
                }, onPeek: { model.maskPeekHeld = $0 }, onBrush: { if model.sourceURL != nil { model.toggleMaskBrush($0) } })
            }
        }
        .onDrop(of: [.fileURL, .image, .json, .plainText], isTargeted: $dropTargeted) { providers in
            ingest(providers)
        }
        .onPasteCommand(of: [.fileURL, .image, .plainText]) { providers in
            _ = ingest(providers)
        }
        .onOpenURL { url in route(url) }
        .onKeyPress(.leftArrow) { if model.workspaceMode == .glyphs, model.sourceURL != nil { model.stepInk(-1); return .handled }; return .ignored }
        .onKeyPress(.rightArrow) { if model.workspaceMode == .glyphs, model.sourceURL != nil { model.stepInk(1); return .handled }; return .ignored }
        .onKeyPress(.escape) {
            if model.variantsOpen { model.variantsOpen = false; return .handled }
            if model.pickTargetOn || model.maskBrush != nil || model.focusBoxOn {
                model.pickTargetOn = false
                model.maskBrush = nil
                model.focusBoxOn = false
                return .handled
            }
            if model.spotlight != nil || model.bandSolo != nil || model.goldenDiff != nil {
                model.spotlight = nil
                model.bandSolo = nil
                model.goldenDiff = nil
                return .handled
            }
            return .ignored
        }
        .focusedSceneValue(\.model, model)
        .onAppear { model.sessionStart() }
    }

    private func route(_ url: URL) {
        if url.pathExtension.lowercased() == "json", Model.peekRecipe(url: url) != nil {
            model.loadRecipe(url: url)
        } else if url.pathExtension.lowercased() == "txt",let text=try? String(contentsOf:url,encoding:.utf8),text.hasPrefix("HIERO-CARRY/") {
            model.importCarry(text)
        } else {
            model.load(url: url)
        }
    }

    /// Shared by drag-and-drop and Cmd+V paste: recipe JSON first,
    /// then file URLs in every representation a source app may use,
    /// then image data with no file behind it. Failures say so.
    private func ingest(_ providers: [NSItemProvider]) -> Bool {
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.json.identifier) {
            p.loadDataRepresentation(forTypeIdentifier: UTType.json.identifier) { data, _ in
                guard let data else { return }
                DispatchQueue.main.async {
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("hierogram-recipe-\(UUID().uuidString).json")
                    do {
                        try data.write(to: tmp)
                        if Model.peekRecipe(url: tmp) != nil {
                            model.loadRecipe(url: tmp)
                        } else {
                            model.showToast("That JSON is not a Hierogram recipe")
                        }
                    } catch {
                        model.loadError = "That drop could not be read."
                    }
                }
            }
            return true
        }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let u = item as? URL {
                    url = u
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                    url = URL(string: str)
                } else if let str = item as? String {
                    url = URL(string: str)
                } else {
                    url = nil
                }
                if let url {
                    DispatchQueue.main.async { route(url) }
                } else {
                    DispatchQueue.main.async { model.loadError = "That drop did not carry a readable file." }
                }
            }
            return true
        }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let ext = p.registeredTypeIdentifiers.contains(UTType.gif.identifier) ? "gif"
                : p.registeredTypeIdentifiers.contains(UTType.jpeg.identifier) ? "jpg" : "png"
            p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                if let data {
                    DispatchQueue.main.async { model.load(imageData: data, ext: ext) }
                }
            }
            return true
        }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            p.loadItem(forTypeIdentifier:UTType.plainText.identifier,options:nil) { item,_ in
                let text = (item as? String) ?? (item as? Data).flatMap {String(data:$0,encoding:.utf8)}
                // A snapshot dragged from its menu carries its id; anything else is Carry text.
                if let text {DispatchQueue.main.async {
                    if let id = UUID(uuidString: text), model.snapshots.contains(where: { $0.id == id }) { model.pinCompareFromSnapshot(id) }
                    else { model.importCarry(text) }
                }}
            };return true
        }
        return false
    }
}

struct Onboarding: View {
    @ObservedObject var model: Model
    var body: some View {
        VStack(spacing: 20) {
            GlyphField(hover: model.dropHover)
                .accessibilityLabel("Drop a photo")
            HStack(spacing: 8) {
                Chip(label: "Open…  ⌘O", selected: true) { model.openImage() }
                Chip(label: "Sample", selected: false) { model.loadSample("sample-poster", job: .custom) }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// "drop a photo" set live in braille, real typed characters on the window
/// itself, with a faint field of specks that fades out at the edges. Edge
/// cells and specks re-pick slowly so it breathes; a hovering file lifts the
/// ink and thickens the specks. Reduce Motion holds it still.
struct GlyphField: View {
    var hover: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let cols = 120, rows = 26
    static let cell = CGSize(width: 6, height: 11)
    /// Letter coverage sampled at braille's 2x4 dots per cell.
    static let mask: [Float] = {
        let w = cols * 2, h = rows * 4, scale = 4
        let pw = w * scale, ph = h * scale
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
        let font = NSFont.systemFont(ofSize: CGFloat(ph) * 0.62, weight: .bold)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "drop a photo",
                    attributes: [.font: font, .foregroundColor: NSColor.white]))
        let lw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let sx = min(1, CGFloat(pw) * 0.86 / lw)
        ctx.scaleBy(x: sx, y: sx)
        ctx.textPosition = CGPoint(x: (CGFloat(pw) / sx - lw) / 2, y: CGFloat(ph) / sx * 0.30)
        CTLineDraw(line, ctx)
        guard let data = ctx.data else { return [] }
        let px = data.bindMemory(to: UInt8.self, capacity: pw * ph)
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            var sum = 0
            for dy in 0..<scale { for dx in 0..<scale { sum += Int(px[(y * scale + dy) * pw + x * scale + dx]) } }
            out[y * w + x] = Float(sum) / Float(255 * scale * scale)
        } }
        return out
    }()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 10, paused: reduceMotion)) { tl in
            let t = reduceMotion ? 0 : tl.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in draw(&ctx, t: t) }
        }
        .frame(width: CGFloat(Self.cols) * Self.cell.width, height: CGFloat(Self.rows) * Self.cell.height)
    }

    private static func hash(_ a: Int, _ b: Int) -> Double {
        var h = UInt64(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663)
        h = (h ^ (h >> 13)) &* 0x5bd1e995; h ^= h >> 15
        return Double(h & 0xffff) / 65535
    }

    private func draw(_ ctx: inout GraphicsContext, t: Double) {
        let mask = Self.mask, w = Self.cols * 2
        guard !mask.isEmpty else { return }
        let specks: [Character] = ["⠁", "⠂", "⠄", "⠈", "⠐", "⠠"]
        let letterAlpha = hover ? 20 : 18
        var cache: [String: GraphicsContext.ResolvedText] = [:]
        func glyph(_ c: Character, _ alpha: Int) -> GraphicsContext.ResolvedText {
            let key = "\(c)\(alpha)"
            if let r = cache[key] { return r }
            let r = ctx.resolve(Text(String(c)).font(.system(size: 10, design: .monospaced))
                .foregroundColor(Color.primary.opacity(Double(alpha) / 20)))
            cache[key] = r; return r
        }
        for row in 0..<Self.rows { for col in 0..<Self.cols {
            let h = Self.hash(col, row)
            let nx = (Double(col) + 0.5) / Double(Self.cols) * 2 - 1, ny = (Double(row) + 0.5) / Double(Self.rows) * 2 - 1
            let fade = max(0, 1 - pow(nx * nx + ny * ny, 1.6))
            // Each cell's threshold drifts slowly, so edge dots re-pick.
            let threshold = Float(0.5 + 0.16 * sin(t * 0.45 + h * 6.283))
            let bits = [(0,0,0),(0,1,1),(0,2,2),(1,0,3),(1,1,4),(1,2,5),(0,3,6),(1,3,7)]
                .reduce(0) { $0 | (mask[(row * 4 + $1.1) * w + col * 2 + $1.0] > threshold ? 1 << $1.2 : 0) }
            var c: Character, alpha: Int
            if bits != 0 {
                c = Character(UnicodeScalar(0x2800 + bits)!); alpha = letterAlpha
            } else {
                // Sparse specks, each re-picking on its own slow beat.
                guard h > (hover ? 0.35 : 0.55), fade > 0.02 else { continue }
                let beat = Int(t / (2.5 + h * 3) + h * 7)
                c = specks[Int(Self.hash(col &+ beat, row &- beat) * Double(specks.count)) % specks.count]
                alpha = Int(((hover ? 6 : 4) * fade).rounded())
                guard alpha > 0 else { continue }
            }
            ctx.draw(glyph(c, alpha), at: CGPoint(x: (Double(col) + 0.5) * Self.cell.width, y: (Double(row) + 0.5) * Self.cell.height))
        } }
    }
}
