import SwiftUI
import AppKit
import QuickLookThumbnailing

// MARK: - Portal landing overlay
//
// A click-through, full-screen transparent panel on the screen you're looking
// at (the one with the cursor). While the phone drags a card toward its left
// edge the Mac's left edge glows. When the item arrives it flies in from that
// edge in the chosen style, lands under the cursor with a ripple, holds a
// beat, then gets sucked up into the notch and drops onto the shelf.
//
// Everything is driven from ONE clock (TimelineView + elapsed time) instead
// of chained withAnimation calls, so the path, trail, particles and card are
// always in sync and never stutter between phases.

final class PortalOverlay: ObservableObject {
    static let shared = PortalOverlay()

    struct Flight: Identifiable {
        let id = UUID()
        let arrival: PortalArrival
        let start: Date
        let land: CGPoint          // view coords (top-left origin)
        let notch: CGPoint
        let screenSize: CGSize
        var itemID: String? = nil     // v2: launched from a preview before the bytes arrive
    }

    /// Several can be in the air at once when the phone throws a stack.
    @Published var flights: [Flight] = []
    @Published var thumbs: [UUID: NSImage] = [:]
    @Published var glow: Double = 0
    /// v2: when each launched item's bytes finished arriving (nil = still streaming).
    @Published var readyAt: [UUID: Date] = [:]
    /// v2: 0…1 per item id while its body streams in.
    @Published var progress: [String: Double] = [:]
    /// v2: the card peeking in from the edge while the phone is still dragging.
    @Published var carryImage: NSImage?
    @Published var carryKind: PortalArrival.Kind?
    @Published var carryP: Double = 0
    @Published var carrying = false

    private var panel: NSPanel?
    private var host: NSHostingView<PortalOverlayView>?
    private var hideGlowWork: DispatchWorkItem?

    // Timeline (seconds). Reduce Motion: fade in under the notch, short hold, fade out.
    static var flyEnd: Double { NotchMotion.reduced ? 0.2 : 0.82 }
    static var settleEnd: Double { NotchMotion.reduced ? 0.2 : 1.30 }
    static var holdEnd: Double { NotchMotion.reduced ? 0.9 : 1.75 }
    static var total: Double { NotchMotion.reduced ? 1.15 : 2.30 }

    // MARK: Panel

    private func ensurePanel(on screen: NSScreen) {
        if panel == nil {
            let p = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = true
            p.hidesOnDeactivate = false
            let h = NSHostingView(rootView: PortalOverlayView(model: self))
            p.contentView = h
            panel = p; host = h
        }
        if panel?.frame != screen.frame { panel?.setFrame(screen.frame, display: false) }
        panel?.orderFrontRegardless()
    }

    private static var cursorScreen: NSScreen {
        let m = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(m, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    // MARK: Approach glow

    func showApproach(_ p: Double) {
        hideGlowWork?.cancel()
        if p > 0 {
            if flights.isEmpty { ensurePanel(on: Self.cursorScreen) }
            glow = p
        } else {
            glow = 0
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.flights.isEmpty, self.glow == 0 else { return }
                self.panel?.orderOut(nil)
            }
            hideGlowWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
        }
    }

    // MARK: Landing

    // MARK: v2 carry / launch / complete

    func carry(preview: NSImage?, kind: PortalArrival.Kind?, p: Double) {
        hideGlowWork?.cancel()
        if flights.isEmpty { ensurePanel(on: Self.cursorScreen) }
        if let preview { carryImage = preview }
        if let kind { carryKind = kind }
        carrying = true
        carryP = p
        glow = p
    }

    func carryCancel() {
        carrying = false; carryImage = nil; carryKind = nil; carryP = 0
        showApproach(0)
    }

    /// Released on the phone: the landing starts now from the preview.
    func launch(_ m: PortalReceiver.Meta) {
        let placeholder = PortalArrival(kind: m.kind, name: m.name, url: nil, text: nil,
                                        style: m.style, thumbnail: m.preview)
        carrying = false; carryImage = nil; carryKind = nil; carryP = 0
        _ = startFlight(placeholder, itemID: m.id)
    }

    /// The bytes for a launched item are all here: finish the landing.
    func complete(_ itemID: String, _ a: PortalArrival) {
        progress[itemID] = nil
        guard let fl = flights.first(where: { $0.itemID == itemID }) else { land(a); return }
        if thumbs[fl.id] == nil {
            if let t = a.thumbnail { thumbs[fl.id] = t } else if let url = a.url { loadThumb(url, for: fl.id) }
        }
        let now = Date()
        readyAt[fl.id] = now
        let elapsed = now.timeIntervalSince(fl.start)
        // Arrived before the card finished landing: no visible wait at all.
        let wait = elapsed < Self.holdEnd ? Self.total - elapsed : Self.total - Self.holdEnd
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, wait)) { [weak self] in
            self?.finish(a, id: fl.id)
        }
    }

    /// The connection dropped before this item arrived.
    func abort(_ itemID: String) {
        progress[itemID] = nil
        guard let fl = flights.first(where: { $0.itemID == itemID }) else { return }
        flights.removeAll { $0.id == fl.id }
        thumbs[fl.id] = nil; readyAt[fl.id] = nil
        if flights.isEmpty && glow == 0 { panel?.orderOut(nil) }
        Toasts.shared.show(title: "Didn't arrive", subtitle: fl.arrival.name, icon: "exclamationmark.triangle",
                           sound: nil, badge: nil)
    }

    func land(_ a: PortalArrival, from source: String? = nil) {
        let fl = startFlight(a, itemID: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.total) { [weak self] in
            self?.finish(a, id: fl.id, from: source)
        }
    }

    private func startFlight(_ a: PortalArrival, itemID: String?) -> Flight {
        // While others are still out, keep using their screen.
        let screen = flights.isEmpty ? Self.cursorScreen : (panel?.screen ?? Self.cursorScreen)
        ensurePanel(on: screen)
        let f = screen.frame
        let m = NSEvent.mouseLocation
        let size = f.size
        // Land just under the cursor, kept well inside the screen; items
        // arriving while others are still out fan out to the side.
        let fan = CGFloat(flights.count)
        var pt = CGPoint(x: m.x - f.minX + fan * 46 * (flights.count % 2 == 0 ? 1 : -1),
                         y: f.maxY - m.y + 40 + fan * 14)
        pt.x = min(max(pt.x, 200), size.width - 200)
        pt.y = min(max(pt.y, 220), size.height - 200)
        let notch = CGPoint(x: size.width / 2, y: NotchState.shared.notchSize.height / 2)
        if NotchMotion.reduced { pt = CGPoint(x: notch.x + fan * 46, y: notch.y * 2 + 140) }

        glow = 0
        var fl = Flight(arrival: a, start: Date(), land: pt, notch: notch, screenSize: size)
        fl.itemID = itemID
        if let t = a.thumbnail { thumbs[fl.id] = t } else if let url = a.url { loadThumb(url, for: fl.id) }
        flights.append(fl)

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flyEnd) {
            if Prefs.shared.haptics {
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            }
            NSSound(named: "Pop")?.play()
        }
        return fl
    }

    private func finish(_ a: PortalArrival, id: UUID, from source: String? = nil) {
        flights.removeAll { $0.id == id }
        thumbs[id] = nil; readyAt[id] = nil
        if flights.isEmpty && glow == 0 { panel?.orderOut(nil) }
        let from = source ?? PortalReceiver.shared.connectedName ?? "iPhone"
        if let url = a.url {
            ShelfController.shared.add([url])
            Toasts.shared.show(title: "From \(from)", subtitle: url.lastPathComponent, icon: "iphone",
                               sound: nil, badge: "check")
        } else if a.text != nil {
            Toasts.shared.show(title: "Clipboard", subtitle: "Copied from \(from)", icon: "doc.on.clipboard",
                               sound: nil, badge: "check")
        }
    }

    private func loadThumb(_ url: URL, for id: UUID) {
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 440, height: 440),
                                               scale: 2, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            guard let img = rep?.nsImage else { return }
            DispatchQueue.main.async { [weak self] in
                if self?.flights.contains(where: { $0.id == id }) == true { self?.thumbs[id] = img }
            }
        }
    }
}

// MARK: - Math helpers

private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
private func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint { CGPoint(x: lerp(a.x, b.x, t), y: lerp(a.y, b.y, t)) }
private func clamp01(_ x: Double) -> CGFloat { CGFloat(max(0, min(1, x))) }
private func easeOutCubic(_ t: CGFloat) -> CGFloat { 1 - pow(1 - t, 3) }
private func easeInCubic(_ t: CGFloat) -> CGFloat { t * t * t }
private func easeInOut(_ t: CGFloat) -> CGFloat { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }
private func bezier(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ t: CGFloat) -> CGPoint {
    let u = 1 - t
    return CGPoint(x: u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
                   y: u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y)
}
/// Damped spring response 0→1 (overshoots once, settles), like a real landing.
private func springOut(_ t: CGFloat) -> CGFloat {
    1 - exp(-6.5 * t) * cos(11 * t)
}

// MARK: - The view

struct PortalOverlayView: View {
    @ObservedObject var model: PortalOverlay

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            EdgeGlow(p: model.glow)
            if model.carrying && !NotchMotion.reduced { CarryCard(image: model.carryImage, kind: model.carryKind, p: model.carryP) }
            ForEach(model.flights) { f in
                TimelineView(.animation) { tl in
                    let raw = tl.date.timeIntervalSince(f.start)
                    FlightFrame(f: f, t: Self.effectiveTime(f, raw, model.readyAt[f.id]),
                                thumb: model.thumbs[f.id],
                                waiting: f.itemID != nil && model.readyAt[f.id] == nil,
                                progress: f.itemID.flatMap { model.progress[$0] })
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }

    /// A v2 card that lands before its bytes do waits at the landing spot,
    /// then carries on (absorb into the notch) the moment they arrive.
    static func effectiveTime(_ f: PortalOverlay.Flight, _ raw: Double, _ ready: Date?) -> Double {
        guard f.itemID != nil else { return raw }
        guard let ready else { return min(raw, PortalOverlay.holdEnd) }
        let shift = max(0, ready.timeIntervalSince(f.start) - PortalOverlay.holdEnd)
        return max(min(raw, PortalOverlay.holdEnd), raw - shift)
    }
}

/// While the finger is still dragging on the phone, the card peeks in from
/// the left edge of the screen you're looking at, following the drag.
private struct CarryCard: View {
    let image: NSImage?
    let kind: PortalArrival.Kind?
    let p: Double

    var body: some View {
        GeometryReader { geo in
            let m = NSEvent.mouseLocation
            let screenH = geo.size.height
            let y = min(max(screenH - (m.y - (NSScreen.screens.first { NSMouseInRect(m, $0.frame, false) }?.frame.minY ?? 0)) + 40, 160), screenH - 160)
            let x = -110 + 200 * CGFloat(p)
            Group {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: 150, height: 150).clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.black.opacity(0.88))
                        .frame(width: 150, height: 120)
                        .overlay(Image(systemName: kind == .text ? "doc.on.clipboard.fill" : "doc.fill")
                            .font(.system(size: 30)).foregroundStyle(.white))
                }
            }
            .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
            .rotationEffect(.degrees(-10 + 10 * p))
            .position(x: x, y: y)
            .animation(.spring(response: 0.22, dampingFraction: 0.85), value: p)
        }
    }
}

/// Soft light along the left edge while the phone's card is dragged toward it.
private struct EdgeGlow: View {
    let p: Double
    var body: some View {
        let w = 18 + 90 * p
        LinearGradient(colors: [Color(red: 0.55, green: 0.75, blue: 1).opacity(0.85 * p),
                                Color(red: 0.75, green: 0.55, blue: 1).opacity(0.35 * p),
                                .clear],
                       startPoint: .leading, endPoint: .trailing)
            .frame(width: w)
            .frame(maxHeight: .infinity)
            .mask(LinearGradient(colors: [.clear, .white, .white, .clear],
                                 startPoint: .top, endPoint: .bottom))
            .opacity(p > 0 ? 1 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.9), value: p)
    }
}

private struct FlightFrame: View {
    let f: PortalOverlay.Flight
    let t: Double
    let thumb: NSImage?
    var waiting = false
    var progress: Double? = nil

    private var style: PortalStyle { f.arrival.style }

    // Where the item enters: just off the left edge, a little below the landing height.
    private var entry: CGPoint { CGPoint(x: -160, y: f.land.y + 140) }

    var body: some View {
        let pose = cardPose()
        ZStack(alignment: .topLeading) {
            if !NotchMotion.reduced {
                Canvas { ctx, size in
                    drawEffects(&ctx, size: size)
                }
            }
            if style == .plane && !NotchMotion.reduced && t < PortalOverlay.flyEnd + 0.12 {
                planeView
            }
            ItemCard(arrival: f.arrival, thumb: thumb)
                .scaleEffect(pose.scale)
                .rotationEffect(.degrees(pose.rotation))
                .opacity(pose.opacity)
                .position(pose.center)
            // Landed but the file is still streaming in: a thin progress bar under it.
            if waiting && t >= PortalOverlay.flyEnd {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18))
                    Capsule().fill(Color.white)
                        .frame(width: 140 * CGFloat(max(0.04, min(1, progress ?? 0))))
                }
                .frame(width: 140, height: 4)
                .shadow(color: .black.opacity(0.5), radius: 4)
                .position(x: f.land.x, y: f.land.y + 150)
                .animation(.easeOut(duration: 0.15), value: progress ?? 0)
            }
        }
    }

    // MARK: Card pose per phase

    private struct Pose { var center: CGPoint; var scale: CGFloat; var rotation: Double; var opacity: Double }

    private func flyPosition(_ u: CGFloat) -> CGPoint {
        switch style {
        case .rainbow:
            let ctrl = CGPoint(x: lerp(entry.x, f.land.x, 0.45), y: min(entry.y, f.land.y) - 320)
            return bezier(entry, ctrl, f.land, u)
        case .plane:
            // A swooping path with one loop-de-loop wobble.
            let base = bezier(entry, CGPoint(x: f.land.x * 0.5, y: f.land.y - 260), f.land, u)
            let wob = sin(u * .pi * 2) * 60 * (1 - u)
            return CGPoint(x: base.x, y: base.y + wob)
        case .volcano:
            // Launched straight up from the bottom, arcs over and falls onto the spot.
            let bottom = CGPoint(x: f.land.x, y: f.screenSize.height + 140)
            let apex = CGPoint(x: f.land.x, y: max(80, f.land.y - 300))
            if u < 0.55 { return lerp(bottom, apex, easeOutCubic(u / 0.55)) }
            return lerp(apex, f.land, easeInCubic((u - 0.55) / 0.45))
        case .glide:
            return lerp(entry, f.land, easeOutCubic(u))
        }
    }

    private func cardPose() -> Pose {
        let flyEnd = PortalOverlay.flyEnd, settleEnd = PortalOverlay.settleEnd
        let holdEnd = PortalOverlay.holdEnd, total = PortalOverlay.total
        if NotchMotion.reduced {
            let fade = min(clamp01(t / flyEnd), 1 - clamp01((t - holdEnd) / (total - holdEnd)))
            return Pose(center: f.land, scale: 1, rotation: 0, opacity: Double(fade))
        }
        if t < flyEnd {
            let raw = clamp01(t / flyEnd)
            let u = style == .volcano ? raw : easeInOut(raw) * 0.35 + easeOutCubic(raw) * 0.65
            let c = flyPosition(u)
            switch style {
            case .plane:
                // The plane carries a folded card; it appears as the plane unfolds.
                return Pose(center: c, scale: 0.2, rotation: 0, opacity: raw > 0.88 ? Double((raw - 0.88) / 0.12) : 0)
            case .volcano:
                return Pose(center: c, scale: 0.55 + 0.45 * u, rotation: Double(sin(u * 9) * 14), opacity: 1)
            default:
                return Pose(center: c, scale: 0.45 + 0.55 * u, rotation: Double((1 - u) * -16), opacity: 1)
            }
        }
        if t < holdEnd {
            let s = clamp01((t - flyEnd) / (settleEnd - flyEnd))
            let sp = springOut(s)
            let start: CGFloat = style == .plane ? 0.2 : 1.0
            let squash = style == .volcano ? 1.0 + 0.10 * (1 - sp) : 1.0
            return Pose(center: f.land, scale: lerp(start, 1, sp) * squash, rotation: 0, opacity: 1)
        }
        // Absorb: shrink and get pulled up into the notch.
        let a = clamp01((t - holdEnd) / (total - holdEnd))
        let e = easeInCubic(a)
        let ctrl = CGPoint(x: lerp(f.land.x, f.notch.x, 0.2), y: f.land.y - 40)
        let c = bezier(f.land, ctrl, f.notch, e)
        return Pose(center: c, scale: lerp(1, 0.08, e), rotation: 0, opacity: Double(1 - max(0, a - 0.85) / 0.15))
    }

    // MARK: Plane

    private var planeView: some View {
        let raw = clamp01(t / PortalOverlay.flyEnd)
        let u = easeInOut(raw) * 0.35 + easeOutCubic(raw) * 0.65
        let p = flyPosition(u), q = flyPosition(min(1, u + 0.01))
        let angle = atan2(q.y - p.y, q.x - p.x) * 180 / .pi
        let fade = raw > 0.9 ? Double(1 - (raw - 0.9) / 0.1) : 1
        return Image(systemName: "paperplane.fill")
            .font(.system(size: 54, weight: .regular))
            .foregroundStyle(LinearGradient(colors: [.white, Color(white: 0.82)], startPoint: .top, endPoint: .bottom))
            .shadow(color: .black.opacity(0.35), radius: 10, y: 6)
            .rotationEffect(.degrees(angle + 45))       // the glyph points to the upper right
            .scaleEffect(1 + 0.4 * (raw > 0.9 ? (raw - 0.9) * 10 : 0))
            .opacity(fade)
            .position(p)
    }

    // MARK: Effects (trail, ripple, eruption)

    private func drawEffects(_ ctx: inout GraphicsContext, size: CGSize) {
        let flyEnd = PortalOverlay.flyEnd
        let raw = clamp01(t / flyEnd)

        switch style {
        case .rainbow:
            // The trail follows the card and then fades away from the tail.
            let fade = t < flyEnd ? 1.0 : max(0, 1 - (t - flyEnd) / 0.5)
            guard fade > 0 else { break }
            let head = t < flyEnd ? easeInOut(raw) * 0.35 + easeOutCubic(raw) * 0.65 : 1
            let tailLen: CGFloat = t < flyEnd ? 0.55 : 0.55 * CGFloat(fade)
            let tail = max(0, head - tailLen)
            let bands: [Color] = [.red, .orange, .yellow, .green, Color(red: 0.2, green: 0.6, blue: 1), .purple]
            let bandW: CGFloat = 9
            for (i, color) in bands.enumerated() {
                let off = (CGFloat(i) - CGFloat(bands.count - 1) / 2) * bandW
                var path = Path()
                let steps = 40
                for k in 0...steps {
                    let u = lerp(tail, head, CGFloat(k) / CGFloat(steps))
                    var p = flyPosition(u)
                    p.y += off
                    if k == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                ctx.stroke(path, with: .color(color.opacity(0.85 * fade)),
                           style: StrokeStyle(lineWidth: bandW + 0.6, lineCap: .round, lineJoin: .round))
            }
        case .volcano:
            drawVolcano(&ctx, size: size)
        case .plane:
            // Dotted contrail behind the plane.
            guard t < flyEnd + 0.4 else { break }
            let fade = t < flyEnd ? 1.0 : 1 - (t - flyEnd) / 0.4
            let head = easeInOut(raw) * 0.35 + easeOutCubic(raw) * 0.65
            var k: CGFloat = max(0, head - 0.5)
            while k < head - 0.02 {
                let p = flyPosition(k)
                let a = Double((k - (head - 0.5)) / 0.5) * fade
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)),
                         with: .color(.white.opacity(0.7 * a)))
                k += 0.025
            }
        case .glide:
            break
        }

        // Landing ripple: two soft rings spreading out from the spot.
        if t >= flyEnd && t < flyEnd + 0.9 {
            for (i, delay) in [0.0, 0.14].enumerated() {
                let r = clamp01((t - flyEnd - delay) / 0.75)
                guard r > 0 else { continue }
                let radius = 40 + 200 * easeOutCubic(r)
                let rect = CGRect(x: f.land.x - radius, y: f.land.y - radius, width: radius * 2, height: radius * 2)
                ctx.stroke(Path(ellipseIn: rect),
                           with: .color(.white.opacity(Double(1 - r) * (i == 0 ? 0.55 : 0.3))),
                           lineWidth: 2.5 * (1 - r) + 0.5)
            }
        }
    }

    private func drawVolcano(_ ctx: inout GraphicsContext, size: CGSize) {
        let x = f.land.x, h = size.height
        // The cone rises out of the bottom edge, then sinks back after the launch.
        let rise = clamp01(t / 0.22)
        let sink = clamp01((t - 0.9) / 0.4)
        let coneH: CGFloat = 150 * easeOutCubic(rise) * (1 - easeInCubic(sink))
        if coneH > 1 {
            var cone = Path()
            cone.move(to: CGPoint(x: x - 150, y: h))
            cone.addLine(to: CGPoint(x: x - 34, y: h - coneH))
            cone.addLine(to: CGPoint(x: x + 34, y: h - coneH))
            cone.addLine(to: CGPoint(x: x + 150, y: h))
            cone.closeSubpath()
            ctx.fill(cone, with: .linearGradient(Gradient(colors: [Color(red: 0.42, green: 0.26, blue: 0.18),
                                                                    Color(red: 0.2, green: 0.12, blue: 0.09)]),
                                                 startPoint: CGPoint(x: x, y: h - coneH), endPoint: CGPoint(x: x, y: h)))
            // Glowing lava lip.
            ctx.fill(Path(ellipseIn: CGRect(x: x - 36, y: h - coneH - 6, width: 72, height: 12)),
                     with: .color(Color(red: 1, green: 0.45, blue: 0.1).opacity(0.9)))
        }
        // Eruption: lava sparks thrown up from the crater with gravity.
        let tt = t - 0.18
        guard tt > 0, tt < 1.4 else { return }
        var rng = SeededRandom(seed: 7)
        for _ in 0..<34 {
            let vx = CGFloat(rng.next() * 2 - 1) * 260
            let vy = -CGFloat(500 + rng.next() * 520)
            let delay = rng.next() * 0.18
            let life = 0.9 + rng.next() * 0.4
            let s = tt - delay
            guard s > 0, s < life else { continue }
            let px = x + vx * CGFloat(s)
            let py = h - 150 * easeOutCubic(rise) + vy * CGFloat(s) + 900 * CGFloat(s * s)
            let a = 1 - s / life
            let r = CGFloat(3 + rng.next() * 5) * CGFloat(a + 0.3)
            let col = rng.next() > 0.5 ? Color(red: 1, green: 0.55, blue: 0.1) : Color(red: 1, green: 0.85, blue: 0.3)
            ctx.fill(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                     with: .color(col.opacity(a)))
        }
    }
}

/// Tiny deterministic RNG so particles look identical on every frame.
private struct SeededRandom {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 }
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }
}

// MARK: - The card that flies

private struct ItemCard: View {
    let arrival: PortalArrival
    let thumb: NSImage?

    var body: some View {
        Group {
            if let thumb, arrival.kind == .image || arrival.kind == .video {
                let ar = thumb.size.width / max(1, thumb.size.height)
                let w: CGFloat = ar >= 1 ? 240 : 240 * ar
                let h: CGFloat = ar >= 1 ? 240 / ar : 240
                ZStack {
                    Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: w, height: h).clipped()
                    if arrival.kind == .video {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 40)).foregroundStyle(.white.opacity(0.92))
                            .shadow(radius: 6)
                    }
                }
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else {
                VStack(spacing: 10) {
                    if arrival.kind == .text {
                        Image(systemName: "doc.on.clipboard.fill").font(.system(size: 34))
                            .foregroundStyle(.white)
                        Text(arrival.text ?? "")
                            .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.85))
                            .lineLimit(3).multilineTextAlignment(.center)
                    } else {
                        Image(nsImage: thumb ?? (arrival.url.map { NSWorkspace.shared.icon(forFile: $0.path) }
                                                  ?? NSImage(systemSymbolName: "doc.fill", accessibilityDescription: nil)!))
                            .resizable().aspectRatio(contentMode: .fit).frame(width: 84, height: 84)
                        Text(arrival.url?.lastPathComponent ?? (arrival.name.isEmpty ? "File" : arrival.name))
                            .font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white)
                            .lineLimit(2).multilineTextAlignment(.center)
                    }
                }
                .padding(18)
                .frame(width: 200, height: 170)
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.black.opacity(0.88)))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.06)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 1))
            }
        }
        .shadow(color: .black.opacity(0.45), radius: 22, y: 12)
    }
}
