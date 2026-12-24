import SwiftUI
import AppKit
import AVFoundation
import EventKit
import CoreLocation
import Carbon

// MARK: - First-run setup
//
// One small window (not the notch): a scrolling list of features, each with
// its real switch, plus an Allow button where macOS has to be asked. Nothing
// asks until a button or switch is pressed. Shown on launch while
// Prefs.onboarded is false, from Settings › Run Setup Again, or with
// MYNOTCH_ONBOARD=1. MYNOTCH_ONBOARDRENDER=<dir> writes it to PNGs.

enum PermState { case granted, denied, unknown }

enum Permission: CaseIterable {
    case accessibility, automation, calendar, camera, location, audio, bluetooth

    /// The System Settings privacy pane that holds this switch.
    var pane: String {
        switch self {
        case .accessibility: return "Privacy_Accessibility"
        case .automation:    return "Privacy_Automation"
        case .calendar:      return "Privacy_Calendars"
        case .camera:        return "Privacy_Camera"
        case .location:      return "Privacy_LocationServices"
        case .audio:         return "Privacy_ScreenCapture"   // "System Audio Recording Only"
        case .bluetooth:     return "Privacy_Bluetooth"
        }
    }
    func openSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(u)
        }
    }
}

/// Live granted / not-granted state for the setup list, re-read every
/// 1.5 s while the window is open (grants happen in System Settings).
final class PermissionCenter: ObservableObject {
    @Published private(set) var states: [Permission: PermState] = [:]
    private var timer: Timer?
    private var automation: PermState = .unknown
    private let aeQueue = DispatchQueue(label: "MyNotch.onboarding.automation")
    private var calendarAsk: CalendarController?   // kept alive until it answers

    init() { refresh() }

    func startPolling() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    func stopPolling() { timer?.invalidate(); timer = nil }

    func refresh() {
        var s: [Permission: PermState] = [:]
        s[.accessibility] = SystemHUD.shared.isTrusted ? .granted : .unknown
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: s[.calendar] = .granted
        case .notDetermined: s[.calendar] = .unknown
        default: s[.calendar] = .denied
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: s[.camera] = .granted
        case .notDetermined: s[.camera] = .unknown
        default: s[.camera] = .denied
        }
        switch CLLocationManager().authorizationStatus {
        case .authorizedAlways: s[.location] = .granted
        case .notDetermined: s[.location] = .unknown
        default: s[.location] = .denied
        }
        s[.audio] = AudioCaptureAccess.state
        s[.automation] = automation
        s[.bluetooth] = BluetoothAccess.current
        if s != states { states = s }
        // Apple Events checks can block (a hung Music), so off the main thread.
        aeQueue.async { [weak self] in
            let a = MusicAutomation.state(ask: false)
            DispatchQueue.main.async {
                guard let self, let a else { return }
                self.automation = a
                if self.states[.automation] != a { self.states[.automation] = a }
            }
        }
    }

    /// A row's Allow button. Reuses each feature's own request path.
    func request(_ p: Permission) {
        if states[p] == .denied { p.openSettings(); return }
        switch p {
        case .accessibility:
            // Same as Settings › Allow: the system prompt, then the pane.
            SystemHUD.shared.requestAccess()
            p.openSettings()
        case .automation:
            aeQueue.async { [weak self] in
                let a = MusicAutomation.requestAccess()
                DispatchQueue.main.async { if let a { self?.automation = a }; self?.refresh() }
            }
        case .calendar:
            let c = CalendarController()
            calendarAsk = c
            c.requestAndLoad()
        case .camera:
            AVCaptureDevice.requestAccess(for: .video) { _ in DispatchQueue.main.async { self.refresh() } }
        case .location:
            Weather.shared.locate()
        case .bluetooth:
            BluetoothAccess.shared.request()
        case .audio:
            // Creating the visualizer's process tap is what asks; let it stop
            // again on its own if nothing in the island is using it.
            AudioVisualizer.shared.forceStart()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { AudioVisualizer.shared.sync() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refresh() }
    }
}

/// "System Audio Recording Only" has no public status call; TCC's own
/// preflight answers without prompting.
enum AudioCaptureAccess {
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private static let preflight: Preflight? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let sym = dlsym(h, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(sym, to: Preflight.self)
    }()
    static var state: PermState {
        guard let f = preflight else { return .unknown }
        switch f("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }
}

/// Automation consent for the players MusicController scripts. Blocking —
/// call off the main thread.
enum MusicAutomation {
    static let bundleIDs = ["com.apple.Music", "com.spotify.client"]

    private static func check(_ id: String, ask: Bool) -> OSStatus? {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { return nil }
        let target = NSAppleEventDescriptor(bundleIdentifier: id)
        guard let desc = target.aeDesc else { return nil }
        return AEDeterminePermissionToAutomateTarget(desc, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
    }

    /// nil = no player running, so nothing to ask yet.
    static func state(ask: Bool) -> PermState? {
        let results = bundleIDs.compactMap { check($0, ask: ask) }
        if results.isEmpty { return nil }
        if results.contains(noErr) { return .granted }
        if results.contains(OSStatus(errAEEventNotPermitted)) { return .denied }
        return .unknown
    }

    /// Asks for each running player; with none running, opens Music hidden
    /// first (the consent prompt needs a running target).
    static func requestAccess() -> PermState? {
        if let s = state(ask: true) { return s }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") else { return nil }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        cfg.hides = true
        let opened = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in opened.signal() }
        _ = opened.wait(timeout: .now() + 10)
        Thread.sleep(forTimeInterval: 1)
        return state(ask: true)
    }
}

// MARK: - Window

final class Onboarding: NSObject, NSWindowDelegate {
    static let shared = Onboarding()
    static let size = CGSize(width: 440, height: 600)

    private var window: NSWindow?
    private let permissions = PermissionCenter()

    /// Launch hook: show when not onboarded yet (or MYNOTCH_ONBOARD=1).
    func showIfNeeded() {
        let forced = ProcessInfo.processInfo.environment["MYNOTCH_ONBOARD"] == "1"
        guard forced || !Prefs.shared.onboarded else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.show() }
    }

    func show() {
        prepareFirstRun()
        if let w = window { NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil); return }
        let root = OnboardingView(permissions: permissions, onFinish: { [weak self] in self?.finish() })
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                         styleMask: [.titled, .closable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.title = "Set Up My Notch"
        w.isMovableByWindowBackground = true
        w.isOpaque = false
        w.backgroundColor = .clear
        w.isReleasedWhenClosed = false
        w.standardWindowButton(.miniaturizeButton)?.isHidden = true
        w.standardWindowButton(.zoomButton)?.isHidden = true
        w.contentView = NSHostingView(rootView: root)
        w.setContentSize(Self.size)
        w.center()
        w.delegate = self
        window = w
        permissions.refresh()
        permissions.startPolling()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Before a new user's setup: whatever macOS would ask about at launch
    /// waits for its button (or switch) in the list.
    private func prepareFirstRun() {
        let d = UserDefaults.standard
        guard !Prefs.shared.onboarded, !d.bool(forKey: BluetoothAccess.askLaterKey) else { return }
        d.set(true, forKey: BluetoothAccess.askLaterKey)
        d.set(true, forKey: "askedAccessibility")       // SystemHUD's one-time prompt
        // Watching for AirDrops means reading Downloads, which asks: starts off, like Portal.
        if d.object(forKey: "prefAirDropLanding") == nil { Prefs.shared.airDropLanding = false }
    }

    private func finish() { window?.close() }

    /// "Open Settings…": close setup, open the Settings window.
    func finishOpeningSettings() {
        window?.close()
        SettingsWindowController.shared.show()
    }

    /// Done, or closed early: either way it counts as set up.
    func windowWillClose(_ notification: Notification) {
        permissions.stopPolling()
        Prefs.shared.onboarded = true
        window = nil
    }

    // MARK: Offscreen render (MYNOTCH_ONBOARDRENDER=<dir>)

    /// Writes the whole list in every look to <dir>/onboarding-<look>.png
    /// and returns true (the caller quits before anything else starts).
    @MainActor static func renderIfRequested() -> Bool {
        guard let dir = ProcessInfo.processInfo.environment["MYNOTCH_ONBOARDRENDER"] else { return false }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let perms = PermissionCenter()
        let saved = Theme.shared.look
        for look in [Look.dark, .light, .glass] {
            Theme.shared.look = look
            let view = OnboardingView(permissions: perms, onFinish: {}, rendering: true)
                .frame(width: size.width)
            let r = ImageRenderer(content: view)
            r.scale = 2
            let file = out.appendingPathComponent("onboarding-\(look.rawValue).png")
            if let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                try? png.write(to: file)
                print("ONBOARDRENDER \(file.path)")
            } else {
                print("ONBOARDRENDER failed \(file.lastPathComponent)")
            }
        }
        Theme.shared.look = saved
        return true
    }
}

// MARK: - Views

struct OnboardingView: View {
    @ObservedObject var permissions: PermissionCenter
    let onFinish: () -> Void
    var rendering = false
    @ObservedObject private var theme = Theme.shared

    var body: some View {
        VStack(spacing: 0) {
            // ImageRenderer can't draw a scroll view; it gets the full length.
            if rendering { page } else { ScrollView { page } }
            footer
        }
        .foregroundColor(.ink)
        .background(background.ignoresSafeArea())
        .environment(\.colorScheme, theme.scheme)
    }

    private var page: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
            VStack(spacing: 5) {
                Text("Set Up My Notch")
                    .font(.system(size: 21, weight: .semibold))
                    .tracking(-0.3)
                    .accessibilityAddTraits(.isHeader)
                Text("Rest the pointer on the notch to peek, click to open.\nKeep what you'll use; change it any time in Settings.")
                    .font(.system(size: 12.5))
                    .foregroundColor(.ink.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 4)
            FeatureList(permissions: permissions)
            LookPicker()
        }
        .padding(.horizontal, 24)
        .padding(.top, 34)
        .padding(.bottom, 16)
    }

    @ViewBuilder private var background: some View {
        // ImageRenderer can't draw behind-window glass; stand in a dark wash.
        if rendering && theme.look == .glass {
            LinearGradient(colors: [Color(red: 0.16, green: 0.2, blue: 0.3), Color(red: 0.08, green: 0.08, blue: 0.12)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        } else {
            ThemedPanelFill(shape: Rectangle())
        }
    }

    private var footer: some View {
        HStack {
            Button("All Settings\u{2026}") { Onboarding.shared.finishOpeningSettings() }
                .buttonStyle(PressStyle(scale: 0.95))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.ink.opacity(0.6))
            Spacer()
            Button(action: onFinish) {
                Text("Done")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.inkInverse)
                    .padding(.horizontal, 20).frame(height: 28)
                    .background(Capsule().fill(Color.ink))
                    .contentShape(Capsule())
            }
            .buttonStyle(PressStyle(scale: 0.95))
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .overlay(alignment: .top) { Rectangle().fill(Color.ink.opacity(0.08)).frame(height: 0.5) }
    }
}

/// Every feature worth deciding on up front. The rest is in Settings.
private struct FeatureList: View {
    @ObservedObject var permissions: PermissionCenter
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var portal = PortalReceiver.shared
    @State private var hooksReady = HookInstaller.allInstalled
    @State private var hookMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            row("Music", "What's playing, beside the notch", "music.note", .pink, $prefs.musicIsland, needs: .automation)
            line
            row("Moving Bars", "Follow the sound. Never recorded.", "waveform", .orange, $prefs.realVisualizer, needs: .audio)
            line
            row("Volume & Brightness", "In the notch instead of macOS's pop-ups", "speaker.wave.2.fill", .purple, $prefs.systemHUD, needs: .accessibility)
            line
            row("Notifications", "Other apps' banners drop from the notch", "bell.badge.fill", .red, $prefs.notificationsInNotch, needs: .accessibility)
            line
            row("Device Alerts", "Chargers, USB, Wi-Fi, Bluetooth", "bolt.fill", .green, $prefs.deviceAlerts, needs: .bluetooth)
            line
            row("Calendar", "Today's events", "calendar", .red, $prefs.calendarTab, needs: .calendar)
            line
            row("Weather", "Where you are, in the Calendar tab", "cloud.sun.fill", .blue, $prefs.weather, needs: .location)
            line
            row("Mirror", "Your camera, for a quick look", "camera.fill", .gray, $prefs.mirrorTab, needs: .camera)
            line
            row("File Tray", "Drag files to the notch to hold them", "tray.full.fill", .indigo, $prefs.shelfTab)
        }
        .modifier(ListCard())
        VStack(spacing: 0) {
            if HookInstaller.claudePresent || HookInstaller.codexPresent {
                row("Claude & Codex", hookMessage ?? "A pop-up when a task finishes", "sparkles", .brown, agents) {
                    if !hooksReady {
                        GlassPillButton(title: "Set Up") {
                            let message = HookInstaller.install()
                            hooksReady = HookInstaller.allInstalled
                            hookMessage = hooksReady ? nil : message
                        }
                        .accessibilityLabel("Set up Claude and Codex pop-ups")
                    }
                }
                line
            }
            // These two ask macOS the moment they're switched on (local network, Downloads folder).
            row("Portal", prefs.portal ? "Type \(portal.pairCode) in Portal on your iPhone or PC"
                                       : "Send files here from your iPhone or PC", "iphone.radiowaves.left.and.right", .cyan, $prefs.portal)
            line
            row("AirDrop Landing", "Animates files AirDropped to this Mac", "arrow.down.circle.fill", .blue, $prefs.airDropLanding)
        }
        .modifier(ListCard())
    }

    private var agents: Binding<Bool> {
        Binding(get: { prefs.claudePopups || prefs.codexPopups },
                set: { prefs.claudePopups = $0; prefs.codexPopups = $0 })
    }

    private var line: some View {
        Rectangle().fill(Color.ink.opacity(0.08)).frame(height: 0.5).padding(.leading, 38)
    }

    /// Allow shows only while the feature is on and still needs it.
    private func row(_ title: String, _ caption: String, _ symbol: String, _ color: Color,
                     _ value: Binding<Bool>, needs p: Permission) -> some View {
        row(title, caption, symbol, color, value) {
            if value.wrappedValue {
                switch permissions.states[p] ?? .unknown {
                case .granted: EmptyView()
                case .denied:
                    GlassPillButton(title: "Allow\u{2026}") { permissions.request(p) }
                        .help("Turned off in System Settings")
                        .accessibilityLabel("Allow \(title) in System Settings")
                case .unknown:
                    GlassPillButton(title: "Allow") { permissions.request(p) }
                        .accessibilityLabel("Allow \(title)")
                }
            }
        }
    }

    private func row<Extra: View>(_ title: String, _ caption: String, _ symbol: String, _ color: Color, _ value: Binding<Bool>,
                                  @ViewBuilder extra: () -> Extra = { EmptyView() }) -> some View {
        HStack(spacing: 12) {
            Tile(symbol: symbol, color: color)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                Text(caption)
                    .font(.system(size: 10.5))
                    .foregroundColor(.ink.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            extra()
            Toggle(title, isOn: value)
                .toggleStyle(IslandSwitchStyle())
                .labelsHidden()
        }
        .padding(.vertical, 7)
    }
}

private struct ListCard: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, 12).padding(.vertical, 2).glassCard()
    }
}

/// Coloured squircle, like the Settings panel's icon tiles.
private struct Tile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 26
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(LinearGradient(colors: [color, color.opacity(0.78)], startPoint: .top, endPoint: .bottom))
            .overlay(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
            .frame(width: size, height: size)
            .overlay(Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundColor(.white))
            .accessibilityHidden(true)
    }
}
