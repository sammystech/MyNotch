import SwiftUI
import AppKit

// MARK: - Motion

// One motion language for the whole notch, tuned to feel like the iPhone's
// Dynamic Island: a soft spring with just a hint of overshoot on the morph,
// quicker and tighter for small feedback.
enum NotchMotion {
    /// System Settings → Accessibility → Reduce Motion: everything becomes a
    /// short fade or ease, with no bounce, scaling or blur.
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static func spring(_ response: Double, _ damping: Double) -> Animation {
        reduced ? .easeOut(duration: 0.16) : .spring(response: response, dampingFraction: damping)
    }

    /// Open / close / resize morph of the black shape.
    static var morph: Animation { spring(0.44, 0.78) }
    /// The panel opening (hover onto files, click, drag-to-shelf). Measured
    /// against Canopy at 60 fps: it springs out with ~6% overshoot and
    /// settles in about half a second, a livelier pop than `morph`.
    static var open: Animation { spring(0.42, 0.68) }
    /// Closing back into the notch: no overshoot.
    static var collapse: Animation { spring(0.38, 0.9) }
    /// Hover "peek" and other small nudges.
    static var nudge: Animation { spring(0.3, 0.7) }
    /// Switching tabs, sliding the selection pill.
    static var tab: Animation { spring(0.34, 0.84) }
    /// Button presses.
    static var press: Animation { spring(0.22, 0.62) }
}

// Content blooms out of the island: it scales up from the top edge and
// sharpens from a blur, the way the iPhone island's content materializes as
// the shape grows. Leaves quickly so the shape's collapse reads first.
struct BloomModifier: ViewModifier {
    let progress: CGFloat   // 0 = hidden, 1 = shown
    func body(content: Content) -> some View {
        content
            .opacity(Double(progress))
            .scaleEffect(NotchMotion.reduced ? 1 : 0.9 + 0.1 * progress, anchor: .top)
            .blur(radius: NotchMotion.reduced ? 0 : (1 - progress) * 8)
    }
}

extension AnyTransition {
    static var bloom: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: BloomModifier(progress: 0), identity: BloomModifier(progress: 1))
                .animation(NotchMotion.morph.delay(0.05)),
            removal: .modifier(active: BloomModifier(progress: 0), identity: BloomModifier(progress: 1))
                .animation(.easeOut(duration: 0.14))
        )
    }
    /// Tab-to-tab swap: a short blur cross-dissolve.
    static var swap: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: SwapModifier(progress: 0), identity: SwapModifier(progress: 1)),
            removal: .modifier(active: SwapModifier(progress: 0), identity: SwapModifier(progress: 1))
        )
    }
}

struct SwapModifier: ViewModifier {
    let progress: CGFloat
    func body(content: Content) -> some View {
        content
            .opacity(Double(progress))
            .scaleEffect(NotchMotion.reduced ? 1 : 0.97 + 0.03 * progress)
            .blur(radius: NotchMotion.reduced ? 0 : (1 - progress) * 6)
    }
}

// MARK: - Type, greys and fills
//
// The whole app is drawn from this: four text sizes, three strengths of ink
// and two flat fills, straight on black like the iPhone's Dynamic Island.
// No bevels, sheens, strokes or tinted boxes. Colour is only ever content:
// album art, a calendar's colour, battery state, the green of a switch.

extension Font {
    static let islandHero = Font.system(size: 22, weight: .semibold)       // the day, the temperature
    static let islandTitle = Font.system(size: 15, weight: .semibold)      // a song, an event
    static let islandBody = Font.system(size: 13)
    static let islandLabel = Font.system(size: 13, weight: .medium)        // rows, buttons
    static let islandCaption = Font.system(size: 11, weight: .medium)      // times, file names; never smaller
}

extension ShapeStyle where Self == Color {
    /// Supporting text (7:1 on black).
    static var ink2: Color { Color.ink.opacity(0.62) }
    /// Resting: tabs that aren't open, the gear, lyrics still to come (5:1).
    static var ink3: Color { Color.ink.opacity(0.5) }
    /// Ground of a button, a drop zone or a group of rows.
    static var fill: Color { Color.ink.opacity(0.12) }
    /// Solid ground of something that opens over other content.
    static var menu: Color { Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? .white : NSColor(white: 0.14, alpha: 1) }) }
    /// Empty part of a bar.
    static var track: Color { Color.ink.opacity(0.24) }
}

extension View {
    /// Groups rows on a flat, slightly raised ground (white in the Light look).
    func card(radius: CGFloat = 14) -> some View { modifier(CardModifier(radius: radius)) }

    /// Fades the bottom of a scrolling list, so rows don't end in a hard cut.
    func fadesOut(_ height: CGFloat = 18) -> some View {
        mask(VStack(spacing: 0) {
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: height)
        })
    }
}

private struct CardModifier: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.background(RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(scheme == .light ? Color.white : Color.white.opacity(0.09)))
    }
}

// MARK: - Haptics

/// Trackpad feedback: one small tick a beat after a click, and nothing on
/// hover (both were tried; only this felt right). Follows Settings → Haptic
/// Feedback. (Force Touch trackpads only; a no-op on a mouse.)
enum Haptics {
    typealias Pattern = NSHapticFeedbackManager.FeedbackPattern
    private static let log = ProcessInfo.processInfo.environment["MYNOTCH_HAPTICLOG"] == "1"
    private static func note(_ s: String) {
        if log { FileHandle.standardError.write(String(format: "HAPTIC %.3f %@\n", CACurrentMediaTime(), s).data(using: .utf8)!) }
    }

    /// How long after you LET GO the confirmation starts. Firing on the
    /// press itself landed on top of the trackpad's own click and felt like
    /// a double-click; this way the click is the click, and the rumble a
    /// beat later is the "got it". (Release + 0.4s ≈ half a second after
    /// you pressed.)
    static let afterRelease: Double = 0.4

    /// One small tick — just a quiet "got it", not a rumble.
    private static let rumble: [(at: Double, pattern: Pattern)] = [
        (0.00, .generic),
    ]
    private static var pending: [DispatchWorkItem] = []

    /// Confirm a click. A new click restarts the rumble rather than
    /// stacking two on top of each other.
    static func confirm(after delay: Double = afterRelease) {
        guard Prefs.shared.haptics else { return }
        pending.forEach { $0.cancel() }
        pending = rumble.map { step in
            let w = DispatchWorkItem {
                note("tick +\(step.at)")
                NSHapticFeedbackManager.defaultPerformer.perform(step.pattern, performanceTime: .now)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + step.at, execute: w)
            return w
        }
        note("confirm scheduled")
    }
}

// MARK: - Buttons

/// Brightens under the pointer (to the eye only, never a tick), squishes
/// while pressed, springs back.
struct PressStyle: ButtonStyle {
    var scale: CGFloat = 0.86
    func makeBody(configuration: Configuration) -> some View { Pressable(configuration: configuration, scale: scale) }

    private struct Pressable: View {
        let configuration: Configuration
        let scale: CGFloat
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !NotchMotion.reduced ? scale : 1)
                .brightness(enabled && (hovering || configuration.isPressed) ? (scheme == .light ? -0.12 : 0.18) : 0)
                .animation(NotchMotion.press, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = $0 }
                // Every button in the island uses this style, so this one spot
                // gives all of them the click confirmation — on RELEASE.
                .onChange(of: configuration.isPressed) { was, now in
                    if was && !now { Haptics.confirm() }
                }
        }
    }
}

/// Small capsule button ("Join", "Allow", "Undo"…).
struct PillButton: View {
    let title: String
    var symbol: String? = nil
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .semibold)) }
                Text(title).font(.islandLabel)
            }
            .foregroundColor(prominent ? .inkInverse : .ink)
            .padding(.horizontal, 13).frame(height: 26)
            .background(Capsule().fill(prominent ? Color.ink : Color.fill))
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle(scale: 0.94))
    }
}

/// Glyph, one line, maybe a button: an empty tab, or one that needs access.
struct EmptyState<Action: View>: View {
    let symbol: String
    let title: String
    @ViewBuilder var action: Action

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .regular))
                .foregroundColor(.ink3)
                .accessibilityHidden(true)
            Text(title).font(.islandLabel).foregroundColor(.ink2)
                .multilineTextAlignment(.center)
            action
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
extension EmptyState where Action == EmptyView {
    init(symbol: String, title: String) { self.init(symbol: symbol, title: title) { EmptyView() } }
}

// MARK: - iOS switch

/// An iOS-style switch: green track, white knob with a soft shadow, springy
/// throw. Replaces AppKit's mini switch, which looked out of place on black.
struct IslandSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        return ZStack(alignment: on ? .trailing : .leading) {
            Capsule()
                .fill(on ? Color(red: 0.19, green: 0.82, blue: 0.35) : Color.track)
            Circle()
                .fill(Color.white)
                .shadow(color: .black.opacity(0.2), radius: 1, x: 0, y: 0.5)
                .padding(2)
        }
        .frame(width: 38, height: 22)
        .contentShape(Capsule())
        .onTapGesture {        // fires on release
            Haptics.confirm()
            withAnimation(NotchMotion.spring(0.28, 0.72)) { configuration.isOn.toggle() }
        }
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

// MARK: - Album colour

extension NSImage {
    /// A vivid-but-readable accent sampled from the artwork, for tinting the
    /// island's EQ bars the way the iPhone tints them to the album.
    func accentColor() -> Color? {
        guard let cg = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let n = 12
        guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8,
                                  bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        let px = data.bindMemory(to: UInt8.self, capacity: n * n * 4)

        // Pick the most saturated reasonably-bright pixels, weighted — so a
        // mostly-beige cover with a red title still yields red, not beige.
        var r = 0.0, g = 0.0, b = 0.0, wsum = 0.0
        for i in 0..<(n * n) {
            let pr = Double(px[i * 4]) / 255, pg = Double(px[i * 4 + 1]) / 255, pb = Double(px[i * 4 + 2]) / 255
            let mx = max(pr, pg, pb), mn = min(pr, pg, pb)
            let sat = mx > 0 ? (mx - mn) / mx : 0
            let w = pow(sat, 2) * (mx > 0.25 ? 1 : 0.1) + 0.002
            r += pr * w; g += pg * w; b += pb * w; wsum += w
        }
        guard wsum > 0 else { return nil }
        let c = NSColor(srgbRed: r / wsum, green: g / wsum, blue: b / wsum, alpha: 1)
        // Lift it so it reads on pure black: keep the hue, push brightness up.
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
        c.usingColorSpace(.sRGB)?.getHue(&h, saturation: &s, brightness: &v, alpha: &a)
        if s < 0.12 { return Color.white }   // monochrome cover → white bars
        return Color(hue: Double(h), saturation: Double(min(0.75, max(0.4, s))),
                     brightness: Double(max(0.82, v)))
    }
}
