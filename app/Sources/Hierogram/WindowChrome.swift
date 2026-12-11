import AppKit
import SwiftUI

/// Sits behind the window bar. The stock title bar is hidden, so this
/// view makes our 40 pt bar the window's top edge: it centres the
/// traffic lights in the bar, drags the window from empty bar space and
/// zooms on double-click (respecting the user's Dock setting).
struct WindowChrome: NSViewRepresentable {
    static let barHeight: CGFloat = 40
    static let lightsInset: CGFloat = 16

    final class ChromeView: NSView {
        private var observers: [Any] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                         NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.alignLights() })
            }
            DispatchQueue.main.async { self.alignLights() }
        }
        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        /// AppKit lays the buttons out for a 28 pt title bar; move them so
        /// their centre sits on the centre of our bar.
        func alignLights() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            var x = WindowChrome.lightsInset
            for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = window.standardWindowButton(type), let bar = button.superview else { continue }
                let size = button.frame.size
                let centreFromTop = WindowChrome.barHeight / 2
                let y = bar.isFlipped ? centreFromTop - size.height / 2 : bar.bounds.height - centreFromTop - size.height / 2
                button.setFrameOrigin(NSPoint(x: x, y: y))
                x += size.width + 6
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
                if action == "Minimize" { window.performMiniaturize(nil) } else if action != "None" { window.performZoom(nil) }
                return
            }
            window.performDrag(with: event)
        }
    }

    func makeNSView(context: Context) -> ChromeView { ChromeView() }
    func updateNSView(_ view: ChromeView, context: Context) {}
}

/// The window bar's icons, drawn from the sketch's 16 pt paths
/// (spec/hw4-template.html, `.top`) instead of SF Symbols.
struct InkIcon: Shape {
    enum Kind { case pencil, undo, redo, camera, eye, more, inspector, chevron }
    let kind: Kind

    func path(in rect: CGRect) -> Path {
        var p = Path()
        switch kind {
        case .pencil:
            p.move(to: .init(x: 10.5, y: 2.5)); p.addLine(to: .init(x: 13.5, y: 5.5)); p.addLine(to: .init(x: 5.5, y: 13.5))
            p.addLine(to: .init(x: 2.5, y: 13.5)); p.addLine(to: .init(x: 2.5, y: 10.5)); p.closeSubpath()
            p.move(to: .init(x: 9, y: 4)); p.addLine(to: .init(x: 12, y: 7))
        case .undo, .redo:
            p.move(to: .init(x: 5.5, y: 3.5)); p.addLine(to: .init(x: 2.5, y: 6.5)); p.addLine(to: .init(x: 5.5, y: 9.5))
            p.move(to: .init(x: 2.5, y: 6.5)); p.addLine(to: .init(x: 9.5, y: 6.5))
            p.addArc(center: .init(x: 9.5, y: 10.5), radius: 4, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
            p.addLine(to: .init(x: 7, y: 14.5))
            if kind == .redo { p = p.applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 16, ty: 0)) }
        case .camera:
            p.addRoundedRect(in: CGRect(x: 2, y: 4, width: 12, height: 9), cornerSize: .init(width: 2, height: 2))
            p.move(to: .init(x: 5.5, y: 4)); p.addLine(to: .init(x: 6.5, y: 2.5)); p.addLine(to: .init(x: 9.5, y: 2.5)); p.addLine(to: .init(x: 10.5, y: 4))
            p.addEllipse(in: CGRect(x: 5.8, y: 6.3, width: 4.4, height: 4.4))
        case .eye:
            p.move(to: .init(x: 1.5, y: 8))
            p.addCurve(to: .init(x: 8, y: 3.5), control1: .init(x: 1.5, y: 8), control2: .init(x: 4, y: 3.5))
            p.addCurve(to: .init(x: 14.5, y: 8), control1: .init(x: 12, y: 3.5), control2: .init(x: 14.5, y: 8))
            p.addCurve(to: .init(x: 8, y: 12.5), control1: .init(x: 14.5, y: 8), control2: .init(x: 12, y: 12.5))
            p.addCurve(to: .init(x: 1.5, y: 8), control1: .init(x: 4, y: 12.5), control2: .init(x: 1.5, y: 8))
            p.closeSubpath()
            p.addEllipse(in: CGRect(x: 6, y: 6, width: 4, height: 4))
        case .more:
            for x in [3.5, 8, 12.5] { p.addEllipse(in: CGRect(x: x - 0.8, y: 7.2, width: 1.6, height: 1.6)) }
        case .inspector:
            p.addRoundedRect(in: CGRect(x: 1.5, y: 2.5, width: 13, height: 11), cornerSize: .init(width: 2, height: 2))
            p.move(to: .init(x: 10, y: 2.5)); p.addLine(to: .init(x: 10, y: 13.5))
        case .chevron:
            p.move(to: .init(x: 3.2, y: 5.6)); p.addLine(to: .init(x: 8, y: 10.4)); p.addLine(to: .init(x: 12.8, y: 5.6))
        }
        let s = min(rect.width, rect.height) / 16
        return p.applying(CGAffineTransform(scaleX: s, y: s).concatenating(.init(translationX: rect.minX, y: rect.minY)))
    }
}

extension InkIcon {
    /// Stroked at the sketch's weight: 1.4 on a 16 pt box, round caps and joins.
    func ink(size: CGFloat = 16, weight: CGFloat = 1.4) -> some View {
        stroke(style: StrokeStyle(lineWidth: weight, lineCap: .round, lineJoin: .round)).frame(width: size, height: size)
    }
}
