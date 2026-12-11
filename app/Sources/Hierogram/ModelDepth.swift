import AppKit
import AsciiCore
import SwiftUI
import UniformTypeIdentifiers

extension Model {
    func beginModelPreparation() -> UUID {
        let id=UUID(); modelPreparations.insert(id); preparingModel="Preparing model…"; return id
    }
    func endModelPreparation(_ id:UUID) {
        modelPreparations.remove(id); preparingModel=modelPreparations.isEmpty ? nil : "Preparing model…"
    }

    func cancelPhotoWork() {
        refinementTask?.cancel(); rmbgCutMaskCG = nil; progressiveCut = false; progressiveMask = nil; progressiveBounds = nil
        captionTask?.cancel(); inkThumbnails = [:]
        photoGeneration = UUID(); inferenceGeneration = UUID()
        preparationTask?.cancel(); depthTask?.cancel()
        preparationTask = nil; depthTask = nil
        modelPreparations.removeAll(); preparingModel = nil; analyzingSubject = false
        depthMap = nil; voteDoubt = nil; visionMaskCG = nil
        parallaxTask?.cancel(); parallaxFrames = []
        coreMLMaskCG = nil; subjectAnalysis = nil
        depthSlice = 1; artDepth = .off
    }

    func installModel(slot:ModelSlot) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false; panel.prompt = "Load Model"
        panel.message = "\(slot.rawValue): choose an .mlpackage, .mlmodel or .mlmodelc."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        preparationTask?.cancel()
        let generation = photoGeneration
        let preparation = beginModelPreparation()
        preparationTask = Task {
            defer { endModelPreparation(preparation) }
            let worker = Task.detached(priority:.userInitiated) { () -> Result<String,Error> in
                Result {
                    let slots = PhotoInference.shared.slots
                    _ = try slots.install(url,slot:slot)
                    return slots.record(slot)?.name ?? url.deletingPathExtension().lastPathComponent
                }
            }
            let result = await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
            guard !Task.isCancelled, generation == photoGeneration else { return }
            switch result {
            case .success(let name):
                if slot == .subject { subjectSlotName = name; setMaskEngine(.rmbg) }
                else { depthSlotName = name; depthMap = nil; prepareDepth(fetch:false) }
                showToast("Loaded \(name)")
            case .failure(let error): showToast(error.localizedDescription)
            }
        }
    }

    func prepareDepth(fetch:Bool = true) {
        guard let cg = sourceCGImage, let url = sourceURL else { return }
        depthTask?.cancel()
        let generation = photoGeneration
        let preparation = beginModelPreparation()
        depthTask = Task {
            defer { endModelPreparation(preparation) }
            let worker = Task.detached(priority:.userInitiated) { () -> Result<CGImage,Error> in
                do {
                    let service = PhotoInference.shared
                    if try service.slots.verifiedURL(.depth) == nil {
                        guard fetch else { throw ModelRefusal("Load a Depth model first.") }
                        _ = try await service.slots.fetchDepth()
                    }
                    try Task.checkCancellation()
                    let hash = ModelHash.data(try Data(contentsOf:url))
                    return .success(try service.depthMap(image:cg,photo:hash))
                } catch { return .failure(error) }
            }
            let result = await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
            guard !Task.isCancelled, generation == photoGeneration else { return }
            switch result {
            case .success(let map):
                depthMap = map; depthSlotName = PhotoInference.shared.slots.record(.depth)?.name
                scheduleConvert()
            case .failure(let error): showToast(error.localizedDescription)
            }
        }
    }

    func setArtDepth(_ mode:ArtDepth) {
        pushUndo(); artDepth = mode
        if mode != .off && depthMap == nil { prepareDepth() }
        scheduleConvert()
    }

    var depthForArt: CGImage? {
        guard let depthMap else { return nil }
        guard autoTrim, let bounds = currentMaskBounds() else { return depthMap }
        return depthMap.cropping(to:CGRect(x:bounds.minX*CGFloat(depthMap.width),y:bounds.minY*CGFloat(depthMap.height),width:bounds.width*CGFloat(depthMap.width),height:bounds.height*CGFloat(depthMap.height)).integral) ?? depthMap
    }

    func prepareParallaxPreview(_ image:CGImage) {
        parallaxTask?.cancel(); parallaxFrames = []
        guard artDepth == .parallax, let depth = depthForArt else { return }
        let generation = photoGeneration
        parallaxTask = Task {
            let frames = await Task.detached(priority:.userInitiated) { () -> [CGImage] in
                let w = min(640,image.width), h = max(1,Int(Double(image.height)*Double(w)/Double(image.width)))
                let pixels = CutoutFinish.rgba(image,width:w,height:h)
                guard let provider = CGDataProvider(data:Data(pixels) as CFData), let resized = CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent) else { return [] }
                return (0..<32).compactMap { DepthEffects.parallax(resized,depth:depth,phase:Double($0)/32) }
            }.value
            guard !Task.isCancelled, photoGeneration == generation, artDepth == .parallax else { return }
            parallaxFrames = frames.map { NSImage(cgImage:$0,size:.zero) }
        }
    }

    func exportParallaxLoop() {
        guard let image = displayImage?.cgImage(forProposedRect:nil,context:nil,hints:nil), let depth = depthForArt else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Hierogram-Parallax.gif"
        panel.allowedContentTypes = [.gif]
        panel.message = "Saves a looping GIF and MP4 together."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let gif = url.deletingPathExtension().appendingPathExtension("gif")
        let mp4 = url.deletingPathExtension().appendingPathExtension("mp4")
        // The panel covers GIF replacement; explicitly cover the companion file as well.
        if FileManager.default.fileExists(atPath:mp4.path) {
            let alert = NSAlert(); alert.messageText = "Replace \(mp4.lastPathComponent)?"
            alert.addButton(withTitle:"Replace"); alert.addButton(withTitle:"Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task {
            let result = await Task.detached(priority:.userInitiated) { () -> String? in
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let g = temp.appendingPathExtension("gif"), m = temp.appendingPathExtension("mp4")
                defer { try? FileManager.default.removeItem(at:g); try? FileManager.default.removeItem(at:m) }
                do {
                    try await ParallaxExport.write(image:image,depth:depth,gif:g,mp4:m)
                    try Data(contentsOf:g).write(to:gif,options:.atomic)
                    try Data(contentsOf:m).write(to:mp4,options:.atomic)
                    return nil
                } catch { return error.localizedDescription }
            }.value
            if let result { showToast(result) } else { lastExportURL = gif; showToast("Saved GIF and MP4") }
        }
    }
}

struct DepthSlotControls: View {
    @ObservedObject var model:Model
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            FlowChips {
                Chip(label:"Load Model…",selected:false) { model.installModel(slot:.depth) }.help("Depth slot: " + (model.depthSlotName ?? "empty"))
                Chip(label:model.depthSlotName == nil ? "Depth Anything" : "Estimate",selected:false,disabled:model.sourceURL == nil || model.preparingModel != nil) { model.prepareDepth() }
            }
            if let state = model.preparingModel { Text(state).foregroundStyle(Ink.muted).accessibilityLabel(state) }
        }
    }
}
