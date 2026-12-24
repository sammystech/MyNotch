import SwiftUI
import AppKit
import Carbon
import Combine
import ServiceManagement

// MARK: - App entry

@main
struct NotchNookApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        // No real window scene — the notch lives in its own borderless panel.
        SwiftUI.Settings { EmptyView() }
    }
}

// MARK: - Shared UI state

final class NotchState: ObservableObject {
    static let shared = NotchState()
    @Published var expanded = false           // fully open (opened by a CLICK)
    @Published var extended = false           // taller view (e.g. more calendar)
    @Published var peeking = false            // hover: slightly enlarged "contact" state
    @Published var musicActive = false        // something is playing → island mode
    @Published var interacting = false        // dragging inside (scrub) → don't auto-close
    @Published var hoveringArt = false        // cursor precisely on the island's album art
    @Published var dragActive = false         // a file drag is hovering the notch
    @Published var shelfHasFiles = false      // shelf non-empty → hover auto-opens, panel grows
    @Published var fileDragArmed = false      // a file drag is happening ANYWHERE on screen
    enum DropTarget: Equatable { case tray, airdrop, phone(String) }
    @Published var dropTarget: DropTarget?    // which drop box the dragged file is over
    var airDropRect: CGRect = .zero           // AirDrop box, window coords (top-left origin)
    var phoneRects: [String: CGRect] = [:]    // Portal phone boxes by peer id, same coords
    var debugPinned = false                   // MYNOTCH_PIN=1: never auto-close (testing)
    var debugFakeDrag = false                 // MYNOTCH_FAKEDRAG=1: hold the armed state (testing)
    @Published var hud: HUDState?             // volume/brightness pill showing in the island
    @Published var toast: ToastState?         // a message popped out of the notch
    @Published var selected: WidgetKind = .music     // not the Mirror: the camera only starts when asked for

    // notchSize is measured from the hardware notch at launch.
    @Published var notchSize = CGSize(width: 220, height: 32)

    // The window is always the largest (extended) size, so animating between
    // states never resizes the window — only the SwiftUI content moves.
    let openWidth: CGFloat = 380
    let compactHeight: CGFloat = 220
    let shelfHeight: CGFloat = 300      // roomier so files are easy to see/grab
    let extendedHeight: CGFloat = 400

    // Dynamic-island wings: extra width each side for album art + EQ bars.
    // Kept tight on purpose: this black area extends past the hardware notch
    // into macOS's translucent menu bar, so every extra point here is extra
    // opaque-black-vs-frosted-glass mismatch. Just enough for art + EQ bars.
    let islandWing: CGFloat = 34
    // Peek growth: subtle, just enough to read as "you're touching it".
    let peekGrowW: CGFloat = 16
    let peekGrowH: CGFloat = 5

    // Transparent margin around the largest shape so its soft shadow (and the
    // open panel's concave shoulders) aren't clipped by the window edge.
    // Clicks in the margin pass through to whatever is underneath.
    let shadowMargin: CGFloat = 44
    var windowSize: CGSize {
        CGSize(width: openWidth + shadowMargin * 2, height: extendedHeight + shadowMargin)
    }
    var openSize: CGSize {
        if extended { return CGSize(width: openWidth, height: extendedHeight) }
        // Give the shelf more room the moment it's actually holding something.
        // Shelf-with-files and Settings both want the roomier panel.
        let roomy = (selected == .shelf && shelfHasFiles) || selected == .settings
        let h = roomy ? shelfHeight : compactHeight
        return CGSize(width: openWidth, height: h)
    }

    // What the collapsed notch actually shows right now: bare notch, or the
    // music island (wings), grown slightly while peeking.
    // The volume/brightness pill stays LEVEL with the notch (no drop):
    // icon in the left wing, level bar + number in the right wing.
    let hudWing: CGFloat = 96
    let hudDrop: CGFloat = 0

    let toastWing: CGFloat = 70
    let toastDrop: CGFloat = 46

    var collapsedVisibleSize: CGSize {
        if hud == nil, let toast, toast.card {
            // A little wider than a plain pop-up, for the battery readings.
            // One more line when the output volume is shown under the battery.
            return CGSize(width: notchSize.width + toastWing * 2 + 24,
                          height: notchSize.height + toastDrop + (toast.volume != nil ? 14 : 0))
        }
        if hud == nil, let toast {
            return CGSize(width: notchSize.width + toastWing * 2,
                          height: notchSize.height + toastDrop + (toast.tall ? 14 : 0))
        }
        if hud != nil {
            return CGSize(width: notchSize.width + hudWing * 2, height: notchSize.height + hudDrop)
        }
        var w = notchSize.width + (musicActive ? islandWing * 2 : 0)
        var h = notchSize.height
        if peeking { w += peekGrowW; h += peekGrowH }
        return CGSize(width: w, height: h)
    }

    // The hover/click target when closed — exactly the visible black shape,
    // so menu-bar icons next to it never trigger it.
    var collapsedHitSize: CGSize { collapsedVisibleSize }
}

// MARK: - App delegate / lifecycle

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var controller: NotchController!
    private var hideMenuItem: NSMenuItem!
    private var statusItem: NSStatusItem!
    private var loginMenuItem: NSMenuItem!
    private let launchKey = "launchAtLogin"
    private var bag = Set<AnyCancellable>()
    private var hideHotKey: EventHotKeyRef?

    // mynotch://notify?title=…&subtitle=… → a toast out of the notch.
    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach { Toasts.shared.handle($0) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if LyricsController.runDebugTestIfRequested() { return }   // MYNOTCH_LYRICSTEST: headless, quits
        if let dir = ProcessInfo.processInfo.environment["MYNOTCH_LOCKRENDER"] {  // lock-screen layouts → PNGs, quit
            LockScreenRender.run(into: dir); return
        }
        if AudioVisualizer.runDebugTestIfRequested() { return }    // MYNOTCH_VISTEST=seconds: headless tap, quits
        if ProcessInfo.processInfo.environment["MYNOTCH_LMTEST"] == "1" {   // headset listening modes, quits
            ListeningMode.describe().forEach { FileHandle.standardError.write(("LM " + $0 + "\n").data(using: .utf8)!) }
            exit(0)
        }
        // MYNOTCH_NOWPLAYINGTEST=1: start the MediaRemote helper, print the first
        // 3 JSON states (artwork shortened) or "NOWPLAYING none" after 5 s, quit.
        if ProcessInfo.processInfo.environment["MYNOTCH_NOWPLAYINGTEST"] == "1" {
            NowPlayingStream.runDebugTest(); return
        }
        NSApp.setActivationPolicy(.accessory)   // no Dock icon
        // MYNOTCH_OUTPUTSTEST=1: print the audio output list and quit, before
        // anything else runs (and before quitting other running copies).
        if ProcessInfo.processInfo.environment["MYNOTCH_OUTPUTSTEST"] == "1" {
            for d in AudioOutputs.list() {
                print("OUTPUT id=\(d.id) default=\(d.isDefault) symbol=\(d.symbol) name=\(d.name)")
            }
            exit(0)
        }
        // Headless checks, before anything touches TCC-guarded services.
        // MYNOTCH_WEATHERTEST=lat,lon (or a city name): fetch + parse once, print, quit.
        if let spec = ProcessInfo.processInfo.environment["MYNOTCH_WEATHERTEST"] {
            func out(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(0) }
            let report: (WeatherSnapshot?) -> Void = { s in
                guard let s else { out("WEATHER fetch/parse failed") }
                out("WEATHER place=\(s.place) temp=\(Weather.deg(s.temp)) condition=\(Weather.condition(s.code)) symbol=\(Weather.symbol(s.code, day: s.isDay)) high=\(Weather.deg(s.high)) low=\(Weather.deg(s.low)) hourly=\(s.hours.count)")
            }
            let p = spec.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if p.count == 2 { Weather.forecast(lat: p[0], lon: p[1], place: "\(p[0]),\(p[1])", report) }
            else {
                Weather.geocode(spec) { hit in
                    guard let (lat, lon, name) = hit else { out("WEATHER geocode failed for \(spec)") }
                    Weather.forecast(lat: lat, lon: lon, place: name, report)
                }
            }
            return
        }
        if ProcessInfo.processInfo.environment["MYNOTCH_FOCUSTEST"] == "1" {
            let line: String
            switch FocusMonitor.readDetailed() {
            case .unreadable: line = "FOCUS unreadable"
            case .none: line = "FOCUS none"
            case .mode(let m): line = "FOCUS \(m.name) symbol=\(m.symbol) id=\(m.id)"
            }
            FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
            exit(0)
        }
        // MYNOTCH_CORNERSTEST=seconds: only the corner masks (forced on), then quit.
        if let secs = Double(ProcessInfo.processInfo.environment["MYNOTCH_CORNERSTEST"] ?? "") {
            ScreenCorners.shared.forceShow()
            DispatchQueue.main.asyncAfter(deadline: .now() + secs) { exit(0) }
            return
        }
        // MYNOTCH_SCREENSTEST=1: print displays + Show Island On picks, quit
        // (before the single-instance guard, so the installed copy keeps running).
        if ProcessInfo.processInfo.environment["MYNOTCH_SCREENSTEST"] == "1" {
            IslandScreen.printReport()
            exit(0)
        }
        // MYNOTCH_ONBOARDRENDER=<dir>: setup window steps → PNGs, quit (before
        // the single-instance guard, so the installed copy keeps running).
        if Onboarding.renderIfRequested() { exit(0) }
        // MYNOTCH_SETTINGSRENDER=<dir>: Settings window sections → PNGs, quit (same reason).
        if SettingsWindowController.renderIfRequested() { exit(0) }
        // Only one My Notch at a time. Two copies (say an old install and a
        // fresh build) stack two islands, and only one of them holds the
        // Accessibility grant, so macOS's own volume pop-up comes back.
        // The newest launch wins: quit any older copy.
        let me = NSRunningApplication.current
        for other in NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            where other.processIdentifier != me.processIdentifier {
            other.terminate()
            // An older copy that ignores the polite quit is force-quit.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if !other.isTerminated { other.forceTerminate() }
            }
        }
        controller = NotchController()
        controller.show()
        Onboarding.shared.showIfNeeded()           // first-run setup window (MYNOTCH_ONBOARD=1 forces it)
        if let spec = ProcessInfo.processInfo.environment["MYNOTCH_CLICKAT"] { controller.runDebugClicks(spec) }
        if let spec = ProcessInfo.processInfo.environment["MYNOTCH_HUDDRAG"] { controller.runHUDDrag(spec) }
        setupStatusItem()
        registerHideHotKey()
        NotificationCenter.default.addObserver(forName: .notchHiddenChanged, object: nil, queue: .main) { [weak self] _ in
            self?.notchHiddenChanged()
        }
        // SMAppService register/status are synchronous XPC round trips to the
        // launch-services daemon — slow right after a reboot, which is exactly
        // when a launch-at-login app starts. Keep them off the launch path.
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.syncLoginItem() }
        Updater.shared.checkInBackgroundIfDue()   // silent; speaks up only if there is news
        LockScreenMusic.shared.start()             // Now Playing card on the lock screen
        LyricsController.shared.sync()             // synced lyrics follow the playing track
        HookInstaller.refreshInstalledScripts()    // keep Claude/Codex pop-up scripts current
        ScreenCorners.shared.sync()                // rounded bottom screen corners
        // Everything that can bring up a permission prompt waits until setup is
        // done, so a new Mac isn't met by a wall of them.
        Prefs.shared.$onboarded.filter { $0 }.first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.startServices() }
            .store(in: &bag)

        // Debug hook for screenshot verification (MYNOTCH_EXPAND=1 [MYNOTCH_TAB=…]).
        let env = ProcessInfo.processInfo.environment
        if env["MYNOTCH_PIN"] == "1" { NotchState.shared.debugPinned = true }
        if env["MYNOTCH_FAKEMUSIC"] == "1" { MusicController.shared.debugFake() }
        if env["MYNOTCH_LOCKPREVIEW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { LockScreenMusic.shared.show(onLockScreen: false) }
        }
        if let keys = env["MYNOTCH_KEYS"] { SystemHUD.shared.runDebugKeys(keys) }
        // MYNOTCH_TAPTEST=1: exercise the media-key pairing logic with a
        // counting stub (no real volume change), print results, quit.
        // MYNOTCH_STRESS=N: N rapid open/close + tab switches while a watchdog measures the
        // longest main-thread stall. Prints STRESS lines, then quits.
        // The Mirror (a real camera, light and all) only with MYNOTCH_STRESSCAMERA=1.
        if let n = Int(env["MYNOTCH_STRESS"] ?? "") {
            let lock = NSLock(); var worst = 0.0, pings = 0
            let watchdog = Thread {
                while true {
                    let sent = CACurrentMediaTime()
                    let done = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { done.signal() }
                    done.wait()
                    let lag = CACurrentMediaTime() - sent
                    lock.lock(); worst = max(worst, lag); pings += 1; lock.unlock()
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
            watchdog.start()
            let kinds: [WidgetKind] = env["MYNOTCH_STRESSCAMERA"] == "1"
                ? [.mirror, .music, .mirror, .shelf, .calendar, .mirror, .settings]
                : [.music, .shelf, .calendar, .settings]
            let s = NotchState.shared
            for i in 0..<n {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(i) * 0.16) {
                    withAnimation(NotchMotion.morph) {
                        if i % 9 == 8 { s.expanded.toggle() }     // close/reopen every 9th step
                        else { s.expanded = true; s.selected = kinds[i % kinds.count] }
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(n) * 0.16 + 2.5) {
                withAnimation { s.expanded = false }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    lock.lock(); let w = worst, p = pings; lock.unlock()
                    FileHandle.standardError.write(String(format: "STRESS steps=%d pings=%d worst_main_stall_ms=%.1f\n", n, p, w * 1000).data(using: .utf8)!)
                    exit(0)
                }
            }
        }
        if let name = env["MYNOTCH_BTTOAST"] {    // preview the headphones card with live battery
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                Toasts.shared.showDeviceCard(name: name, symbol: VolumeControl.headphoneSymbol(for: name))
            }
        }
        if env["MYNOTCH_BTLIST"] == "1" {
            for l in SystemEvents.describePaired() { FileHandle.standardError.write(("BT " + l + "\n").data(using: .utf8)!) }
            exit(0)
        }
        if env["MYNOTCH_TAPTEST"] == "1" {
            let t = MediaKeyTap(); var calls = 0
            t.handler = { _, _, _, _ in calls += 1; return true }
            func line(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
            let vd = 1   // volume-down
            // A: normal press, 3 repeats, release — all ours.
            var a = [t.testFeed(code: vd, down: true, repeat: false)]
            for _ in 0..<3 { a.append(t.testFeed(code: vd, down: true, repeat: true)) }
            a.append(t.testFeed(code: vd, down: false, repeat: false))
            line("A normal press  swallowed=\(a)  (want all true)")
            // B: the bug — down swallowed, tap times out, then the release.
            _ = t.testFeed(code: vd, down: true, repeat: false)
            _ = t.testFeed(code: vd, down: true, repeat: false, timeout: true)
            let bUp = t.testFeed(code: vd, down: false, repeat: false)
            line("B up after timeout swallowed=\(bUp)  (want false: macOS must see it)")
            // C: a stray release with no press we handled.
            line("C stray up      swallowed=\(t.testFeed(code: vd, down: false, repeat: false))  (want false)")
            // D: runaway — 60 repeats without a release.
            calls = 0
            _ = t.testFeed(code: vd, down: true, repeat: false)
            for _ in 0..<60 { _ = t.testFeed(code: vd, down: true, repeat: true) }
            line("D 1 press + 60 repeats -> volume steps taken: \(calls)  (want <= 41)")
            _ = t.testFeed(code: vd, down: false, repeat: false)
            exit(0)
        }
        // MYNOTCH_POWER="4:1,5:0,5.5:1,…" = at t seconds, fake AC on(1)/off(0).
        if let spec = env["MYNOTCH_POWER"] {
            for step in spec.split(separator: ",") {
                let p = step.split(separator: ":"); guard p.count == 2, let t = Double(p[0]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { SystemEvents.shared.simulatePower(p[1] == "1") }
            }
        }
        // MYNOTCH_OPENURL="mynotch://notify?…": deliver a URL in-process (tests).
        if let u = env["MYNOTCH_OPENURL"], let url = URL(string: u) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Toasts.shared.handle(url) }
        }
        // MYNOTCH_SENDTEST=<file path | text:…>: send it to the first phone found,
        // print SENDTEST done/failed, quit. MYNOTCH_PAIRCODE=1234 answers a pair request.
        if let spec = env["MYNOTCH_SENDTEST"] {
            let src: PortalSender.Source = spec.hasPrefix("text:") ? .text(String(spec.dropFirst(5)))
                                                                    : .file(URL(fileURLWithPath: spec))
            func line(_ s: String) { print("SENDTEST " + s); fflush(stdout) }
            var cancel: AnyCancellable?
            cancel = PortalSender.shared.$peers.compactMap(\.first).first().sink { peer in
                line("peer \(peer.name) platform=\(peer.platform)")
                let t0 = Date()
                PortalSender.shared.send([src], to: peer) { sent, total in
                    line(sent == total ? String(format: "done %d/%d in %.2fs", sent, total, Date().timeIntervalSince(t0))
                                       : "failed \(sent)/\(total)")
                    exit(sent == total ? 0 : 1)
                }
                _ = cancel
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { line("failed: no phone found / timeout"); exit(2) }
        }
        if env["MYNOTCH_FAKEDRAG"] == "1" {
            NotchState.shared.debugFakeDrag = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NotchState.shared.fileDragArmed = true }
        }
        if env["MYNOTCH_EXPAND"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if let tab = env["MYNOTCH_TAB"], let kind = WidgetKind(rawValue: tab) {
                    NotchState.shared.selected = kind
                }
                // MYNOTCH_DROP=tray|airdrop: show the drag-over state (testing).
                if let d = env["MYNOTCH_DROP"] {
                    NotchState.shared.dragActive = true
                    NotchState.shared.dropTarget = d == "airdrop" ? .airdrop : .tray
                }
                if env["MYNOTCH_EXTEND"] == "1" { NotchState.shared.extended = true }
                // Animated, so the debug hook also exercises the real morph.
                withAnimation(NotchMotion.morph) { NotchState.shared.expanded = true }
            }
        }
    }

    /// Runs once, when setup is finished (at launch for everyone who has been through it).
    private func startServices() {
        SystemHUD.shared.sync()                    // volume/brightness → island
        // Portal + AirDrop first: SystemEvents' Bluetooth registration can wait on a
        // permission prompt, and nothing after it starts until that's answered.
        PortalReceiver.shared.sync()               // iPhone Portal → files land on the Mac
        PortalSender.shared.sync()                 // …and Mac → iPhone while Portal is open there
        AirDropWatcher.shared.sync()               // AirDropped files get the Portal landing
        SystemEvents.shared.sync()                 // USB / Bluetooth / Wi-Fi / charger → notch
        NotificationMirror.shared.sync()           // other apps' notification banners → notch
        FocusMonitor.shared.sync()                 // active Focus -> symbol + pop-up
        ListeningMode.shared.sync()                // AirPods noise-control changes → pop-up
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "rectangle.topthird.inset.filled",
                                   accessibilityDescription: "MyNotch")
        }
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Toggle Notch", action: #selector(toggleNotch), keyEquivalent: "t"))
        hideMenuItem = NSMenuItem(title: "Hide Notch", action: #selector(toggleHidden), keyEquivalent: "n")
        hideMenuItem.keyEquivalentModifierMask = [.control, .option, .command]
        hideMenuItem.state = Prefs.shared.notchHidden ? .on : .off
        menu.addItem(hideMenuItem)
        loginMenuItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLoginItem), keyEquivalent: "")
        menu.addItem(loginMenuItem)
        menu.addItem(NSMenuItem(title: "Check for Updates\u{2026}", action: #selector(checkUpdates), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Settings\u{2026}", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit My Notch", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        menu.delegate = self
        statusItem.menu = menu
    }

    /// "Send Clipboard to <phone>" for every phone with Portal open, rebuilt each time the menu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        loginMenuItem.state = Prefs.shared.launchAtLogin ? .on : .off
        let tag = 0x504F5254
        menu.items.filter { $0.tag == tag }.forEach(menu.removeItem)
        let peers = PortalSender.shared.peers
        guard !peers.isEmpty, let quit = menu.items.lastIndex(where: { $0.isSeparatorItem }) else { return }
        var at = quit
        for p in peers {
            let item = NSMenuItem(title: "Send Clipboard to \(p.name)", action: #selector(sendClipboard(_:)), keyEquivalent: "")
            item.target = self; item.tag = tag; item.representedObject = p.id
            menu.insertItem(item, at: at); at += 1
        }
        let sep = NSMenuItem.separator(); sep.tag = tag
        menu.insertItem(sep, at: at)
    }

    @objc private func sendClipboard(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let p = PortalSender.shared.peers.first(where: { $0.id == id }) else { return }
        PortalSender.shared.sendClipboard(to: p)
    }

    // MARK: Launch at login

    /// Off-main. On by default. If macOS merely lost the item (an update can do
    /// that) it's put back; if the user switched it off in System Settings
    /// (.requiresApproval) that choice wins and our switch follows.
    private func syncLoginItem() {
        let defaults = UserDefaults.standard
        let service = SMAppService.mainApp
        let wanted = defaults.object(forKey: launchKey) == nil || defaults.bool(forKey: launchKey)
        if wanted, service.status == .notRegistered || service.status == .notFound {
            do { try service.register() }
            catch {
                // Couldn't ask (a copy outside Applications, say). That isn't the
                // user switching it off: leave the setting alone and try next launch.
                NSLog("MyNotch login-item error: \(error.localizedDescription)")
                return
            }
        }
        let actual = service.status == .enabled
        DispatchQueue.main.async { Prefs.shared.readLogin(actual) }
    }

    @objc private func toggleLoginItem() { Prefs.shared.launchAtLogin.toggle() }

    @objc private func checkUpdates() { Updater.shared.checkNow() }

    @objc private func openSettings() { SettingsWindowController.shared.show() }

    @objc private func toggleHidden() { Prefs.shared.notchHidden.toggle() }

    private func notchHiddenChanged() {
        hideMenuItem?.state = Prefs.shared.notchHidden ? .on : .off
        controller?.applyHidden()
    }

    /// ⌃⌥⌘N from any app. Carbon hot keys need no Accessibility permission.
    private func registerHideHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { Prefs.shared.notchHidden.toggle() }
            return noErr
        }, 1, &spec, nil, nil)
        syncHideHotKey()
        NotificationCenter.default.addObserver(forName: .hideShortcutChanged, object: nil, queue: .main) { [weak self] _ in
            self?.syncHideHotKey()
        }
    }

    private func syncHideHotKey() {
        if let ref = hideHotKey { UnregisterEventHotKey(ref); hideHotKey = nil }
        let on = Prefs.shared.hideShortcut
        hideMenuItem?.keyEquivalent = on ? "n" : ""
        guard on else { return }
        RegisterEventHotKey(UInt32(kVK_ANSI_N), UInt32(controlKey | optionKey | cmdKey),
                            EventHotKeyID(signature: OSType(0x4D4E5448), id: 1), GetApplicationEventTarget(), 0, &hideHotKey)
    }

    @objc private func toggleNotch() {
        if Prefs.shared.notchHidden { Prefs.shared.notchHidden = false }
        let s = NotchState.shared
        if !s.selected.isOn { s.selected = .firstOn }
        withAnimation(NotchMotion.open) { s.expanded.toggle() }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
