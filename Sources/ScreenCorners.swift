import AppKit

// MARK: - Rounded screen corners
//
// The built-in display's top corners are rounded by the hardware; this
// rounds the bottom ones to match with tiny black quarter-circle masks.
// External displays get all four corners. Each mask is its own borderless,
// click-through window on every Space (fullscreen apps included), rebuilt
// whenever the display setup changes.

final class ScreenCorners {
    static let shared = ScreenCorners()
    static let radius: CGFloat = 10

    private var windows: [NSWindow] = []
    private var observer: NSObjectProtocol?

    func sync() {
        if Prefs.shared.roundedCorners {
            if observer == nil {
                observer = NotificationCenter.default.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
                ) { [weak self] _ in self?.rebuild() }
            }
            rebuild()
        } else {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            tearDown()
        }
    }

    /// Test hook: show the masks regardless of the setting.
    func forceShow() {
        rebuild()
        for s in NSScreen.screens { NSLog("CORNERS screen frame=\(s.frame) builtIn=\(s.isBuiltIn)") }
        for w in windows { NSLog("CORNERS window frame=\(w.frame)") }
    }

    private func tearDown() {
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
    }

    private func rebuild() {
        tearDown()
        let r = Self.radius
        for screen in NSScreen.screens {
            let f = screen.frame
            var corners: [Corner] = [.bottomLeft, .bottomRight]
            if !screen.isBuiltIn { corners += [.topLeft, .topRight] }
            for c in corners {
                let origin: NSPoint
                switch c {
                case .bottomLeft:  origin = NSPoint(x: f.minX, y: f.minY)
                case .bottomRight: origin = NSPoint(x: f.maxX - r, y: f.minY)
                case .topLeft:     origin = NSPoint(x: f.minX, y: f.maxY - r)
                case .topRight:    origin = NSPoint(x: f.maxX - r, y: f.maxY - r)
                }
                windows.append(makeWindow(NSRect(origin: origin, size: NSSize(width: r, height: r)), c))
            }
        }
    }

    private func makeWindow(_ frame: NSRect, _ corner: Corner) -> NSWindow {
        let w = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true                 // never intercepts a click
        w.level = .screenSaver                      // above the Dock and menu bar
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.isReleasedWhenClosed = false
        w.animationBehavior = .none
        w.contentView = CornerView(corner: corner)
        w.orderFrontRegardless()
        return w
    }

    enum Corner { case bottomLeft, bottomRight, topLeft, topRight }
}

/// Black everywhere outside a quarter circle centred on the inner corner.
private final class CornerView: NSView {
    let corner: ScreenCorners.Corner
    init(corner: ScreenCorners.Corner) { self.corner = corner; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds, r = b.width
        let p = NSBezierPath()
        // (screen corner, arc centre, arc start/end angles), y up.
        switch corner {
        case .bottomLeft:
            p.move(to: NSPoint(x: 0, y: 0)); p.line(to: NSPoint(x: r, y: 0))
            p.appendArc(withCenter: NSPoint(x: r, y: r), radius: r, startAngle: 270, endAngle: 180, clockwise: true)
        case .bottomRight:
            p.move(to: NSPoint(x: r, y: 0)); p.line(to: NSPoint(x: r, y: r))
            p.appendArc(withCenter: NSPoint(x: 0, y: r), radius: r, startAngle: 0, endAngle: 270, clockwise: true)
        case .topLeft:
            p.move(to: NSPoint(x: 0, y: r)); p.line(to: NSPoint(x: 0, y: 0))
            p.appendArc(withCenter: NSPoint(x: r, y: 0), radius: r, startAngle: 180, endAngle: 90, clockwise: true)
        case .topRight:
            p.move(to: NSPoint(x: r, y: r)); p.line(to: NSPoint(x: r, y: 0))
            p.appendArc(withCenter: NSPoint(x: 0, y: 0), radius: r, startAngle: 0, endAngle: 90, clockwise: false)
        }
        p.close()
        NSColor.black.setFill()
        p.fill()
    }
}

extension NSScreen {
    var isBuiltIn: Bool {
        guard let n = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
        return CGDisplayIsBuiltin(n.uint32Value) != 0
    }
}
