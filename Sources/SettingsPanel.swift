import SwiftUI

// The notch's gear tab: a compact card that opens the Settings window
// (SettingsWindow.swift), plus the most-used switches.
struct SettingsPanel: View {
    @ObservedObject private var settings = Prefs.shared

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var body: some View {
        ZStack {
            Theme.panelFill
            ScrollView(showsIndicators: false) {
                VStack(spacing: 10) {
                    header
                    // The few switches people flip most; everything else is in the Settings window.
                    card {
                        row("Music in the Notch", "music.note", .pink, $settings.musicIsland)
                        separator
                        row("Volume & Brightness in Notch", "speaker.wave.2.fill", .purple, $settings.systemHUD)
                        separator
                        row("Notifications in Notch", "bell.badge.fill", .red, $settings.notificationsInNotch)
                        separator
                        row("iPhone Portal", "iphone.radiowaves.left.and.right", .cyan, $settings.portal)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 4)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 11) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 34, height: 34)
                .shadow(color: .black.opacity(0.5), radius: 3, y: 2)
            VStack(alignment: .leading, spacing: 1) {
                Text("My Notch")
                    .font(.system(size: 13, weight: .semibold))
                Text("Version \(version)")
                    .font(.system(size: 10))
                    .foregroundColor(.ink.opacity(0.45))
            }
            Spacer()
            GlassPillButton(title: "Open Settings\u{2026}", symbol: "gearshape.fill") {
                withAnimation(NotchMotion.collapse) { NotchState.shared.expanded = false }
                SettingsWindowController.shared.show()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .glassCard()
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 0) { content() }
            .padding(.horizontal, 12).padding(.vertical, 3)
            .glassCard()
    }

    // Hairline that starts after the icon tile, like iOS.
    private var separator: some View {
        Rectangle().fill(Color.ink.opacity(0.08)).frame(height: 0.5)
            .padding(.leading, 30)
    }

    private func tile(_ symbol: String, _ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
            .fill(LinearGradient(colors: [color, color.opacity(0.78)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
            .frame(width: 20, height: 20)
            .overlay(Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white))
    }

    private func row(_ title: String, _ symbol: String, _ color: Color, _ value: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            tile(symbol, color)
            Text(title)
                .font(.system(size: 11.5))
                .foregroundColor(.ink.opacity(0.92))
            Spacer()
            Toggle(title, isOn: value)
                .toggleStyle(IslandSwitchStyle())
                .labelsHidden()
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// Publishes whether Accessibility is granted, so Settings updates live.
final class HUDStatus: ObservableObject {
    static let shared = HUDStatus()
    @Published var trusted = AXIsProcessTrusted()
    private init() {
        // Coming back from System Settings counts too: with the volume pill off nothing else looks.
        for n in [.systemHUDChanged, NSApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                let now = AXIsProcessTrusted()
                if self?.trusted != now { self?.trusted = now }
            }
        }
    }
}
