import SwiftUI

// The notch's gear tab: the switches people flip most, and the way to the rest
// (SettingsWindow.swift).
struct SettingsPanel: View {
    @ObservedObject private var settings = Prefs.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("My Notch").font(.islandHero).accessibilityAddTraits(.isHeader)
                Spacer()
                PillButton(title: "All Settings") {
                    withAnimation(NotchMotion.collapse) { NotchState.shared.expanded = false }
                    SettingsWindowController.shared.show()
                }
            }
            .padding(.bottom, 8)
            row("Music", "music.note", $settings.musicIsland)
            row("Volume and brightness", "speaker.wave.2.fill", $settings.systemHUD)
            row("Notifications", "bell.fill", $settings.notificationsInNotch)
            row("Portal", "iphone.radiowaves.left.and.right", $settings.portal)
            Spacer(minLength: 0)
        }
    }

    private func row(_ title: String, _ symbol: String, _ value: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(title).font(.islandLabel)
            Spacer()
            Toggle(title, isOn: value).toggleStyle(IslandSwitchStyle()).labelsHidden()
        }
        .frame(height: 40)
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
