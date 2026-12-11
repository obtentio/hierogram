import AppKit
import AsciiCore

struct CutMaskResult {
    let mask: CGImage
    var analysis: SubjectIsolate.Analysis? = nil
}
protocol CutMaskSource: Sendable {
    func vision(_ image: CGImage, boost: Bool) -> CutMaskResult?
    func refine(_ image: CGImage, boost: Bool, focus: CGRect?) -> CGImage?
}
struct SystemCutMaskSource: CutMaskSource {
    func vision(_ image: CGImage, boost: Bool) -> CutMaskResult? {
        guard let analysis = SubjectIsolate.analyze(image: image, boost: boost),
              let mask = analysis.softMask(for: Set(analysis.instanceIDs)) else { return nil }
        return CutMaskResult(mask: mask, analysis: analysis)
    }
    func refine(_ image: CGImage, boost: Bool, focus: CGRect?) -> CGImage? {
        let service = PhotoInference.shared
        let engine = service.slots.record(.subject) == nil ? "BiRefNet" : "RMBG"
        return try? service.mask(image: image, photo: Model.imageHash(image), engine: engine, boost: boost, focus: focus).0
    }
}

extension Model {
    func refreshProgressiveBounds() {
        guard progressiveCut, let image = sourceCGImage,
              let mask = SubjectIsolate.applyStrokes(maskStrokes, to: bestAvailableCutMask, width: image.width, height: image.height) else { return }
        progressiveBounds = SubjectIsolate.maskBounds(mask)
    }

    func stopProgressiveCut() {
        refinementTask?.cancel(); rmbgCutMaskCG = nil; progressiveCut = false; progressiveMask = nil; progressiveBounds = nil
    }

    /// Export truth: a completed RMBG matte wins; until then Vision is final.
    /// Never export an interpolated transition mask or wait for a model.
    var bestAvailableCutMask: CGImage? {
        if progressiveCut { return rmbgCutMaskCG ?? visionMaskCG }
        return maskEngine == .vision ? (subjectAnalysis?.softMask(for: selectedInstances) ?? visionMaskCG) : coreMLMaskCG
    }

    /// A running cut is stale once the photo, the request, the workspace or the cut toggle changes.
    private func cutStillWanted(_ generation: UUID, _ request: UUID) -> Bool {
        !Task.isCancelled && photoGeneration == generation && inferenceGeneration == request && workspaceMode == .cutout && cutOn
    }

    func beginProgressiveCut(_ mode: MaskMode) {
        refinementTask?.cancel()
        progressiveCut = true
        let generation = photoGeneration, request = inferenceGeneration
        guard let image = sourceCGImage else { return }
        let boost = maskBoost, focus = maskFocusRect, provider = cutMaskSource
        let cachedVision = visionMaskCG.map { CutMaskResult(mask: $0, analysis: subjectAnalysis) }
        let cachedRefined = rmbgCutMaskCG
        refinementTask = Task {
            let vision = await Task.detached(priority: .userInitiated) {
                cachedVision ?? provider.vision(image, boost: boost)
            }.value
            guard cutStillWanted(generation, request) else { return }
            guard let vision else {
                // Preserve the existing model cut on images where Vision finds no instances.
                let fallback = await Task.detached(priority: .utility) { provider.refine(image, boost: boost, focus: focus) }.value
                guard cutStillWanted(generation, request) else { return }
                guard let fallback else { showToast("No foreground found"); return }
                rmbgCutMaskCG = fallback; progressiveMask = fallback
                progressiveBounds = SubjectIsolate.maskBounds(fallback); maskMode = mode
                scheduleConvert()
                return
            }
            let mask = vision.mask
            if let analysis = vision.analysis {
                subjectAnalysis = analysis
                if selectedInstances.isEmpty { selectedInstances = Set(analysis.instanceIDs) }
            }
            visionMaskCG = mask; progressiveMask = cachedRefined ?? mask
            progressiveBounds = SubjectIsolate.applyStrokes(maskStrokes, to: mask, width: image.width, height: image.height).flatMap { SubjectIsolate.maskBounds($0) }
            maskMode = mode
            scheduleConvert()
            // Publish the first completed Vision render before asking Core ML for its edge.
            let revision = cutRenderRevision
            while cutRenderRevision == revision {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            if cachedRefined != nil { return }
            let refined = await Task.detached(priority: .utility) { () -> CGImage? in
                cachedRefined ?? provider.refine(image, boost: boost, focus: focus)
            }.value
            guard cutStillWanted(generation, request), let refined else { return }
            rmbgCutMaskCG = refined
            // Blend alpha only. The photo, finish and Vision crop stay fixed throughout.
            let start = ProcessInfo.processInfo.systemUptime
            while true {
                guard cutStillWanted(generation, request) else { return }
                let t = min(1, (ProcessInfo.processInfo.systemUptime-start)/0.16)
                progressiveMask = Self.blendMasks(mask, refined, fraction: t)
                let revision = cutRenderRevision
                scheduleConvert()
                while cutRenderRevision == revision {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                if t >= 1 { break }
            }
        }
    }

    nonisolated static func imageHash(_ image: CGImage) -> String {
        ModelHash.data(CutoutFinish.png(image) ?? Data())
    }

    nonisolated static func blendMasks(_ a: CGImage, _ b: CGImage, fraction: Double) -> CGImage? {
        guard let g = CGContext(data: nil, width: a.width, height: a.height, bitsPerComponent: 8, bytesPerRow: a.width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: a.width, height: a.height)
        g.draw(a, in: rect); g.setAlpha(fraction); g.draw(b, in: rect)
        return g.makeImage()
    }

    /// All cutout export formats take one consistent snapshot of the best completed matte.
    func cutoutForExport() -> CutoutFinish.Result? {
        guard let image = sourceCGImage, maskMode != .off || (depthMap != nil && depthSlice < 1) else { return nil }
        let base = depthMap.flatMap { depthSlice < 1 ? DepthEffects.slice($0, fraction: depthSlice, width: image.width, height: image.height) : nil } ?? bestAvailableCutMask
        guard let mask = SubjectIsolate.applyStrokes(maskStrokes, to: base, width: image.width, height: image.height,
                            smartSnapGuide: smartBrushSnap ? image : nil, detailSource: image) else { return nil }
        let glyphs = cutoutBackdrop == .glyphs ? Converter.convert(image: image, cols: min(110, settings.cols), mode: .tone, dic: dic).flatMap {
            Render.png(lines: $0.lines, font: dic.font, pointSize: 12, dark: true)
        }.flatMap { NSImage(data: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil) } : nil
        return CutoutFinish.render(image: image, mask: mask, crop: autoTrim ? (progressiveBounds ?? SubjectIsolate.maskBounds(mask)) : nil,
                 options: cutoutFinish, edge: maskEdge, feather: maskFeather, cutoff: maskCutoff, sharp: maskSharpness,
                 invert: maskMode == .invert, backdrop: cutoutBackdrop.rawValue, glyphs: glyphs, depth: depthMap, disagreement: voteDoubt)
    }
}
