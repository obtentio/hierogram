import AppKit
import SwiftUI
struct CanvasImageStage: View {
    @ObservedObject var model: Model
    let w, h: CGFloat
    let img: NSImage
    let checkerboard: Bool
    let reduceMotion: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 16, paused: paused)) { timeline in
            let animated = animationEnabled && !model.parallaxFrames.isEmpty
            let frame = frame(at: timeline.date, animated: animated)
            if !checkerboard, !animated, !model.showingA, frame === model.displayImage, let gpu = model.metalPreview
            {
                MetalStage(frame: gpu, interpolate: model.zoom < 1.0)
            } else {
                Image(nsImage: frame).resizable().interpolation(checkerboard || model.zoom < 1.0 ? .medium : .none)
            }
        }.frame(width: w, height: h).blur(radius: model.squint && checkerboard ? 6 : 0)
        .brightness(model.inkMatch && checkerboard ? (model.compareA?.meanInk ?? model.meanInk) - model.meanInk : 0)
        .accessibilityLabel(model.accessibilityLabel)
    }
    private var signatureInk: Bool { ["Breathe", "Thread"].contains(model.settings.art.ink) }
    private var animationEnabled: Bool { !checkerboard && (model.artDepth == .parallax || signatureInk) && !reduceMotion && !model.showingA }
    private var paused: Bool { !animationEnabled || model.parallaxFrames.isEmpty }
    private func frame(at date: Date, animated: Bool) -> NSImage {
        guard animated else { return img }
        let frames = model.parallaxFrames
        let elapsed = max(0, date.timeIntervalSince(model.signatureAnimationStart))
        let index =
            model.settings.art.ink == "Thread"
            ? min(frames.count - 1, Int(elapsed * 16)) : Int(elapsed * 11) % frames.count
        return frames[index]
    }
}
struct CheckerboardView: View {
    var tile: CGFloat = 8
    var body: some View {
        Canvas { ctx, size in
            let cols = Int(ceil(size.width / tile))
            let rows = Int(ceil(size.height / tile))
            let light = Color(white: 0.16)
            let dark = Color(white: 0.09)
            for r in 0..<rows {
                for c in 0..<cols {
                    let rect = CGRect(x: CGFloat(c) * tile, y: CGFloat(r) * tile, width: tile, height: tile)
                    ctx.fill(Path(rect), with: .color((r + c).isMultiple(of: 2) ? light : dark))
                }
            }
        }.allowsHitTesting(false)
    }
}
extension CanvasView {
    @ViewBuilder func backdrop(w: CGFloat, h: CGFloat, checkerboard: Bool) -> some View {
        if checkerboard {
            Group {
                switch model.cutoutBackdrop {
                case .checker: CheckerboardView()
                case .dark: Color(white: 0.06)
                case .light: Color.white
                case .alpha: Color.black
                case .blur, .glyphs, .fringe, .lens: Ink.window
                case .studio:
                    LinearGradient(colors: [Color(white: 0.18), Color(white: 0.08)], startPoint: .top, endPoint: .bottom)
                }
            }.frame(width: w, height: h)
        }
    }
    var variantGrid: some View {
        GeometryReader { geometry in
            VStack(spacing: 8) {
                HStack {
                    Text("4-Up").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Chip(label: "Cancel (Esc)", selected: false) { model.variantsOpen = false }
                }
                if model.loadingVariants {
                    VStack(spacing: 8) { GlyphSpinner(); Text("Rendering four looks…").font(.system(size: 12)).foregroundStyle(.secondary) }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    grid(height: max(60, (geometry.size.height - 180) / 2))
                }
            }.padding(12)
        }
    }
    private func grid(height: CGFloat) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            ForEach(model.variants) { variant in variantButton(variant, height: height) }
        }
    }
    private func variantButton(_ variant: Model.StyleVariant, height: CGFloat) -> some View {
        Button {
            if let cutout = variant.cutout {
                model.pushUndo()
                model.restoreCutout(cutout)
            } else { model.mutate { $0 = variant.settings } }
            model.variantsOpen = false
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Image(nsImage: variant.preview).resizable().scaledToFit().frame(maxWidth: .infinity).frame(height: height)
                Text(variant.title).font(.system(size: 12, weight: .semibold))
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    var emptyArtwork: some View {
        VStack(spacing: 10) {
            if model.busy {
                GlyphSpinner()
                Text("Measuring glyphs…").font(.system(size: 12)).foregroundStyle(.secondary)
            } else if let error = model.loadError {
                Text(error).font(.system(size: 13))
                    .foregroundStyle(Color(red: 0.85, green: 0.3, blue: 0.2)).multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Chip(label: "Open another image", selected: false) { model.openImage() }
                    Chip(label: "Reset to job defaults", selected: false) { model.applyJob(model.settings.job) }
                }
            } else {
                Text("Nothing converted yet").font(.system(size: 13)).foregroundStyle(.secondary)
                Chip(label: "Convert again", selected: false) { model.scheduleConvert() }
            }
        }
    }
}
