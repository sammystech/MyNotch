import SwiftUI
import ServiceManagement

/// User-facing preferences, persisted in UserDefaults.
final class Prefs: ObservableObject {
    static let shared = Prefs()

    @Published var haptics: Bool { didSet { set(haptics, "prefHaptics") } }
    @Published var shelfAutoOpen: Bool { didSet { set(shelfAutoOpen, "prefShelfAutoOpen") } }
    @Published var musicIsland: Bool { didSet { set(musicIsland, "prefMusicIsland"); MusicController.shared.syncIsland() } }
    @Published var scratchSound: Bool { didSet { set(scratchSound, "prefScratchSound") } }
    @Published var launchAtLogin: Bool {
        didSet {
            guard !readingLogin else { return }
            set(launchAtLogin, "launchAtLogin"); LoginItem.set(launchAtLogin)
        }
    }
    private var readingLogin = false
    /// Show what macOS has now (the user can also change it in System Settings).
    func readLogin(_ actual: Bool) {
        guard launchAtLogin != actual else { return }
        readingLogin = true; launchAtLogin = actual; readingLogin = false
        set(actual, "launchAtLogin")
    }
    @Published var systemHUD: Bool { didSet { set(systemHUD, "prefSystemHUD"); SystemHUD.shared.sync() } }
    @Published var autoUpdate: Bool { didSet { set(autoUpdate, "prefAutoUpdate") } }
    @Published var claudePopups: Bool { didSet { set(claudePopups, "prefClaudePopups") } }
    @Published var codexPopups: Bool { didSet { set(codexPopups, "prefCodexPopups") } }
    @Published var deviceAlerts: Bool { didSet { set(deviceAlerts, "prefDeviceAlerts"); SystemEvents.shared.sync() } }
    @Published var notificationsInNotch: Bool { didSet { set(notificationsInNotch, "prefNotifInNotch"); NotificationMirror.shared.sync() } }
    @Published var hideSystemBanners: Bool { didSet { set(hideSystemBanners, "prefHideBanners") } }
    @Published var lockScreenMusic: Bool { didSet { set(lockScreenMusic, "prefLockScreenMusic") } }
    /// Spinning record in the Music tab; off = Apple Music-style album art.
    @Published var vinyl: Bool { didSet { set(vinyl, "prefVinyl") } }
    /// Receive things thrown from the iPhone Portal app.
    @Published var portal: Bool { didSet { set(portal, "prefPortal"); PortalReceiver.shared.sync(); PortalSender.shared.sync() } }
    /// Time-synced lyrics in the Music tab and on the lock screen.
    @Published var lyrics: Bool { didSet { set(lyrics, "prefLyrics"); LyricsController.shared.sync() } }
    /// Lock screen: the album art fills the whole screen behind the player.
    @Published var lockScreenFullArt: Bool { didSet { set(lockScreenFullArt, "prefLockFullArt") } }
    /// Today's weather in the Calendar tab.
    @Published var weather: Bool { didSet { set(weather, "prefWeather"); Weather.shared.sync() } }
    /// Calendar tab opens on the bigger weather page instead of the inline line.
    @Published var weatherAltLayout: Bool { didSet { set(weatherAltLayout, "prefWeatherAlt") } }
    @Published var focusInNotch: Bool { didSet { set(focusInNotch, "prefFocusInNotch"); FocusMonitor.shared.sync() } }
    @Published var roundedCorners: Bool { didSet { set(roundedCorners, "prefRoundedCorners"); ScreenCorners.shared.sync() } }
    /// Files AirDropped to this Mac get the Portal landing animation.
    @Published var airDropLanding: Bool { didSet { set(airDropLanding, "prefAirDropLanding"); AirDropWatcher.shared.sync() } }
    /// Landing style for AirDrops (rainbow / plane / volcano / glide).
    @Published var airDropStyle: String { didSet { UserDefaults.standard.set(airDropStyle, forKey: "prefAirDropStyle") } }
    /// The island is switched off entirely (menu bar "Hide Notch", ⌃⌥⌘N).
    @Published var notchHidden: Bool {
        didSet { set(notchHidden, "prefNotchHidden"); NotificationCenter.default.post(name: .notchHiddenChanged, object: nil) }
    }
    /// Island look: "dark" (default), "light" or "glass". Theme.shared mirrors it.
    @Published var look: String {
        didSet { UserDefaults.standard.set(look, forKey: "prefLook"); Theme.shared.look = Look(rawValue: look) ?? .dark }
    }
    /// EQ bars follow the real system audio (Core Audio process tap); off = the animated loop.
    @Published var realVisualizer: Bool { didSet { set(realVisualizer, "prefRealVisualizer"); AudioVisualizer.shared.sync() } }
    /// Pop-up when AirPods switch Noise Cancellation / Transparency / Adaptive / Off.
    @Published var listeningModeAlerts: Bool { didSet { set(listeningModeAlerts, "prefListeningModeAlerts"); ListeningMode.shared.sync() } }
    /// Show Island On: "builtin" (default), "main" or "mouse" — see IslandScreen.
    @Published var islandScreen: String { didSet { UserDefaults.standard.set(islandScreen, forKey: "prefIslandScreen") } }
    // Tabs: each can be switched off; the gear stays.
    @Published var mirrorTab: Bool { didSet { set(mirrorTab, "prefMirrorTab") } }
    @Published var musicTab: Bool { didSet { set(musicTab, "prefMusicTab") } }
    @Published var shelfTab: Bool { didSet { set(shelfTab, "prefShelfTab") } }
    @Published var calendarTab: Bool { didSet { set(calendarTab, "prefCalendarTab") } }
    /// ⌃⌥⌘N hides or shows the notch from any app.
    @Published var hideShortcut: Bool { didSet { set(hideShortcut, "prefHideShortcut"); NotificationCenter.default.post(name: .hideShortcutChanged, object: nil) } }
    /// First-run setup window finished (or skipped). See Onboarding.
    @Published var onboarded: Bool { didSet { set(onboarded, "prefOnboarded") } }

    private init() {
        let d = UserDefaults.standard
        // Read before this init writes anything: a key any earlier launch left
        // behind means an existing user, who is never forced through setup.
        let existingUser = ["prefHaptics", "launchAtLogin", "autoUpdateForcedOn1", "askedAccessibility",
                            "prefLook", "prefSystemHUD", "portalPaired"].contains { d.object(forKey: $0) != nil }
        // Default everything ON the first time it runs.
        func flag(_ key: String) -> Bool { d.object(forKey: key) == nil ? true : d.bool(forKey: key) }
        haptics       = flag("prefHaptics")
        shelfAutoOpen = flag("prefShelfAutoOpen")
        musicIsland   = flag("prefMusicIsland")
        scratchSound  = flag("prefScratchSound")
        // The last known value; AppDelegate.syncLoginItem reads the real one off
        // the main thread (SMAppService is a slow, synchronous XPC call).
        launchAtLogin = flag("launchAtLogin")
        systemHUD     = flag("prefSystemHUD")
        claudePopups  = flag("prefClaudePopups")
        codexPopups   = flag("prefCodexPopups")
        deviceAlerts  = flag("prefDeviceAlerts")
        notificationsInNotch = flag("prefNotifInNotch")
        hideSystemBanners    = flag("prefHideBanners")
        lockScreenMusic      = flag("prefLockScreenMusic")
        vinyl                = d.bool(forKey: "prefVinyl")
        // Portal opens a listener and announces this Mac on the network, so new
        // users switch it on themselves; anyone who already had it keeps it.
        if d.object(forKey: "prefPortal") == nil { d.set(existingUser, forKey: "prefPortal") }
        portal               = d.bool(forKey: "prefPortal")
        // Auto-update is ON for every new install, and forced on ONCE for
        // everyone moving to this version (even if they'd turned it off) —
        // after that, their choice sticks.
        if !d.bool(forKey: "autoUpdateForcedOn1") {
            d.set(true, forKey: "autoUpdateForcedOn1")
            d.set(true, forKey: "prefAutoUpdate")
        }
        autoUpdate    = flag("prefAutoUpdate")
        lyrics            = flag("prefLyrics")
        lockScreenFullArt = d.bool(forKey: "prefLockFullArt")
        weather          = flag("prefWeather")
        weatherAltLayout = d.bool(forKey: "prefWeatherAlt")   // compact by default
        focusInNotch     = flag("prefFocusInNotch")
        roundedCorners   = flag("prefRoundedCorners")
        look          = Theme.shared.look.rawValue   // stored value, or MYNOTCH_LOOK (not saved)
        airDropLanding = flag("prefAirDropLanding")
        airDropStyle = d.string(forKey: "prefAirDropStyle") ?? "rainbow"
        notchHidden = d.bool(forKey: "prefNotchHidden")
        realVisualizer      = flag("prefRealVisualizer")
        listeningModeAlerts = flag("prefListeningModeAlerts")
        mirrorTab    = flag("prefMirrorTab")
        musicTab     = flag("prefMusicTab")
        shelfTab     = flag("prefShelfTab")
        calendarTab  = flag("prefCalendarTab")
        hideShortcut = flag("prefHideShortcut")
        islandScreen        = d.string(forKey: "prefIslandScreen") ?? "builtin"
        if d.object(forKey: "prefOnboarded") == nil { d.set(existingUser, forKey: "prefOnboarded") }
        onboarded           = d.bool(forKey: "prefOnboarded")
    }

    private func set(_ v: Bool, _ key: String) { UserDefaults.standard.set(v, forKey: key) }
}

/// Launch-at-login, shared by the menu bar item and the in-notch settings.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// SMAppService calls are synchronous XPC — always off the main thread.
    static func set(_ on: Bool) {
        DispatchQueue.global(qos: .utility).async {
            do {
                let s = SMAppService.mainApp
                if on, s.status != .enabled { try s.register() }
                else if !on, s.status == .enabled { try s.unregister() }
            } catch {
                NSLog("MyNotch login-item error: \(error.localizedDescription)")
            }
        }
    }
}

extension Notification.Name {
    static let notchHiddenChanged = Notification.Name("MyNotch.notchHiddenChanged")
    static let hideShortcutChanged = Notification.Name("MyNotch.hideShortcutChanged")
}
