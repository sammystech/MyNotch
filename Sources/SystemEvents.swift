import AppKit
import CoreBluetooth
import IOKit
import IOKit.ps
import IOKit.usb
import IOBluetooth
import Network

// MARK: - Device, Bluetooth, Wi-Fi and power alerts → the notch
//
// Watches for hardware/network changes and pops each one out of the notch:
//   • USB devices plugged in / removed            (IOKit matching notifications)
//   • Bluetooth devices connected / disconnected   (IOBluetooth)
//   • Wi-Fi / internet lost, and back online      (Network.framework path monitor)
//   • Charger plugged in / unplugged              (IOKit power sources)
// AirPods & other headphones are announced by the audio-output switch in
// SystemHUD (with the exact model's glyph), so Bluetooth audio is skipped here
// on connect to avoid a double pop-up.

final class SystemEvents: NSObject {
    static let shared = SystemEvents()

    private var running = false
    private var quietUntil = Date.distantFuture   // swallow the burst of "already connected" at start
    private var notifyPort: IONotificationPortRef?
    private var addedIter: io_iterator_t = 0
    private var removedIter: io_iterator_t = 0
    private var usbNames: [UInt64: String] = [:]  // registry id → product name
    private var btConnect: IOBluetoothUserNotification?
    private var btDisconnects: [IOBluetoothUserNotification] = []
    private var pathMonitor: NWPathMonitor?
    private var online: Bool?
    private var netWork: DispatchWorkItem?
    private var offlineShown = false              // "Back Online" only answers an offline pop-up
    private var wakeObservers: [NSObjectProtocol] = []
    private var powerSource: CFRunLoopSource?
    private var onAC: Bool?
    // Charger debounce: a flaky charger flickers off/on constantly. Only a
    // real unplug (off for 5s+) re-arms the "Charging" pop-up.
    private var chargerAnnounced = false
    private var pendingUnplug: DispatchWorkItem?
    private let unplugSettle: TimeInterval = 5

    func sync() {
        if Prefs.shared.deviceAlerts { start() } else { stop() }
    }

    private func start() {
        guard !running else { return }
        running = true
        quietUntil = Date().addingTimeInterval(3)
        // Everything that drops during sleep comes back in the seconds after a
        // wake; that isn't news.
        let nc = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ quiet: @escaping () -> Date) {
            wakeObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.quietUntil = quiet() })
        }
        on(NSWorkspace.willSleepNotification) { .distantFuture }
        on(NSWorkspace.didWakeNotification) { Date().addingTimeInterval(10) }
        on(NSWorkspace.screensDidWakeNotification) { Date().addingTimeInterval(10) }   // a sleep that was called off
        startUSB()
        startBluetooth()
        startNetwork()
        startPower()
        if ProcessInfo.processInfo.environment["MYNOTCH_EVENTLOG"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                FileHandle.standardError.write("EVENTS usb=\(usbNames.values.sorted()) bt=\(btDisconnects.count) online=\(String(describing: online)) ac=\(String(describing: onAC)) battery=\(Self.batteryPercent ?? -1)\n".data(using: .utf8)!)
            }
        }
    }

    private func stop() {
        guard running else { return }
        running = false
        wakeObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver); wakeObservers.removeAll()
        netWork?.cancel(); netWork = nil; offlineShown = false
        pendingUnplug?.cancel(); pendingUnplug = nil
        if addedIter != 0 { IOObjectRelease(addedIter); addedIter = 0 }
        if removedIter != 0 { IOObjectRelease(removedIter); removedIter = 0 }
        if let p = notifyPort { IONotificationPortDestroy(p); notifyPort = nil }
        btConnect?.unregister(); btConnect = nil
        btDisconnects.forEach { $0.unregister() }; btDisconnects.removeAll()
        pathMonitor?.cancel(); pathMonitor = nil; online = nil
        if let src = powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .defaultMode); powerSource = nil }
    }

    private var quiet: Bool { Date() < quietUntil }

    private var lastAlert: (key: String, at: Date)?

    /// `key`: a newer pop-up about the same thing replaces the older one.
    private func alert(_ title: String, _ subtitle: String, _ symbol: String,
                       tint: String? = nil, check: Bool = false, key toastKey: String? = nil, evenIfQuiet: Bool = false) {
        guard running, evenIfQuiet || !quiet else { return }
        // The same event often arrives twice (e.g. Bluetooth classic + LE).
        let key = title + "|" + subtitle
        if let last = lastAlert, last.key == key, Date().timeIntervalSince(last.at) < 4 { return }
        lastAlert = (key, Date())
        if ProcessInfo.processInfo.environment["MYNOTCH_EVENTLOG"] == "1" {
            FileHandle.standardError.write(String(format: "ALERT %.2f %@ | %@\n", CACurrentMediaTime(), title, subtitle).data(using: .utf8)!)
        }
        Toasts.shared.show(title: title, subtitle: subtitle,
                           icon: "device:" + symbol + (tint.map { "#" + $0 } ?? ""),
                           sound: nil, badge: check ? "check" : nil, key: toastKey ?? "device|" + title)
    }

    // MARK: USB

    private func startUSB() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
        let me = Unmanaged.passUnretained(self).toOpaque()

        IOServiceAddMatchingNotification(port, kIOFirstMatchNotification,
                                         IOServiceMatching("IOUSBHostDevice"), { refcon, iter in
            Unmanaged<SystemEvents>.fromOpaque(refcon!).takeUnretainedValue().usbAdded(iter)
        }, me, &addedIter)
        usbAdded(addedIter, announce: false)      // arm + record what's already plugged in

        IOServiceAddMatchingNotification(port, kIOTerminatedNotification,
                                         IOServiceMatching("IOUSBHostDevice"), { refcon, iter in
            Unmanaged<SystemEvents>.fromOpaque(refcon!).takeUnretainedValue().usbRemoved(iter)
        }, me, &removedIter)
        usbRemoved(removedIter, announce: false)
    }

    private func usbAdded(_ iter: io_iterator_t, announce: Bool = true) {
        while case let service = IOIteratorNext(iter), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &id)
            guard let name = Self.usbName(service) else { continue }
            // No pop-ups for phones/watches over USB either.
            let lower = name.lowercased()
            if lower.contains("iphone") || lower.contains("watch") { continue }
            usbNames[id] = name
            if announce { alert(name, "Connected", Self.usbSymbol(name), check: true) }
        }
    }

    private func usbRemoved(_ iter: io_iterator_t, announce: Bool = true) {
        while case let service = IOIteratorNext(iter), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &id)
            guard let name = usbNames.removeValue(forKey: id) else { continue }
            if announce { alert(name, "Disconnected", Self.usbSymbol(name)) }
        }
    }

    /// A human product name, or nil for things nobody plugged in (hubs, the
    /// Mac's own internal USB devices).
    private static func usbName(_ service: io_service_t) -> String? {
        func prop(_ key: String) -> String? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
        }
        guard let name = prop("USB Product Name") ?? prop("kUSBProductString"),
              !name.isEmpty else { return nil }
        let n = name.lowercased()
        if n.contains("hub") || n.contains("internal") || n.contains("apple t2") { return nil }
        if let builtIn = IORegistryEntryCreateCFProperty(service, "Built-In" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool, builtIn { return nil }
        return name
    }

    private static func usbSymbol(_ name: String) -> String {
        let n = name.lowercased()
        if n.contains("iphone") { return "iphone" }
        if n.contains("ipad") { return "ipad" }
        if n.contains("keyboard") { return "keyboard" }
        if n.contains("mouse") { return "computermouse" }
        if n.contains("controller") || n.contains("gamepad") { return "gamecontroller" }
        if n.contains("camera") || n.contains("webcam") { return "web.camera" }
        if n.contains("audio") || n.contains("dac") || n.contains("headset") || n.contains("mic") { return "headphones" }
        if n.contains("ssd") || n.contains("drive") || n.contains("disk") || n.contains("storage")
            || n.contains("flash") || n.contains("t7") || n.contains("t9") || n.contains("sandisk") { return "externaldrive.fill" }
        if n.contains("display") || n.contains("monitor") { return "display" }
        return "cable.connector"
    }

    // MARK: Bluetooth

    /// Also called once Bluetooth has been allowed (BluetoothAccess).
    func startBluetooth() {
        guard running, btConnect == nil, !BluetoothAccess.waiting else { return }
        btConnect = IOBluetoothDevice.register(forConnectNotifications: self,
                                               selector: #selector(btConnected(_:device:)))
        // That call can sit on macOS's permission question; start the quiet
        // spell after it, so what's already connected isn't announced.
        quietUntil = Date().addingTimeInterval(3)
    }

    @objc private func btConnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        if let d = device.register(forDisconnectNotification: self, selector: #selector(btDisconnected(_:device:))) {
            btDisconnects.append(d)
        }
        // Headphones get the big card (it also covers macOS's own banner).
        if Self.isAudio(device), !Self.isIgnored(device), !quiet, let name = Self.realName(device) {
            Toasts.shared.showDeviceCard(name: name, symbol: VolumeControl.headphoneSymbol(for: name))
            return
        }
        guard !Self.isAudio(device), !Self.isIgnored(device),
              let name = Self.realName(device), let symbol = Self.btSymbol(device) else { return }
        // Battery level arrives a beat after the connection; give it a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            let battery = DeviceBattery.text(for: device)
            self?.alert(name, ["Connected", battery].compactMap { $0 }.joined(separator: " · "), symbol, check: true)
        }
    }

    @objc private func btDisconnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        note.unregister()
        btDisconnects.removeAll { $0 === note }
        guard !Self.isIgnored(device), let name = Self.realName(device) else { return }
        // Only things we recognise: headphones (AirPods, Beats…) or a named
        // keyboard/mouse/trackpad/controller — never a generic "Bluetooth Device".
        guard let symbol = Self.isAudio(device) ? VolumeControl.headphoneSymbol(for: name)
                                                : Self.btSymbol(device) else { return }
        alert(name, "Disconnected", symbol)
    }

    /// Things that are always nearby and reconnect on their own — not worth a
    /// pop-up: the user's iPhone and Apple Watch (user asked for both gone).
    private static func isIgnored(_ d: IOBluetoothDevice) -> Bool {
        let n = (d.name ?? "").lowercased()
        // "phone" as a WORD only — "headphones" must not count as a phone.
        let phone = n.range(of: "\\bphone\\b", options: .regularExpression) != nil
        return n.contains("watch") || n.contains("iphone") || phone
            || d.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorWearable)
            || d.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorPhone)
    }

    /// Test hook: what each paired device would show (MYNOTCH_BTLIST=1).
    static func describePaired() -> [String] {
        (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).map { d in
            let name = realName(d)
            let symbol: String? = isIgnored(d) ? nil
                : isAudio(d) ? name.map { VolumeControl.headphoneSymbol(for: $0) } : btSymbol(d)
            let verdict = (name != nil && symbol != nil && !isIgnored(d)) ? "POP-UP (\(symbol!))" : "silent"
            var probe = ""
            for k in ["batteryPercentSingle", "batteryPercentLeft", "batteryPercentRight", "batteryPercentCase", "batteryPercentCombined"]
                where d.responds(to: NSSelectorFromString(k)) { probe += " \(k)=\(d.value(forKey: k) ?? "nil")" }
            return "\(d.name ?? "<no name>") [class \(d.deviceClassMajor)/\(d.deviceClassMinor)] connected=\(d.isConnected()) -> \(verdict)\(probe)"
        }
    }

    /// The device's own name, or nil for unnamed/placeholder ones (which were
    /// the source of the vague "Bluetooth Device" pop-ups).
    private static func realName(_ d: IOBluetoothDevice) -> String? {
        guard let n = d.name?.trimmingCharacters(in: .whitespaces), !n.isEmpty else { return nil }
        let l = n.lowercased()
        if l == "bluetooth device" || l.hasPrefix("unknown") || l.range(of: "^[0-9a-f]{2}([-:][0-9a-f]{2}){5}$",
                                                                       options: .regularExpression) != nil {
            return nil
        }
        return n
    }

    private static func isAudio(_ d: IOBluetoothDevice) -> Bool {
        d.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorAudio)
    }

    /// An icon for a device we recognise — nil means "not something worth a
    /// pop-up" (unknown gadgets, cars, beacons…).
    private static func btSymbol(_ d: IOBluetoothDevice) -> String? {
        let n = (d.name ?? "").lowercased()
        if n.contains("trackpad") { return "rectangle.and.hand.point.up.left" }
        if n.contains("mouse") { return "magicmouse" }
        if n.contains("keyboard") { return "keyboard" }
        if n.contains("controller") || n.contains("dualsense") || n.contains("xbox") { return "gamecontroller" }
        if n.contains("pencil") { return "applepencil" }
        if n.contains("watch") { return "applewatch" }
        if n.contains("iphone") { return "iphone" }
        switch d.deviceClassMajor {
        case UInt32(kBluetoothDeviceClassMajorPeripheral):
            // Keyboards/mice/trackpads report the Peripheral class; the minor
            // class says which (bits: 0x10 keyboard, 0x20 pointing device).
            let minor = d.deviceClassMinor
            if minor & 0x20 != 0 { return "computermouse" }
            if minor & 0x10 != 0 { return "keyboard" }
            return "gamecontroller"
        default: return nil
        }
    }

    // MARK: Wi-Fi / internet

    private func startNetwork() {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.pathChanged(path) }
        }
        m.start(queue: DispatchQueue(label: "mynotch.net"))
        pathMonitor = m
    }

    private func pathChanged(_ path: NWPath) {
        let up = path.status == .satisfied
        let wifi = path.usesInterfaceType(.wifi) || path.availableInterfaces.contains { $0.type == .wifi }
        guard let was = online else { online = up; return }      // first reading: just remember
        // Debounce: Wi-Fi often flickers for a second while roaming. Back to
        // how it was within that second = nothing happened, so cancel first.
        netWork?.cancel(); netWork = nil
        guard up != was else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.online = up
            if up {
                guard self.offlineShown else { return }
                self.offlineShown = false
                self.alert("Back Online", wifi ? "Wi-Fi connected" : "Connected", "wifi", tint: "34C759", check: true, key: "network")
            } else {
                self.offlineShown = !self.quiet
                self.alert(wifi ? "Wi-Fi Disconnected" : "No Internet", "Your Mac is offline", "wifi.slash", tint: "FF453A", key: "network")
            }
        }
        netWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    // MARK: Power

    private func startPower() {
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let src = IOPSNotificationCreateRunLoopSource({ ctx in
            Unmanaged<SystemEvents>.fromOpaque(ctx!).takeUnretainedValue().powerChanged()
        }, me)?.takeRetainedValue() else { return }
        powerSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        onAC = Self.isOnAC
        chargerAnnounced = onAC == true      // already plugged in at launch: don't announce
    }

    private func powerChanged() {
        let ac = Self.isOnAC
        if ProcessInfo.processInfo.environment["MYNOTCH_EVENTLOG"] == "1" {
            FileHandle.standardError.write(String(format: "POWER %.2f ac=%@ was=%@ announced=%@\n", CACurrentMediaTime(), "\(ac)", "\(String(describing: onAC))", "\(chargerAnnounced)").data(using: .utf8)!)
        }
        guard ac != onAC else { return }
        onAC = ac
        if ac {
            // Back within 5s of dropping out = a glitch, not a new plug-in.
            pendingUnplug?.cancel(); pendingUnplug = nil
            guard !chargerAnnounced else { return }
            chargerAnnounced = true
            // The adapter's details (watts, name) fill in a moment after the
            // plug goes in — wait for them, up to ~4s.
            announceCharger(attempt: 0)
        } else {
            // Only a real unplug counts: still off after 5s → "On Battery",
            // and the next plug-in will announce again.
            pendingUnplug?.cancel()
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.onAC == false else { return }
                self.chargerAnnounced = false
                self.alert("On Battery", Self.batteryPercent.map { "\($0)%" } ?? "", Self.batterySymbol,
                           key: "power", evenIfQuiet: true)
            }
            pendingUnplug = w
            DispatchQueue.main.asyncAfter(deadline: .now() + unplugSettle, execute: w)
        }
    }

    /// Test hook: feed fake AC on/off changes through the same logic.
    func simulatePower(_ ac: Bool) {
        guard ac != onAC else { return }
        onAC = !ac
        Self.forcedAC = ac
        powerChanged()
        Self.forcedAC = nil
    }
    private static var forcedAC: Bool?

    private func announceCharger(attempt: Int, lastWatts: Int? = nil) {
        let info = Self.chargerInfo()
        // Wait for the wattage, and for it to settle: USB-C PD first
        // negotiates at 20V (a 140W MagSafe reads 94W) and steps up to 28V
        // a moment later. Announce once two reads in a row agree.
        if (info.watts == nil || info.watts != lastWatts) && attempt < 8 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                // Only a REAL unplug (5s settle) cancels this — a flicker
                // while we wait for the wattage must not swallow the pop-up.
                guard let self, self.chargerAnnounced else { return }
                self.announceCharger(attempt: attempt + 1, lastWatts: info.watts)
            }
            return
        }
        let pct = Self.batteryPercent ?? 0
        var parts = [info.port]
        if let w = info.watts { parts.append("\(w)W") }
        if info.charging, let mins = Self.minutesToFull, mins > 0 {
            parts.append(mins >= 60 ? "\(mins / 60) hr \(mins % 60) min to full" : "\(mins) min to full")
        } else if !info.charging, pct < 100 {
            parts.append("charging on hold")
        }
        alert(info.charging ? "Charging · \(pct)%" : "Plugged In · \(pct)%",
              parts.joined(separator: " · "), "battery.100percent.bolt", tint: "34C759", check: true,
              key: "power", evenIfQuiet: true)       // plugging in often wakes the Mac
    }

    /// Which port the power is coming in on, the adapter's wattage, and
    /// whether the battery is actually taking charge (Optimized Charging can
    /// hold it at 80%). The same IOKit sources power utilities like Vorssaint
    /// read: IOPSCopyExternalPowerAdapterDetails + the AppleSmartBattery entry.
    static func chargerInfo() -> (port: String, watts: Int?, charging: Bool) {
        var watts: Int?
        if let d = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            watts = (d[kIOPSPowerAdapterWattsKey] as? Int).flatMap { $0 > 0 ? $0 : nil }
            // Apple adapters carry their rating in the name ("140W USB-C
            // Power Adapter") — trust that over a mid-negotiation reading.
            if let name = d["Name"] as? String,
               let r = name.range(of: #"\d{2,3}(?=W)"#, options: .regularExpression),
               let rated = Int(name[r]) {
                watts = max(watts ?? 0, rated)
            }
        }
        let port = magSafeActive ? "MagSafe" : "USB-C"
        // A flaky charger can catch IsCharging=false mid-dropout; only call it
        // "on hold" where Optimized Charging actually holds (≈80%+).
        let rawCharging = (smartBattery("IsCharging") as? Bool) ?? true
        let charging = rawCharging || (batteryPercent ?? 100) < 79
        return (port, watts, charging)
    }

    /// The MagSafe port publishes ConnectionActive in the IORegistry.
    private static var magSafeActive: Bool {
        let match = ["IOPropertyMatch": ["PortTypeDescription": "MagSafe 3"]] as CFDictionary
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iter) }
        var active = false
        while case let s = IOIteratorNext(iter), s != 0 {
            if let v = IORegistryEntryCreateCFProperty(s, "ConnectionActive" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Bool, v { active = true }
            IOObjectRelease(s)
        }
        return active
    }

    private static func smartBattery(_ key: String) -> Any? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        return IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static var minutesToFull: Int? {
        guard let m = smartBattery("AvgTimeToFull") as? Int, m > 0, m < 65535 else { return nil }
        return m
    }

    private static var isOnAC: Bool {
        if let forcedAC { return forcedAC }
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return true }
        let type = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
        return type == kIOPMACPowerKey
    }

    private static var batteryPercent: Int? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            if let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
               let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 {
                return cur * 100 / max
            }
        }
        return nil
    }

    private static var batterySymbol: String {
        switch batteryPercent ?? 100 {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

// MARK: - Bluetooth permission

/// New users are asked for Bluetooth when they press Allow (setup or Settings),
/// not at launch. Checking never prompts; asking means starting a central manager.
final class BluetoothAccess: NSObject, ObservableObject, CBCentralManagerDelegate {
    static let shared = BluetoothAccess()
    @Published private(set) var state = BluetoothAccess.current
    private var manager: CBCentralManager?

    /// Set by first-run setup. Earlier installs were asked at launch, so they never wait.
    static let askLaterKey = "bluetoothAskLater"
    static var waiting: Bool {
        UserDefaults.standard.bool(forKey: askLaterKey) && CBManager.authorization == .notDetermined
    }

    static var current: PermState {
        switch CBManager.authorization {
        case .allowedAlways: return .granted
        case .notDetermined: return .unknown
        default: return .denied
        }
    }

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
    }

    func refresh() { if state != Self.current { state = Self.current } }

    func request() {
        guard manager == nil else { return }
        manager = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard Self.current != .unknown else { return }
        DispatchQueue.main.async { [self] in
            manager = nil
            refresh()
            guard Prefs.shared.onboarded else { return }      // the services start when setup is done
            SystemEvents.shared.startBluetooth()
            ListeningMode.shared.sync()
        }
    }
}

// MARK: - Accessory battery

/// Battery of a Bluetooth accessory, as macOS's own Bluetooth menu shows it.
/// AirPods/Beats report per bud + case through IOBluetoothDevice's battery
/// properties (private, so looked up by name — 0 means "not reporting");
/// Magic Mouse/Keyboard/Trackpad report through their HID driver.
enum DeviceBattery {
    static func parts(for d: IOBluetoothDevice) -> [BatteryPart] {
        func pct(_ key: String) -> Int? {
            guard d.responds(to: NSSelectorFromString(key)),
                  let n = (d.value(forKey: key) as? NSNumber)?.intValue, n > 0, n <= 100 else { return nil }
            return n
        }
        let pro = (d.name ?? "").lowercased().contains("pro")
        var out: [BatteryPart] = []
        if let l = pct("batteryPercentLeft") { out.append(BatteryPart(symbol: pro ? "airpodpro.left" : "airpod.left", label: "Left", percent: l)) }
        if let r = pct("batteryPercentRight") { out.append(BatteryPart(symbol: pro ? "airpodpro.right" : "airpod.right", label: "Right", percent: r)) }
        if let c = pct("batteryPercentCase") {
            out.append(BatteryPart(symbol: pro ? "airpodspro.chargingcase.wireless" : "airpods.chargingcase", label: "Case", percent: c))
        }
        if out.isEmpty, let one = pct("batteryPercentSingle") ?? pct("batteryPercentCombined") ?? hidBattery(named: d.name) {
            out.append(BatteryPart(symbol: "battery.100percent", label: "Battery", percent: one))
        }
        return out
    }

    /// "L 84% · R 87% · Case 100%" (one number when both buds match).
    static func text(for d: IOBluetoothDevice) -> String? {
        let p = parts(for: d)
        return p.isEmpty ? nil : summary(p, connected: false)
    }

    static func summary(_ p: [BatteryPart], connected: Bool) -> String {
        var bits: [String] = connected ? ["Connected"] : []
        let l = p.first { $0.label == "Left" }, r = p.first { $0.label == "Right" }
        if let l, let r, l.percent == r.percent { bits.append("\(l.percent)%") }
        else {
            if let l { bits.append("L \(l.percent)%") }
            if let r { bits.append("R \(r.percent)%") }
        }
        for x in p where x.label != "Left" && x.label != "Right" {
            bits.append(x.label == "Battery" ? "\(x.percent)%" : "\(x.label) \(x.percent)%")
        }
        return bits.joined(separator: " · ")
    }

    /// The connected Bluetooth device behind an audio output name.
    static func parts(forAudioDevice name: String) -> [BatteryPart] {
        let connected = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).filter { $0.isConnected() }
        guard let d = connected.first(where: { $0.name == name })
                ?? connected.first(where: { name.contains($0.name ?? "\u{0}") || ($0.name ?? "").contains(name) })
        else { return [] }
        return parts(for: d)
    }

    /// Magic accessories publish BatteryPercent on their HID service.
    private static func hidBattery(named name: String?) -> Int? {
        guard let name else { return nil }
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("AppleDeviceManagementHIDEventService"), &it) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            func prop(_ k: String) -> Any? { IORegistryEntryCreateCFProperty(s, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
            if (prop("Product") as? String) == name, let p = prop("BatteryPercent") as? Int, p > 0 { return p }
        }
        return nil
    }
}
