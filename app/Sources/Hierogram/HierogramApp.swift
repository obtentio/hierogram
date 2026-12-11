import AppKit
import AsciiCore
import SwiftUI
import UniformTypeIdentifiers

// Hierogram - measured-glyph ASCII conversion.
//
// A unified top bar, artwork canvas and collapsible trailing inspector.
// Neutral chrome keeps the artwork central; red signals errors and overflow.
//
// This file holds the app entry, telemetry, the shared small building
// blocks and the gesture engines. The recipe truth is Settings.swift,
// the state machine is Model.swift, exports are ModelExports.swift,
// and the views are ContentView / Rail / CanvasView / Instruments /
// CommandPalette.

/// App telemetry with a pre-registered deletion rule (TELEMETRY.md):
/// counts only, never content. Append-only JSON lines in the app's
/// Application Support folder.
enum Telemetry {
    static func log(_ event: String, _ detail: [String: String] = [:]) {
        var obj: [String: String] = ["event": event,
                                     "ts": ISO8601DateFormatter().string(from: Date())]
        for (k, v) in detail { obj[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hierogram", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("telemetry.jsonl")
        if let fh = try? FileHandle(forWritingTo: file) {
            fh.seekToEndOfFile()
            fh.write(line.data(using: .utf8)!)
            try? fh.close()
        } else {
            try? line.write(to: file, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Small building blocks

struct Chip: View {
    let label: String
    let selected: Bool
    var disabled: Bool = false
    let action: () -> Void
    var body: some View {
        Button(action: action) { Text(label) }
            .buttonStyle(PillStyle(selected: selected))
            .disabled(disabled)
            .opacity(disabled ? 0.35 : 1)
    }
}

/// The one pill: every chip and every picker option. The whole pill takes
/// the click, lifts on hover, and selection inverts it without changing its
/// width, so neighbours never jump.
struct PillStyle: ButtonStyle {
    var selected = false
    var wide = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13)).lineLimit(1)
            .fixedSize(horizontal: !wide, vertical: false)
            .frame(maxWidth: wide ? .infinity : nil)
            .padding(.horizontal, wide ? 6 : 10).padding(.vertical, 5)
            .background(selected ? Ink.foreground : Ink.foreground.opacity(hovering && enabled ? 0.14 : 0.07),
                        in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(selected ? Ink.window : Ink.foreground)
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .onHover { hovering = $0 }
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Every press answers in under a frame: a 4% sink and a breath of
/// dim, so a click never feels like it fell into a void.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct ValueSlider: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var format: String = "%.0f"
    var body: some View {
        InkStrip(label: label, value: $value, range: range, format: format, baseline: label == "Amount" ? 1 : ["Cutoff","Threshold","Defringe","Morph"].contains(label) ? 0.5 : label == "Sharp" ? 0.72 : 0)
    }
}

struct PickerRow<T: Hashable & CaseIterable & RawRepresentable>: View where T.RawValue == String, T.AllCases: RandomAccessCollection {
    let label: String
    @Binding var selection: T
    var body: some View {
        InkPicks(label: label, options: Array(T.allCases).map { ($0, Ink.word($0.rawValue)) }, selection: $selection, columns: 2)
    }
}

// MARK: - Gesture engines

/// Trackpad gesture engine for the canvas: pinch (magnify events) and
/// Command/Option + two-finger scroll zoom, caught with a local event
/// monitor scoped to this view's rectangle. Plain scroll passes
/// through untouched - the ScrollViews keep panning. One engine for
/// every gesture, so pinch never double-fires through two paths.
struct CanvasGestures: NSViewRepresentable {
    var onZoom: (Double) -> Void
    var onSmartZoom: () -> Void = {}

    final class CatcherView: NSView {
        var onZoom: ((Double) -> Void)?
        var onSmartZoom: (() -> Void)?
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .smartMagnify, .scrollWheel]) { [weak self] event in
                    guard let self, let window = self.window, event.window === window else { return event }
                    let point = self.convert(event.locationInWindow, from: nil)
                    guard self.bounds.contains(point) else { return event }
                    if event.type == .smartMagnify {
                        self.onSmartZoom?()
                        return nil
                    }
                    if event.type == .magnify {
                        self.onZoom?(1 + Double(event.magnification))
                        return nil
                    }
                    if event.type == .scrollWheel,
                       event.modifierFlags.intersection([.command, .option]) != [] {
                        let scale = event.hasPreciseScrollingDeltas ? 0.008 : 0.05
                        self.onZoom?(exp(-Double(event.scrollingDeltaY) * scale))
                        return nil
                    }
                    return event
                }
            } else if window == nil, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }

    func makeNSView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.onZoom = onZoom
        v.onSmartZoom = onSmartZoom
        return v
    }
    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onZoom = onZoom
        nsView.onSmartZoom = onSmartZoom
    }
}

/// C1 flicker: hold backslash to flash the pinned A state. A local
/// key monitor (not a SwiftUI shortcut) because shortcuts fire once
/// per press — flicker needs the held duration. Repeats are ignored;
/// the key is passed through so it still types into text fields.
struct FlickerKeys: NSViewRepresentable {
    var onHold: (Bool) -> Void

    final class CatcherView: NSView {
        var onHold: ((Bool) -> Void)?
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                    guard let self, let window = self.window, event.window === window else { return event }
                    guard event.charactersIgnoringModifiers == "\\",
                          event.modifierFlags.intersection([.command, .option, .control]) == [] else { return event }
                    if event.type == .keyDown, !event.isARepeat {
                        self.onHold?(true)
                    } else if event.type == .keyUp {
                        self.onHold?(false)
                    }
                    return event
                }
            } else if window == nil, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }

    func makeNSView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.onHold = onHold
        return v
    }
    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onHold = onHold
    }
}

/// Window-scoped canvas keys leave text input and modified shortcuts alone.
struct CanvasKeys: NSViewRepresentable {
    var onKey: (String) -> Bool
    var onPeek: (Bool) -> Void
    var onBrush: (MaskBrushTool) -> Void = { _ in }

    final class CatcherView: NSView {
        var onKey: ((String) -> Bool)?
        var onPeek: ((Bool) -> Void)?
        var onBrush: ((MaskBrushTool) -> Void)?
        private var monitor: Any?
        private var resignObserver: NSObjectProtocol?
        private var peekKey: UInt16?

        private func releasePeek() {
            if peekKey != nil { peekKey = nil; onPeek?(false) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver); self.resignObserver = nil }
            releasePeek()
            guard let window else { return }
            resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                                   object: window, queue: .main) { [weak self] _ in
                self?.releasePeek()
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                if event.type == .keyUp, event.keyCode == self.peekKey {
                    self.releasePeek()
                    return nil
                }
                if event.type == .keyDown, event.keyCode == 1,
                   event.modifierFlags.intersection([.command,.control]).isEmpty,
                   !(self.window?.firstResponder is NSTextView), !(self.window?.firstResponder is NSTextField) {
                    self.onBrush?(event.modifierFlags.contains(.option) ? .erase : event.modifierFlags.contains(.shift) ? .detail : .keep)
                    return nil
                }
                guard event.type == .keyDown,
                      event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                      !(self.window?.firstResponder is NSTextView),
                      !(self.window?.firstResponder is NSTextField),
                      let key = event.charactersIgnoringModifiers?.lowercased() else { return event }
                if key == " " {
                    if !event.isARepeat { self.peekKey = event.keyCode; self.onPeek?(true) }
                    return nil
                }
                if key == "x", event.isARepeat { return nil }
                return self.onKey?(key) == true ? nil : event
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        }
    }

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onKey = onKey
        view.onPeek = onPeek
        view.onBrush = onBrush
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.onKey = onKey
        view.onPeek = onPeek
        view.onBrush = onBrush
    }
}

// MARK: - Menu plumbing

struct FocusedModelKey: FocusedValueKey {
    typealias Value = Model
}

extension FocusedValues {
    var model: Model? {
        get { self[FocusedModelKey.self] }
        set { self[FocusedModelKey.self] = newValue }
    }
}

/// One window at a time: closing it keeps the app running, and a Dock click opens a fresh one.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var openMain: (() -> Void)?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { Self.openMain?() }
        return true
    }
}

/// Grabs the scene's openWindow action so the app delegate can reopen the window.
private struct MainWindowOpener: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View {
        content.onAppear { AppDelegate.openMain = { openWindow(id: "main") } }
    }
}

@main
struct HierogramApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @FocusedValue(\.model) private var model

    var body: some Scene {
        Window("Hierogram", id: "main") {
            ContentView().preferredColorScheme(.dark).modifier(MainWindowOpener())
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open image…") { model?.openImage() }
                    .keyboardShortcut("o", modifiers: .command)
                Button("Open recipe…") { model?.openRecipe() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Divider()
                Button("Save Recipe…") { model?.saveRecipe() }
                    .keyboardShortcut("s", modifiers: [.command, .option, .shift])
                    .disabled(model?.sourceURL == nil)
                Button("Export text…") { model?.exportText() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model?.sourceURL == nil)
                Button("Export PNG…") { model?.exportPNG() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(model?.sourceURL == nil)
                Button("Export SVG…") { model?.exportSVG() }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                    .disabled(model?.sourceURL == nil)
            }
            CommandGroup(after: .pasteboard) {
                Button("Copy") {
                    if NSApp.keyWindow?.firstResponder is NSTextView { NSApp.sendAction(#selector(NSText.copy(_:)),to:nil,from:nil) }
                    else if let model { model.workspaceMode == .cutout ? model.copyPNG() : model.copyPlain() }
                }.keyboardShortcut("c",modifiers:.command)
            }
            CommandGroup(after: .undoRedo) {
                Button("Undo") { model?.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!(model?.canUndo ?? false))
                Button("Redo") { model?.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!(model?.canRedo ?? false))
            }
            CommandMenu("Canvas") {
                Button("Toggle inspector") { model?.inspectorOpen.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .disabled(model?.sourceURL == nil)

                Button("Command palette") { model?.paletteOpen = true }
                    .keyboardShortcut("k", modifiers: .command)
                Button("Take snapshot") { model?.takeSnapshot() }
                    .keyboardShortcut("b", modifiers: .command)
                    .disabled(model?.sourceURL == nil)
                Button("Pin Compare A") { model?.pinCompareA() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(model?.sourceURL == nil)
                Divider()
                Button("Toggle cutout") {
                    guard let m = model else { return }
                    m.setMaskMode(m.maskMode == .off ? .cutout : .off)
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(model?.sourceURL == nil)
                Button("Toggle mask brush") {
                    guard let m = model else { return }
                    m.toggleMaskBrush(m.maskBrush == nil ? .keep : m.maskBrush!)
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model?.sourceURL == nil)
                Divider()
                Button("Zoom in") { model?.zoomIn() }
                    .keyboardShortcut("=", modifiers: .command)
                Button("Zoom out") { model?.zoomOut() }
                    .keyboardShortcut("-", modifiers: .command)
                Button("Zoom to fit") { model?.zoomFit() }
                    .keyboardShortcut("0", modifiers: .command)
                Divider()
                Button("Copy text + rich text") { model?.copyRich() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(model?.sourceURL == nil)
                Button("Copy for Discord") { model?.copyDiscord() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(model?.sourceURL == nil)
                Divider()
                Button("Reveal last export in Finder") { model?.revealInFinder() }
                    .disabled(model?.lastExportURL == nil && model?.sourceURL == nil)
            }
        }
    }
}