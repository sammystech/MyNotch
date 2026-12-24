import AppKit
import SwiftUI
import Combine

// Borderless, floating panel that sits over the menu bar / notch.
// canBecomeKey is false: nothing here takes text input, and a nonactivating
// panel that grabs key focus would steal it from the frontmost app.
final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// Content view that drives hover via an AppKit tracking area (reliable, unlike
// SwiftUI onHover on a resizing view), forwards clicks on the collapsed notch,
// and passes events through the transparent margins so apps below stay usable.
final class HitContainerView: NSView {
    var hoverChanged: ((Bool) -> Void)?
    var clickAction: (() -> Void)?
    private var tracking: NSTrackingArea?

    // Rect helpers, bottom-left origin, anchored top-center. Heights are +1 so
    // the screen's very top pixel row counts as inside — NSRect.contains
    // excludes the max edge, and a cursor slammed against the top of the
    // screen sits exactly on it (that's the natural way to hit the notch).
    private func band(_ size: CGSize) -> NSRect {
        NSRect(x: (bounds.width - size.width) / 2,
               y: bounds.height - size.height,
               width: size.width, height: size.height + 1)
    }

    // Hover: exactly the visible black area — leaving it closes instantly.
    // (Consequence: "show less" shrinks the panel out from under the cursor,
    // which then counts as leaving and closes it. Consistent with the rule.)
    private func hoverRect() -> NSRect {
        let s = NotchState.shared
        return band(s.expanded ? s.openSize : s.collapsedHitSize)
    }

    // Clicks: always against what's visibly there.
    private func hitRect() -> NSRect {
        let s = NotchState.shared
        // While a file drag is in flight, accept the whole top of the panel.
        // Requiring the cursor to land on the bare 185x32pt notch mid-drag is
        // why dropping "never worked" — you can't aim that precisely, and you
        // can't click to open first because a drag is already in progress.
        if s.fileDragArmed { return band(CGSize(width: s.openWidth, height: 170)) }
        return band(s.expanded ? s.openSize : s.collapsedHitSize)
    }

    // The album-art (left wing) of the collapsed music island — clicking here
    // toggles play/pause instead of opening the panel.
    private func artWingRect() -> NSRect? {
        let s = NotchState.shared
        guard s.musicActive, !s.expanded, s.hud == nil, s.toast == nil else { return nil }
        let vis = s.collapsedVisibleSize
        let wing = (vis.width - s.notchSize.width) / 2
        guard wing > 6 else { return nil }
        return NSRect(x: (bounds.width - vis.width) / 2,
                      y: bounds.height - vis.height,
                      width: wing, height: vis.height + 1)
    }

    // VoiceOver: while closed, the island is one button that opens the panel.
    override func isAccessibilityElement() -> Bool { !NotchState.shared.expanded }
    override func accessibilityRole() -> NSAccessibility.Role? {
        NotchState.shared.expanded ? .group : .button
    }
    override func accessibilityLabel() -> String? { "My Notch" }
    override func accessibilityPerformPress() -> Bool {
        guard !NotchState.shared.expanded else { return false }
        clickAction?()
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: hoverRect(),
                               options: [.activeAlways, .mouseEnteredAndExited],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
        evaluate()
    }

    // Re-measure tracking after the open/close/island state changes.
    func refresh() { updateTrackingAreas() }

    // Sync hover state to where the cursor actually is right now.
    private func evaluate() {
        guard let win = window else { return }
        let p = convert(win.mouseLocationOutsideOfEventStream, from: nil)
        hoverChanged?(hoverRect().contains(p))
    }

    override func mouseEntered(with event: NSEvent) { hoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { hoverChanged?(false) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hitRect().contains(point) else { return nil }
        if NotchState.shared.fileDragArmed { return self }
        // Collapsed: the whole notch is one button — take the event ourselves
        // so mouseDown opens the panel. Open: let SwiftUI's controls have it.
        // Exception: the volume/brightness pill's right wing is a live slider.
        let s = NotchState.shared
        if !s.expanded, s.hud != nil, point.x > bounds.midX + s.notchSize.width / 2 {
            return super.hitTest(point)
        }
        return s.expanded ? super.hitTest(point) : self
    }

    override func mouseDown(with event: NSEvent) {
        if NotchState.shared.expanded { super.mouseDown(with: event); return }
        // Collapsed: clicking the album art toggles playback; anywhere else opens.
        let p = convert(event.locationInWindow, from: nil)
        if let art = artWingRect(), art.contains(p) {
            Haptics.confirm(after: 0.5)     // from mouse-down, so ≈ same feel
            MusicController.shared.playPause()
        } else {
            clickAction?()
        }
    }

    // Accessory app / non-activating panel: without this, the FIRST click while
    // another app is focused is eaten as an activation click and the notch
    // doesn't open. This makes every click register on the first press.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: File shelf drag & drop
    //
    // Dragging files onto the notch opens it straight to the Shelf. The panel
    // joins every Space, so you can drop here, switch desktops, and drag the
    // files back out somewhere else.
    var onDragEnter: (() -> Void)?
    var onDragExit: (() -> Void)?
    var onDrop: (([URL], NotchState.DropTarget) -> Void)?

    // Which of the two drop boxes (AirDrop / Files Tray) is under the drag.
    private func dropTarget(for sender: NSDraggingInfo) -> NotchState.DropTarget {
        let p = convert(sender.draggingLocation, from: nil)
        let top = CGPoint(x: p.x, y: bounds.height - p.y)   // SwiftUI's top-left space
        let air = NotchState.shared.airDropRect
        if !air.isEmpty && air.insetBy(dx: -4, dy: -4).contains(top) { return .airdrop }
        for (id, r) in NotchState.shared.phoneRects where !r.isEmpty && r.insetBy(dx: -4, dy: -4).contains(top) {
            return .phone(id)
        }
        return .tray
    }

    private func trackTarget(_ sender: NSDraggingInfo) {
        let t = dropTarget(for: sender)
        let s = NotchState.shared
        guard s.expanded, s.dropTarget != t else { return }
        withAnimation(NotchMotion.nudge) { s.dropTarget = t }
    }

    // Read the drag's files ONCE per drag (keyed by the drag's sequence
    // number): reading the pasteboard on every draggingUpdated was a full
    // pasteboard round-trip on the main thread at mouse-move rate.
    private var cachedDrag: (seq: Int, urls: [URL])?

    private func urls(from sender: NSDraggingInfo) -> [URL] {
        if let c = cachedDrag, c.seq == sender.draggingSequenceNumber { return c.urls }
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let found = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                           options: opts) as? [URL]) ?? []
        cachedDrag = (sender.draggingSequenceNumber, found)
        return found
    }

    /// Mail attachments, Photos and some browsers don't drag a file: they
    /// promise one, and write it only once told where to put it.
    private func promises(from sender: NSDraggingInfo) -> [NSFilePromiseReceiver] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver]) ?? []
    }
    private let promiseQueue: OperationQueue = {
        let q = OperationQueue(); q.qualityOfService = .userInitiated; return q
    }()

    /// Files we can take: real ones, or a promise of some.
    private func hasFiles(_ sender: NSDraggingInfo) -> Bool {
        guard Prefs.shared.shelfTab else { return false }
        return !urls(from: sender).isEmpty || sender.draggingPasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasFiles(sender) else { return [] }
        onDragEnter?()
        trackTarget(sender)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasFiles(sender) else { return [] }
        trackTarget(sender)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { onDragExit?() }
    override func draggingEnded(_ sender: NSDraggingInfo) { onDragExit?() }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        hasFiles(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let found = urls(from: sender)
        let target = dropTarget(for: sender)
        guard found.isEmpty else { onDrop?(found, target); return true }
        let waiting = promises(from: sender)
        for p in waiting {
            p.receivePromisedFiles(atDestination: ShelfController.promiseDir, options: [:], operationQueue: promiseQueue) { [weak self] url, error in
                guard error == nil else { return }
                DispatchQueue.main.async { self?.onDrop?([url], target) }
            }
        }
        return !waiting.isEmpty
    }
}

final class NotchController {
    private let panel: NotchPanel
    private let container: HitContainerView
    private let state = NotchState.shared
    private var bag = Set<AnyCancellable>()
    private var pollTimer: Timer?
    private var lastInside = false

    // Dynamic-Island spring: smooth, with a hint of overshoot as it settles.
    private static let anim = NotchMotion.open

    init() {
        if let s = IslandScreen.choose() { NotchState.shared.notchSize = IslandScreen.islandSize(on: s) }
        let size = state.windowSize
        panel = NotchPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        // One level ABOVE .statusBar: menu-bar status icons live at exactly
        // .statusBar, and a same-level tie lets them draw over the island.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false                        // shadow is drawn in SwiftUI
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true

        container = HitContainerView(frame: NSRect(origin: .zero, size: size))
        let host = NSHostingView(rootView: NotchRootView())
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container

        container.hoverChanged = { [weak self] inside in self?.setHover(inside) }
        container.clickAction = { [weak self] in self?.openPanel() }

        container.registerForDraggedTypes([.fileURL]
            + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        container.onDragEnter = { [weak self] in self?.beginFileDrag() }
        container.onDragExit  = { [weak self] in self?.endFileDrag() }
        container.onDrop = { [weak self] urls, target in
            switch target {
            case .airdrop: ShelfController.shared.airDrop(urls)
            case .phone(let id): PortalSender.shared.send(urls, toPeerID: id)
            case .tray: ShelfController.shared.add(urls)
            }
            self?.endFileDrag(keepOpen: true)
        }

        // The headphones card has to sit ABOVE macOS's own "Connected"
        // banner (a MenuBarAgent window at layer 101) to hide it.
        state.$toast
            .map { $0?.card == true }
            .removeDuplicates()
            .sink { [weak self] card in
                self?.panel.level = NSWindow.Level(rawValue: card ? 102 : NSWindow.Level.statusBar.rawValue + 1)
            }
            .store(in: &bag)

        // Whenever any geometry-affecting state changes, remeasure tracking.
        Publishers.MergeMany(
            state.$expanded.map { _ in () }.eraseToAnyPublisher(),
            state.$extended.map { _ in () }.eraseToAnyPublisher(),
            state.$peeking.map { _ in () }.eraseToAnyPublisher(),
            state.$musicActive.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            DispatchQueue.main.async { self?.container.refresh() }
        }
        .store(in: &bag)

        // Re-measure the notch and re-center if displays/resolution change.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.relocate(force: true)
        }

        // Show Island On changed in Settings: move now. ($islandScreen fires
        // in willSet, so pass the new value through.)
        Prefs.shared.$islandScreen
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] pref in self?.relocate(pref: pref, force: true) }
            .store(in: &bag)

        // Safety-net poll: enter/exit events don't fire for warped cursors,
        // space switches, or a cursor already parked on the notch at launch.
        // .common so it keeps running during menu/modal/event tracking —
        // the default mode silently paused it, and with it this safety net.
        startPolling()

        // Screen locked or asleep: tuck everything away, so the Mirror's camera
        // can't stay on behind it, and stop watching a cursor nobody is moving.
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.collapseNow(); self?.stopPolling()
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.startPolling()
        }
        DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.collapseNow() }
    }

    private func startPolling() {
        guard pollTimer == nil, !Prefs.shared.notchHidden else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.pollCursor() }
        t.tolerance = 0.03
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    private func stopPolling() { pollTimer?.invalidate(); pollTimer = nil }

    /// Closed, with nothing held: whatever the cursor was doing no longer counts.
    private func collapseNow() {
        guard !state.debugPinned else { return }
        if state.interacting { MusicController.shared.abortInteraction() }
        if SystemHUD.shared.dragging { SystemHUD.shared.endDrag() }
        state.interacting = false; state.dragActive = false
        state.expanded = false; state.extended = false; state.peeking = false
        lastInside = false
    }

    /// Hide Notch: the whole island goes away until switched back on.
    func applyHidden() {
        if Prefs.shared.notchHidden {
            collapseNow()
            stopPolling()
            panel.orderOut(nil)
        } else {
            show()
        }
    }

    func show() {
        guard !Prefs.shared.notchHidden else { return }
        positionAtTop()
        panel.orderFrontRegardless()
        startPolling()
        DispatchQueue.main.async { [weak self] in self?.container.refresh() }
    }

    // Watch for a file drag starting ANYWHERE on screen. AppKit only tells us
    // about a drag once the cursor is already over a registered destination —
    // useless when that destination is a 185x32pt notch you're trying to hit
    // mid-drag. Monitoring globally lets us open the shelf as you approach.
    private static let dragLog = ProcessInfo.processInfo.environment["MYNOTCH_DRAGLOG"] == "1"
    private static func dlog(_ s: String) {
        guard dragLog else { return }
        FileHandle.standardError.write(("DRAG " + s + "\n").data(using: .utf8)!)
    }

    // NOTE: deliberately NO NSEvent global monitor here. Watching
    // .leftMouseDragged globally can trigger macOS's Input Monitoring
    // permission prompt — a scary ask for a notch app — and it isn't needed:
    // pollCursor() already detects a real drag from pressedMouseButtons plus
    // the drag pasteboard, neither of which needs any permission.

    // The drag that's already on the pasteboard at launch is an old one.
    private var lastDragPBChange = NSPasteboard(name: .drag).changeCount

    private func armIfFileDrag() {
        guard !state.fileDragArmed, Prefs.shared.shelfTab else { return }
        let pbNow = NSPasteboard(name: .drag).changeCount
        guard pbNow != lastDragPBChange else { return }   // nothing new to inspect
        lastDragPBChange = pbNow
        Self.dlog("checking drag pasteboard")
        // Only arm for actual files — never hijack a text selection or a
        // window being dragged past the top of the screen.
        let pb = NSPasteboard(name: .drag)
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard pb.canReadObject(forClasses: [NSURL.self], options: opts)
                || pb.canReadObject(forClasses: [NSFilePromiseReceiver.self]) else {
            Self.dlog("pasteboard has no file urls")
            return
        }
        Self.dlog("ARMED")
        state.fileDragArmed = true
        container.refresh()
    }

    private func disarmFileDrag() {
        guard state.fileDragArmed else { return }
        state.fileDragArmed = false
        withAnimation(Self.anim) { state.dragActive = false; state.dropTarget = nil }
        container.refresh()
        pollCursor()
    }

    private func pollCursor() {
        // Primary file-drag detection: while a mouse button is held, look at the
        // drag pasteboard directly. The global event monitor above is a faster
        // path, but monitors can miss events; this poll cannot, so dragging a
        // photo up to the notch reliably opens it with no click.
        if NSEvent.pressedMouseButtons == 0 {
            if state.fileDragArmed && !state.debugFakeDrag { disarmFileDrag() }
        } else {
            armIfFileDrag()
        }
        followMouseIfNeeded()

        let live = state.expanded ? state.openSize : state.collapsedHitSize
        let f = panel.frame
        // +1 above the screen top so the topmost cursor row counts as inside.
        let rect = NSRect(x: f.midX - live.width / 2, y: f.maxY - live.height,
                          width: live.width, height: live.height + 1)
        let mouse = NSEvent.mouseLocation

        // Dragging files toward the top? Open the shelf on approach — no
        // click required (and none is possible mid-drag).
        if state.fileDragArmed, !state.expanded {
            Self.dlog("armed; cursor=\(Int(mouse.x)),\(Int(mouse.y)) panelMaxY=\(Int(f.maxY))")
            let approach = NSRect(x: f.midX - state.openWidth / 2,
                                  y: f.maxY - 170, width: state.openWidth, height: 171)
            if approach.contains(mouse) {
                Self.dlog("OPENING on approach")
                withAnimation(Self.anim) {
                    state.peeking = false
                    state.selected = .shelf
                    state.dragActive = true
                    state.expanded = true
                }
                lastInside = true
                return
            }
        }

        // Safety net for a stuck drag. `interacting` (set while scrubbing the
        // progress bar or jogging the record) suppresses auto-close, and it's
        // normally cleared in DragGesture.onEnded — but SwiftUI does NOT send
        // onEnded when a gesture is CANCELLED (Mission Control, a hot corner,
        // a Space switch mid-drag). That left `interacting` true forever: the
        // notch could never close again and, if the jog had paused playback,
        // music stayed paused with no way to resume. If no mouse button is
        // actually held, no drag is in progress — recover.
        if state.interacting && NSEvent.pressedMouseButtons == 0 {
            state.interacting = false
            MusicController.shared.abortInteraction()
        }
        // A slider drag whose gesture was cancelled (panel collapsed, Space
        // switch…) never gets onEnded — finish it here so the volume pill
        // doesn't stay stuck and stop appearing.
        if SystemHUD.shared.dragging && NSEvent.pressedMouseButtons == 0 {
            SystemHUD.shared.endDrag()
        }

        setHover(rect.contains(mouse))

        // Precise hover over the island's album art (left wing) — drives the
        // play/pause overlay, only when the cursor is actually ON the art.
        var overArt = false
        if state.musicActive && !state.expanded {
            let vis = state.collapsedVisibleSize
            let wing = (vis.width - state.notchSize.width) / 2
            if wing > 6 {
                let artRect = NSRect(x: f.midX - vis.width / 2, y: f.maxY - vis.height,
                                     width: wing, height: vis.height + 1)
                overArt = artRect.contains(mouse)
            }
        }
        if state.hoveringArt != overArt {
            withAnimation(.easeOut(duration: 0.15)) { state.hoveringArt = overArt }
        }
    }

    // Gated transition log for automated testing (MYNOTCH_TESTLOG=1).
    private static let testLog = ProcessInfo.processInfo.environment["MYNOTCH_TESTLOG"] == "1"
    private func logTransition(_ inside: Bool) {
        guard Self.testLog else { return }
        let m = NSEvent.mouseLocation
        FileHandle.standardError.write(
            "HOVER inside=\(inside) cursor=(\(Int(m.x)),\(Int(m.y))) expanded=\(state.expanded) peeking=\(state.peeking) island=\(state.musicActive)\n"
                .data(using: .utf8)!)
    }

    // Hover in → peek (slight grow, no haptic). Click → open. Hover out →
    // un-peek, and if open, close.
    // Change-driven: repeated same-state calls (e.g. from the poll) are
    // ignored so they can't keep re-deferring the pending close.
    private func setHover(_ inside: Bool) {
        guard panel.isVisible else { return }
        // Don't close while the user is dragging something inside (e.g.
        // scrubbing the music progress bar) even if the cursor strays out.
        // Checked before `lastInside` is stored, so the poll closes the panel
        // as soon as the drag ends out there.
        if !inside, state.interacting || state.debugPinned || state.dragActive { return }
        guard inside != lastInside else { return }
        lastInside = inside
        logTransition(inside)
        if inside {
            // Files waiting on the shelf? Hovering opens it straight away so
            // grabbing them back out is one motion, no click needed.
            // Not while a pop-up is out: it widens the hover area, and the
            // cursor hasn't necessarily moved at all.
            if !state.expanded && state.shelfHasFiles && Prefs.shared.shelfAutoOpen && Prefs.shared.shelfTab
                && state.hud == nil && state.toast == nil {
                withAnimation(Self.anim) {
                    state.peeking = false
                    state.selected = .shelf
                    state.expanded = true
                }
                return
            }
            if !state.expanded && !state.peeking {
                withAnimation(NotchMotion.nudge) { state.peeking = true }
            }
        } else {
            // Close the instant the cursor leaves the black area — no grace
            // delay. (Edge flicker was fixed by the +1pt top-edge rects.)
            // Collapse is a touch tighter than the open so it tucks away
            // cleanly instead of wobbling back into the notch.
            withAnimation(state.expanded ? NotchMotion.collapse : NotchMotion.nudge) {
                if state.peeking { state.peeking = false }
                if state.expanded {
                    state.expanded = false
                    state.extended = false
                }
            }
        }
    }

    // A drag is hovering: pop the notch open on the Shelf so there's a big
    // target to drop into.
    private func beginFileDrag() {
        withAnimation(Self.anim) {
            state.dragActive = true
            state.selected = .shelf
            state.peeking = false
            state.expanded = true
        }
    }

    private func endFileDrag(keepOpen: Bool = false) {
        withAnimation(Self.anim) { state.dragActive = false; state.dropTarget = nil }
        guard !keepOpen else { return }
        // Cursor may already be off the panel — let the normal hover rules decide.
        lastInside = true            // force the next evaluation to re-check
        pollCursor()
    }

    private func openPanel() {
        guard !state.expanded else { return }
        // A toast is showing: clicking it goes to its app (Claude), not the panel.
        // Something's showing (a pop-up, notification, volume/brightness):
        // the first click just clears it quickly; the next click opens.
        if state.hud != nil { SystemHUD.shared.dismissQuickly(); return }
        if state.toast != nil { Toasts.shared.clicked(); return }
        // No artificial haptic here — the trackpad's own click is the
        // feedback; adding .levelChange on top read as a hard double-click.
        withAnimation(Self.anim) {
            state.peeking = false
            // Clicking the island while music plays goes straight to Music,
            // like tapping the iPhone Dynamic Island.
            if state.musicActive && Prefs.shared.musicTab { state.selected = .music }
            if !state.selected.isOn { state.selected = .firstOn }
            state.expanded = true
        }
    }

    /// MYNOTCH_CLICKAT="x,y;x,y" (window points, top-left origin): clicks those
    /// spots from inside the app, 1s apart, starting 2.5s after launch.
    /// Synthetic CGEvent clicks from an unprivileged tool are silently dropped
    /// by macOS (mouse-down never reaches the window), so UI tests go this way.
    func runDebugClicks(_ spec: String) {
        // "jog:cx,cy,r" = one slow clockwise lap dragged around (cx,cy).
        if spec.hasPrefix("jog:") {
            let v = spec.dropFirst(4).split(separator: ",").compactMap { Double($0) }
            guard v.count == 3 else { return }
            let (cx, cy, r) = (v[0], v[1], v[2])
            func send(_ type: NSEvent.EventType, _ deg: Double) {
                let a = deg * .pi / 180
                let loc = NSPoint(x: cx + r * cos(a), y: panel.frame.height - (cy + r * sin(a)))
                if let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: panel.windowNumber, context: nil,
                                              eventNumber: 0, clickCount: 1, pressure: 1) {
                    panel.sendEvent(e)
                }
            }
            let steps = 60
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { send(.leftMouseDown, 0) }
            for k in 1...steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(k) * 0.025) {
                    send(.leftMouseDragged, Double(k) * 6)
                    if k == steps / 2 {
                        FileHandle.standardError.write("DEBUGJOG mid jogging=\(MusicController.shared.jogging)\n".data(using: .utf8)!)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(steps + 1) * 0.025) {
                send(.leftMouseUp, 360)
                FileHandle.standardError.write("DEBUGJOG released\n".data(using: .utf8)!)
            }
            return
        }
        // "move:x,y;x,y" = pointer moves (hover), 0.3s apart, no clicks.
        let hoverOnly = spec.hasPrefix("move:")
        let body = hoverOnly ? String(spec.dropFirst(5)) : spec
        if hoverOnly {
            let pts = body.split(separator: ";").compactMap { pair -> CGPoint? in
                let v = pair.split(separator: ",").compactMap { Double($0) }
                return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil
            }
            for (i, p) in pts.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 + Double(i) * 0.3) { [weak self] in
                    guard let self else { return }
                    let loc = NSPoint(x: p.x, y: self.panel.frame.height - p.y)
                    if let e = NSEvent.mouseEvent(with: .mouseMoved, location: loc, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: self.panel.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: 0, pressure: 0) {
                        self.panel.sendEvent(e)
                    }
                    FileHandle.standardError.write("DEBUGMOVE \(p)\n".data(using: .utf8)!)
                }
            }
            return
        }
        let pts = spec.split(separator: ";").compactMap { pair -> CGPoint? in
            let v = pair.split(separator: ",").compactMap { Double($0) }
            return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil
        }
        for (i, p) in pts.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 + Double(i)) { [weak self] in
                guard let self else { return }
                let loc = NSPoint(x: p.x, y: self.panel.frame.height - p.y)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: self.panel.windowNumber, context: nil,
                                                  eventNumber: 0, clickCount: 1, pressure: 1) {
                        self.panel.sendEvent(e)
                    }
                }
                FileHandle.standardError.write(String(format: "DEBUGCLICK %.3f released %@ -> selected=%@ expanded=%@ toast=%@\n", CACurrentMediaTime(), "\(p)", "\(self.state.selected)", "\(self.state.expanded)", "\(self.state.toast != nil)").data(using: .utf8)!)
            }
        }
    }

    /// Test hook: MYNOTCH_HUDDRAG="0.2>0.8" drags the volume/brightness
    /// slider from 20% to 80% of its width (3s after launch), like a finger.
    func runHUDDrag(_ spec: String) {
        let parts = spec.split(separator: ">").compactMap { Double($0) }
        guard parts.count == 2 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            guard let self else { return }
            let nw = self.state.notchSize.width
            let barX = self.panel.frame.width / 2 + nw / 2 + self.state.hudWing - 11 - 26 - 6 - 48
            func send(_ type: NSEvent.EventType, _ f: Double) {
                let loc = NSPoint(x: barX + 48 * f, y: self.panel.frame.height - 16)
                if let e = NSEvent.mouseEvent(with: type, location: loc, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: self.panel.windowNumber, context: nil,
                                              eventNumber: 0, clickCount: 1, pressure: 1) {
                    self.panel.sendEvent(e)
                }
            }
            send(.leftMouseDown, parts[0])
            for k in 1...10 { send(.leftMouseDragged, parts[0] + (parts[1] - parts[0]) * Double(k) / 10) }
            send(.leftMouseUp, parts[1])
            FileHandle.standardError.write("HUDDRAG done level=\(self.state.hud?.level ?? -1)\n".data(using: .utf8)!)
        }
    }

    private func targetScreen() -> NSScreen? { IslandScreen.choose() }

    // Fixed-size window, flush to the very top, centered horizontally.
    private func positionAtTop() {
        guard let screen = targetScreen() else { return }
        islandDisplay = screen.displayID
        let f = screen.frame
        let size = state.windowSize
        let x = f.midX - size.width / 2
        let y = f.maxY - size.height
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    // Which display the island is on now, so relocation only happens on a change.
    private var islandDisplay: CGDirectDisplayID?
    private var screenCheckTick = 0

    /// Re-pick the island's display (Show Island On) and, if it changed or
    /// `force`, re-measure the notch and move there. Never mid-interaction.
    private func relocate(pref: String = Prefs.shared.islandScreen, force: Bool = false) {
        guard let screen = IslandScreen.choose(pref: pref) else { return }
        guard force || screen.displayID != islandDisplay else { return }
        if !force, state.expanded || state.fileDragArmed || state.interacting { return }
        state.notchSize = IslandScreen.islandSize(on: screen)
        // positionAtTop() re-chooses from the stored pref, which lags a
        // just-changed pref by one willSet — place on `screen` directly.
        islandDisplay = screen.displayID
        let f = screen.frame, size = state.windowSize
        panel.setFrame(NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height,
                              width: size.width, height: size.height), display: true)
        container.refresh()
    }

    /// "Display With Mouse": called from the 0.1 s poll, but only looks every
    /// 3rd tick, and only moves the window when the cursor's display changed.
    private func followMouseIfNeeded() {
        guard Prefs.shared.islandScreen == IslandScreen.mouse else { return }
        screenCheckTick += 1
        guard screenCheckTick % 3 == 0 else { return }
        relocate()
    }
}

/// Picks the display the island lives on and the size of its collapsed pill.
/// Hardware-notch displays use the measured notch; any other display gets a
/// drawn 200x32 pill flush with its top edge.
enum IslandScreen {
    static let builtIn = "builtin", main = "main", mouse = "mouse"
    static let choices: [(id: String, title: String)] = [
        (builtIn, "Built-in Display"), (main, "Main Display"), (mouse, "Display With Mouse"),
    ]
    /// MYNOTCH_FAKENOTCHLESS=1: treat every display as notchless (testing).
    static let fakeNotchless = ProcessInfo.processInfo.environment["MYNOTCH_FAKENOTCHLESS"] == "1"
    static let drawnSize = CGSize(width: 200, height: 32)

    static func hasNotch(_ s: NSScreen) -> Bool {
        !fakeNotchless && s.safeAreaInsets.top > 0
            && s.auxiliaryTopLeftArea != nil && s.auxiliaryTopRightArea != nil
    }

    static func isBuiltIn(_ s: NSScreen) -> Bool { CGDisplayIsBuiltin(s.displayID) != 0 }

    static func choose(pref: String = Prefs.shared.islandScreen,
                       mouse at: NSPoint = NSEvent.mouseLocation) -> NSScreen? {
        let screens = NSScreen.screens
        // Built-in: the notch display (unchanged behaviour), else the laptop
        // panel, else (closed lid / desktop Mac) the menu-bar display.
        let builtIn = screens.first(where: hasNotch) ?? screens.first(where: isBuiltIn) ?? screens.first
        switch pref {
        case main:
            return screens.first ?? builtIn          // screens[0] = the menu-bar display
        case mouse:
            // maxY inclusive: a cursor pinned to the top edge is on that screen.
            return screens.first { s in
                let r = s.frame
                return at.x >= r.minX && at.x < r.maxX && at.y >= r.minY && at.y <= r.maxY
            } ?? builtIn
        default:
            return builtIn
        }
    }

    // Measure the real hardware notch so the collapsed pill fits it exactly.
    static func islandSize(on screen: NSScreen) -> CGSize {
        if hasNotch(screen), let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            return CGSize(width: screen.frame.width - left.width - right.width, height: screen.safeAreaInsets.top)
        }
        return drawnSize          // no hardware notch: draw our own pill
    }

    /// The collapsed pill's rect in global screen coordinates.
    static func islandRect(on screen: NSScreen) -> NSRect {
        let size = islandSize(on: screen), f = screen.frame
        return NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height, width: size.width, height: size.height)
    }

    /// MYNOTCH_SCREENSTEST=1: print screens and the pick for every choice.
    static func printReport() {
        func r(_ x: NSRect) -> String { "(\(Int(x.minX)),\(Int(x.minY)) \(Int(x.width))x\(Int(x.height)))" }
        let m = NSEvent.mouseLocation
        print("SCREENS fakeNotchless=\(fakeNotchless) mouse=(\(Int(m.x)),\(Int(m.y))) count=\(NSScreen.screens.count)")
        for (i, s) in NSScreen.screens.enumerated() {
            print("SCREEN \(i) id=\(s.displayID) name=\"\(s.localizedName)\" frame=\(r(s.frame)) builtIn=\(isBuiltIn(s)) hardwareNotch=\(s.safeAreaInsets.top > 0) hasNotch=\(hasNotch(s))")
        }
        for c in choices {
            guard let s = choose(pref: c.id) else { print("CHOICE \(c.id) -> none"); continue }
            let i = NSScreen.screens.firstIndex(of: s) ?? -1
            print("CHOICE \(c.id) -> screen \(i) \"\(s.localizedName)\" notch=\(hasNotch(s)) island=\(r(islandRect(on: s)))")
        }
    }
}

extension NSScreen {
    /// The display the island lives on: the one with the hardware notch, or
    /// (no notch anywhere) the menu-bar display. Never `NSScreen.main` —
    /// that's whichever display has focus, so with a second monitor plugged
    /// in the island used to jump over to it.
    static var notch: NSScreen? {
        screens.first { $0.safeAreaInsets.top > 0 } ?? screens.first
    }

    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
