import SwiftUI
import AppKit
import Combine

// MARK: - Sections

/// The Settings window's sidebar. Every pref lives in exactly one section.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, music, lockScreen, notifications, portal, weather, shelf, display, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .music: return "Music"
        case .lockScreen: return "Lock Screen"
        case .notifications: return "Notifications & Pop-ups"
        case .portal: return "Portal"
        case .weather: return "Weather & Focus"
        case .shelf: return "Shelf"
        case .display: return "Display"
        case .about: return "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .music: return "music.note"
        case .lockScreen: return "lock.fill"
        case .notifications: return "bell.badge.fill"
        case .portal: return "iphone.radiowaves.left.and.right"
        case .weather: return "cloud.sun.fill"
        case .shelf: return "tray.full.fill"
        case .display: return "display"
        case .about: return "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .general: return .gray
        case .music: return .pink
        case .lockScreen: return .blue
        case .notifications: return .red
        case .portal: return .cyan
        case .weather: return .indigo
        case .shelf: return .teal
        case .display: return .purple
        case .about: return Color(white: 0.45)
        }
    }

    /// Row titles in this section, for the sidebar search (keep in step with the views below).
    var rowTitles: [String] {
        switch self {
        case .general:
            return ["Look", "Hide Notch", "Show Island On", "Open at Login", "Haptic Feedback",
                    "Install Updates Automatically", "Check for Updates", "Run Setup Again"]
        case .music:
            return ["Music in the Notch", "Vinyl Record", "Scratch Sound", "Lyrics", "Real Audio Visualizer"]
        case .lockScreen:
            return ["Music on Lock Screen", "Full-Screen Album Art"]
        case .notifications:
            return ["Device & Wi-Fi Alerts", "Listening Mode Alerts", "Notifications in Notch",
                    "Hide Corner Banners", "Claude Code Pop-ups", "Codex Pop-ups", "Pop-up Setup",
                    "Volume & Brightness in Notch", "Accessibility"]
        case .portal:
            return ["iPhone Portal", "Pairing Code", "Paired Devices", "Animate AirDrops", "AirDrop Landing Style"]
        case .weather:
            return ["Weather", "Big Weather Page", "Location", "Focus in Notch"]
        case .shelf:
            return ["Open Tray on Hover", "Tray"]
        case .display:
            return ["Rounded Screen Corners"]
        case .about:
            return ["GitHub", "Quit My Notch"]
        }
    }

    func matches(_ query: String) -> Bool {
        SettingsSearch.matches(title, query) || rowTitles.contains { SettingsSearch.matches($0, query) }
    }
}

enum SettingsSearch {
    static func matches(_ title: String, _ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || title.localizedCaseInsensitiveContains(q)
    }
}

private struct SettingsQueryKey: EnvironmentKey { static let defaultValue = "" }
extension EnvironmentValues {
    /// The sidebar search text; rows whose title doesn't match hide themselves.
    var settingsQuery: String {
        get { self[SettingsQueryKey.self] }
        set { self[SettingsQueryKey.self] = newValue }
    }
}

final class SettingsModel: ObservableObject {
    @Published var selected: SettingsSection = .general
    @Published var query = ""
}

// MARK: - Window

/// The one Settings window (menu bar "Settings…", the notch's gear card, end of setup).
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    static let size = CGSize(width: 760, height: 560)
    static let minSize = CGSize(width: 640, height: 460)

    private var window: NSWindow?
    private let model = SettingsModel()
    private var lookSub: AnyCancellable?
    /// Whoever had focus before we opened; gets it back when the window closes.
    private var previousApp: NSRunningApplication?

    func show(_ section: SettingsSection? = nil) {
        if let section { model.selected = section; model.query = "" }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != NSRunningApplication.current.processIdentifier { previousApp = front }
        if let w = window {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            return
        }
        let w = SettingsNSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                 backing: .buffered, defer: false)
        w.title = "My Notch Settings"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.contentMinSize = Self.minSize
        w.contentView = NSHostingView(rootView: SettingsRootView(model: model))
        w.setContentSize(Self.size)
        w.center()
        w.setFrameAutosaveName("MyNotchSettings")
        w.delegate = self
        Self.applyLook(Theme.shared.look, to: w)
        lookSub = Theme.shared.$look.receive(on: DispatchQueue.main).sink { [weak w] look in
            if let w { Self.applyLook(look, to: w) }
        }
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Dark and Glass draw in Dark Aqua, Light in Aqua.
    static func appearance(for look: Look) -> NSAppearance? {
        NSAppearance(named: look == .light ? .aqua : .darkAqua)
    }

    private static func applyLook(_ look: Look, to w: NSWindow) { w.appearance = appearance(for: look) }

    func windowWillClose(_ notification: Notification) {
        lookSub = nil
        window = nil
        // An LSUIElement app has nothing else to show: hand focus back.
        if let prev = previousApp, !prev.isTerminated { prev.activate() }
        previousApp = nil
    }

    // MARK: Offscreen render (MYNOTCH_SETTINGSRENDER=<dir>)

    /// Renders the sidebar and every section (window-sized and full-length) in
    /// Dark and Light to PNGs, returns true (the caller quits before anything starts).
    @MainActor static func renderIfRequested() -> Bool {
        guard let dir = ProcessInfo.processInfo.environment["MYNOTCH_SETTINGSRENDER"] else { return false }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let saved = Theme.shared.look
        for look in [Look.dark, .light] {
            Theme.shared.look = look
            let app = appearance(for: look)
            let sidebarModel = SettingsModel()
            write(SettingsSidebar(model: sidebarModel).frame(width: SettingsRootView.sidebarWidth, height: size.height),
                  size: CGSize(width: SettingsRootView.sidebarWidth, height: size.height),
                  appearance: app, to: out.appendingPathComponent("settings-sidebar-\(look.rawValue).png"))
            // Search state: "pop" keeps only matching sections and rows.
            let searching = SettingsModel(); searching.query = "pop"; searching.selected = .notifications
            write(SettingsRootView(model: searching), size: size, appearance: app,
                  to: out.appendingPathComponent("settings-search-\(look.rawValue).png"))
            for (i, section) in SettingsSection.allCases.enumerated() {
                let m = SettingsModel(); m.selected = section
                write(SettingsRootView(model: m), size: size, appearance: app,
                      to: out.appendingPathComponent("settings-\(i + 1)-\(section.rawValue)-\(look.rawValue).png"))
                // Full length: a tall detail pane, so nothing hides below the fold.
                let tall = CGSize(width: size.width - SettingsRootView.sidebarWidth, height: 1000)
                write(SettingsDetail(section: section).frame(width: tall.width, height: tall.height),
                      size: tall, appearance: app,
                      to: out.appendingPathComponent("settings-\(i + 1)-\(section.rawValue)-\(look.rawValue)-full.png"))
            }
        }
        Theme.shared.look = saved
        return true
    }

    /// Draws `view` in an offscreen window. Form, Toggle and Picker are AppKit
    /// controls that ImageRenderer can't draw (it paints placeholders), so this
    /// caches the real hosting view instead; MYNOTCH_SETTINGSRENDER_IR=1 uses ImageRenderer.
    @MainActor private static func write<V: View>(_ view: V, size: CGSize, appearance: NSAppearance?, to url: URL) {
        var cg: CGImage?
        if ProcessInfo.processInfo.environment["MYNOTCH_SETTINGSRENDER_IR"] == "1" {
            let r = ImageRenderer(content: view.frame(width: size.width, height: size.height)
                .environment(\.colorScheme, appearance?.name == .aqua ? .light : .dark))
            r.scale = 2
            cg = r.cgImage
        } else {
            let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                             styleMask: [.borderless], backing: .buffered, defer: false)
            w.appearance = appearance
            w.backgroundColor = appearance?.name == .aqua ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.16, alpha: 1)
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
            host.frame = NSRect(origin: .zero, size: size)
            w.contentView = host
            w.orderFrontRegardless()
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            }
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                cg = rep.cgImage
            }
            w.orderOut(nil)
        }
        guard let cg, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            print("SETTINGSRENDER failed \(url.lastPathComponent)"); return
        }
        try? png.write(to: url)
        print("SETTINGSRENDER \(url.path)")
    }
}

/// ⌘W and the text-editing shortcuts: an LSUIElement app has no main menu to provide them.
private final class SettingsNSWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers else { return super.performKeyEquivalent(with: event) }
        let action: Selector?
        switch key {
        case "w": performClose(nil); return true
        case "x": action = #selector(NSText.cut(_:))
        case "c": action = #selector(NSText.copy(_:))
        case "v": action = #selector(NSText.paste(_:))
        case "a": action = #selector(NSText.selectAll(_:))
        case "z": action = Selector(("undo:"))
        default: action = nil
        }
        if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Root

struct SettingsRootView: View {
    static let sidebarWidth: CGFloat = 215
    @ObservedObject var model: SettingsModel

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(model: model)
                .frame(width: Self.sidebarWidth)
            Divider().ignoresSafeArea()
            SettingsDetail(section: model.selected,
                           // Filter rows when any row matches; a section-name-only match shows it whole.
                           query: model.selected.rowTitles.contains { SettingsSearch.matches($0, model.query) }
                               ? model.query : "")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .frame(minWidth: SettingsWindowController.minSize.width, minHeight: SettingsWindowController.minSize.height)
    }
}

// MARK: - Sidebar

struct SettingsSidebar: View {
    @ObservedObject var model: SettingsModel

    private var visible: [SettingsSection] { SettingsSection.allCases.filter { $0.matches(model.query) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Color.clear.frame(height: 40)   // traffic lights
            searchField
            ScrollView(showsIndicators: false) {
                VStack(spacing: 2) {
                    ForEach(visible) { s in item(s) }
                    if visible.isEmpty {
                        Text("No Results")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.top, 20)
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(SidebarMaterial().ignoresSafeArea())
        .onChange(of: model.query) { _ in
            if !visible.contains(model.selected), let first = visible.first { model.selected = first }
        }
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("Search", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
            if !model.query.isEmpty {
                Button { model.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
        .padding(.horizontal, 10)
    }

    private func item(_ s: SettingsSection) -> some View {
        let on = s == model.selected
        return Button { model.selected = s } label: {
            HStack(spacing: 8) {
                SettingsTile(symbol: s.symbol, color: s.color)
                Text(s.title)
                    .font(.system(size: 13))
                    .foregroundStyle(on ? Color.white : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(on ? Color.accentColor : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// System Settings' coloured squircle icon.
struct SettingsTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 22

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(LinearGradient(colors: [color.opacity(0.9), color], startPoint: .top, endPoint: .bottom))
            .overlay(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5))
            .frame(width: size, height: size)
            .overlay(Image(systemName: symbol)
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundColor(.white))
    }
}

private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .sidebar
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

// MARK: - Rows

/// Title + one-line description on the left, the control on the right.
struct SettingRow<Control: View>: View {
    @Environment(\.settingsQuery) private var query
    let title: String
    let detail: String?
    let control: Control

    init(_ title: String, _ detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title; self.detail = detail; self.control = control()
    }

    var body: some View {
        if SettingsSearch.matches(title, query) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13))
                    if let detail {
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                control
            }
            .padding(.vertical, 1)
        }
    }
}

struct ToggleRow: View {
    let title: String
    let detail: String?
    @Binding var isOn: Bool

    init(_ title: String, _ detail: String? = nil, isOn: Binding<Bool>) {
        self.title = title; self.detail = detail; _isOn = isOn
    }

    var body: some View {
        SettingRow(title, detail) {
            Toggle(title, isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
    }
}

/// A grouped card that disappears when a search hides all of its rows.
struct SettingsGroup<Content: View>: View {
    @Environment(\.settingsQuery) private var query
    let titles: [String]
    var header: String? = nil
    var footer: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        if titles.contains(where: { SettingsSearch.matches($0, query) }) {
            Section {
                content
            } header: {
                if let header { Text(header) }
            } footer: {
                if let footer, query.isEmpty {
                    Text(footer)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Detail

struct SettingsDetail: View {
    let section: SettingsSection
    var query: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(section.title).font(.system(size: 15, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 20)
            .frame(height: 52)
            Divider()
            Form { content }
                .formStyle(.grouped)
                .environment(\.settingsQuery, query)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder private var content: some View {
        switch section {
        case .general: GeneralSettings()
        case .music: MusicSettings()
        case .lockScreen: LockScreenSettings()
        case .notifications: NotificationSettings()
        case .portal: PortalSettings()
        case .weather: WeatherFocusSettings()
        case .shelf: ShelfSettings()
        case .display: DisplaySettings()
        case .about: AboutSettings()
        }
    }
}

private var appVersion: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
}

private func openPrivacy(_ anchor: String) {
    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
        NSWorkspace.shared.open(u)
    }
}

private struct GeneralSettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        SettingsGroup(titles: ["Look", "Hide Notch", "Show Island On"]) {
            SettingRow("Look", "How the open island is drawn.") {
                Picker("Look", selection: $prefs.look) {
                    ForEach(Look.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            ToggleRow("Hide Notch", "Switch the island off. Press \u{2303}\u{2325}\u{2318}N from any app to toggle.",
                      isOn: $prefs.notchHidden)
            SettingRow("Show Island On", "Which display the island lives on.") {
                Picker("Show Island On", selection: $prefs.islandScreen) {
                    ForEach(IslandScreen.choices, id: \.id) { Text($0.title).tag($0.id) }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        SettingsGroup(titles: ["Open at Login", "Haptic Feedback"]) {
            ToggleRow("Open at Login", "Start My Notch when you log in.", isOn: $prefs.launchAtLogin)
            ToggleRow("Haptic Feedback", "A light tap on the trackpad when the island opens.", isOn: $prefs.haptics)
        }
        SettingsGroup(titles: ["Install Updates Automatically", "Check for Updates"]) {
            ToggleRow("Install Updates Automatically", "Download and install new versions in the background.",
                      isOn: $prefs.autoUpdate)
            SettingRow("Check for Updates", "You have version \(appVersion).") {
                Button("Check Now") { Updater.shared.checkNow() }
            }
        }
        SettingsGroup(titles: ["Run Setup Again"]) {
            SettingRow("Run Setup Again", "Walk through permissions and the first-run tour.") {
                Button("Run Setup\u{2026}") { Onboarding.shared.show() }
            }
        }
    }
}

private struct MusicSettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        SettingsGroup(titles: ["Music in the Notch", "Lyrics", "Real Audio Visualizer"],
                      footer: "To switch speakers or AirPods, use the AirPlay button in the notch's Music tab.") {
            ToggleRow("Music in the Notch", "Album art and a visualizer around the notch while music plays.",
                      isOn: $prefs.musicIsland)
            ToggleRow("Lyrics", "Time-synced lyrics in the Music tab and on the lock screen.", isOn: $prefs.lyrics)
            ToggleRow("Real Audio Visualizer", "Bars follow the actual sound instead of a loop.",
                      isOn: $prefs.realVisualizer)
        }
        SettingsGroup(titles: ["Vinyl Record", "Scratch Sound"]) {
            ToggleRow("Vinyl Record", "A spinning record instead of flat album art.", isOn: $prefs.vinyl)
            ToggleRow("Scratch Sound", "A record scratch when you drag the vinyl.", isOn: $prefs.scratchSound)
                .disabled(!prefs.vinyl)
        }
    }
}

private struct LockScreenSettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        SettingsGroup(titles: ["Music on Lock Screen", "Full-Screen Album Art"]) {
            ToggleRow("Music on Lock Screen", "A Now Playing card on the lock screen.", isOn: $prefs.lockScreenMusic)
            ToggleRow("Full-Screen Album Art", "The artwork fills the lock screen behind the player.",
                      isOn: $prefs.lockScreenFullArt)
                .disabled(!prefs.lockScreenMusic)
        }
    }
}

private struct NotificationSettings: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var hud = HUDStatus.shared
    @State private var hooksReady = HookInstaller.allInstalled
    @State private var hookMessage: String?

    var body: some View {
        SettingsGroup(titles: ["Device & Wi-Fi Alerts", "Listening Mode Alerts"]) {
            ToggleRow("Device & Wi-Fi Alerts", "Chargers, USB drives, Bluetooth devices and Wi-Fi drops.",
                      isOn: $prefs.deviceAlerts)
            ToggleRow("Listening Mode Alerts", "When AirPods switch Noise Cancellation, Transparency or Adaptive.",
                      isOn: $prefs.listeningModeAlerts)
        }
        SettingsGroup(titles: ["Notifications in Notch", "Hide Corner Banners"]) {
            ToggleRow("Notifications in Notch", "Other apps' notifications drop out of the notch.",
                      isOn: $prefs.notificationsInNotch)
            ToggleRow("Hide Corner Banners", "Hide the macOS banner in the corner while it shows in the notch.",
                      isOn: $prefs.hideSystemBanners)
                .disabled(!prefs.notificationsInNotch)
        }
        SettingsGroup(titles: ["Claude Code Pop-ups", "Codex Pop-ups", "Pop-up Setup"]) {
            ToggleRow("Claude Code Pop-ups", "A pop-up when a Claude Code conversation finishes.",
                      isOn: $prefs.claudePopups)
            ToggleRow("Codex Pop-ups", "A pop-up when a Codex task finishes.", isOn: $prefs.codexPopups)
            SettingRow("Pop-up Setup", hooksReady ? "Claude Code and Codex are connected."
                       : (hookMessage ?? "One-time setup so Claude Code and Codex can reach the notch.")) {
                if hooksReady {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Set Up") {
                        hookMessage = HookInstaller.install()
                        hooksReady = HookInstaller.allInstalled
                    }
                }
            }
        }
        SettingsGroup(titles: ["Volume & Brightness in Notch", "Accessibility"]) {
            ToggleRow("Volume & Brightness in Notch",
                      prefs.systemHUD ? "Replaces Apple's volume and brightness pop-ups."
                                      : "Using Apple's original volume and brightness pop-ups.",
                      isOn: $prefs.systemHUD)
            SettingRow("Accessibility", hud.trusted ? "Allowed. My Notch can replace the system pop-ups."
                                                    : "Needed to replace the system pop-ups.") {
                if hud.trusted {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Allow\u{2026}") {
                        SystemHUD.shared.requestAccess()
                        openPrivacy("Privacy_Accessibility")
                    }
                }
            }
        }
    }
}

private struct PortalSettings: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var portal = PortalReceiver.shared

    private static let styles: [(PortalStyle, String)] = [
        (.rainbow, "Rainbow"), (.plane, "Paper Plane"), (.volcano, "Volcano"), (.glide, "Glide"),
    ]

    var body: some View {
        SettingsGroup(titles: ["iPhone Portal", "Pairing Code"],
                      footer: "Get Portal on your iPhone, or Portal for Windows on a PC, on the same Wi-Fi, then type the pairing code once. Each code works one time.") {
            ToggleRow("iPhone Portal", "Throw photos, files and text from your iPhone onto this Mac.", isOn: $prefs.portal)
            if prefs.portal {
                SettingRow("Pairing Code", portal.connectedName.map { "Connected to \($0)." }
                           ?? "Type this in Portal to pair a new device.") {
                    Text(portal.pairCode)
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
        if prefs.portal {
            SettingsGroup(titles: ["Paired Devices"], header: "Paired Devices") {
                if portal.pairedNames.isEmpty {
                    SettingRow("Paired Devices", "Nothing paired yet.") { EmptyView() }
                }
                ForEach(portal.pairedNames.sorted(by: { $0.value < $1.value }), id: \.key) { id, name in
                    SettingRow(name) {
                        Button("Forget") { portal.forget(id) }
                    }
                    .environment(\.settingsQuery, "")
                }
            }
        }
        SettingsGroup(titles: ["Animate AirDrops", "AirDrop Landing Style"], header: "AirDrop") {
            ToggleRow("Animate AirDrops", "Files AirDropped to this Mac land with the Portal animation.",
                      isOn: $prefs.airDropLanding)
            SettingRow("AirDrop Landing Style", "How AirDropped files fly in.") {
                Picker("AirDrop Landing Style", selection: $prefs.airDropStyle) {
                    ForEach(Self.styles, id: \.0) { Text($0.1).tag($0.0.rawValue) }
                }
                .labelsHidden()
                .fixedSize()
            }
            .disabled(!prefs.airDropLanding)
        }
    }
}

private struct WeatherFocusSettings: View {
    @ObservedObject private var prefs = Prefs.shared
    @AppStorage("weatherCity") private var city: String?

    var body: some View {
        SettingsGroup(titles: ["Weather", "Big Weather Page", "Location"], header: "Weather") {
            ToggleRow("Weather", "Today's weather in the Calendar tab.", isOn: $prefs.weather)
            ToggleRow("Big Weather Page", "Open on a full weather page instead of one line.",
                      isOn: $prefs.weatherAltLayout)
                .disabled(!prefs.weather)
            SettingRow("Location", city ?? "This Mac's current location.") {
                Button("Change\u{2026}") { Weather.shared.promptForCity() }
            }
            .disabled(!prefs.weather)
        }
        SettingsGroup(titles: ["Focus in Notch"], header: "Focus",
                      footer: "Focus is read from macOS's Focus files, which needs Full Disk Access for My Notch. Without it the Focus symbol stays hidden.") {
            ToggleRow("Focus in Notch", "Show the active Focus beside the notch.", isOn: $prefs.focusInNotch)
            SettingRow("Full Disk Access", "Privacy & Security \u{203A} Full Disk Access.") {
                Button("Open\u{2026}") { openPrivacy("Privacy_AllFiles") }
            }
            .environment(\.settingsQuery, "")
        }
    }
}

private struct ShelfSettings: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var shelf = ShelfController.shared

    var body: some View {
        SettingsGroup(titles: ["Open Tray on Hover", "Tray"]) {
            ToggleRow("Open Tray on Hover", "When the tray holds files, hovering the notch opens it.",
                      isOn: $prefs.shelfAutoOpen)
            SettingRow("Tray", shelf.items.isEmpty ? "The tray is empty."
                       : "^[\(shelf.items.count) file](inflect: true) in the tray.") {
                Button("Empty Tray") { shelf.clear() }
                    .disabled(shelf.items.isEmpty)
            }
        }
    }
}

private struct DisplaySettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        SettingsGroup(titles: ["Rounded Screen Corners"]) {
            ToggleRow("Rounded Screen Corners", "Round the bottom corners of the screen to match the top.",
                      isOn: $prefs.roundedCorners)
        }
    }
}

private struct AboutSettings: View {
    @Environment(\.settingsQuery) private var query

    var body: some View {
        if query.isEmpty {
            Section {
                VStack(spacing: 6) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 72, height: 72)
                    Text("My Notch").font(.system(size: 17, weight: .semibold))
                    Text("Version \(appVersion)").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
        }
        SettingsGroup(titles: ["GitHub", "Quit My Notch"]) {
            SettingRow("GitHub", "Source, releases and issues.") {
                Link("Open", destination: URL(string: "https://github.com/\(Updater.repo)")!)
            }
            SettingRow("Quit My Notch", "The island goes away until you open the app again.") {
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
    }
}
