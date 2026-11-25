import SwiftUI
import AppKit
import Combine

// MARK: - Look (Dark / Light / Liquid Glass)
//
// Every island colour goes through here. Two halves:
//  • `Color.ink` / `Color.inkInverse` / `Color.surface` are DYNAMIC colours
//    that follow the SwiftUI colour scheme of wherever they're drawn. The
//    collapsed island always draws in `.dark` (it must stay black to merge
//    with the hardware notch); the open panel draws in `Theme.scheme`.
//  • `Theme.panelFill` is the open panel's background: black, near-white, or
//    clear (Liquid Glass, with the glass drawn behind by `ThemedPanelFill`).

enum Look: String, CaseIterable, Identifiable {
    case dark, light, glass
    var id: String { rawValue }
    var title: String {
        switch self {
        case .dark: return "Dark"
        case .light: return "Light"
        case .glass: return "Glass"
        }
    }
}

final class Theme: ObservableObject {
    static let shared = Theme()
    @Published var look: Look

    private init() {
        // MYNOTCH_LOOK=dark|light|glass previews a look without saving it
        // (screenshot testing; the real app shares these defaults).
        if let s = ProcessInfo.processInfo.environment["MYNOTCH_LOOK"], let l = Look(rawValue: s) {
            look = l
        } else {
            look = Look(rawValue: UserDefaults.standard.string(forKey: "prefLook") ?? "") ?? .dark
        }
    }

    /// Colour scheme the open panel draws in. Glass keeps white ink.
    var scheme: ColorScheme { look == .light ? .light : .dark }

    /// Opaque background of the open panel and its tabs' content.
    static var panelFill: Color {
        switch shared.look {
        case .dark:  return .black
        case .light: return Color(white: 0.965)
        case .glass: return .clear
        }
    }
}

private func dynamicColor(dark: NSColor, light: NSColor) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? light : dark
    })
}

extension ShapeStyle where Self == Color {
    /// Text and glyph colour: white on black/glass, near-black on light.
    static var ink: Color { dynamicColor(dark: .white, light: NSColor(white: 0.08, alpha: 1)) }
    /// The opposite of `ink`, for text on an `ink`-filled chip.
    static var inkInverse: Color { dynamicColor(dark: .black, light: .white) }
    /// Solid ground of a surface (black / near-white) for washes and pills.
    static var surface: Color { dynamicColor(dark: .black, light: NSColor(white: 0.965, alpha: 1)) }
}

// MARK: - Panel background

/// Fills `shape` with the open panel's look. Glass uses the system's Liquid
/// Glass on macOS 26+, else a behind-window HUD material, plus a light dark
/// tint so white text stays legible over any wallpaper.
struct ThemedPanelFill<S: Shape>: View {
    let shape: S
    @ObservedObject private var theme = Theme.shared

    var body: some View {
        switch theme.look {
        case .dark:  shape.fill(Color.black)
        case .light: shape.fill(Color(white: 0.965))
        case .glass:
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(.regular.tint(Color.black.opacity(0.32)), in: shape)
            } else {
                VisualEffectBackground()
                    .clipShape(shape)
                    .overlay(shape.fill(Color.black.opacity(0.28)))
            }
        }
    }
}

/// NSVisualEffectView sampling what's behind the window (pre-macOS 26 glass).
struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// A pill/capsule popped over the open panel (HUD, toast) in the current look.
struct ThemedPill: View {
    @ObservedObject private var theme = Theme.shared
    var body: some View {
        ThemedPanelFill(shape: Capsule())
            .overlay(Capsule().strokeBorder(Color.ink.opacity(theme.look == .light ? 0.1 : 0.14), lineWidth: 0.7))
    }
}

// MARK: - Settings: Look picker

/// iOS-style segmented control in a glass card: Dark / Light / Glass.
struct LookPicker: View {
    @ObservedObject private var prefs = Prefs.shared
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .fill(LinearGradient(colors: [Color.indigo, Color.indigo.opacity(0.78)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 20, height: 20)
                .overlay(Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 10, weight: .semibold)).foregroundColor(.white))
            Text("Look")
                .font(.system(size: 11.5))
                .foregroundColor(.ink.opacity(0.92))
            Spacer()
            HStack(spacing: 0) {
                ForEach(Look.allCases) { look in
                    let on = prefs.look == look.rawValue
                    Button {
                        guard !on else { return }
                        withAnimation(NotchMotion.tab) { prefs.look = look.rawValue }
                    } label: {
                        Text(look.title)
                            .font(.system(size: 10.5, weight: on ? .semibold : .medium))
                            .foregroundColor(.ink.opacity(on ? 1 : 0.55))
                            .frame(width: 50, height: 20)
                            .background {
                                if on {
                                    Capsule().fill(Color.clear)
                                        .darkGlass(Capsule(), intensity: 0.9)
                                        .matchedGeometryEffect(id: "lookPill", in: ns)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressStyle(scale: 0.94))
                }
            }
            .padding(2)
            .background(Capsule().fill(Color.ink.opacity(0.07)))
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .glassCard()
    }
}
