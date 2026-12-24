import AppKit
import Combine
import SwiftUI

// MARK: - Notch toasts (e.g. "Claude Code — conversation finished")
//
// The Claude Code and Codex hooks (see HookInstaller) pop a message out of the
// notch by opening
//   mynotch://notify?title=…&subtitle=…&source=claude|codex[&sound=Ping]
// (`open -g` keeps whatever you're doing in front). Any web page can open that
// link too, so a URL never picks an icon or an app: claude and codex have
// fixed ones, and any other source gets a plain bell that opens nothing.

struct ToastState: Equatable {
    var title: String
    var subtitle: String
    var icon: String = "claude"        // "claude", "app:<bundle id>", or an SF Symbol
    var openBundle: String?            // app to bring forward when the toast is clicked
    var badge: String? = "check"       // trailing mark; nil = none
    var tall = false                   // notifications: room for a 2-line message
    var opensOnClick = false           // Claude/Codex: a click jumps to the app
    var card = false                   // headphones: the big card with per-bud battery
    var battery: [BatteryPart] = []
    var volume: Double?                // headphones card: output level once they're the output (0…1)
    var id = UUID()
}

/// One battery reading on the headphones card (left bud, right bud, case…).
struct BatteryPart: Equatable {
    let symbol: String
    let label: String
    let percent: Int
}

/// One pop-up, with everything needed to show it now or later.
struct ToastRequest {
    var toast: ToastState
    var sound: String?
    var hold: TimeInterval
    var key: String?            // a newer pop-up with the same key replaces this one
    var at = Date()
}

/// Pop-ups waiting for their turn: one shows at a time.
struct ToastQueue {
    static let limit = 8
    static let maxWait: TimeInterval = 120      // later than this it's old news
    private(set) var items: [ToastRequest] = []
    var count: Int { items.count }

    mutating func add(_ r: ToastRequest) {
        if let k = r.key, let i = items.firstIndex(where: { $0.key == k }) { items[i] = r; return }
        items.append(r)
        if items.count > Self.limit { items.removeFirst() }
    }

    /// An interrupted pop-up goes back to the front, unless a newer one with its key is waiting.
    mutating func putBack(_ r: ToastRequest) {
        if let k = r.key, items.contains(where: { $0.key == k }) { return }
        items.insert(r, at: 0)
        if items.count > Self.limit { items.removeLast() }
    }

    mutating func next(now: Date = Date()) -> ToastRequest? {
        while !items.isEmpty {
            let r = items.removeFirst()
            if now.timeIntervalSince(r.at) <= Self.maxWait { return r }
        }
        return nil
    }

    /// With several waiting each gets about 2 s. Long ones (a pairing code to
    /// type, a transfer in progress) keep their time.
    static func hold(_ normal: TimeInterval, waiting: Int) -> TimeInterval {
        waiting >= 3 && normal <= 10 ? min(normal, 2) : normal
    }
}

/// What a mynotch://notify URL may say. Everything else in it is ignored.
struct ToastLink: Equatable {
    enum Source { case claude, codex, other }
    var source: Source
    var title: String
    var subtitle: String
    var sound: String?

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "mynotch", url.host?.lowercased() == "notify" else { return nil }
        let q = Dictionary(
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                .map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        switch q["source"] {
        case "claude": source = .claude
        case "codex":  source = .codex
        default:       source = .other
        }
        title = Self.clean(q["title"])
        if title.isEmpty { title = source == .claude ? "Claude Code" : source == .codex ? "Codex" : "Notification" }
        subtitle = Self.clean(q["subtitle"])
        // A system sound's name ("Ping"), never a path; empty = silent.
        let s = q["sound"] ?? "Ping"
        sound = !s.isEmpty && s.count <= 20 && s.allSatisfy({ $0.isASCII && $0.isLetter }) ? s : nil
    }

    /// One line, at most 120 characters.
    private static func clean(_ s: String?) -> String {
        String((s ?? "").components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ").prefix(120))
    }
}

final class Toasts {
    static let shared = Toasts()
    private var hideWork: DispatchWorkItem?
    // How long a pop-up stays out (user: "stay up too long" at 4.5s).
    private let holdTime: TimeInterval = 3.2
    private let tallHoldTime: TimeInterval = 3.8   // notifications: a beat longer to read the message

    private var queue = ToastQueue()
    private var current: ToastRequest?
    private var gap = false                // the short pause between two pop-ups
    private var shown: TimeInterval = 0    // how long the current one has been visible…
    private var since: Date?               // …up to here; nil = clock paused
    private var hudSub: AnyCancellable?

    private init() {
        // The volume/brightness pill covers a pop-up: stop its clock meanwhile.
        hudSub = NotchState.shared.$hud.map { $0 != nil }.removeDuplicates().sink { [weak self] covered in
            guard let self, let c = self.current, !c.toast.card else { return }
            if covered { self.pauseClock() } else { self.runClock() }
        }
    }

    private var lastOther = Date.distantPast

    /// Handle mynotch://notify?… — returns true if the URL was ours.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard let link = ToastLink(url) else { return false }
        switch link.source {
        case .claude:
            guard Prefs.shared.claudePopups else { return true }
            show(title: link.title, subtitle: link.subtitle, icon: "claude", sound: link.sound,
                 opensOnClick: true, key: "claude|" + link.title)
        case .codex:
            guard Prefs.shared.codexPopups else { return true }
            // By path: Codex and ChatGPT share the bundle id com.openai.codex.
            let path = "/Applications/Codex.app"
            let app = FileManager.default.fileExists(atPath: path) ? path : "com.openai.codex"
            show(title: link.title, subtitle: link.subtitle, icon: "app:" + app, sound: link.sound,
                 opensOnClick: true, key: "codex|" + link.title)
        case .other:
            guard Date().timeIntervalSince(lastOther) >= 2 else { return true }
            lastOther = Date()
            show(title: link.title, subtitle: link.subtitle, icon: "device:bell.fill", sound: link.sound,
                 badge: nil, key: "link")
        }
        return true
    }

    static let dbg = ProcessInfo.processInfo.environment["MYNOTCH_TOASTLOG"] == "1"

    /// Shows a pop-up, or lines it up behind the one that's out. One with the
    /// same `key` (showing or waiting) is replaced instead.
    func show(title: String, subtitle: String, icon: String = "claude",
              sound: String? = "Ping", open: String? = nil, badge: String? = "check",
              tall: Bool = false, opensOnClick: Bool = false, hold: TimeInterval? = nil, key: String? = nil) {
        if Self.dbg { FileHandle.standardError.write("TOASTSHOW\n".data(using: .utf8)!) }
        guard !Prefs.shared.notchHidden else { return }
        // Default click target: Claude for the Claude icon, the app itself for app: icons.
        let target = open ?? (icon == "claude" ? "com.anthropic.claudefordesktop"
                              : icon.hasPrefix("app:") ? String(icon.dropFirst(4)) : nil)
        let toast = ToastState(title: title, subtitle: subtitle, icon: icon, openBundle: target,
                               badge: badge, tall: tall, opensOnClick: opensOnClick)
        let r = ToastRequest(toast: toast, sound: sound, hold: hold ?? (tall ? tallHoldTime : holdTime),
                             key: key ?? Self.portalKey(title, icon))
        if let c = current {
            if let k = r.key, k == c.key { present(r) } else { queue.add(r); waitingChanged() }
        } else if gap {
            queue.add(r)
        } else {
            present(r)
        }
    }

    /// Portal's status pop-ups follow each other ("Sending to…" → "Sent to…",
    /// "Pair…" → "Paired") and stay out for up to 30 s, so the next one must replace the last.
    private static func portalKey(_ title: String, _ icon: String) -> String? {
        guard icon == "iphone" || icon == "exclamationmark.triangle" else { return nil }
        if ["Sending to ", "Sent to ", "Couldn't send to "].contains(where: title.hasPrefix) { return "portal-send" }
        if title.hasPrefix("Pair ") || title == "Paired" { return "portal-pair" }
        return nil
    }

    /// Nothing showing and nothing waiting (notifications go after our own pop-ups).
    var idle: Bool { current == nil && !gap && queue.count == 0 }

    private func present(_ r: ToastRequest) {
        current = r
        withAnimation(NotchMotion.spring(0.5, 0.66)) {   // a lively pop out of the notch
            NotchState.shared.toast = r.toast
        }
        if let sound = r.sound, !sound.isEmpty, let snd = NSSound(named: NSSound.Name(sound)) {
            snd.stop(); snd.play()
        }
        shown = 0; since = nil
        hideWork?.cancel()
        if NotchState.shared.hud == nil { runClock() }
    }

    // MARK: The clock

    private func runClock() {
        guard let c = current else { return }
        hideWork?.cancel()
        since = Date()
        let total = ToastQueue.hold(c.hold, waiting: queue.count + NotificationMirror.shared.waiting)
        let w = DispatchWorkItem { self.dismiss() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.2, total - shown), execute: w)
    }

    private func pauseClock() {
        guard let s = since else { return }
        shown += Date().timeIntervalSince(s)
        since = nil
        hideWork?.cancel()
    }

    /// More came in: the one that's out may have to go sooner.
    func waitingChanged() {
        guard since != nil else { return }
        pauseClock(); runClock()
    }

    private func close(_ animation: Animation) {
        hideWork?.cancel(); hideWork = nil
        coverTimer?.invalidate(); coverTimer = nil
        since = nil; current = nil
        withAnimation(animation) { NotchState.shared.toast = nil }
        guard !gap else { return }
        gap = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.gap = false
            self.showNext()
        }
    }

    private func showNext() {
        guard current == nil else { return }
        if Prefs.shared.notchHidden { queue = ToastQueue(); return }
        if let r = queue.next() { present(r) } else { NotificationMirror.shared.pump() }
    }

    // MARK: Headphones card
    //
    // When AirPods connect, macOS drops its own "Connected" banner (a
    // MenuBarAgent window, ~352×152) right under the notch. We show a bigger
    // card in the same spot, lift the island above the banner's window layer,
    // and hold the card until the banner has gone — so ours is the one you see.
    private var lastCard: (name: String, at: Date)?
    private var coverTimer: Timer?

    func showDeviceCard(name: String, symbol: String) {
        guard !Prefs.shared.notchHidden else { return }     // hidden island: macOS's own banner stays
        // The Bluetooth connect and the audio-output switch both call this.
        if let last = lastCard, last.name == name, Date().timeIntervalSince(last.at) < 8 { return }
        lastCard = (name, Date())
        let parts = DeviceBattery.parts(forAudioDevice: name)
        let id = UUID()
        // The card can't wait (it covers macOS's banner), so whatever is out
        // goes back in line, without its sound.
        if var c = current, !c.toast.card {
            pauseClock()
            c.hold -= shown
            if c.hold > 0.8 { c.hold = max(2, c.hold); c.sound = nil; queue.putBack(c) }
        }
        let toast = ToastState(title: name, subtitle: DeviceBattery.summary(parts, connected: true),
                               icon: "device:" + symbol, badge: nil, card: true,
                               battery: parts, volume: Self.outputVolume(for: name), id: id)
        current = ToastRequest(toast: toast, hold: 3.5, key: "device|" + name)
        since = nil
        withAnimation(NotchMotion.spring(0.5, 0.72)) { NotchState.shared.toast = toast }
        // Buds report their levels a moment after connecting — refresh.
        for delay in [0.8, 2.0, 3.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard var t = NotchState.shared.toast, t.id == id else { return }
                let fresh = DeviceBattery.parts(forAudioDevice: name)
                let vol = Self.outputVolume(for: name) ?? t.volume
                guard (fresh != t.battery && !fresh.isEmpty) || vol != t.volume else { return }
                if !fresh.isEmpty { t.battery = fresh }
                t.volume = vol
                t.subtitle = DeviceBattery.summary(t.battery, connected: true)
                withAnimation(.easeInOut(duration: 0.25)) { NotchState.shared.toast = t }
            }
        }
        hideWork?.cancel(); hideWork = nil
        coverTimer?.invalidate()
        var age: TimeInterval = 0, lastTick = Date()     // age stands still while the volume pill covers the card
        var lastSeen = Date()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard NotchState.shared.toast?.id == id else { timer.invalidate(); return }   // replaced/dismissed
            if Self.systemBannerVisible() {
                lastSeen = Date()
                BannerDismisser.shared.dismissNow()
            }
            if NotchState.shared.hud == nil { age += Date().timeIntervalSince(lastTick) }
            lastTick = Date()
            // At least 3.5s, longer only if the macOS banner is somehow still up; never past 10s.
            if (age > 3.5 && Date().timeIntervalSince(lastSeen) > 0.3) || age > 10 {
                timer.invalidate()
                self.dismiss()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        coverTimer = t
    }

    /// The output level, once the default output IS these headphones (the
    /// Bluetooth connect can beat the output switch; the refreshes catch up).
    /// Reads VolumeControl's cached snapshot: no CoreAudio call on main.
    static func outputVolume(for name: String) -> Double? {
        let v = SystemHUD.shared.volume
        guard v.isHeadphones else { return nil }
        let out = v.deviceName
        guard out == name || out.contains(name) || name.contains(out) else { return nil }
        return v.muted ? 0 : max(0, min(1, v.volume))
    }

    /// Is macOS's own system banner (a MenuBarAgent window above the menu-bar
    /// layer) on screen right now?
    static func systemBannerVisible() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains {
            let b = $0[kCGWindowBounds as String] as? [String: Any]
            return ($0[kCGWindowOwnerName as String] as? String) == "MenuBarAgent"
                && (($0[kCGWindowLayer as String] as? Int) ?? 0) >= 100
                && ((b?["Height"] as? Double) ?? 0) > 60
                && ((b?["X"] as? Double) ?? -1e5) > -1000          // not one we already moved away
        }
    }

    func dismiss() { close(NotchMotion.collapse) }

    /// A click on a pop-up: Claude/Codex open their app; everything else
    /// just tucks away (the next click opens the island).
    func clicked() {
        if NotchState.shared.toast?.opensOnClick == true { activate() } else { dismissQuickly() }
    }

    /// Clicked away: a quick, snappy tuck back into the notch.
    func dismissQuickly() { close(NotchMotion.spring(0.24, 0.92)) }

    /// Clicking the toast jumps to the app it's about (Claude, Codex, …).
    func activate() {
        if let id = NotchState.shared.toast?.openBundle, let app = Self.appURL(id) {
            NSWorkspace.shared.openApplication(at: app, configuration: .init())
        }
        dismiss()
    }

    /// Real app icons for "app:<bundle id>", cached.
    private static var iconCache: [String: NSImage?] = [:]   // nil = looked, none (don't re-search every render)
    static func appIcon(_ ref: String) -> NSImage? {
        if let hit = iconCache[ref] { return hit }
        guard let url = appURL(ref) else { iconCache[ref] = .some(nil); return nil }
        let lazy = NSWorkspace.shared.icon(forFile: url.path)
        // Workspace icons draw lazily, and SwiftUI rendered them blank — so
        // rasterize once into a plain bitmap at a crisp size.
        let px = 96
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        lazy.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: NSSize(width: 32, height: 32))
        img.addRepresentation(rep)
        iconCache[ref] = img
        return img
    }

    /// A bundle id, or a path to an .app.
    static func appURL(_ ref: String) -> URL? {
        if ref.hasPrefix("/") {
            return FileManager.default.fileExists(atPath: ref) ? URL(fileURLWithPath: ref) : nil
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: ref)
    }
}

// MARK: - Claude logo

/// Claude's mark: a coral burst of rounded rays, drawn as vectors so it's
/// crisp at any size.
struct ClaudeBurst: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        let rays = 12
        for i in 0..<rays {
            let a = Double(i) / Double(rays) * 2 * .pi + .pi / 12
            let len = r * (i % 2 == 0 ? 1.0 : 0.78)
            let w = r * 0.17
            let tip = CGPoint(x: c.x + CGFloat(cos(a)) * len, y: c.y + CGFloat(sin(a)) * len)
            let base = CGPoint(x: c.x + CGFloat(cos(a)) * r * 0.12, y: c.y + CGFloat(sin(a)) * r * 0.12)
            var ray = Path()
            ray.move(to: base); ray.addLine(to: tip)
            p.addPath(ray.strokedPath(StrokeStyle(lineWidth: w, lineCap: .round)))
        }
        return p
    }
}

private let claudeCoral = Color(red: 0.85, green: 0.47, blue: 0.34)

private struct ToastIcon: View {
    let icon: String
    var body: some View {
        if icon.hasPrefix("device:") {
            // Hardware (AirPods, Beats…): a big, crisp glyph, no tile — like
            // the iPhone's connection pop-up. Optional tint: "device:wifi#34C759".
            let parts = String(icon.dropFirst(7)).split(separator: "#", maxSplits: 1).map(String.init)
            Image(systemName: parts.first ?? "bell.fill")
                .font(.system(size: 26, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(parts.count > 1 ? Color(hex: parts[1]) : .ink)
                .frame(width: 38, height: 38)
        } else if icon.hasPrefix("app:"), let img = Toasts.appIcon(String(icon.dropFirst(4))) {
            // The app's own icon already has its shape and depth.
            Image(nsImage: img).resizable().interpolation(.high)
                .frame(width: 32, height: 32)
                .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
        } else {
            tile
        }
    }

    private var tile: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.16), Color(white: 0.09)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
            if icon == "claude" {
                ClaudeBurst().fill(claudeCoral).padding(6)
            } else {
                Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
            }
        }
        .frame(width: 30, height: 30)
    }
}

// MARK: - The toast as the island

/// Pops out of the notch: the island widens and drops into a pill holding
/// the logo, a title and a subtitle — like an iPhone Live Activity alert.
struct ToastIslandContent: View {
    let toast: ToastState
    let notchHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: notchHeight)          // the hardware notch
            if toast.card {
                DeviceCardView(toast: toast).id(toast.id)
                    .frame(maxHeight: .infinity)
            } else {
                row
                    .padding(.horizontal, 16)
                    .frame(maxHeight: .infinity)
            }
        }
        .overlay { if !NotchMotion.reduced { Sheen().id(toast.id).allowsHitTesting(false) } }
    }

    /// Each element enters on its own beat — logo pops with a twist, title
    /// and message rise out of a blur one after the other, the check bounces
    /// in last. `.id` gives every new pop-up a fresh run of the choreography.
    var row: some View { ToastRowView(toast: toast).id(toast.id) }
}

private struct ToastRowView: View {
    let toast: ToastState
    @StateObject private var go = AppearTrigger()

    var body: some View {
        HStack(spacing: 11) {
            ToastIcon(icon: toast.icon)
                .modifier(IconPop(go: go.fired))
            VStack(alignment: .leading, spacing: 1.5) {
                Text(toast.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.ink)
                    .lineLimit(1)
                    .modifier(Rise(delay: 0.12, go: go.fired))
                if !toast.subtitle.isEmpty {
                    Text(toast.subtitle)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.ink.opacity(toast.tall ? 0.72 : 0.55))
                        .lineLimit(toast.tall ? 2 : 1)
                        .truncationMode(.middle)
                        .modifier(Rise(delay: 0.2, go: go.fired))
                }
            }
            Spacer(minLength: 6)
            if toast.badge == "check" {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.black, Color(red: 0.2, green: 0.82, blue: 0.4))
                    .modifier(CheckPop(go: go.fired))
            }
        }
        .onAppear { DispatchQueue.main.async { go.fired = true } }
    }
}

/// Fires once, right after the view appears — keyframe animations are
/// started by a trigger change (a "play once" without one never runs).
final class AppearTrigger: ObservableObject { @Published var fired = false }

private struct Pop {
    var scale: CGFloat = 0.25
    var angle: Double = -14
    var opacity: Double = 0
}

/// The logo pops in with a twist. (All of these: just a short fade with Reduce Motion.)
private struct IconPop: ViewModifier {
    let go: Bool
    func body(content: Content) -> some View {
        if NotchMotion.reduced { content.modifier(FadeIn(go: go)) } else {
            content.keyframeAnimator(initialValue: Pop(), trigger: go) { v, p in
                v.scaleEffect(go ? p.scale : 0.25)
                    .rotationEffect(.degrees(go ? p.angle : -14))
                    .opacity(go ? p.opacity : 0)
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    LinearKeyframe(0.25, duration: 0.06)
                    SpringKeyframe(1.18, duration: 0.24, spring: .snappy)
                    SpringKeyframe(1.0, duration: 0.3, spring: .bouncy)
                }
                KeyframeTrack(\.angle) {
                    LinearKeyframe(-14, duration: 0.06)
                    SpringKeyframe(4, duration: 0.24)
                    SpringKeyframe(0, duration: 0.3)
                }
                KeyframeTrack(\.opacity) {
                    LinearKeyframe(0, duration: 0.06)
                    LinearKeyframe(1, duration: 0.14)
                }
            }
        }
    }
}

/// The check bounces in last.
private struct CheckPop: ViewModifier {
    let go: Bool
    func body(content: Content) -> some View {
        if NotchMotion.reduced { content.modifier(FadeIn(go: go)) } else {
            content.keyframeAnimator(initialValue: Pop(scale: 0, angle: 0), trigger: go) { v, p in
                v.scaleEffect(go ? p.scale : 0).opacity(go ? p.opacity : 0)
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    LinearKeyframe(0, duration: 0.3)
                    SpringKeyframe(1.3, duration: 0.2, spring: .snappy)
                    SpringKeyframe(1.0, duration: 0.3, spring: .bouncy)
                }
                KeyframeTrack(\.opacity) {
                    LinearKeyframe(0, duration: 0.3)
                    LinearKeyframe(1, duration: 0.1)
                }
            }
        }
    }
}

private struct FadeIn: ViewModifier {
    let go: Bool
    func body(content: Content) -> some View {
        content.opacity(go ? 1 : 0).animation(.easeOut(duration: 0.15), value: go)
    }
}

/// Rise out of a blur after `delay`.
private struct Rise: ViewModifier {
    let delay: Double
    let go: Bool
    struct V { var y: CGFloat = 9; var blur: CGFloat = 6; var opacity: Double = 0 }
    func body(content: Content) -> some View {
        if NotchMotion.reduced { content.modifier(FadeIn(go: go)) } else {
            content.keyframeAnimator(initialValue: V(), trigger: go) { v, p in
                v.offset(y: go ? p.y : 9).blur(radius: go ? p.blur : 6).opacity(go ? p.opacity : 0)
            } keyframes: { _ in
                KeyframeTrack(\.y) {
                    LinearKeyframe(9, duration: delay)
                    SpringKeyframe(0, duration: 0.42, spring: .smooth)
                }
                KeyframeTrack(\.blur) {
                    LinearKeyframe(6, duration: delay)
                    CubicKeyframe(0, duration: 0.3)
                }
                KeyframeTrack(\.opacity) {
                    LinearKeyframe(0, duration: delay)
                    CubicKeyframe(1, duration: 0.25)
                }
            }
        }
    }
}

/// One soft highlight that sweeps across the pill as it lands.
private struct Sheen: View {
    @StateObject private var go = AppearTrigger()
    var body: some View {
        GeometryReader { g in
            LinearGradient(colors: [.clear, .white.opacity(0.11), .clear],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: g.size.width * 0.35)
                .rotationEffect(.degrees(14))
                .keyframeAnimator(initialValue: CGFloat(-0.5), trigger: go.fired) { v, x in
                    v.offset(x: (go.fired ? x : -0.5) * g.size.width)
                } keyframes: { _ in
                    LinearKeyframe(-0.5, duration: 0.18)
                    CubicKeyframe(1.3, duration: 0.75)
                }
        }
        .clipped()
        .onAppear { DispatchQueue.main.async { go.fired = true } }
    }
}

extension Color {
    /// "34C759" → Color.
    init(hex: String) {
        let v = UInt64(hex, radix: 16) ?? 0xFFFFFF
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }
}

// The headphones pop-up: same size as the others, with a battery reading
// per part (left, right, case) where the message line would be.
private struct DeviceCardView: View {
    let toast: ToastState
    @StateObject private var go = AppearTrigger()

    var body: some View {
        HStack(spacing: 11) {
            ToastIcon(icon: toast.icon)
                .scaleEffect(go.fired || NotchMotion.reduced ? 1 : 0.4)
                .opacity(go.fired ? 1 : 0)
                .animation(.spring(response: 0.45, dampingFraction: 0.6), value: go.fired)
            VStack(alignment: .leading, spacing: 3) {
                Text(toast.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                if toast.battery.isEmpty {
                    Text("Connected")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.ink.opacity(0.55))
                } else {
                    HStack(spacing: 9) {
                        ForEach(toast.battery, id: \.label) { BatteryChip(part: $0) }
                    }
                }
                if let v = toast.volume { VolumeChip(level: v).transition(.opacity) }
            }
            .modifier(Rise(delay: 0.1, go: go.fired))
            Spacer(minLength: 0)
        }
        .foregroundColor(.ink)
        .padding(.horizontal, 16)
        .onAppear { DispatchQueue.main.async { go.fired = true } }
    }
}

/// Output volume on the headphones card: a speaker glyph, a short bar, the number.
private struct VolumeChip: View {
    let level: Double
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: level <= 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.ink.opacity(0.7))
                .frame(width: 13)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.ink.opacity(0.18))
                Capsule().fill(Color.ink.opacity(0.85))
                    .frame(width: 54 * CGFloat(level))
            }
            .frame(width: 54, height: 3.5)
            Text("\(Int((level * 100).rounded()))")
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundColor(.ink.opacity(0.85))
        }
        .help("Volume")
    }
}

private struct BatteryChip: View {
    let part: BatteryPart
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: part.symbol)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundColor(.ink.opacity(0.7))
            Text("\(part.percent)%")
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundColor(part.percent <= 20 ? Color(red: 1, green: 0.35, blue: 0.3)
                                                    : Color(red: 0.3, green: 0.86, blue: 0.45))
        }
        .help(part.label)
    }
}

// MARK: - Hiding macOS's own "Connected" banner

/// macOS's AirPods banner is a MenuBarAgent window with the accessibility
/// identifier "smart-routing-system-banner". It has no close action, but
/// Accessibility (which My Notch already has) can move it — so it goes off
/// screen the moment it appears, and our pop-up is the one you see.
final class BannerDismisser {
    static let shared = BannerDismisser()
    private let queue = DispatchQueue(label: "MyNotch.banner-dismiss")
    private var busy = false        // queue only

    func dismissNow() {
        queue.async { [self] in
            guard !busy else { return }
            busy = true
            defer { busy = false }
            moveAway()
        }
    }

    private func moveAway() {
        guard AXIsProcessTrusted(),
              let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first
        else { return }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var w: AnyObject?
        AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &w)
        for win in (w as? [AXUIElement]) ?? [] {
            var ident: AnyObject?
            AXUIElementCopyAttributeValue(win, kAXIdentifierAttribute as CFString, &ident)
            guard (ident as? String) == "smart-routing-system-banner" else { continue }
            var off = CGPoint(x: -10000, y: -10000)
            if let v = AXValueCreate(.cgPoint, &off) {
                AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, v)
            }
        }
    }
}
