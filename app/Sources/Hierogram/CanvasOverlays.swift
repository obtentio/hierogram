import SwiftUI
extension CanvasView {
    @ViewBuilder func split(w: CGFloat, h: CGFloat, checkerboard: Bool) -> some View {
        if model.splitWipeOn || model.maskPeekHeld, let src = checkerboard ? model.cutoutPhotoImage : model.sourceImage {
            let splitW = max(0, min(w, w * CGFloat(model.maskPeekHeld ? 1 : model.splitWipeX)))
            Image(nsImage: src).resizable().frame(width: w, height: h)
                .mask(HStack(spacing: 0) {
                    Rectangle().frame(width: splitW)
                    Spacer(minLength: 0)
                }).allowsHitTesting(false)
            Rectangle().fill(Color.white.opacity(0.9))
                .frame(width: 2, height: h).shadow(radius: 3).offset(x: splitW - 1)
                .allowsHitTesting(false)
            Circle().fill(Color.white)
                .frame(width: 24, height: 24)
                .overlay(Text("↔").font(.system(size: 11, weight: .semibold)).foregroundStyle(.black))
                .shadow(radius: 4).position(x: splitW, y: h / 2).gesture(DragGesture(minimumDistance: 0)
                    .onChanged { val in model.splitWipeX = Double(min(max(val.location.x / max(w, 1), 0.02), 0.98)) })
        }
    }
    @ViewBuilder func stroke(w: CGFloat, h: CGFloat) -> some View {
        if !liveStrokePoints.isEmpty, let tool = model.maskBrush {
            Path { path in
                let pts = liveStrokePoints.map { CGPoint(x: $0.x * w, y: $0.y * h) }
                guard let first = pts.first else { return }
                path.move(to: first)
                for p in pts.dropFirst() { path.addLine(to: p) }
            }.stroke(Color.primary.opacity(tool == .erase ? 0.4 : 0.65),
                style: StrokeStyle(lineWidth: max(4, CGFloat(model.maskBrushSize) * w * 2), lineCap: .round, lineJoin: .round))
            .allowsHitTesting(false)
        }
    }
    @ViewBuilder func selection(w: CGFloat, h: CGFloat) -> some View {
        if let start = focusDragStart, let cur = focusDragCurrent {
            let rx = min(start.x, cur.x) * w
            let ry = min(start.y, cur.y) * h
            let rw = abs(cur.x - start.x) * w
            let rh = abs(cur.y - start.y) * h
            Rectangle().fill(Color.primary.opacity(0.14))
                .overlay(Rectangle().stroke(Color.primary, style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
                .frame(width: max(2, rw), height: max(2, rh)).offset(x: rx, y: ry).allowsHitTesting(false)
        }
    }
    @ViewBuilder func loupeGuides(size: CGSize) -> some View {
        let xScale = size.width / max(model.displayImage?.size.width ?? 1, 1)
        let yScale = size.height / max(model.displayImage?.size.height ?? 1, 1)
        ForEach(Array(model.loupeRects.enumerated()), id: \.offset) { _, rect in
            Rectangle().stroke(Color.primary.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                .frame(width: rect.width * model.cellAdvance * xScale, height: rect.height * model.cellLineH * yScale)
                .offset(x: rect.minX * model.cellAdvance * xScale, y: rect.minY * model.cellLineH * yScale)
                .allowsHitTesting(false)
        }
    }
    func zoomedImage(_ img: NSImage, in pane: CGSize, interactive: Bool, checkerboard: Bool = false) -> some View {
        let fit = min((pane.width - 24) / max(img.size.width, 1), (pane.height - 24) / max(img.size.height, 1))
        let w = img.size.width * fit * CGFloat(model.zoom)
        let h = img.size.height * fit * CGFloat(model.zoom)
        return ScrollView([.vertical, .horizontal]) {
            ZStack(alignment: .topLeading) {
                backdrop(w: w, h: h, checkerboard: checkerboard)
                trace(w: w, h: h, checkerboard: checkerboard)
                CanvasImageStage(model: model, w: w, h: h, img: img, checkerboard: checkerboard, reduceMotion: reduceMotion)
                split(w: w, h: h, checkerboard: checkerboard)
                mask(w: w, h: h)
                stroke(w: w, h: h)
                cursor(w: w)
                selection(w: w, h: h)
                doubt(w: w, h: h, checkerboard: checkerboard)
                if interactive { interaction(size: CGSize(width: w, height: h)) }
            }.padding(12).frame(minWidth: pane.width, minHeight: pane.height)
        }
    }
    @ViewBuilder func trace(w: CGFloat, h: CGFloat, checkerboard: Bool) -> some View {
        if model.trace, let src = checkerboard ? model.cutoutPhotoImage : model.sourceImage {
            Image(nsImage: src).resizable().frame(width: w, height: h)
                .opacity(0.28)
        }
    }
    @ViewBuilder func mask(w: CGFloat, h: CGFloat) -> some View {
        if model.pickTargetOn || (model.maskBrush != nil && showMaskOverlay), let ov = model.pickerOverlayImage {
            Image(nsImage: ov).resizable().frame(width: w, height: h)
                .opacity(0.82).allowsHitTesting(false)
        }
    }
    @ViewBuilder func cursor(w: CGFloat) -> some View {
        if let tool = model.maskBrush, let pt = brushHoverPoint {
            let d = max(8, CGFloat(model.maskBrushSize) * w * 2)
            Circle().stroke(Color.primary.opacity(tool == .erase ? 0.5 : 0.9), lineWidth: 1.5)
                .frame(width: d, height: d).position(x: pt.x, y: pt.y).allowsHitTesting(false)
        }
    }
    @ViewBuilder func doubt(w: CGFloat, h: CGFloat, checkerboard: Bool) -> some View {
        if let point = model.doubtPoint, checkerboard {
            Circle().stroke(Ink.foreground, lineWidth: 1)
                .frame(width: 36, height: 36).position(x: point.x * w, y: point.y * h).allowsHitTesting(false)
        }
    }
}
