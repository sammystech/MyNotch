import SwiftUI
import AppKit
import AVFoundation
import EventKit
import CoreLocation
import Carbon

// MARK: - First-run setup
//
// A small centred window (not the notch): Welcome → Permissions → iPhone
// Portal → Look → Done. Every step can be skipped. Shown on launch while
// Prefs.onboarded is false, from Settings › Run Setup Again, or with
// MYNOTCH_ONBOARD=1. MYNOTCH_ONBOARDRENDER=<dir> writes each step to PNGs.

enum OnboardingStep: Int, CaseIterable {
    case welcome, permissions, portal, look, done
}

enum PermState { case granted, denied, unknown }

enum Permission: String, CaseIterable, Identifiable {
    case accessibility, automation, calendar, camera, location, audio
    var id: String { rawValue }

    var title: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .automation:    return "Music & Spotify"
        case .calendar:      return "Calendar"
        case .camera:        return "Camera"
        case .location:      return "Location"
        case .audio:         return "System Audio"
        }
    }
    var caption: String {
        switch self {
        case .accessibility: return "Volume and brightness pop-ups in the notch"
        case .automation:    return "See and control what's playing"
        case .calendar:      return "Today's events"
        case .camera:        return "The mirror"
        case .location:      return "Weather where you are"
        case .audio:         return "Powers the real visualizer. Nothing is saved."
        }
    }
    var symbol: String {
        switch self {
        case .accessibility: return "speaker.wave.2.fill"
        case .automation:    return "music.note"
        case .calendar:      return "calendar"
        case .camera:        return "camera.fill"
        case .location:      return "location.fill"
        case .audio:         return "waveform"
        }
    }
    var color: Color {
        switch self {
        case .accessibility: return .purple
        case .automation:    return .pink
        case .calendar:      return .red
        case .camera:        return .gray
        case .location:      return .blue
        case .audio:         return .orange
        }
    }
    /// The System Settings privacy pane that holds this switch.
    var pane: String {
        switch self {
        case .accessibility: return "Privacy_Accessibility"
        case .automation:    return "Privacy_Automation"
        case .calendar:      return "Privacy_Calendars"
        case .camera:        return "Privacy_Camera"
        case .location:      return "Privacy_LocationServices"
        case .audio:         return "Privacy_ScreenCapture"   // "System Audio Recording Only"
        }
    }
    func openSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(u)
        }
    }
}

/// Live granted / not-granted state for the Permissions step, re-read every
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

    /// The one button on each row. Reuses each feature's own request path.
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
    static let size = CGSize(width: 440, height: 480)

    private var window: NSWindow?
    private let permissions = PermissionCenter()

    /// Launch hook: show when not onboarded yet (or MYNOTCH_ONBOARD=1).
    func showIfNeeded() {
        let forced = ProcessInfo.processInfo.environment["MYNOTCH_ONBOARD"] == "1"
        guard forced || !Prefs.shared.onboarded else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.show() }
    }

    func show() {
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

    private func finish() { window?.close() }

    /// "Open Settings…" on the last step: close setup, open the Settings window.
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

    /// Writes every step in Dark and Light to <dir>/onboarding-<n>-<step>-<look>.png
    /// and returns true (the caller quits before anything else starts).
    @MainActor static func renderIfRequested() -> Bool {
        guard let dir = ProcessInfo.processInfo.environment["MYNOTCH_ONBOARDRENDER"] else { return false }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let perms = PermissionCenter()
        let saved = Theme.shared.look
        for look in [Look.dark, .light, .glass] {
            Theme.shared.look = look
            for step in OnboardingStep.allCases {
                let view = OnboardingView(permissions: perms, onFinish: {}, initialStep: step, rendering: true)
                    .frame(width: size.width, height: size.height)
                let r = ImageRenderer(content: view)
                r.scale = 2
                let name = "onboarding-\(step.rawValue + 1)-\(step)-\(look.rawValue).png"
                if let cg = r.cgImage {
                    let rep = NSBitmapImageRep(cgImage: cg)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: out.appendingPathComponent(name))
                        print("ONBOARDRENDER \(out.appendingPathComponent(name).path)")
                    }
                } else {
                    print("ONBOARDRENDER failed \(name)")
                }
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
    @ObservedObject private var prefs = Prefs.shared
    @State private var step: OnboardingStep

    init(permissions: PermissionCenter, onFinish: @escaping () -> Void,
         initialStep: OnboardingStep = .welcome, rendering: Bool = false) {
        self.permissions = permissions
        self.onFinish = onFinish
        self.rendering = rendering
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch step {
                case .welcome:     WelcomeStep()
                case .permissions: PermissionsStep(permissions: permissions)
                case .portal:      PortalStep()
                case .look:        LookStep()
                case .done:        DoneStep()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 32)
            .padding(.top, 34)
            .transition(.opacity)
            .id(step)
            footer
        }
        .foregroundColor(.ink)
        .background(background.ignoresSafeArea())
        .environment(\.colorScheme, theme.scheme)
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
            Group {
                if step == .welcome {
                    Button("Skip Setup") { onFinish() }
                } else if step != .done {
                    Button("Back") { go(-1) }
                } else {
                    Color.clear.frame(height: 1)
                }
            }
            .buttonStyle(PressStyle(scale: 0.95))
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.ink.opacity(0.5))
            .frame(width: 96, alignment: .leading)

            Spacer()
            HStack(spacing: 6) {
                ForEach(OnboardingStep.allCases, id: \.self) { s in
                    Capsule()
                        .fill(Color.ink.opacity(s == step ? 0.85 : 0.18))
                        .frame(width: s == step ? 16 : 6, height: 6)
                }
            }
            Spacer()

            Button { step == .done ? onFinish() : go(1) } label: {
                Text(step == .done ? "Done" : "Continue")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.inkInverse)
                    .padding(.horizontal, 16).frame(height: 28)
                    .background(Capsule().fill(Color.ink))
                    .contentShape(Capsule())
            }
            .buttonStyle(PressStyle(scale: 0.95))
            .keyboardShortcut(.defaultAction)
            .frame(width: 96, alignment: .trailing)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 22)
        .padding(.top, 10)
    }

    private func go(_ d: Int) {
        guard let next = OnboardingStep(rawValue: step.rawValue + d) else { return }
        withAnimation(.easeInOut(duration: 0.2)) { step = next }
    }
}

private struct StepHeader: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.system(size: 21, weight: .semibold))
                .tracking(-0.3)
            Text(subtitle)
                .font(.system(size: 12.5))
                .foregroundColor(.ink.opacity(0.55))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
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
    }
}

private struct WelcomeStep: View {
    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 0)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
                .shadow(color: .black.opacity(0.3), radius: 6, y: 3)
            StepHeader(title: "Welcome to My Notch",
                       subtitle: "Your notch becomes a little island for music, your day and your files.")
                .frame(maxWidth: 300)
            VStack(alignment: .leading, spacing: 14) {
                feature("cursorarrow.motionlines", "Hover to peek", "Rest the pointer on the notch for a quick look.")
                feature("cursorarrow.click.2", "Click to open", "Music, calendar, mirror, files and settings.")
            }
            .padding(.top, 4)
            Spacer(minLength: 0)
        }
    }

    private func feature(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 28)
                .foregroundColor(.ink.opacity(0.85))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 12)).foregroundColor(.ink.opacity(0.55))
            }
        }
    }
}

private struct PermissionsStep: View {
    @ObservedObject var permissions: PermissionCenter
    var body: some View {
        VStack(spacing: 16) {
            StepHeader(title: "Permissions",
                       subtitle: "Allow only what you'll use. You can change these later.")
            VStack(spacing: 0) {
                ForEach(Array(Permission.allCases.enumerated()), id: \.element) { i, p in
                    if i > 0 {
                        Rectangle().fill(Color.ink.opacity(0.08)).frame(height: 0.5).padding(.leading, 38)
                    }
                    row(p)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 2)
            .glassCard()
            Spacer(minLength: 0)
        }
    }

    private func row(_ p: Permission) -> some View {
        let state = permissions.states[p] ?? .unknown
        return HStack(spacing: 12) {
            Tile(symbol: p.symbol, color: p.color)
            VStack(alignment: .leading, spacing: 1) {
                Text(p.title).font(.system(size: 12.5, weight: .medium))
                Text(p.caption)
                    .font(.system(size: 10.5))
                    .foregroundColor(.ink.opacity(0.5))
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }
            Spacer(minLength: 6)
            switch state {
            case .granted:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 17))
                    .foregroundColor(Color(red: 0.2, green: 0.78, blue: 0.35))
                    .frame(height: 24)
            case .denied:
                GlassPillButton(title: "Settings") { permissions.request(p) }
            case .unknown:
                GlassPillButton(title: "Allow") { permissions.request(p) }
            }
        }
        .padding(.vertical, 7)
    }
}

private struct PortalStep: View {
    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 0)
            Tile(symbol: "iphone.radiowaves.left.and.right", color: .cyan, size: 64)
            StepHeader(title: "iPhone Portal",
                       subtitle: "Get My Notch Portal on your iPhone to send photos, files and your clipboard here. To pair, type the code shown in the notch.")
                .frame(maxWidth: 330)
            Spacer(minLength: 0)
        }
    }
}

private struct LookStep: View {
    @ObservedObject private var prefs = Prefs.shared
    var body: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 0)
            StepHeader(title: "Pick a Look", subtitle: "How the open island looks. Change it later in Settings.")
            HStack(spacing: 14) {
                ForEach(Look.allCases) { look in
                    let on = prefs.look == look.rawValue
                    Button {
                        withAnimation(NotchMotion.tab) { prefs.look = look.rawValue }
                    } label: {
                        VStack(spacing: 8) {
                            swatch(look)
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(on ? Color.accentColor : Color.ink.opacity(0.12),
                                                  lineWidth: on ? 2.5 : 0.8))
                            Text(look.title)
                                .font(.system(size: 12, weight: on ? .semibold : .regular))
                                .foregroundColor(.ink.opacity(on ? 1 : 0.6))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle(scale: 0.96))
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// A tiny open island in that look.
    private func swatch(_ look: Look) -> some View {
        let fill: AnyShapeStyle
        let ink: Color
        switch look {
        case .dark:  fill = AnyShapeStyle(Color.black); ink = .white
        case .light: fill = AnyShapeStyle(Color(white: 0.965)); ink = Color(white: 0.08)
        case .glass:
            fill = AnyShapeStyle(LinearGradient(colors: [Color(red: 0.45, green: 0.55, blue: 0.75), Color(red: 0.25, green: 0.22, blue: 0.4)],
                                                startPoint: .topLeading, endPoint: .bottomTrailing))
            ink = .white
        }
        return ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(fill)
            if look == .glass {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.12))
            }
            VStack(alignment: .leading, spacing: 6) {
                Capsule().fill(Color.black).frame(width: 34, height: 9)
                    .frame(maxWidth: .infinity)
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 4).fill(ink.opacity(0.85)).frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 4) {
                        Capsule().fill(ink.opacity(0.8)).frame(width: 40, height: 4)
                        Capsule().fill(ink.opacity(0.4)).frame(width: 28, height: 4)
                    }
                }
                Capsule().fill(ink.opacity(0.25)).frame(height: 3)
            }
            .padding(.horizontal, 12)
        }
        .frame(width: 108, height: 78)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct DoneStep: View {
    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 0)
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 60, weight: .regular))
                .foregroundColor(Color(red: 0.2, green: 0.78, blue: 0.35))
            StepHeader(title: "You're All Set",
                       subtitle: "Move the pointer to the notch to start. You can run this setup again from Settings.")
                .frame(maxWidth: 320)
            Button { Onboarding.shared.finishOpeningSettings() } label: {
                Text("Open Settings\u{2026}")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.ink.opacity(0.6))
                    .underline()
            }
            .buttonStyle(PressStyle(scale: 0.95))
            Spacer(minLength: 0)
        }
    }
}
