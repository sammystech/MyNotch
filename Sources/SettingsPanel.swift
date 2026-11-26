import SwiftUI

// iOS Settings, in the dark: inset-grouped glass cards, coloured squircle
// icon tiles, and iOS switches — all on pure black.
struct SettingsPanel: View {
    @ObservedObject private var settings = Prefs.shared
    @ObservedObject private var shelf = ShelfController.shared
    @ObservedObject private var portal = PortalReceiver.shared

    // Re-read when the tap comes up after access is granted.
    @ObservedObject private var hudStatus = HUDStatus.shared
    private var hudTrusted: Bool { hudStatus.trusted }

    @State private var hooksReady = HookInstaller.allInstalled
    @State private var hookMessage: String?

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var body: some View {
        ZStack {
            Theme.panelFill
            ScrollView(showsIndicators: false) {
                VStack(spacing: 10) {
                    header
                    LookPicker()

                    card {
                        row("Open at Login", "power", .gray, $settings.launchAtLogin)
                        separator
                        row("Haptic Feedback", "hand.tap.fill", .blue, $settings.haptics)
                        separator
                        HStack(spacing: 10) {
                            tile("display", .gray)
                            Text("Show Island On")
                                .font(.system(size: 11.5))
                                .foregroundColor(.ink.opacity(0.92))
                            Spacer()
                            Picker("", selection: $settings.islandScreen) {
                                ForEach(IslandScreen.choices, id: \.id) { Text($0.title).tag($0.id) }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .fixedSize()
                        }
                        .padding(.vertical, 6)
                    }

                    card {
                        row("Weather", "cloud.sun.fill", .cyan, $settings.weather)
                        if settings.weather {
                            separator
                            row("Big Weather Page", "rectangle.expand.vertical", .blue, $settings.weatherAltLayout)
                        }
                        separator
                        row("Focus in Notch", "moon.fill", .indigo, $settings.focusInNotch)
                        separator
                        row("Rounded Screen Corners", "rectangle.roundedbottom", .gray, $settings.roundedCorners)
                        Text("Focus is read from macOS's Focus files, which need Full Disk Access for My Notch (System Settings \u{203A} Privacy & Security). Without it the Focus symbol stays hidden.")
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.45))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 30).padding(.bottom, 6)
                    }

                    card {
                        row("Volume & Brightness in Notch", "speaker.wave.2.fill", .purple, $settings.systemHUD)
                        // Make the choice obvious: notch pill vs Apple's original popup.
                        if !settings.systemHUD || hudTrusted {
                            Text(settings.systemHUD
                                 ? "Volume and brightness show in the notch. Turn off to use Apple's original popups."
                                 : "Using Apple's original volume and brightness popups.")
                                .font(.system(size: 10))
                                .foregroundColor(.ink.opacity(0.45))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 30).padding(.bottom, 6)
                        }
                        if settings.systemHUD && !hudTrusted {
                            HStack(spacing: 8) {
                                Text("Needs Accessibility access to replace the macOS popups.")
                                    .font(.system(size: 10))
                                    .foregroundColor(.ink.opacity(0.5))
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                GlassPillButton(title: "Allow") {
                                    SystemHUD.shared.requestAccess()
                                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                        NSWorkspace.shared.open(u)
                                    }
                                }
                            }
                            .padding(.leading, 30).padding(.bottom, 6)
                        }
                        separator
                        row("Install Updates Automatically", "arrow.triangle.2.circlepath", .green, $settings.autoUpdate)
                    }

                    card {
                        row("Device & Wi-Fi Alerts", "cable.connector", .blue, $settings.deviceAlerts)
                        separator
                        row("Listening Mode Alerts", "beats.headphones", .teal, $settings.listeningModeAlerts)
                        separator
                        row("Notifications in Notch", "bell.badge.fill", .red, $settings.notificationsInNotch)
                        if settings.notificationsInNotch {
                            separator
                            row("Hide Corner Banners", "rectangle.badge.xmark", .gray, $settings.hideSystemBanners)
                        }
                        separator
                        row("Claude Code Pop-ups", "sparkle", Color(red: 0.85, green: 0.47, blue: 0.34), $settings.claudePopups)
                        separator
                        row("Codex Pop-ups", "chevron.left.forwardslash.chevron.right", .indigo, $settings.codexPopups)
                        if !hooksReady {
                            HStack(spacing: 8) {
                                Text(hookMessage ?? "One-time setup so Claude Code and Codex can pop up here when they finish.")
                                    .font(.system(size: 10))
                                    .foregroundColor(.ink.opacity(0.5))
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                GlassPillButton(title: "Set Up") {
                                    hookMessage = HookInstaller.install()
                                    hooksReady = HookInstaller.allInstalled
                                }
                            }
                            .padding(.leading, 30).padding(.bottom, 6)
                        }
                        Text("Pop-ups from the notch when you plug something in, a Bluetooth device connects, Wi-Fi drops, or a conversation finishes.")
                            .font(.system(size: 10))
                            .foregroundColor(.ink.opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 30).padding(.bottom, 6)
                    }

                    card {
                        row("Music in the Notch", "music.note", .pink, $settings.musicIsland)
                        separator
                        row("Music on Lock Screen", "lock.fill", .blue, $settings.lockScreenMusic)
                        if settings.lockScreenMusic {
                            separator
                            row("Full-Screen Album Art on Lock Screen", "photo.fill", .purple, $settings.lockScreenFullArt)
                        }
                        separator
                        row("Lyrics", "quote.bubble.fill", .indigo, $settings.lyrics)
                        separator
                        row("Real Audio Visualizer", "waveform.path", .pink, $settings.realVisualizer)
                        separator
                        row("Vinyl Record", "record.circle", .gray, $settings.vinyl)
                        if settings.vinyl {
                            separator
                            row("Scratch Sound", "waveform", .orange, $settings.scratchSound)
                        }
                    }

                    card {
                        row("Open Tray on Hover", "tray.full.fill", .teal, $settings.shelfAutoOpen)
                        separator
                        HStack(spacing: 10) {
                            tile("doc.on.doc.fill", .indigo)
                            Text(shelf.items.isEmpty ? "Tray is empty"
                                 : "^[\(shelf.items.count) file](inflect: true) in the tray")
                                .font(.system(size: 11.5))
                                .foregroundColor(.ink.opacity(0.9))
                            Spacer()
                            Button("Empty") { shelf.clear() }
                                .buttonStyle(PressStyle(scale: 0.92))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Color(red: 1, green: 0.42, blue: 0.4)
                                    .opacity(shelf.items.isEmpty ? 0.3 : 1))
                                .disabled(shelf.items.isEmpty)
                        }
                        .padding(.vertical, 6)
                    }

                    card {
                        row("iPhone Portal", "iphone.radiowaves.left.and.right", .cyan, $settings.portal)
                        separator
                        row("Animate AirDrops", "airplayaudio", .blue, $settings.airDropLanding)
                        if settings.portal {
                            separator
                            HStack(spacing: 10) {
                                tile("number", .gray)
                                Text(portal.connectedName.map { "Connected: \($0)" } ?? "Pairing code")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.ink.opacity(0.9))
                                Spacer()
                                Text(portal.pairCode)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundColor(.ink.opacity(0.75))
                            }
                            .padding(.vertical, 6)
                            ForEach(portal.pairedNames.sorted(by: { $0.value < $1.value }), id: \.key) { id, name in
                                separator
                                HStack(spacing: 10) {
                                    tile("checkmark", .green)
                                    Text(name).font(.system(size: 11.5)).foregroundColor(.ink.opacity(0.9))
                                    Spacer()
                                    Button("Forget") { portal.forget(id) }
                                        .buttonStyle(PressStyle(scale: 0.92))
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(Color(red: 1, green: 0.42, blue: 0.4))
                                }
                                .padding(.vertical, 6)
                            }
                        }
                    }

                    HStack {
                        Button { NSApp.terminate(nil) } label: {
                            Label("Quit My Notch", systemImage: "power")
                        }
                        .buttonStyle(PressStyle(scale: 0.94))
                        Spacer()
                        Button {
                            withAnimation(NotchMotion.collapse) { NotchState.shared.expanded = false }
                            Onboarding.shared.show()
                        } label: {
                            Label("Run Setup Again", systemImage: "sparkles")
                        }
                        .buttonStyle(PressStyle(scale: 0.94))
                        Spacer()
                        Link(destination: URL(string: "https://github.com/\(Updater.repo)")!) {
                            Label("GitHub", systemImage: "arrow.up.right")
                                .labelStyle(TrailingIconLabel())
                        }
                        .simultaneousGesture(TapGesture().onEnded { Haptics.confirm() })
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.ink.opacity(0.4))
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                    .padding(.bottom, 4)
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
            GlassPillButton(title: "Check for Updates", symbol: "arrow.down.circle.fill") {
                Updater.shared.checkNow()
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
            Toggle("", isOn: value)
                .toggleStyle(IslandSwitchStyle())
                .labelsHidden()
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

private struct TrailingIconLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.title; configuration.icon.font(.system(size: 8.5, weight: .bold)) }
    }
}

/// Publishes whether Accessibility is granted, so Settings updates live.
final class HUDStatus: ObservableObject {
    static let shared = HUDStatus()
    @Published var trusted = AXIsProcessTrusted()
    private init() {
        NotificationCenter.default.addObserver(forName: .systemHUDChanged, object: nil, queue: .main) { [weak self] _ in
            self?.trusted = AXIsProcessTrusted()
        }
    }
}
