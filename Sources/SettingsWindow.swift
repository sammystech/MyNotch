import SwiftUI
import AppKit
import Combine
import Collaboration

// MARK: - Sections

/// The Settings window's sidebar. Every pref lives in exactly one section.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, media, lockScreen, sensory, battery, focus, weather, notifications, portal, shelf, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .media: return "Media"
        case .lockScreen: return "Lock Screen"
        case .sensory: return "Sensory"
        case .battery: return "Battery & Devices"
        case .focus: return "Focus"
        case .weather: return "Weather"
        case .notifications: return "Notifications"
        case .portal: return "Portal"
        case .shelf: return "Shelf"
        case .about: return "About"
        }
    }

    /// Shorter label for the sidebar, where the full title would truncate.
    var sidebarTitle: String { self == .battery ? "Battery" : title }

    /// Filled glyph for the sidebar tile.
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .media: return "play.fill"
        case .lockScreen: return "lock.fill"
        case .sensory: return "speaker.wave.2.fill"
        case .battery: return "bolt.fill"
        case .focus: return "moon.fill"
        case .weather: return "cloud.fill"
        case .notifications: return "bell.fill"
        case .portal: return "laptopcomputer.and.iphone"
        case .shelf: return "tray.full.fill"
        case .about: return "info.circle.fill"
        }
    }

    /// Outline glyph beside the page title.
    var headerSymbol: String {
        switch self {
        case .general: return "gearshape"
        case .media: return "play"
        case .lockScreen: return "lock"
        case .sensory: return "speaker.wave.2"
        case .battery: return "bolt"
        case .focus: return "moon"
        case .weather: return "cloud"
        case .notifications: return "bell"
        case .portal: return "laptopcomputer.and.iphone"
        case .shelf: return "tray.full"
        case .about: return "info.circle"
        }
    }

    /// Sidebar groups: (header, sections). General sits on its own at the top.
    static let groups: [(String?, [SettingsSection])] = [
        (nil, [.general]),
        ("Music", [.media, .lockScreen]),
        ("Notch", [.sensory, .battery, .focus, .weather, .notifications]),
        ("Extras", [.portal, .shelf]),
        ("My Notch", [.about]),
    ]

    /// Row titles in this section, for the sidebar search (keep in step with the views below).
    var rowTitles: [String] {
        switch self {
        case .general:
            return ["Open at Login", "Show Island On", "Mirror Tab", "Music Tab", "Tray Tab", "Calendar Tab",
                    "Hide Notch", "Hide Notch Shortcut", "Rounded Screen Corners", "Look"]
        case .media:
            return ["Music in the Notch", "Lyrics", "Real Audio Visualizer", "Vinyl Record", "Scratch Sound"]
        case .lockScreen:
            return ["Music on Lock Screen", "Full-Screen Album Art"]
        case .sensory:
            return ["Volume & Brightness in Notch", "Accessibility", "Haptic Feedback"]
        case .battery:
            return ["Device & Wi-Fi Alerts", "Listening Mode Alerts", "Bluetooth"]
        case .focus:
            return ["Focus in Notch", "Full Disk Access"]
        case .weather:
            return ["Weather", "Big Weather Page", "Location"]
        case .notifications:
            return ["Notifications in Notch", "Hide Corner Banners", "Accessibility", "Claude Code Pop-ups", "Codex Pop-ups", "Pop-up Setup"]
        case .portal:
            return ["iPhone Portal", "Pairing Code", "Paired Devices", "Animate AirDrops", "AirDrop Landing Style"]
        case .shelf:
            return ["Open Tray on Hover", "Tray"]
        case .about:
            return ["Install Updates Automatically", "Check for Updates", "GitHub", "Run Setup Again", "Quit My Notch"]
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

// MARK: - Palette

/// Flat greys sampled from the reference design; Light is the same layout inverted.
struct SettingsPalette {
    let window, sidebar, divider, field, selection, tile, tileBorder: Color
    let card, cardBorder, separator, trackOff, trackOn, capsule, capsuleBorder: Color
    let text, groupHeader, label, footnote, subtitle, glyph: Color

    private static func g(_ v: Double) -> Color { Color(.sRGB, red: v / 255, green: (v - 2) / 255, blue: (v - 2) / 255) }

    static let dark = SettingsPalette(
        window: g(50), sidebar: g(52), divider: g(70), field: g(64), selection: g(70), tile: g(64), tileBorder: g(87),
        card: g(60), cardBorder: g(84), separator: g(74), trackOff: g(80), trackOn: g(104), capsule: g(76), capsuleBorder: g(101),
        text: Color(white: 0.96), groupHeader: g(98), label: g(135), footnote: g(135), subtitle: g(155), glyph: .white)

    static let light = SettingsPalette(
        window: Color(white: 0.955), sidebar: Color(white: 0.94), divider: Color(white: 0.85), field: Color(white: 0.885),
        selection: Color(white: 0.875), tile: .white, tileBorder: Color(white: 0.84),
        card: .white, cardBorder: Color(white: 0.86), separator: Color(white: 0.89), trackOff: Color(white: 0.84),
        trackOn: Color(white: 0.20), capsule: Color(white: 0.95), capsuleBorder: Color(white: 0.82),
        text: Color(white: 0.1), groupHeader: Color(white: 0.55), label: Color(white: 0.46), footnote: Color(white: 0.46),
        subtitle: Color(white: 0.42), glyph: Color(white: 0.15))

    static func of(_ scheme: ColorScheme) -> SettingsPalette { scheme == .light ? light : dark }
}

private struct PaletteReader<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let content: (SettingsPalette) -> Content
    var body: some View { content(.of(scheme)) }
}

// MARK: - Window

/// The one Settings window (menu bar "Settings…", the notch's gear card, end of setup).
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    static let size = CGSize(width: 600, height: 870)
    static let minSize = CGSize(width: 560, height: 640)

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
        let w = Self.makeWindow(model: model, look: Theme.shared.look)
        w.center()
        w.setFrameAutosaveName("MyNotchSettings2")
        w.delegate = self
        lookSub = Theme.shared.$look.receive(on: DispatchQueue.main).sink { [weak w] look in
            if let w { Self.applyLook(look, to: w) }
        }
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// No visible title bar: content runs under a transparent titlebar, and an
    /// empty unified toolbar makes it tall enough that the traffic lights sit
    /// inside the top of the sidebar.
    private static func makeWindow(model: SettingsModel, look: Look) -> NSWindow {
        let w = SettingsNSWindow(contentRect: NSRect(origin: .zero, size: size),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                 backing: .buffered, defer: false)
        w.title = "My Notch Settings"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.titlebarSeparatorStyle = .none
        let bar = NSToolbar(identifier: "MyNotchSettings")
        bar.showsBaselineSeparator = false
        w.toolbar = bar
        w.toolbarStyle = .unified
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.contentMinSize = minSize
        w.contentView = NSHostingView(rootView: SettingsRootView(model: model))
        w.setContentSize(size)
        applyLook(look, to: w)
        return w
    }

    /// Dark and Glass draw in Dark Aqua, Light in Aqua.
    static func appearance(for look: Look) -> NSAppearance? {
        NSAppearance(named: look == .light ? .aqua : .darkAqua)
    }

    private static func applyLook(_ look: Look, to w: NSWindow) {
        w.appearance = appearance(for: look)
        let p = look == .light ? SettingsPalette.light : .dark
        w.backgroundColor = NSColor(p.window)
    }

    func windowWillClose(_ notification: Notification) {
        lookSub = nil
        window = nil
        // An LSUIElement app has nothing else to show: hand focus back.
        if let prev = previousApp, !prev.isTerminated { prev.activate() }
        previousApp = nil
    }

    // MARK: Offscreen render (MYNOTCH_SETTINGSRENDER=<dir>)

    /// Renders every section (the real window, chrome included, plus a
    /// full-length detail pane) and a search state in Dark and Light to PNGs,
    /// returns true (the caller quits before anything starts).
    @MainActor static func renderIfRequested() -> Bool {
        guard let dir = ProcessInfo.processInfo.environment["MYNOTCH_SETTINGSRENDER"] else { return false }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let saved = Theme.shared.look
        for look in [Look.dark, .light] {
            Theme.shared.look = look
            // Search state: "pop" keeps only matching sections and rows.
            let searching = SettingsModel(); searching.query = "pop"; searching.selected = .notifications
            writeWindow(searching, look: look, to: out.appendingPathComponent("settings-search-\(look.rawValue).png"))
            for (i, section) in SettingsSection.allCases.enumerated() {
                let m = SettingsModel(); m.selected = section
                let name = String(format: "settings-%02d-%@-%@", i + 1, section.rawValue, look.rawValue)
                writeWindow(m, look: look, to: out.appendingPathComponent("\(name).png"))
                // Full length: a tall detail pane, so nothing hides below the fold.
                let tall = CGSize(width: size.width - SettingsRootView.sidebarWidth, height: 1400)
                writeView(SettingsDetail(section: section, scrolls: false).frame(width: tall.width, height: tall.height, alignment: .top),
                          size: tall, look: look, to: out.appendingPathComponent("\(name)-full.png"))
            }
        }
        Theme.shared.look = saved
        return true
    }

    /// The real window, offscreen, drawn with its frame view so the traffic lights show.
    @MainActor private static func writeWindow(_ model: SettingsModel, look: Look, to url: URL) {
        let w = makeWindow(model: model, look: look)
        w.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        w.orderFrontRegardless()
        settle(w.contentView!)
        save(w.contentView!.superview!, to: url)
        w.orderOut(nil)
    }

    @MainActor private static func writeView<V: View>(_ view: V, size: CGSize, look: Look, to url: URL) {
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                         styleMask: [.borderless], backing: .buffered, defer: false)
        applyLook(look, to: w)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        w.contentView = host
        w.orderFrontRegardless()
        settle(host)
        save(host, to: url)
        w.orderOut(nil)
    }

    @MainActor private static func settle(_ v: NSView) {
        for _ in 0..<5 {
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        }
    }

    @MainActor private static func save(_ v: NSView, to url: URL) {
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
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
    static let sidebarWidth: CGFloat = 178
    @ObservedObject var model: SettingsModel

    var body: some View {
        PaletteReader { p in
            HStack(spacing: 0) {
                SettingsSidebar(model: model)
                    .frame(width: Self.sidebarWidth)
                p.divider.frame(width: 1)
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
}

// MARK: - Sidebar

struct SettingsSidebar: View {
    @ObservedObject var model: SettingsModel

    private var visible: [SettingsSection] { SettingsSection.allCases.filter { $0.matches(model.query) } }

    var body: some View {
        PaletteReader { p in
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 57)   // traffic lights
                searchField(p)
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(Array(SettingsSection.groups.enumerated()), id: \.offset) { _, group in
                            let shown = group.1.filter(visible.contains)
                            if !shown.isEmpty {
                                if let header = group.0 {
                                    Text(header)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(p.groupHeader)
                                        .padding(.leading, 10)
                                        .padding(.top, 14)
                                        .padding(.bottom, -2)
                                }
                                ForEach(shown) { item($0, p) }
                            }
                        }
                        if visible.isEmpty {
                            Text("No Results")
                                .font(.system(size: 13))
                                .foregroundStyle(p.footnote)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 20)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 11)
                    .padding(.bottom, 16)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .background(p.sidebar)
        }
        .onChange(of: model.query) { _ in
            if !visible.contains(model.selected), let first = visible.first { model.selected = first }
        }
    }

    private func searchField(_ p: SettingsPalette) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(p.footnote)
            TextField("Search", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
            if !model.query.isEmpty {
                Button { model.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(p.footnote)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 30)
        .background(Capsule().fill(p.field))
        .padding(.horizontal, 16)
    }

    private func item(_ s: SettingsSection, _ p: SettingsPalette) -> some View {
        let on = s == model.selected
        return Button { model.selected = s } label: {
            HStack(spacing: 8.5) {
                SettingsTile(symbol: s.symbol)
                Text(s.sidebarTitle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(p.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6.5)
            .frame(height: 43)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(on ? p.selection : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Dark rounded-square tile with a hairline border and a white monochrome glyph.
struct SettingsTile: View {
    let symbol: String
    var size: CGFloat = 30

    var body: some View {
        PaletteReader { p in
            RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                .fill(p.tile)
                .overlay(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .strokeBorder(p.tileBorder, lineWidth: 1))
                .frame(width: size, height: size)
                .overlay(Image(systemName: symbol)
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(p.glyph))
        }
    }
}

// MARK: - Controls

/// Wide monochrome switch: a pill knob in a capsule track.
struct SettingsSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        PaletteReader { p in
            Capsule()
                .fill(configuration.isOn ? p.trackOn : p.trackOff)
                .frame(width: 54, height: 24)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule().fill(Color.white)
                        .frame(width: 32, height: 20)
                        .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                        .padding(2)
                }
                .animation(.spring(response: 0.25, dampingFraction: 0.8), value: configuration.isOn)
                .contentShape(Capsule())
                .onTapGesture { configuration.isOn.toggle() }
                .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
        }
    }
}

/// Pop-up menu drawn as plain text + a chevron on the right.
struct SettingsMenu: View {
    let options: [(id: String, title: String)]
    @Binding var selection: String

    var body: some View {
        PaletteReader { p in
            Menu {
                ForEach(options, id: \.id) { o in
                    Button { selection = o.id } label: {
                        if o.id == selection { Label(o.title, systemImage: "checkmark") } else { Text(o.title) }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(options.first { $0.id == selection }?.title ?? selection)
                        .font(.system(size: 14, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(p.text)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}

/// Small capsule button, the same shape as the value capsules.
struct SettingsCapsuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PaletteReader { p in
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(p.text)
                .padding(.horizontal, 14)
                .frame(height: 26)
                .background(Capsule().fill(p.capsule))
                .overlay(Capsule().strokeBorder(p.capsuleBorder, lineWidth: 0.5))
                .opacity(configuration.isPressed ? 0.7 : 1)
        }
    }
}

// MARK: - Rows

/// One card row: title on the left, the control on the right, separator above.
struct SettingRow<Control: View>: View {
    @Environment(\.settingsQuery) private var query
    @Environment(\.isEnabled) private var enabled
    let title: String
    var icon: String? = nil
    let control: Control

    init(_ title: String, icon: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title; self.icon = icon; self.control = control()
    }

    var body: some View {
        if SettingsSearch.matches(title, query) {
            PaletteReader { p in
                HStack(spacing: 12) {
                    if let icon {
                        Image(systemName: icon)
                            .font(.system(size: 16, weight: .regular))
                            .foregroundStyle(p.text)
                            .frame(width: 22)
                    }
                    Text(title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                    Spacer(minLength: 12)
                    control
                }
                .opacity(enabled ? 1 : 0.4)
                .padding(.horizontal, 20)
                .frame(height: 53)
                .overlay(alignment: .top) { p.separator.frame(height: 0.5).padding(.horizontal, 20) }
            }
        }
    }
}

struct ToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) { self.title = title; _isOn = isOn }

    var body: some View {
        SettingRow(title) {
            Toggle(title, isOn: $isOn).toggleStyle(SettingsSwitchStyle()).labelsHidden()
        }
    }
}

/// Grey value text beside a row's control.
private struct ValueText: View {
    let text: String
    var mono = false
    var body: some View {
        PaletteReader { p in
            Text(text)
                .font(mono ? .system(size: 17, weight: .semibold, design: .monospaced) : .system(size: 14))
                .foregroundStyle(mono ? p.text : p.footnote)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

/// Small grey label, a rounded card of rows, an optional centred footnote.
/// Disappears when a search hides all of its rows.
struct SettingsGroup<Content: View>: View {
    @Environment(\.settingsQuery) private var query
    let titles: [String]
    var header: String? = nil
    var footer: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        if titles.contains(where: { SettingsSearch.matches($0, query) }) {
            PaletteReader { p in
                VStack(alignment: .leading, spacing: 9) {
                    if let header {
                        Text(header)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(p.label)
                            .padding(.leading, 20)
                    }
                    VStack(spacing: 0) { content }
                        .padding(.top, -0.5)   // hides the first row's separator
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(p.card))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(p.cardBorder, lineWidth: 0.5))
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    if let footer, query.isEmpty {
                        Text(footer)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(p.footnote)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 16)
                    }
                }
            }
        }
    }
}

// MARK: - Detail

struct SettingsDetail: View {
    let section: SettingsSection
    var query: String = ""
    var scrolls = true

    var body: some View {
        PaletteReader { p in
            Group {
                if scrolls { ScrollView { page(p) } } else { page(p) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(p.window)
        }
    }

    private func page(_ p: SettingsPalette) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 11) {
                Image(systemName: section.headerSymbol)
                    .font(.system(size: 22, weight: .regular))
                    .frame(width: 26)
                Text(section.title).font(.system(size: 22.5, weight: .bold))
            }
            .foregroundStyle(p.text)
            .padding(.leading, 1)
            .frame(height: 46)
            .padding(.top, 46)
            .padding(.bottom, 6)
            content
                .environment(\.settingsQuery, query)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 28)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var content: some View {
        switch section {
        case .general: GeneralSettings()
        case .media: MediaSettings()
        case .lockScreen: LockScreenSettings()
        case .sensory: SensorySettings()
        case .battery: BatterySettings()
        case .focus: FocusSettings()
        case .weather: WeatherSettings()
        case .notifications: NotificationSettings()
        case .portal: PortalSettings()
        case .shelf: ShelfSettings()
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

/// The Mac user's account picture and full name.
private enum MacUser {
    static let name: String = { let n = NSFullUserName(); return n.isEmpty ? NSUserName() : n }()
    static let picture: NSImage? = CBIdentity(name: NSUserName(), authority: .default())?.image
}

/// Centred avatar + name + grey subtitle at the top of a page.
private struct ProfileHeader: View {
    @Environment(\.settingsQuery) private var query
    let image: NSImage?
    let title: String
    let subtitle: String
    var square = false

    var body: some View {
        if query.isEmpty {
            PaletteReader { p in
                VStack(spacing: 0) {
                    Group {
                        if let image {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            ZStack {
                                Color(white: 0.82)
                                Image(systemName: "person.fill")
                                    .font(.system(size: 42))
                                    .foregroundStyle(Color(white: 0.55))
                            }
                        }
                    }
                    .frame(width: 84, height: 84)
                    .clipShape(square ? AnyShape(RoundedRectangle(cornerRadius: 19, style: .continuous)) : AnyShape(Circle()))
                    .padding(.bottom, 11)
                    Text(title)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(p.text)
                    Text(subtitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(p.subtitle)
                        .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, -6)
                .padding(.bottom, 6)
            }
        }
    }
}

private struct GeneralSettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        ProfileHeader(image: MacUser.picture, title: MacUser.name, subtitle: "My Notch \(appVersion)")
        SettingsGroup(titles: ["Open at Login"]) {
            ToggleRow("Open at Login", isOn: $prefs.launchAtLogin)
        }
        SettingsGroup(titles: ["Show Island On"], header: "Display",
                      footer: "Choose which screen shows the island.") {
            SettingRow("Show Island On", icon: "display") {
                SettingsMenu(options: IslandScreen.choices, selection: $prefs.islandScreen)
            }
        }
        SettingsGroup(titles: ["Mirror Tab", "Music Tab", "Tray Tab", "Calendar Tab"], header: "Tabs",
                      footer: "The buttons beside the notch when it's open.") {
            ToggleRow("Mirror Tab", isOn: $prefs.mirrorTab)
            ToggleRow("Music Tab", isOn: $prefs.musicTab)
            ToggleRow("Tray Tab", isOn: $prefs.shelfTab)
            ToggleRow("Calendar Tab", isOn: $prefs.calendarTab)
        }
        SettingsGroup(titles: ["Hide Notch", "Hide Notch Shortcut", "Rounded Screen Corners"], header: "Visibility",
                      footer: "The shortcut, \u{2303}\u{2325}\u{2318}N, hides or shows the island from any app.") {
            ToggleRow("Hide Notch", isOn: $prefs.notchHidden)
            ToggleRow("Hide Notch Shortcut", isOn: $prefs.hideShortcut)
            ToggleRow("Rounded Screen Corners", isOn: $prefs.roundedCorners)
        }
        SettingsGroup(titles: ["Look"], header: "Appearance",
                      footer: "How the open island is drawn.") {
            SettingRow("Look") {
                SettingsMenu(options: Look.allCases.map { (id: $0.rawValue, title: $0.title) }, selection: $prefs.look)
            }
        }
    }
}

private struct MediaSettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        SettingsGroup(titles: ["Music in the Notch", "Lyrics", "Real Audio Visualizer"], header: "Now Playing",
                      footer: "Lyrics are looked up on lrclib.net by song title and artist. Switch speakers with the AirPlay button in the Music tab.") {
            ToggleRow("Music in the Notch", isOn: $prefs.musicIsland)
            ToggleRow("Lyrics", isOn: $prefs.lyrics)
            ToggleRow("Real Audio Visualizer", isOn: $prefs.realVisualizer)
        }
        SettingsGroup(titles: ["Vinyl Record", "Scratch Sound"], header: "Vinyl",
                      footer: "A spinning record instead of flat album art. Drag it to scratch.") {
            ToggleRow("Vinyl Record", isOn: $prefs.vinyl)
            ToggleRow("Scratch Sound", isOn: $prefs.scratchSound)
                .disabled(!prefs.vinyl)
        }
    }
}

private struct LockScreenSettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        SettingsGroup(titles: ["Music on Lock Screen", "Full-Screen Album Art"],
                      footer: "A Now Playing card on the lock screen, with the artwork filling the screen behind it if you like.") {
            ToggleRow("Music on Lock Screen", isOn: $prefs.lockScreenMusic)
            ToggleRow("Full-Screen Album Art", isOn: $prefs.lockScreenFullArt)
                .disabled(!prefs.lockScreenMusic)
        }
    }
}

/// "Allowed ✓", or a button to go and allow it.
private struct AllowedValue: View {
    let allowed: Bool
    let ask: () -> Void
    var body: some View {
        if allowed {
            ValueText(text: "Allowed")
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
        } else {
            Button("Allow\u{2026}", action: ask).buttonStyle(SettingsCapsuleButtonStyle())
        }
    }
}

private struct AccessibilityRow: View {
    @ObservedObject private var hud = HUDStatus.shared
    var body: some View {
        SettingRow("Accessibility") {
            AllowedValue(allowed: hud.trusted) {
                SystemHUD.shared.requestAccess()
                openPrivacy("Privacy_Accessibility")
            }
        }
    }
}

private struct SensorySettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        SettingsGroup(titles: ["Volume & Brightness in Notch", "Accessibility"], header: "System HUD",
                      footer: prefs.systemHUD ? "Replaces Apple's volume and brightness pop-ups. Needs Accessibility."
                                              : "Using Apple's original volume and brightness pop-ups.") {
            ToggleRow("Volume & Brightness in Notch", isOn: $prefs.systemHUD)
            AccessibilityRow()
        }
        SettingsGroup(titles: ["Haptic Feedback"], header: "Haptics",
                      footer: "One light tap on the trackpad after you click.") {
            ToggleRow("Haptic Feedback", isOn: $prefs.haptics)
        }
    }
}

private struct BatterySettings: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var bluetooth = BluetoothAccess.shared

    var body: some View {
        SettingsGroup(titles: ["Device & Wi-Fi Alerts"], header: "Devices",
                      footer: "Chargers, USB drives, Bluetooth devices and Wi-Fi drops.") {
            ToggleRow("Device & Wi-Fi Alerts", isOn: $prefs.deviceAlerts)
        }
        SettingsGroup(titles: ["Listening Mode Alerts"], header: "AirPods",
                      footer: "When AirPods switch Noise Cancellation, Transparency or Adaptive.") {
            ToggleRow("Listening Mode Alerts", isOn: $prefs.listeningModeAlerts)
        }
        SettingsGroup(titles: ["Bluetooth"], header: "Permission",
                      footer: "Needed for Bluetooth devices and AirPods. Chargers, USB and Wi-Fi work without it.") {
            SettingRow("Bluetooth") {
                AllowedValue(allowed: bluetooth.state == .granted) {
                    if bluetooth.state == .denied { openPrivacy("Privacy_Bluetooth") } else { bluetooth.request() }
                }
            }
        }
    }
}

private struct FocusSettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        SettingsGroup(titles: ["Focus in Notch", "Full Disk Access"],
                      footer: "Focus is read from macOS's Focus files, which needs Full Disk Access for My Notch. Without it the Focus symbol stays hidden.") {
            ToggleRow("Focus in Notch", isOn: $prefs.focusInNotch)
            SettingRow("Full Disk Access") {
                Button("Open\u{2026}") { openPrivacy("Privacy_AllFiles") }
                    .buttonStyle(SettingsCapsuleButtonStyle())
            }
        }
    }
}

private struct WeatherSettings: View {
    @ObservedObject private var prefs = Prefs.shared
    @AppStorage("weatherCity") private var city: String?

    var body: some View {
        SettingsGroup(titles: ["Weather", "Big Weather Page", "Location"],
                      footer: "Today's weather in the Calendar tab. The big page opens on a full forecast instead of one line.") {
            ToggleRow("Weather", isOn: $prefs.weather)
            ToggleRow("Big Weather Page", isOn: $prefs.weatherAltLayout)
                .disabled(!prefs.weather)
            SettingRow("Location") {
                ValueText(text: city ?? "Current Location")
                Button("Change\u{2026}") { Weather.shared.promptForCity() }
                    .buttonStyle(SettingsCapsuleButtonStyle())
            }
            .disabled(!prefs.weather)
        }
    }
}

private struct NotificationSettings: View {
    @ObservedObject private var prefs = Prefs.shared
    @State private var hooksReady = HookInstaller.allInstalled
    @State private var hookMessage: String?

    var body: some View {
        SettingsGroup(titles: ["Notifications in Notch", "Hide Corner Banners", "Accessibility"], header: "Notifications",
                      footer: "Other apps' notifications drop out of the notch; the corner banner can stay hidden. Needs Accessibility.") {
            ToggleRow("Notifications in Notch", isOn: $prefs.notificationsInNotch)
            ToggleRow("Hide Corner Banners", isOn: $prefs.hideSystemBanners)
                .disabled(!prefs.notificationsInNotch)
            AccessibilityRow()
        }
        SettingsGroup(titles: ["Claude Code Pop-ups", "Codex Pop-ups", "Pop-up Setup"], header: "Pop-ups",
                      footer: hooksReady ? "A pop-up when a Claude Code conversation or Codex task finishes."
                                         : (hookMessage ?? "One-time setup so Claude Code and Codex can reach the notch.")) {
            ToggleRow("Claude Code Pop-ups", isOn: $prefs.claudePopups)
            ToggleRow("Codex Pop-ups", isOn: $prefs.codexPopups)
            SettingRow("Pop-up Setup") {
                if hooksReady {
                    ValueText(text: "Connected")
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Set Up") {
                        hookMessage = HookInstaller.install()
                        hooksReady = HookInstaller.allInstalled
                    }
                    .buttonStyle(SettingsCapsuleButtonStyle())
                }
            }
        }
    }
}

private struct PortalSettings: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var portal = PortalReceiver.shared

    private static let styles: [(id: String, title: String)] = [
        (PortalStyle.rainbow.rawValue, "Rainbow"), (PortalStyle.plane.rawValue, "Paper Plane"),
        (PortalStyle.volcano.rawValue, "Volcano"), (PortalStyle.glide.rawValue, "Glide"),
    ]

    var body: some View {
        SettingsGroup(titles: ["iPhone Portal", "Pairing Code"],
                      footer: portal.connectedName.map { "Connected to \($0)." }
                          ?? "Get Portal on your iPhone, or Portal for Windows on a PC, on the same Wi-Fi, then type the pairing code once. What you send isn't encrypted, so use it on Wi-Fi you trust.") {
            ToggleRow("iPhone Portal", isOn: $prefs.portal)
            if prefs.portal {
                SettingRow("Pairing Code") { ValueText(text: portal.pairCode, mono: true) }
            }
        }
        if prefs.portal {
            SettingsGroup(titles: ["Paired Devices"], header: "Paired Devices") {
                if portal.pairedNames.isEmpty {
                    SettingRow("Paired Devices") { ValueText(text: "None yet") }
                }
                ForEach(portal.pairedNames.sorted(by: { $0.value < $1.value }), id: \.key) { id, name in
                    SettingRow(name, icon: "iphone") {
                        Button("Forget") { portal.forget(id) }
                            .buttonStyle(SettingsCapsuleButtonStyle())
                    }
                    .environment(\.settingsQuery, "")
                }
            }
        }
        SettingsGroup(titles: ["Animate AirDrops", "AirDrop Landing Style"], header: "AirDrop",
                      footer: "Files AirDropped to this Mac land with the Portal animation.") {
            ToggleRow("Animate AirDrops", isOn: $prefs.airDropLanding)
            SettingRow("AirDrop Landing Style") {
                SettingsMenu(options: Self.styles, selection: $prefs.airDropStyle)
            }
            .disabled(!prefs.airDropLanding)
        }
    }
}

private struct ShelfSettings: View {
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var shelf = ShelfController.shared

    var body: some View {
        SettingsGroup(titles: ["Open Tray on Hover", "Tray"],
                      footer: "When the tray holds files, hovering the notch opens it.") {
            ToggleRow("Open Tray on Hover", isOn: $prefs.shelfAutoOpen)
            SettingRow("Tray") {
                ValueText(text: shelf.items.isEmpty ? "Empty" : shelf.items.count == 1 ? "1 file" : "\(shelf.items.count) files")
                Button("Empty Tray") { shelf.clear() }
                    .buttonStyle(SettingsCapsuleButtonStyle())
                    .disabled(shelf.items.isEmpty)
            }
        }
    }
}

private struct AboutSettings: View {
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        ProfileHeader(image: NSApp.applicationIconImage, title: "My Notch", subtitle: "Version \(appVersion)", square: true)
        SettingsGroup(titles: ["Install Updates Automatically", "Check for Updates"], header: "Updates",
                      footer: prefs.autoUpdate ? "New versions download and install in the background."
                                               : "You'll be told once about each new version.") {
            ToggleRow("Install Updates Automatically", isOn: $prefs.autoUpdate)
            SettingRow("Check for Updates") {
                Button("Check Now") { Updater.shared.checkNow() }
                    .buttonStyle(SettingsCapsuleButtonStyle())
            }
        }
        SettingsGroup(titles: ["GitHub", "Run Setup Again", "Quit My Notch"], header: "My Notch") {
            SettingRow("GitHub") {
                Button("Open") { NSWorkspace.shared.open(URL(string: "https://github.com/\(Updater.repo)")!) }
                    .buttonStyle(SettingsCapsuleButtonStyle())
            }
            SettingRow("Run Setup Again") {
                Button("Run Setup\u{2026}") { Onboarding.shared.show() }
                    .buttonStyle(SettingsCapsuleButtonStyle())
            }
            SettingRow("Quit My Notch") {
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(SettingsCapsuleButtonStyle())
            }
        }
    }
}
