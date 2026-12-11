import AppKit
import AsciiCore
import CoreImage

extension Model {
    struct CutoutState: Codable {
        var finish: CutoutFinish.Options
        var mode: MaskMode
        var engine: MaskEngine
        var boost: Bool
        var decontaminate: Bool
        var cutoff: Double
        var sharp: Double
        var edge: Double
        var feather: Double
        var trim: Bool
        var strokes: [SubjectIsolate.MaskStroke]
        var focus: CGRect?
        var selected: Set<Int>
        var backdrop: CutoutBackdrop
        var brushSize: Double
        var snap: Bool
        var slice: Double? = nil
        var artDepthMode: ArtDepth? = nil
        var transparentPaper: Bool? = nil
        var automaticCut: Bool? = nil
    }
    var cutoutState: CutoutState {
        CutoutState(finish: cutoutFinish, mode: maskMode, engine: maskEngine, boost: maskBoost,
                    decontaminate: maskDecontaminate, cutoff: maskCutoff, sharp: maskSharpness,
                    edge: maskEdge, feather: maskFeather, trim: autoTrim, strokes: maskStrokes,
                    focus: maskFocusRect, selected: selectedInstances, backdrop: cutoutBackdrop,
                    brushSize: maskBrushSize, snap: smartBrushSnap, slice:depthSlice, artDepthMode:artDepth, transparentPaper:transparentDualPaper, automaticCut:progressiveCut && workspaceMode == .cutout)
    }
    // MARK: Non-destructive MaskNode (soft alpha cutout, clickable Vision instances, auto-trim)
    func prepareArtMixMask() {
        guard sourceCGImage != nil, !analyzingSubject else {return}
        Task {
            let mask = await ensureMask()
            if mask != nil {scheduleConvert()}
        }
    }

    private func ensureVisionMask() async -> CGImage? {
        if let a = subjectAnalysis { return a.softMask(for:selectedInstances) }
        if let mask = visionMaskCG { return mask }
        guard let cg = sourceCGImage, let url = sourceURL else { return nil }
        let generation = photoGeneration, request = inferenceGeneration, boost = maskBoost
        analyzingSubject = true
        let result = await Task.detached(priority:.userInitiated) { () -> Result<CGImage,Error> in
            Result { try PhotoInference.shared.mask(image:cg,photo:ModelHash.data(try Data(contentsOf:url)),engine:"Vision",boost:boost).0 }
        }.value
        guard generation == photoGeneration, request == inferenceGeneration else { return nil }
        analyzingSubject = false
        switch result {
        case .success(let mask): visionMaskCG = mask; return mask
        case .failure(let error): showToast(error.localizedDescription); return nil
        }
    }

    func ensureSubjectAnalysis() async -> SubjectIsolate.Analysis? {
        if let existing = subjectAnalysis { return existing }
        guard let cg = sourceCGImage ?? sourceURL.flatMap({ Converter.loadOrientedImage(url: $0) }) else { return nil }
        sourceCGImage = cg
        analyzingSubject = true
        let boost = maskBoost
        let generation = photoGeneration, request = inferenceGeneration
        let analysis = await Task.detached(priority: .userInitiated) {
            SubjectIsolate.analyze(image: cg, boost: boost)
        }.value
        guard generation == photoGeneration, request == inferenceGeneration else { return nil }
        analyzingSubject = false
        guard let analysis else {
            showToast("No foreground objects detected in this image")
            return nil
        }
        subjectAnalysis = analysis
        selectedInstances = Set(analysis.instanceIDs)
        maskCompositeCache = nil
        return analysis
    }

    func setWorkspaceMode(_ mode: WorkspaceMode) {
        guard mode != workspaceMode else { return }
        // Cutout remembers the cut the user asked for, even if its model is still preparing.
        if workspaceMode == .cutout { if cutOn { cutMaskSaved = (maskMode == .off ? .cutout : maskMode, autoTrim) } } else { artMaskSaved = (maskMode, autoTrim) }
        refinementTask?.cancel()
        workspaceMode = mode
        maskCompositeCache = nil
        let (saved, trim) = mode == .cutout ? (cutOn ? cutMaskSaved : (.off, false)) : artMaskSaved
        autoTrim = trim
        setMaskMode(saved)
    }

    /// The Cut button: the only thing that starts a cut on a photo.
    func toggleCut() {
        pushUndo()
        maskCompositeCache = nil
        let on = !cutOn
        // Explicit instance selection keeps its Vision objects when Cut is toggled again.
        if let analysis = subjectAnalysis {
            progressiveCut = on && selectedInstances == Set(analysis.instanceIDs)
        } else { progressiveCut = on }
        autoTrim = on && cutMaskSaved.1
        setMaskMode(on ? (cutMaskSaved.0 == .off ? .cutout : cutMaskSaved.0) : .off)
    }

    func setMaskMode(_ mode: MaskMode) {
        if workspaceMode == .cutout { cutOn = mode != .off }
        if mode == .off {
            refinementTask?.cancel()
            if workspaceMode == .cutout { progressiveCut = false; progressiveMask = nil; progressiveBounds = nil }
            maskMode = .off
            pickTargetOn = false
            maskBrush = nil
            maskCompositeCache = nil
            scheduleConvert()
            return
        }
        if workspaceMode == .cutout && progressiveCut {
            beginProgressiveCut(mode)
            return
        }
        let workspace = workspaceMode
        Task {
            guard await ensureMask() != nil else { return }
            // A slow model can finish after the user left this workspace or turned Cut off.
            guard workspaceMode == workspace, workspace != .cutout || cutOn else { return }
            maskMode = mode
            maskCompositeCache = nil
            Telemetry.log("mask_mode", ["mode": mode.rawValue, "engine": maskEngine.rawValue])
            scheduleConvert()
        }
    }

    func setMaskEngine(_ engine: MaskEngine) {
        guard availableEngines.contains(engine) else { return }
        stopProgressiveCut()
        inferenceGeneration = UUID()
        maskEngine = engine
        coreMLMaskCG = nil; voteDoubt = nil; maskCompositeCache = nil
        guard maskMode != .off || autoTrim else { return } // picking an engine never starts a cut
        if engine == .vision {
            Task { _ = await ensureVisionMask(); refreshPickerOverlay(); scheduleConvert() }
        } else {
            pickTargetOn = false
            Task {
                guard await ensureCoreMLMask() != nil else { return }
                if maskMode == .off { maskMode = .cutout }
                refreshPickerOverlay(); scheduleConvert()
            }
        }
    }

    func installCoreMLModel() { installModel(slot:.subject) }

    func ensureCoreMLMask() async -> CGImage? {
        if let existing = coreMLMaskCG { return existing }
        guard let cg = sourceCGImage, let url = sourceURL else { return nil }
        let generation = photoGeneration, request = inferenceGeneration
        let engine = maskEngine, boost = maskBoost, focus = maskFocusRect
        analyzingSubject = true
        let preparation = beginModelPreparation()
        defer { endModelPreparation(preparation) }
        let result = await Task.detached(priority:.userInitiated) { () -> Result<(CGImage,CGImage?),Error> in
            Result {
                let hash = ModelHash.data(try Data(contentsOf:url))
                return try PhotoInference.shared.mask(image:cg,photo:hash,engine:engine.rawValue,boost:boost,focus:focus)
            }
        }.value
        guard generation == photoGeneration, request == inferenceGeneration, engine == maskEngine else { return nil }
        analyzingSubject = false
        switch result {
        case .success(let value): coreMLMaskCG = value.0; voteDoubt = value.1; maskCompositeCache = nil; return value.0
        case .failure(let error): showToast(error.localizedDescription); return nil
        }
    }

    func setFocusRect(_ rect: CGRect?) {
        stopProgressiveCut()
        inferenceGeneration = UUID()
        // Map from trimmed viewport back to full-image coordinates if Auto-trim is active.
        if let r = rect, let bounds = interactionBounds {
            maskFocusRect = CGRect(x: bounds.minX + r.minX * bounds.width,
                                   y: bounds.minY + r.minY * bounds.height,
                                   width: r.width * bounds.width,
                                   height: r.height * bounds.height)
        } else {
            maskFocusRect = rect
        }
        focusBoxOn = false
        coreMLMaskCG = nil
        maskCompositeCache = nil
        if maskEngine == .vision && maskFocusRect != nil && CoreMLMatting.discoverModelURL() != nil {
            maskEngine = .birefnet
        }
        Task {
            if maskEngine != .vision {
                guard await ensureCoreMLMask() != nil else { return }
            }
            if maskMode == .off { maskMode = .cutout }
            refreshPickerOverlay()
            scheduleConvert()
            showToast(maskFocusRect == nil ? "Focus box cleared" : "BiRefNet HD zoomed into focus box")
        }
    }

    func openVariants() {
        if workspaceMode == .cutout { openCutoutVariants(); return }
        guard let url = sourceURL, let cg = sourceCGImage ?? Converter.loadOrientedImage(url: url) else { return }
        variantsOpen = true
        loadingVariants = true
        variants = []
        let base = settings
        Task {
            let built = await Task.detached(priority: .userInitiated) { () -> [(String, String, Settings, Data)] in
                let specs: [(String, String, (inout Settings) -> Void)] = [
                    ("Unified blocks", "Clean tone + blocks", { s in
                        s.dialect = .glyphs; s.dictKind = .unified; s.mode = .tone; s.colour = .off; s.cols = min(s.cols, 120)
                    }),
                    ("Full structure", "Edges + shape match", { s in
                        s.dialect = .glyphs; s.dictKind = .unified; s.mode = .full; s.colour = .off; s.cols = min(s.cols, 120)
                    }),
                    ("Braille high resolution", "2×4 Floyd–Steinberg dots", { s in
                        s.dialect = .braille; s.binChoice = .fs; s.colour = .off; s.cols = min(s.cols, 100)
                    }),
                    ("Colour poster", "Unified + source colour", { s in
                        s.dialect = .glyphs; s.dictKind = .unified; s.mode = .tone; s.colour = .source; s.cols = min(s.cols, 120)
                    }),
                ]
                var out: [(String, String, Settings, Data)] = []
                for (title, sub, mutate) in specs {
                    var s = base
                    mutate(&s)
                    let dic = s.dictKind == .braille ? GlyphDictionary.brailleFallback() : GlyphDictionary.sfMono(kind: s.dictKind)
                    let res = Self.runPipeline(url: url, image: cg, s: s, dic: dic, aspect: nil)
                    guard res.ok else { continue }
                    let png: Data?
                    if let kind = s.dialect.kind, s.art.second == nil {
                        png = Render.subcellPNG(lines: res.lines, kind: kind, dot: 4, dark: s.dark)
                    } else if !res.colourCells.isEmpty {
                        png = Render.pngColour(cells: res.colourCells, font: dic.font, pointSize: 8)
                    } else {
                        png = Render.png(lines: res.lines, font: dic.font, pointSize: 8, dark: s.dark)
                    }
                    if let png { out.append((title, sub, s, png)) }
                }
                return out
            }.value
            variants = built.compactMap { (t, sub, s, data) in
                NSImage(data: data).map { StyleVariant(title: t, subtitle: sub, settings: s, preview: $0) }
            }
            loadingVariants = false
        }
    }

    private func openCutoutVariants() {
        guard let cg = sourceCGImage,
              let base = maskEngine != .vision ? coreMLMaskCG : (subjectAnalysis?.softMask(for:selectedInstances) ?? visionMaskCG),
              let mask = SubjectIsolate.applyStrokes(maskStrokes,to:base,width:cg.width,height:cg.height,smartSnapGuide:smartBrushSnap ? cg : nil,detailSource:cg) else { return }
        let state = cutoutState, settings = settings
        variantsOpen = true; loadingVariants = true; variants = []
        Task {
            let built = await Task.detached(priority:.userInitiated) { () -> [(String,CutoutState,Data)] in
                let specs = [("Current",state.sharp,state.feather),("Soft",0.2,0.0),("Sharp",1.0,0.0),("Feather",state.sharp,2.0)]
                return specs.compactMap { name,sharp,feather in
                    var variant = state; variant.sharp = sharp; variant.feather = feather
                    let crop = variant.trim ? SubjectIsolate.maskBounds(mask) : nil
                    guard let result = CutoutFinish.render(image:cg,mask:mask,crop:crop,options:variant.finish,edge:variant.edge,feather:feather,cutoff:variant.cutoff,sharp:sharp),let data = CutoutFinish.png(result.image) else { return nil }
                    return (name,variant,data)
                }
            }.value
            variants = built.compactMap { name,state,data in
                NSImage(data:data).map { StyleVariant(title:name,subtitle:"",settings:settings,preview:$0,cutout:state) }
            }
            loadingVariants = false
        }
    }

    func toggleMaskBoost() {
        rmbgCutMaskCG = nil
        inferenceGeneration = UUID()
        maskBoost.toggle()
        subjectAnalysis = nil
        visionMaskCG = nil
        coreMLMaskCG = nil
        maskCompositeCache = nil
        if maskMode != .off || autoTrim || workspaceMode == .cutout {
            setMaskMode(maskMode == .off ? .cutout : maskMode)
        }
    }

    var subjectChangedCount: Int {
        [maskMode != (workspaceMode == .cutout ? .cutout : .off), dualLayer != .off,
         !transparentDualPaper, maskEngine != .vision, autoTrim, maskBoost, !maskDecontaminate,
         maskFocusRect != nil, !maskStrokes.isEmpty, maskSharpness != 0.72,
         maskCutoff != 0.5, maskEdge != 0, maskFeather != 0, cutoutShadow != 0]
            .filter { $0 }.count
    }

    func resetSubjectControls() {
        dualLayer = .off
        transparentDualPaper = true
        autoTrim = false
        maskBoost = false
        maskDecontaminate = true
        maskSharpness = 0.72
        maskCutoff = 0.5
        maskEdge = 0
        maskFeather = 0
        cutoutShadow = 0
        maskBrush = nil
        focusBoxOn = false
        maskFocusRect = nil
        coreMLMaskCG = nil
        maskStrokes = []
        setMaskEngine(.vision)
        setMaskMode(workspaceMode == .cutout ? .cutout : .off)
    }

    func toggleMaskDecontaminate() {
        maskDecontaminate.toggle()
        invalidateMask()
    }

    func toggleMaskBrush(_ tool: MaskBrushTool) {
        if maskBrush == tool {
            maskBrush = nil
            return
        }
        pickTargetOn = false
        maskBrush = tool
        if maskMode == .off {
            setMaskMode(.cutout)
        } else {
            refreshPickerOverlay()
        }
    }

    func appendMaskStroke(points: [CGPoint]) {
        guard let tool = maskBrush, !points.isEmpty else { return }
        // Map strokes back into full-image coordinates when Auto-trim is active.
        var mapped = points
        if let rect = interactionBounds {
            mapped = points.map { CGPoint(x: rect.minX + $0.x * rect.width,
                                          y: rect.minY + $0.y * rect.height) }
        }
        let kind: SubjectIsolate.MaskStroke.Kind = tool == .erase ? .erase : (tool == .detail ? .detailDark : .keep)
        let stroke = SubjectIsolate.MaskStroke(points: mapped, radius: maskBrushSize, kind: kind)
        pushUndo()
        maskStrokes.append(stroke)
        maskStrokeChanged()
    }

    func undoMaskStroke() {
        guard !maskStrokes.isEmpty else { return }
        maskStrokes.removeLast()
        maskStrokeChanged()
    }

    func clearMaskStrokes() {
        guard !maskStrokes.isEmpty else { return }
        pushUndo()
        maskStrokes.removeAll()
        maskStrokeChanged()
    }

    private func maskStrokeChanged() {
        maskCompositeCache = nil
        refreshPickerOverlay()
        refreshProgressiveBounds()
        scheduleConvert()
    }

    func invalidateMask(debounce: Bool = false) {
        maskCompositeCache = nil
        scheduleConvert(debounce: debounce)
    }

    private func ensureMask() async -> CGImage? {
        maskEngine == .vision ? await ensureVisionMask() : await ensureCoreMLMask()
    }

    var interactionBounds: CGRect? {
        if workspaceMode == .cutout, cutoutFrame.width > 0 {
            return CGRect(x: cutoutFrame.minX / CGFloat(max(1,sourcePixels.w)), y: cutoutFrame.minY / CGFloat(max(1,sourcePixels.h)), width: cutoutFrame.width / CGFloat(max(1,sourcePixels.w)), height: cutoutFrame.height / CGFloat(max(1,sourcePixels.h)))
        }
        return autoTrim ? currentMaskBounds() : nil
    }

    func matchCutoutLight() {
        guard let photo = sourceCGImage,
              let mask = bestAvailableCutMask else { return }
        pushUndo()
        cutoutFinish.light = CutoutFinish.matchLight(image: photo, mask: mask)
        cutoutFinish.shadow = .cast
        if cutoutFinish.strength == 0 { cutoutFinish.strength = 0.5 }
    }

    func nextDoubt() {
        guard let cg = cutoutDoubtImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let candidates = MaskVote.regions(cg)
        guard !candidates.isEmpty else { showToast("No Doubt"); return }
        let point = candidates[doubtIndex % candidates.count]; doubtIndex += 1
        doubtPoint = point
        loupeRects = [CGRect(x: max(0,point.x-0.06), y: max(0,point.y-0.06), width: 0.12, height: 0.12)]
    }

    func currentMaskBounds() -> CGRect? {
        if progressiveCut && workspaceMode == .cutout { return progressiveBounds }
        let base = maskEngine != .vision && coreMLMaskCG != nil
            ? coreMLMaskCG : (subjectAnalysis?.softMask(for: selectedInstances) ?? visionMaskCG)
        guard let base else { return nil }
        let final = SubjectIsolate.applyStrokes(maskStrokes, to: base, width: base.width, height: base.height) ?? base
        return SubjectIsolate.maskBounds(final)
    }

    func toggleAutoTrim() {
        if autoTrim {
            autoTrim = false
            maskCompositeCache = nil
            refreshPickerOverlay()
            scheduleConvert()
            return
        }
        Task {
            guard await ensureMask() != nil else { return }
            autoTrim = true
            maskCompositeCache = nil
            refreshPickerOverlay()
            scheduleConvert()
        }
    }

    func togglePickTarget() {
        stopProgressiveCut()
        if pickTargetOn {
            pickTargetOn = false
            return
        }
        maskBrush = nil
        Task {
            guard let a = await ensureSubjectAnalysis() else { return }
            maskEngine = .vision
            if maskMode == .off { maskMode = .cutout; if workspaceMode == .cutout { cutOn = true } }
            pickTargetOn = true
            showToast("Click objects on the canvas to keep or drop (\(a.instanceIDs.count) found)")
            scheduleConvert()
        }
    }

    func toggleInstance(at normalizedPoint: CGPoint) {
        guard let analysis = subjectAnalysis else { return }
        // If Auto-trim is active, map the click from the trimmed viewport back
        // into full-image normalized coordinates so object picking stays exact.
        var pt = normalizedPoint
        if let rect = interactionBounds {
            pt = CGPoint(x: rect.minX + pt.x * rect.width,
                         y: rect.minY + pt.y * rect.height)
        }
        guard let id = analysis.instanceAt(normalizedPoint: pt) else {
            showToast("Clicked background — click a foreground object")
            return
        }
        pushUndo()
        if selectedInstances.contains(id) {
            if selectedInstances.count == 1 {
                showToast("At least one object must stay selected — switch Cutout to Off instead")
                return
            }
            selectedInstances.remove(id)
            showToast("Removed object \(id)")
        } else {
            selectedInstances.insert(id)
            showToast("Kept object \(id)")
        }
        maskCompositeCache = nil
        refreshPickerOverlay()
        scheduleConvert()
    }

    func keepAllInstances() {
        guard let analysis = subjectAnalysis else { return }
        selectedInstances = Set(analysis.instanceIDs)
        maskCompositeCache = nil
        refreshPickerOverlay()
        showToast("All \(analysis.instanceIDs.count) objects kept")
        scheduleConvert()
    }

    func refreshPickerOverlay() {
        guard (pickTargetOn || maskBrush != nil || maskPeekHeld), let cg = sourceCGImage else {
            pickerOverlayImage = nil
            return
        }
        let analysis = subjectAnalysis
        let visionMask = visionMaskCG
        let selected = selectedInstances
        let engine = maskEngine
        let coreMask = coreMLMaskCG
        let strokes = maskStrokes
        let smartSnap = self.smartBrushSnap
        let viewport = interactionBounds
        let cutMask = progressiveCut && workspaceMode == .cutout ? (progressiveMask ?? bestAvailableCutMask) : nil
        Task {
            let img = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                let baseMask: CGImage? = cutMask ?? (engine != .vision ? coreMask : (analysis?.softMask(for: selected) ?? visionMask))
                let finalMask = SubjectIsolate.applyStrokes(strokes, to: baseMask, width: cg.width, height: cg.height,
                                                            smartSnapGuide: smartSnap ? cg : nil, detailSource: cg)
                guard var ov = SubjectIsolate.pickerOverlay(image: cg, mask: finalMask) else { return nil }
                if let rect = viewport {
                    let frame = CGRect(x:rect.minX*CGFloat(ov.width),y:rect.minY*CGFloat(ov.height),width:rect.width*CGFloat(ov.width),height:rect.height*CGFloat(ov.height))
                    let ci = CIImage(cgImage:ov)
                    let out = CGRect(x:frame.minX,y:CGFloat(ov.height)-frame.maxY,width:frame.width,height:frame.height)
                    if let aligned = MatteEnhance.sharedCIContext.createCGImage(ci,from:out) { ov = aligned }
                    else if let c = CGContext(data:nil,width:Int(frame.width),height:Int(frame.height),bitsPerComponent:8,bytesPerRow:Int(frame.width)*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) {
                        c.draw(ov,in:CGRect(x:-frame.minX,y:frame.maxY-CGFloat(ov.height),width:CGFloat(ov.width),height:CGFloat(ov.height)))
                        if let aligned = c.makeImage() { ov = aligned }
                    }
                }
                return ov
            }.value
            if (pickTargetOn || maskBrush != nil || maskPeekHeld), let img {
                pickerOverlayImage = NSImage(cgImage: img, size: CGSize(width: img.width, height: img.height))
            }
        }
    }

    /// Legacy command-palette hooks route to the non-destructive MaskNode.
    func trimToSubject() { toggleAutoTrim() }
    func isolateSubject() { setMaskMode(maskMode == .cutout ? .off : .cutout) }
}
