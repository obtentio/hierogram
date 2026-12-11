import AppKit
import AsciiCore
import CoreImage
import CoreText
import SwiftUI
import UniformTypeIdentifiers

enum StageView: String, CaseIterable {
    case result = "Result"
    case tone = "Tone field"
    case edges = "Edge map"
    case glyphs = "Glyph map"
}

enum ScopeLayer: String, CaseIterable {
    case clipping = "Clipping", banding = "Banding", peaking = "Peaking"
    var legend: String {
        switch self {
        case .clipping: return "Tone beyond the set's measured reach — widen the set or open the curve."
        case .banding: return "Long runs of one glyph in smooth tone — try a dither or the S-curve."
        case .peaking: return "Edges finer than the grid can carry — more columns or soften."
        }
    }
}

enum Band: String, CaseIterable {
    case shadows = "Shadows", midtones = "Midtones", highlights = "Highlights"
    func contains(_ tone: Float) -> Bool {
        switch self {
        case .shadows: return tone < 0.33
        case .midtones: return tone >= 0.33 && tone < 0.66
        case .highlights: return tone >= 0.66
        }
    }
}

enum WorkbenchTool: String, CaseIterable {
    case brush = "Brush", eraser = "Eraser", dropper = "Dropper", text = "Text"
}

enum MaskMode: String, CaseIterable, Codable {
    case off = "Off", cutout = "Knockout", fade = "Fade", invert = "Invert"
}

enum MaskEngine: String, CaseIterable, Codable {
    case vision = "Vision", birefnet = "BiRefNet", rmbg = "RMBG", vote = "Vote"
}

enum MaskBrushTool: String, CaseIterable {
    case keep = "Keep", erase = "Erase", detail = "Refine"
}

enum WorkspaceMode: String, CaseIterable {
    case glyphs = "Ink", cutout = "Cut"
}

enum CutoutBackdrop: String, CaseIterable, Codable {
    case checker = "Checker", dark = "Dark", light = "Light", alpha = "Alpha", studio = "Studio", blur = "Photo Blur", glyphs = "Glyphs", fringe = "Fringe", lens = "Lens Blur"
}

enum DualLayerMode: String, CaseIterable {
    case off = "Normal", subjectAscii = "Subject ASCII", bgAscii = "BG ASCII"
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

struct Snapshot: Identifiable {
    let id = UUID()
    var name: String?
    let settings: Settings
    let sourceURL: URL
    let overrides: [Int: Character]
    let thumb: Data?
    let lines: [String]
    let meanInk: Double
    let date = Date()
    var cutout: Model.CutoutState? = nil
    var workspace: WorkspaceMode = .glyphs
}

struct CompareSlot {
    var settings: Settings
    var sourceURL: URL
    var overrides: [Int: Character]
    var image: NSImage?
    var meanInk: Double
    var lines: [String] = []
}

struct LedgerRow: Identifiable {
    let id: String
    let band: String
    let count: Int
    let share: Double
    let intended: Double
    let delivered: Double
    var fee: Double { delivered - intended }
}

@MainActor
final class Model: ObservableObject {
    var cutMaskSource: CutMaskSource = SystemCutMaskSource()
    var rmbgCutMaskCG: CGImage?
    var progressiveCut = false
    var progressiveMask: CGImage?
    var progressiveBounds: CGRect?
    var refinementTask: Task<Void,Never>?
    var cutRenderRevision = 0
    func stopWork() {
        cancelPhotoWork()
        convertTask?.cancel(); renderTask?.cancel(); sessionSaveTask?.cancel()
    }
    // MARK: Recipe truth
    @Published var settings = Settings() {
        didSet {
            let debounce = debounceNext
            debounceNext = false
            if settings != oldValue { scheduleConvert(debounce: debounce) }
            scheduleSessionSave()
        }
    }
    /// Sliders set this true for one mutation; chips leave it false.
    var scrubbingCutout = false
    func setCutoutScrubbing(_ active:Bool) {
        if active && !scrubbingCutout { pushUndo() }
        scrubbingCutout = active
    }
    var debounceNext = false
    private var scrubbingSettings = false

    func beginScrubbingSettings() {
        pushUndo()
        scrubbingSettings = true
    }

    func endScrubbingSettings() { scrubbingSettings = false }

    /// Chip/menu mutations go through here so undo captures them.
    func mutate(_ change: (inout Settings) -> Void) {
        pushUndo()
        change(&settings)
    }

    @discardableResult
    func applyDescription(_ text: String) -> String? {
        var next = settings
        var layers = dualLayer
        guard let receipt = RecipeParser.apply(text, to: &next, dualLayer: &layers) else { return nil }
        pushUndo()
        settings = next
        dualLayer = layers
        return receipt
    }

    /// Slider bindings: every drag tick debounces; undo marks once per
    /// burst (see scheduleConvert).
    func bind<T>(_ kp: WritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(get: { self.settings[keyPath: kp] },
                set: { self.captureSettingsUndo(key:kp, continuous:T.self == Double.self || T.self == Int.self || T.self == String.self); self.debounceNext = true; self.settings[keyPath: kp] = $0 })
    }

    func bindInt(_ kp: WritableKeyPath<Settings, Int>) -> Binding<Double> {
        Binding(get: { Double(self.settings[keyPath: kp]) },
                set: { self.captureSettingsUndo(key:kp, continuous:true); self.debounceNext = true; self.settings[keyPath: kp] = Int($0.rounded()) })
    }

    // MARK: Source & non-destructive MaskNode
    // A new photo starts with every inspector section folded, on both tabs.
    @Published var sourceURL: URL? { didSet { if sourceURL != oldValue { openSections = [:] } } }
    /// Unfolded section titles per tab; survives tab switches, cleared per photo.
    @Published var openSections: [WorkspaceMode: Set<String>] = [:]
    @Published var sourceImage: NSImage?
    @Published var sourceInfo = ""
    @Published var loadError: String?
    var sourcePixels: (w: Int, h: Int) = (0, 0)
    var sourceCGImage: CGImage?
    @Published var subjectAnalysis: SubjectIsolate.Analysis?
    @Published var selectedInstances: Set<Int> = []
    @Published var workspaceMode: WorkspaceMode = .glyphs
    @Published var cutoutPreviewImage: NSImage?
    @Published var cutoutAlphaImage: NSImage?
    @Published var cutoutPNGData: Data?
    @Published var cutoutBackdrop: CutoutBackdrop = .checker { didSet { scheduleConvert() } }
    @Published var cutoutFinish = CutoutFinish.Options() { didSet { maskCompositeCache = nil; scheduleConvert(debounce: true) } }
    @Published var cutoutView: CutoutView = .image
    @Published var cutoutDoubtImage: NSImage?
    @Published var cutoutPhotoImage: NSImage?
    @Published var cutoutFrame: CGRect = .zero
    @Published var doubtPoint: CGPoint?
    var doubtIndex = 0
    enum CutoutView: String, CaseIterable { case image = "Image", matte = "Matte", doubt = "Doubt" }

    @Published var cutoutShadow: Double = 0 {
        didSet { if cutoutShadow != oldValue { invalidateMask(debounce: true) } }
    }
    @Published var dualLayer: DualLayerMode = .off {
        didSet {
            if dualLayer != oldValue {
                if dualLayer != .off && maskMode == .off { setMaskMode(.cutout) }
                else { rebuildDisplay() }
            }
        }
    }
    @Published var transparentDualPaper: Bool = true { didSet { rebuildDisplay() } }
    @Published var maskPeekHeld = false { didSet { refreshPickerOverlay() } }
    @Published var splitWipeOn = false
    @Published var splitWipeX: Double = 0.5
    @Published var smartBrushSnap = true
    @Published var maskMode: MaskMode = .off
    @Published var maskEngine: MaskEngine = .vision
    @Published var maskBoost = false
    @Published var maskDecontaminate = true
    @Published var sourceHealth: MatteEnhance.ImageHealth?
    @Published var preparingModel: String?
    var modelPreparations: Set<UUID> = []
    @Published var subjectSlotName = ModelSlots().record(.subject)?.name
    @Published var depthSlotName = ModelSlots().record(.depth)?.name
    @Published var depthMap: CGImage?
    @Published var voteDoubt: CGImage?
    @Published var depthSlice: Double = 1 { didSet { maskCompositeCache = nil; scheduleConvert(debounce:true) } }
    enum ArtDepth: String, Codable, CaseIterable { case off = "Off", stereogram = "Stereogram", parallax = "Parallax" }
    @Published var artDepth: ArtDepth = .off
    var photoGeneration = UUID()
    var inferenceGeneration = UUID()
    var depthTask: Task<Void,Never>?
    var preparationTask: Task<Void,Never>?
    var availableEngines: [MaskEngine] { [.vision,.birefnet] + (subjectSlotName == nil ? [] : [.rmbg,.vote]) }
    @Published var coreMLModelName: String? = CoreMLMatting.discoverModelURL()?.deletingPathExtension().lastPathComponent
    var coreMLMaskCG: CGImage?
    var visionMaskCG: CGImage?
    @Published var parallaxFrames: [NSImage] = []
    var parallaxTask: Task<Void,Never>?
    @Published var maskBrush: MaskBrushTool? { didSet { refreshPickerOverlay() } }
    @Published var maskBrushSize: Double = 0.04
    @Published var maskStrokes: [SubjectIsolate.MaskStroke] = []
    @Published var focusBoxOn = false
    @Published var maskFocusRect: CGRect?
    @Published var maskCutoff: Double = 0.5 {
        didSet { if maskCutoff != oldValue { invalidateMask(debounce: true) } }
    }
    @Published var maskSharpness: Double = 0.72 {
        didSet { if maskSharpness != oldValue { invalidateMask(debounce: true) } }
    }
    @Published var maskEdge: Double = 0 {
        didSet { if maskEdge != oldValue { invalidateMask(debounce: true) } }
    }
    @Published var maskFeather: Double = 0 {
        didSet { if maskFeather != oldValue { invalidateMask(debounce: true) } }
    }
    @Published var autoTrim = false
    /// Off for every new photo: nothing is cut until the user presses Cut in Cutout.
    @Published var cutOn = false
    /// A file is hovering over the window (the drop field switches ink).
    @Published var dropHover = false
    /// Art and Cutout keep their own mask state, so a cut never leaks into Art.
    var artMaskSaved: (MaskMode, Bool) = (.off, false)
    var cutMaskSaved: (MaskMode, Bool) = (.cutout, true)
    @Published var pickTargetOn = false { didSet { refreshPickerOverlay() } }
    @Published var pickerOverlayImage: NSImage?
    @Published var analyzingSubject = false
    var maskCompositeCache: (key: String, image: CGImage)?

    // MARK: Conversion output
    @Published private(set) var rawLines: [String] = []
    @Published private(set) var chosen: [Int] = []
    @Published private(set) var rows = 0
    @Published private(set) var busy = false
    @Published private(set) var lastSeconds: Double = 0
    var signatureAnimationStart = Date()
    var artMaskField: [Float]?
    @Published private(set) var stats: CellStats?
    @Published private(set) var colourCells: [[ColourCell]] = []
    @Published private(set) var displayImage: NSImage?
    @Published private(set) var metalPreview: MetalPreviewFrame?
    @Published private(set) var cellAdvance: CGFloat = 0
    @Published private(set) var cellLineH: CGFloat = 0
    @Published private(set) var confettiCount = 0
    @Published private(set) var ledger: [LedgerRow] = []
    @Published private(set) var waveform: [Float] = []      // per-column mean raw tone
    @Published private(set) var scopeCounts: (clipping: Int, banding: Int, peaking: Int) = (0, 0, 0)
    @Published private(set) var discordFit: (count: Int, fits: Bool, suggestedCols: Int?)?
    @Published private(set) var meanInk: Double = 1
    @Published var gifProgress: (done: Int, total: Int)?
    @Published var gifError: String?
    var gifFlag = CancelFlag()
    @Published var lastExportURL: URL?
    @Published var batchProgress: (done: Int, total: Int)?
    var recipeName: String?
    var recipeParent: String?

    func cancelGif() { gifFlag.set() }

    // MARK: View state (never in the recipe)
    @Published var inspectorOpen = true
    @Published var snapshotsOpen = false
    @Published var stage: StageView = .result { didSet { ensureStages() } }
    @Published private(set) var stageImages: [StageView: NSImage] = [:]
    @Published var zoom: Double = 1.0
    @Published var trace = false
    @Published var showWaveform = false
    @Published var scopeLayers: Set<ScopeLayer> = [] { didSet { rebuildDisplay() } }
    @Published var spotlight: Int? { didSet { rebuildDisplay() } }
    @Published var bandSolo: Band? { didSet { rebuildDisplay() } }
    @Published var squint = false { didSet { rebuildDisplay() } }
    @Published var inkThumbnails: [String: NSImage] = [:]
    var thumbnailTask: Task<Void,Never>?
    var captionTask: Task<Void,Never>?
    @Published var workbenchOn = false
    @Published var workbenchTool: WorkbenchTool = .brush
    @Published var brush: Character = "█"
    @Published var benchText: String = "GLYPH"
    @Published var variantsOpen = false
    @Published var variants: [StyleVariant] = []
    @Published var loadingVariants = false

    struct StyleVariant: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let settings: Settings
        let preview: NSImage
        var cutout: CutoutState? = nil
    }
    @Published var overrides: [Int: Character] = [:] { didSet { rebuildDisplay(); scheduleSessionSave() } }
    @Published var loupeRects: [CGRect] = []
    @Published var loupePinning = false
    @Published var paletteOpen = false
    @Published var toast: String?
    @Published var altText: String = "" { didSet { scheduleSessionSave() } }
    @Published var compareA: CompareSlot?
    @Published var flickerHeld = false { didSet { updateFlicker() } }
    @Published private(set) var flickerPhase = false
    @Published var inkMatch = false { didSet { rebuildDisplay() } }
    @Published var morphOn = false
    @Published var morphB: Settings?
    @Published var morphT: Double = 0.5 {
        didSet {
            guard morphOn, let b = morphB else { return }
            debounceNext = true
            settings = Settings.morph(morphAnchor, b, t: morphT)
        }
    }
    var morphAnchor = Settings()
    @Published var cellPing: CellPing?
    @Published var goldenDiff: [Int]? { didSet { rebuildDisplay() } }

    struct CellPing: Identifiable {
        let id = UUID()
        let index: Int
        let row: Int
        let col: Int
        let glyph: Character
        let ink: Double
        let patchTone: Double
        let runnerUp: Character?
        let runnerUpCost: Double
        let chosenCost: Double
    }

    private var convertTask: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?
    var sessionSaveTask: Task<Void, Never>?
    var restoredSession = false
    private var stageKey = ""
    private var flickerTimer: Timer?
    private var loggedSession = false
    private(set) var dic = GlyphDictionary.sfMono()
    private var dicKey = ""
    private var formattedCache: (key: String, text: String)?
    private var lastConvertKey = ""

    // MARK: Undo / snapshots
    private var undoStack: [(Settings, URL?, [Int: Character], DualLayerMode, CutoutState)] = []
    private var redoStack: [(Settings, URL?, [Int: Character], DualLayerMode, CutoutState)] = []
    @Published private(set) var snapshots: [Snapshot] = []
    @Published private(set) var deletedSnapshots: [Snapshot] = []
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    var lines: [String] {
        guard !overrides.isEmpty, settings.cols > 0 else { return rawLines }
        var out = rawLines
        for (i, ch) in overrides {
            let r = i / settings.cols, c = i % settings.cols
            guard r < out.count else { continue }
            var chars = Array(out[r])
            if c < chars.count {
                chars[c] = ch
                out[r] = String(chars)
            }
        }
        return out
    }

    var text: String { lines.joined(separator: "\n") }

    var accessibilityLabel: String {
        guard !rawLines.isEmpty else { return "Empty canvas. Drop an image to convert." }
        let name = sourceURL?.lastPathComponent ?? "pasted image"
        let colour = settings.colour == .off ? "monochrome" : settings.colour.rawValue + " colour"
        return "ASCII art rendition of \(name): \(settings.cols) columns by \(rows) rows, "
            + "\(settings.dialect.rawValue) dialect, \(colour), mean ink \(String(format: "%.0f%%", (1 - meanInk) * 100)). "
            + (altText.isEmpty ? "" : altText)
    }

    func sessionStart() {
        if !loggedSession {
            loggedSession = true
            Telemetry.log("session_start")
            Task.detached(priority:.background) { PhotoInference.shared.warmSubject() }
        }
        // Every launch starts at "drop a photo"; no resume.
    }

    // MARK: Dictionary
    private func refreshDictionary() {
        let key = "\(settings.dictKind.rawValue)|\(settings.alphabet)"
        guard key != dicKey else { return }
        dicKey = key
        if !settings.alphabet.isEmpty {
            let glyphs = Array(TextHygiene.sanitize(word: settings.alphabet))
            if !glyphs.isEmpty {
                dic = GlyphDictionary(font: GlyphDictionary.sfMonoFont(), glyphs: glyphs)
                return
            }
        }
        dic = settings.dictKind == .braille
            ? GlyphDictionary.brailleFallback()
            : GlyphDictionary.sfMono(kind: settings.dictKind)
    }

    // MARK: Loading
    func load(imageData: Data, ext: String) {
        let tmp = SessionStore.workURL(ext: ext)
        do {
            try imageData.write(to: tmp)
            load(url: tmp)
        } catch {
            loadError = "That drop could not be read."
        }
    }

    func load(url: URL) {
        pushUndo()
        cancelPhotoWork()
        sourceURL = url
        sourceImage = NSImage(contentsOf: url)
        sourceCGImage = Converter.loadOrientedImage(url: url)
        if let cg = sourceCGImage {
            sourcePixels = (cg.width, cg.height)
            sourceInfo = "\(cg.width) × \(cg.height) · \(url.pathExtension.uppercased())"
            sourceHealth = MatteEnhance.analyzeHealth(image: cg)
        } else if let img = sourceImage, let rep = img.representations.first {
            sourcePixels = (rep.pixelsWide, rep.pixelsHigh)
            sourceInfo = "\(rep.pixelsWide) × \(rep.pixelsHigh) · \(url.pathExtension.uppercased())"
            sourceHealth = nil
        }
        loadError = sourceImage == nil ? "That file could not be read as an image." : nil
        overrides = [:]
        goldenDiff = nil
        subjectAnalysis = nil
        selectedInstances = []
        coreMLMaskCG = nil
        cutoutPreviewImage = nil
        cutoutPNGData = nil
        workspaceMode = .glyphs
        cutOn = false
        maskMode = .off
        artMaskSaved = (.off, false)
        cutMaskSaved = (.cutout, true)
        maskBrush = nil
        maskStrokes = []
        focusBoxOn = false
        maskFocusRect = nil
        maskCutoff = 0.5
        maskEdge = 0
        maskFeather = 0
        autoTrim = false
        pickTargetOn = false
        pickerOverlayImage = nil
        maskCompositeCache = nil
        if sourceImage != nil, let data = try? Data(contentsOf: url),
           let recipe = Self.extractRecipeFromPNG(data: data) {
            applyRecipe(recipe)
            showToast("Restored embedded Hierogram recipe")
        }
        if depthSlotName != nil { prepareDepth(fetch:false) }
        Telemetry.log("open_image")
        scheduleConvert()
        scheduleSessionSave()
    }

    func loadSample(_ name: String, job: Job) {
        guard let url = Bundle.module.url(forResource: name, withExtension: "jpg") else {
            loadError = "Bundled sample missing."
            return
        }
        applyJob(job)
        load(url: url)
    }

    // MARK: Jobs, undo, snapshots
    func applyJob(_ job: Job) {
        pushUndo()
        var s = Settings.defaults(for: job)
        s.destination = job == .custom ? settings.destination : s.destination
        settings = s
        Telemetry.log("job", ["name": job.rawValue])
    }

    func pushUndo() {
        undoStack.append((settings, sourceURL, overrides, dualLayer, cutoutState))
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        canUndo = true
        canRedo = false
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append((settings, sourceURL, overrides, dualLayer, cutoutState))
        restore(last)
        canUndo = !undoStack.isEmpty
        canRedo = true
    }

    func redo() {
        guard let last = redoStack.popLast() else { return }
        undoStack.append((settings, sourceURL, overrides, dualLayer, cutoutState))
        restore(last)
        canUndo = true
        canRedo = !redoStack.isEmpty
    }

    private func restore(_ state: (Settings, URL?, [Int: Character], DualLayerMode, CutoutState)) {
        let (s, url, ov, layers, cut) = state
        dualLayer = layers
        if url != sourceURL, let url {
            cancelPhotoWork()
            sourceURL = url
            sourceImage = NSImage(contentsOf: url)
            sourceCGImage = Converter.loadOrientedImage(url: url)
            subjectAnalysis = nil; coreMLMaskCG = nil
            if let rep = sourceImage?.representations.first {
                sourcePixels = (rep.pixelsWide, rep.pixelsHigh)
            }
        }
        restoreCutout(cut)
        overrides = ov
        settings = s
        refreshPickerOverlay()
        scheduleConvert()
    }

    func restoreCutout(_ cut: CutoutState) {
        refinementTask?.cancel()
        if cut.boost != maskBoost || cut.focus != maskFocusRect { rmbgCutMaskCG = nil; visionMaskCG = nil; subjectAnalysis = nil }
        progressiveCut = cut.automaticCut ?? false
        progressiveMask = nil; progressiveBounds = nil
        transparentDualPaper = cut.transparentPaper ?? true
        depthSlice = cut.slice ?? 1; artDepth = cut.artDepthMode ?? .off
        cutoutFinish = cut.finish; maskMode = cut.mode; maskBoost = cut.boost
        maskDecontaminate = cut.decontaminate; maskCutoff = cut.cutoff; maskSharpness = cut.sharp
        maskEdge = cut.edge; maskFeather = cut.feather; autoTrim = cut.trim
        if workspaceMode == .cutout { cutOn = cut.mode != .off }
        maskStrokes = cut.strokes; maskFocusRect = cut.focus; selectedInstances = cut.selected
        cutoutBackdrop = cut.backdrop; maskBrushSize = cut.brushSize; smartBrushSnap = cut.snap
        maskCompositeCache = nil

        inferenceGeneration = UUID()
        let generation = photoGeneration, request = inferenceGeneration
        maskEngine = cut.engine
        coreMLMaskCG = nil
        if progressiveCut, workspaceMode == .cutout, cut.mode != .off {
            beginProgressiveCut(cut.mode)
            return
        }
        Task {
            if cut.engine != .vision, cut.mode != .off || cut.trim { _ = await ensureCoreMLMask() }
            else if cut.mode != .off || cut.trim || settings.art.mix == .mask && settings.art.second != nil { _ = await ensureSubjectAnalysis() }
            guard generation == photoGeneration, request == inferenceGeneration else { return }
            selectedInstances = cut.selected.isEmpty ? selectedInstances : cut.selected
            if (cut.slice ?? 1) < 1 || (cut.artDepthMode ?? .off) != .off { prepareDepth() }
            refreshPickerOverlay(); scheduleConvert()
        }
    }

    func takeSnapshot(name: String? = nil) {
        guard let url = sourceURL else { return }
        let thumb = (workspaceMode == .cutout ? cutoutPreviewImage : displayImage).flatMap { pngData($0, maxSize: 400) }
        snapshots.append(Snapshot(name: name, settings: settings, sourceURL: url,
                                  overrides: overrides, thumb: thumb, lines: lines, meanInk: meanInk, cutout: cutoutState, workspace: workspaceMode))
        if snapshots.count > 40 { snapshots.removeFirst() }
        Telemetry.log("snapshot")
    }

    func removeSnapshot(_ id: UUID) {
        guard let i = snapshots.firstIndex(where: { $0.id == id }) else { return }
        deletedSnapshots.append(snapshots.remove(at: i))
        if deletedSnapshots.count > 5 { deletedSnapshots.removeFirst() }
        showToast("Snapshot deleted — Trash menu in the strip brings it back")
    }

    func restoreDeletedSnapshot(_ id: UUID) {
        guard let i = deletedSnapshots.firstIndex(where: { $0.id == id }) else { return }
        snapshots.append(deletedSnapshots.remove(at: i))
        showToast("Snapshot restored")
    }

    func pinCompareFromSnapshot(_ id: UUID) {
        guard let snap = snapshots.first(where: { $0.id == id }) else { return }
        compareA = CompareSlot(settings: snap.settings, sourceURL: snap.sourceURL,
                               overrides: snap.overrides,
                               image: snap.thumb.flatMap { NSImage(data: $0) },
                               meanInk: snap.meanInk, lines: snap.lines)
        showToast("Snapshot pinned as A — hold \\ to flicker")
        Telemetry.log("compare_pin", ["from": "snapshot"])
    }

    func restoreSnapshot(_ snap: Snapshot) {
        pushUndo()
        if snap.sourceURL != sourceURL {
            cancelPhotoWork()
            sourceURL = snap.sourceURL
            sourceImage = NSImage(contentsOf: snap.sourceURL)
            if let rep = sourceImage?.representations.first {
                sourcePixels = (rep.pixelsWide, rep.pixelsHigh)
            }
        }
        overrides = snap.overrides
        settings = snap.settings
        workspaceMode = snap.workspace
        sourceCGImage = Converter.loadOrientedImage(url:snap.sourceURL)
        subjectAnalysis = nil; coreMLMaskCG = nil
        if let cut = snap.cutout { restoreCutout(cut) }
        showToast("Snapshot restored")
        Telemetry.log("snapshot_restore")
    }

    func nameSnapshot(_ id: UUID, name: String) {
        if let i = snapshots.firstIndex(where: { $0.id == id }) {
            snapshots[i].name = name.isEmpty ? nil : name
        }
    }

    func showToast(_ message: String) {
        toast = message
        if let window = NSApp?.keyWindow {
            NSAccessibility.post(element:window,notification:.announcementRequested,userInfo:[.announcement:message,.priority:50])
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if toast == message { toast = nil }
        }
    }

    /// A6 proxy re-import: the edited grid replaces the conversion
    /// output wholesale; instruments that need per-cell stats go quiet
    /// because an edited grid has no measured stats behind it.
    func applyImportedGrid(_ newLines: [String]) {
        takeSnapshot(name: "Before proxy import")
        rawLines = newLines
        rows = newLines.count
        chosen = []
        stats = nil
        colourCells = []
        overrides = [:]
        goldenDiff = nil
        ledger = []
        waveform = []
        scopeCounts = (0, 0, 0)
        confettiCount = 0
        rebuildDisplay()
        updateDiscordFit()
        showToast("Proxy imported — \(rows) rows")
        Telemetry.log("proxy_import")
    }

    // MARK: Conversion
    func scheduleConvert(debounce: Bool = false) {
        convertTask?.cancel()
        guard let url = sourceURL else { return }
        scheduleSessionSave()
        if settings.art.mix == .mask, settings.art.second != nil,
           (maskEngine == .vision ? visionMaskCG == nil && subjectAnalysis == nil : coreMLMaskCG == nil) {
            prepareArtMixMask()
        }
        refreshDictionary()
        let s = settings, dic = self.dic, baseCG = sourceCGImage
        let analysis = subjectAnalysis, visionMask = visionMaskCG, selected = selectedInstances

        let engine = maskEngine, coreMask = coreMLMaskCG, strokes = maskStrokes

        let maskMode = self.maskMode, maskCutoff = self.maskCutoff, maskSharpness = self.maskSharpness
        let maskEdge = self.maskEdge, maskFeather = self.maskFeather
        let decontaminate = self.maskDecontaminate && cutoutFinish.halo > 0
        let smartSnap = self.smartBrushSnap, dropShadow = self.cutoutShadow, autoTrim = self.autoTrim
        let cachedComposite = maskCompositeCache
        let maskKey = "\(url.path)|\(workspaceMode.rawValue)|\(engine.rawValue)|\(maskMode.rawValue)|\(decontaminate)|\(smartSnap)|"
            + "\(String(format: "%.2f", maskCutoff))|\(String(format: "%.2f", maskSharpness))|\(String(format: "%.2f", dropShadow))|"
            + "\(String(format: "%.2f", maskEdge))|\(String(format: "%.2f", maskFeather))|\(autoTrim)|\(s.dark)|"
            + "\(selected.sorted())|\(strokes.count)|\(maskFocusRect?.debugDescription ?? "")"

        let finish = cutoutFinish
        let backdrop = cutoutBackdrop.rawValue
        let depth = workspaceMode == .glyphs ? depthForArt : depthMap, slice = depthSlice, disagreement = voteDoubt
        let depthMode = artDepth
        let currentWorkspace = workspaceMode
        let cutMask = progressiveCut ? (progressiveMask ?? bestAvailableCutMask) : nil
        let fixedCrop = progressiveCut ? progressiveBounds : nil
        busy = true
        let t0 = Date()
        convertTask = Task {
            if debounce {
                try? await Task.sleep(nanoseconds: 120_000_000)
                if Task.isCancelled { return }
            }
            if currentWorkspace == .cutout {
                let res = await Task.detached(priority: .userInitiated) { () -> CutoutFinish.Result? in
                    // Cut off: the whole photo shows (a Depth Slice is its own deliberate cut).
                    guard maskMode != .off || (depth != nil && slice < 1),
                          let cg = baseCG ?? Converter.loadOrientedImage(url: url) else { return nil }
                    let baseMask: CGImage? = depth.flatMap { slice < 1 ? DepthEffects.slice($0,fraction:slice,width:cg.width,height:cg.height) : nil } ?? cutMask ?? (engine != .vision ? coreMask : (analysis?.softMask(for: selected) ?? visionMask))
                    let finalMask = SubjectIsolate.applyStrokes(strokes, to: baseMask, width: cg.width, height: cg.height,
                                                                smartSnapGuide: smartSnap ? cg : nil, detailSource: cg)
                    guard let finalMask else { return nil }
                    let crop = autoTrim ? (fixedCrop ?? SubjectIsolate.maskBounds(finalMask)) : nil
                    let glyphBackground = backdrop == "Glyphs" ? Self.glyphBackdrop(cg, settings: s, dic: dic) : nil
                    return CutoutFinish.render(image: cg, mask: finalMask, crop: crop, options: finish,
                                               edge: maskEdge, feather: maskFeather, cutoff: maskCutoff,
                                               sharp: maskSharpness, invert: maskMode == .invert,
                                               backdrop: backdrop, glyphs: glyphBackground, depth:depth, disagreement:disagreement)
                }.value
                if Task.isCancelled { return }
                applyCutoutResult(res)
                finishConversion(since: t0)
                return
            }
            let out = await Task.detached(priority: .userInitiated) { () -> (ConvertOutput, CGImage?) in
                var effectiveCG = baseCG ?? Converter.loadOrientedImage(url: url)
                let newComposite: CGImage? = {
                    guard let cg = effectiveCG, maskMode != .off || autoTrim else { return nil }
                    if let cached = cachedComposite, cached.key == maskKey { return cached.image }
                    let base = engine != .vision ? coreMask : (analysis?.softMask(for: selected) ?? visionMask)
                    guard let mask = SubjectIsolate.applyStrokes(strokes, to: base, width: cg.width, height: cg.height,
                                                               smartSnapGuide: smartSnap ? cg : nil, detailSource: cg) else { return nil }
                    var work = cg
                    // Empty dark substrate maps to blank space, without stray dim glyphs.
                    if maskMode != .off {
                        work = SubjectIsolate.composite(image: work, mask: mask, backgroundGray: s.dark ? 0 : 1,
                                                        invertMask: maskMode == .invert, bgOpacity: maskMode == .fade ? 0.22 : 0,
                                                        choke: maskEdge, feather: maskFeather, cutoff: maskCutoff,
                                                        sharpness: maskSharpness, decontaminate: decontaminate,
                                                        decontaminationAmount: finish.halo) ?? work
                    }
                    if autoTrim, let rect = SubjectIsolate.maskBounds(mask) {
                        work = work.cropping(to: Self.pixelRect(rect, in: work)) ?? work
                    }
                    return work
                }()
                effectiveCG = newComposite ?? effectiveCG
                let srcW = effectiveCG?.width ?? 0
                let srcH = effectiveCG?.height ?? 0
                let aspect = s.aspectOverride(sourceW: srcW, sourceH: srcH, fontAspect: dic.aspect)
                var res = Self.runPipeline(url: url, image: effectiveCG, s: s, dic: dic, aspect: aspect)
                let stereogram = depthMode == .stereogram && depth != nil
                if stereogram, let depth {
                    res.lines = DepthEffects.stereogram(depth: depth, columns: s.cols, rows: max(1, res.lines.count),
                                                        seed: UInt64(max(0, s.seed)))
                    res.colourCells = []; res.chosen = []; res.stats = nil
                }
                let fade = !stereogram && (maskMode == .fade || maskMode == .cutout)
                let mixMask = s.art.second != nil && s.art.mix == .mask
                if fade || mixMask, let cg = baseCG {
                    let base = engine != .vision ? coreMask : (analysis?.softMask(for: selected) ?? visionMask)
                    if let mask = SubjectIsolate.applyStrokes(strokes, to: base, width: cg.width, height: cg.height) {
                        if fade {
                            let bounds = autoTrim ? SubjectIsolate.maskBounds(mask) : nil
                            let alpha = bounds.flatMap { mask.cropping(to: Self.pixelRect($0, in: mask)) } ?? mask
                            res.applyFade(alpha: alpha)
                        }
                        if mixMask {
                            res.artMask = ArtInk.maskField(mask, cols: s.cols, rows: max(1, res.rows))
                            if let stats = res.stats {
                                res.lines = ArtInk.lines(stats: stats, cols: s.cols, recipe: s.art, text: s.word,
                                                         dark: s.dark, curve: s.toneMap, mask: res.artMask)
                            }
                        }
                    }
                }
                return (res, newComposite)
            }.value
            if Task.isCancelled { return }
            if let comp = out.1 { maskCompositeCache = (maskKey, comp) }
            apply(out.0, settings: s, url: url)
            finishConversion(since: t0)
            Telemetry.log("convert", ["mode": s.mode.rawValue, "cols": "\(s.cols)",
                                      "colour": s.colour.rawValue, "dither": s.ditherChoice.rawValue,
                                      "dialect": s.dialect.rawValue])
            if stage != .result { ensureStages() }
        }
    }

    private var lastUndoMark = Date.distantPast
    private var lastSettingsUndoKey: AnyKeyPath?
    func captureSettingsUndo(key:AnyKeyPath? = nil, continuous:Bool = true) {
        if !scrubbingSettings, !continuous || key != lastSettingsUndoKey || Date().timeIntervalSince(lastUndoMark) > 0.6 { pushUndo() }
        lastSettingsUndoKey = key
        lastUndoMark = Date()
    }

    private func apply(_ out: ConvertOutput, settings s: Settings, url: URL) {
        guard out.ok else {
            loadError = "Conversion failed for this image."
            return
        }
        let gridChanged = rows != out.rows || rawLines.first?.count != out.lines.first?.count
        if gridChanged && !overrides.isEmpty {
            takeSnapshot(name: "Before resize")
            overrides = [:]
            showToast("Grid resized — edits kept in the snapshot strip")
        }
        rawLines = out.lines
        chosen = out.chosen
        rows = out.rows
        stats = out.stats
        artMaskField = out.artMask
        colourCells = out.colourCells
        ledger = out.ledger
        waveform = out.waveform
        scopeCounts = out.scopeCounts
        confettiCount = out.confettiCount
        formattedCache = nil
        rebuildDisplay()
        stageImages = [:]
        stageKey = ""
        let key = "\(url.path)|\(s.hashValue)|\(maskMode.rawValue)|\(autoTrim)|\(selectedInstances.sorted())"
        if key != lastConvertKey {
            lastConvertKey = key
            takeSnapshot()
        }
        if s.destination == .discord {
            updateDiscordFit()
        } else {
            discordFit = nil
        }
    }

    // MARK: Display render (off-main-thread RenderNode using CTFontDrawGlyphs per run)
    func rebuildDisplay() {
        renderTask?.cancel()
        guard !rawLines.isEmpty, settings.cols > 0 else {
            displayImage = nil
            metalPreview = nil
            return
        }
        let cols = settings.cols, rows = self.rows, dic = self.dic
        let settings = self.settings, displayLines = self.lines
        let colourCells = self.colourCells, scopeLayers = self.scopeLayers, stats = self.stats
        let artMask = self.artMaskField, chosen = self.chosen
        let bandSolo = self.bandSolo, spotlight = self.spotlight
        let goldenDiffSet = self.goldenDiff.map(Set.init)
        let overrides = self.overrides
        let squint = self.squint, inkMatch = self.inkMatch, compareAMeanInk = self.compareA?.meanInk
        let dualLayer = self.dualLayer
        let depthMode = self.artDepth
        let transparentPaper = dualLayer != .off && transparentDualPaper
        let photoCG = self.sourceCGImage, maskEngine = self.maskEngine, coreMask = self.coreMLMaskCG
        let analysis = self.subjectAnalysis, visionMask = self.visionMaskCG, selected = self.selectedInstances
        let strokes = self.maskStrokes, smartSnap = self.smartBrushSnap

        renderTask = Task {
            let rendered = await Task.detached(priority: .userInitiated) { () -> (CGImage?, CGFloat, CGFloat, Double, Int, Int, MetalPreviewFrame?)? in
                await Self.renderDisplay(
                    cols: cols, rows: rows, dic: dic, settings: settings,
                    displayLines: displayLines, colourCells: colourCells, scopeLayers: scopeLayers, stats: stats,
                    artMask: artMask, chosen: chosen, bandSolo: bandSolo, spotlight: spotlight,
                    goldenDiffSet: goldenDiffSet, overrides: overrides, squint: squint, inkMatch: inkMatch,
                    compareAMeanInk: compareAMeanInk, dualLayer: dualLayer, depthMode: depthMode, transparentPaper: transparentPaper,
                    photoCG: photoCG, maskEngine: maskEngine, coreMask: coreMask, analysis: analysis,
                    visionMask: visionMask, selected: selected, strokes: strokes, smartSnap: smartSnap)
            }.value
            if Task.isCancelled { return }
            guard let (image, advW, lineH, inkVal, _, _, gpuFrame) = rendered else { return }
            metalPreview = gpuFrame
            cellAdvance = advW
            cellLineH = lineH
            meanInk = inkVal
            if let gpuFrame {
                displayImage = gpuFrame.lazyNSImage()
            } else if let image {
                displayImage = NSImage(cgImage:image,size:CGSize(width:image.width,height:image.height))
                if ["Breathe","Thread"].contains(settings.art.ink) {prepareSignaturePreview()} else {prepareParallaxPreview(image)}
            }
        }
    }

    // MARK: Stages (full-recipe cache key — the stale-key defect fix)
    func ensureStages() {
        guard stage != .result, let url = sourceURL, !settings.dialect.isSubCell,
              settings.dialect != .word, settings.colour == .off else { return }
        let key = "\(url.path)|\(settings.hashValue)"
        if key == stageKey, stageImages[stage] != nil { return }
        stageKey = key
        let s = settings
        let dic = self.dic
        let aspect = s.aspectOverride(sourceW: sourcePixels.w, sourceH: sourcePixels.h, fontAspect: dic.aspect)
        let wanted = stage
        Task {
            let data = await Task.detached(priority: .userInitiated) {
                Converter.stages(url: url, cols: s.cols, mode: s.mode, dic: dic,
                                 dither: s.ditherChoice.dither(amount: Float(s.ditherAmount), seed: s.seed),
                                 weights: s.channel.weights, paper: s.paper, unsharp: Float(s.unsharp),
                                 dark: s.dark, toneMap: s.toneMap, invert: s.invert,
                                 fill: s.fill, budget: s.budget, aspectOverride: aspect)
            }.value
            guard let data else { return }
            var imgs: [StageView: NSImage] = [:]
            if let im = NSImage(data: data.toneField) { imgs[.tone] = im }
            if let im = NSImage(data: data.edgeMap) { imgs[.edges] = im }
            if let im = NSImage(data: data.glyphMap) { imgs[.glyphs] = im }
            stageImages = imgs
            Telemetry.log("stage_view", ["stage": wanted.rawValue])
        }
    }

    private func finishConversion(since start: Date) {
        busy = false
        lastSeconds = Date().timeIntervalSince(start)
    }
    private func applyCutoutResult(_ res: CutoutFinish.Result?) {
        if let res {
            cutoutPreviewImage = NSImage(cgImage: res.image, size: .zero)
            cutoutPNGData = CutoutFinish.png(res.image)
            cutoutAlphaImage = NSImage(cgImage: res.matte, size: .zero)
            cutoutDoubtImage = NSImage(cgImage: res.doubt, size: .zero)
            cutoutPhotoImage = NSImage(cgImage: res.photo, size: .zero)
            cutoutFrame = res.frame
            meanInk = Double(MatteEnhance.analyzeHealth(image:res.image).meanLum)
            refreshPickerOverlay()
        } else if let src = sourceImage {
            cutoutPreviewImage = src
            cutoutPNGData = nil
            cutoutAlphaImage = nil
        }
        cutRenderRevision += 1
    }

    // MARK: Compare / flicker
    func pinCompareA() {
        guard let url = sourceURL, let image = workspaceMode == .cutout ? cutoutPreviewImage : displayImage else { return }
        compareA = CompareSlot(settings: settings, sourceURL: url, overrides: overrides,
                               image: image, meanInk: meanInk, lines: lines)
        showToast("Pinned as A — keep editing, hold \\ to flicker")
        Telemetry.log("compare_pin")
    }

    private func updateFlicker() {
        flickerTimer?.invalidate()
        flickerTimer = nil
        guard flickerHeld, compareA != nil else {
            flickerPhase = false
            return
        }
        flickerTimer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.flickerPhase.toggle()
            }
        }
    }

    var showingA: Bool { flickerHeld && flickerPhase && compareA != nil }

    // MARK: Workbench
    func cellIndex(at point: CGPoint, displayedSize: CGSize) -> Int? {
        guard let img = displayImage, img.size.width > 0, settings.cols > 0 else { return nil }
        let scale = displayedSize.width / img.size.width
        let x = point.x / scale, y = point.y / scale
        let c = Int(x / cellAdvance), r = Int(y / cellLineH)
        guard c >= 0, c < settings.cols, r >= 0, r < rows else { return nil }
        return r * settings.cols + c
    }

    func workbenchClick(_ index: Int, recordUndo: Bool = true) {
        if recordUndo { pushUndo() }
        let r = index / settings.cols, c = index % settings.cols
        let chars = lines.isEmpty ? [] : Array(lines[safe: r] ?? "")
        let current = chars[safe: c] ?? " "
        switch workbenchTool {
        case .brush:
            overrides[index] = brush
        case .eraser:
            overrides.removeValue(forKey: index)
        case .dropper:
            brush = current
            workbenchTool = .brush
            showToast("Brush picked up \(current)")
        case .text:
            let chars = Array(benchText)
            guard !chars.isEmpty else { return }
            for (offset, ch) in chars.enumerated() where c + offset < settings.cols {
                overrides[r * settings.cols + c + offset] = ch
            }
            showToast("Stamped “\(benchText)” at r\(r) c\(c)")
        }
        Telemetry.log("workbench_edit", ["tool": workbenchTool.rawValue])
    }

    func ping(_ index: Int) {
        guard let stats, !chosen.isEmpty, settings.cols > 0 else { return }
        let r = index / settings.cols, c = index % settings.cols
        let g = chosen[index]
        let tone = Double(stats.means[index])
        let target = settings.dark ? dic.ink : dic.perceivedLum
        let chosenCost = abs(Double(target[g]) - tone)
        var runner: Int?
        var runnerCost = Double.greatestFiniteMagnitude
        for (j, t) in target.enumerated() where j != g {
            let cost = abs(Double(t) - tone)
            if cost < runnerCost { runnerCost = cost; runner = j }
        }
        cellPing = CellPing(index: index, row: r, col: c, glyph: dic.glyphs[g],
                            ink: Double(dic.ink[g]), patchTone: tone,
                            runnerUp: runner.map { dic.glyphs[$0] },
                            runnerUpCost: runnerCost, chosenCost: chosenCost)
    }

    func excludeGlyph(_ g: Int) {
        guard !chosen.isEmpty else { return }
        let ch = dic.glyphs[g]
        var alphabet = settings.alphabet.isEmpty ? String(dic.glyphs) : settings.alphabet
        alphabet.removeAll { $0 == ch }
        guard !alphabet.isEmpty else {
            showToast("Cannot exclude the last glyph")
            return
        }
        pushUndo()
        settings.alphabet = alphabet
        showToast("Excluded \(ch) from the set")
    }

    // MARK: Discord constraint
    func updateDiscordFit() {
        guard !colourCells.isEmpty else {
            // Plain text Discord paste: count the fenced text itself.
            let count = formattedText().count
            discordFit = (count, count <= 2000, count > 2000
                          ? max(8, Int(Double(settings.cols) * (2000.0 / Double(count)).squareRoot())) : nil)
            return
        }
        let fit = DiscordExport.fit(cells: colourCells, cols: settings.cols)
        discordFit = (fit.count, fit.fits, fit.suggestedCols)
    }

    func fitToDiscord() {
        if discordFit == nil { updateDiscordFit() }
        guard let suggested = discordFit?.suggestedCols else { return }
        pushUndo()
        settings.cols = suggested
        showToast("Columns set to \(suggested) to fit 2,000 characters")
    }

    // MARK: Zoom
    func zoomIn() { zoom = min(zoom * 1.25, 8) }
    func zoomOut() { zoom = max(zoom / 1.25, 0.25) }
    func zoomFit() { zoom = 1.0 }
    func zoomBy(_ factor: Double) { zoom = min(max(zoom * factor, 0.25), 8) }

    // MARK: Formatted text (cached — was recomputed twice per body pass)
    func formattedText() -> String {
        let key = "\(text.hashValue)|\(settings.textFormat.rawValue)|\(settings.hashValue)"
        if let cached = formattedCache, cached.key == key { return cached.text }
        let body = TextHygiene.apply(lines: lines, options: settings.hygiene)
        let out: String
        switch settings.textFormat {
        case .raw: out = body
        case .fenced: out = "```\n" + body + "\n```"
        case .slashes: out = body.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "// " + $0 }.joined(separator: "\n")
        case .hash: out = body.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "# " + $0 }.joined(separator: "\n")
        }
        formattedCache = (key, out)
        return out
    }

    var contrastRatio: Double {
        func lum(_ w: CGFloat) -> Double {
            let c = Double(w)
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let ink = lum(settings.dark ? 1 : 0)
        let paper = lum(settings.dark ? 0.05 : 1)
        return (max(ink, paper) + 0.05) / (min(ink, paper) + 0.05)
    }

    func pngData(_ image: NSImage, maxSize: CGFloat) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = min(1, maxSize / CGFloat(max(cg.width, cg.height)))
        let w = Int(CGFloat(cg.width) * scale), h = Int(CGFloat(cg.height) * scale)
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: out)
        return rep.representation(using: .png, properties: [:])
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? {
        indices.contains(i) ? self[i] : nil
    }
}