import AppKit
import IOBluetooth
import ObjectiveC

// MARK: - AirPods listening mode (Noise Cancellation / Transparency / Adaptive / Off)
//
// There is no public API. What an unsandboxed app CAN read: IOBluetoothDevice
// has a private, read-only-for-us getter `-listeningMode` (ObjC type `C`,
// an unsigned char) alongside `isANCSupported` / `isTransparencySupported`.
// bluetoothd pushes the headset's setting into every client's device object
// ("Get ListeningMode device setting" in bluetoothd), so the value follows the
// stem squeeze / Control Center. Observed value mapping (same as the
// open-source NoiseBuddy-style tools): 1 Off, 2 Noise Cancellation,
// 3 Transparency, 4 Adaptive. No change notification is exposed, so we poll
// once a second — only while an ANC/Transparency-capable headset is connected.
//
// We never call the setter. Anything unexpected (selector missing, 0, unknown
// value) reads as nil and simply produces no pop-up.
//
// NOT verified on real AirPods (none were connected while this was written).

enum ListeningModeKind: UInt8 {
    case off = 1, noiseCancellation = 2, transparency = 3, adaptive = 4

    var title: String {
        switch self {
        case .off: return "Noise Control Off"
        case .noiseCancellation: return "Noise Cancellation"
        case .transparency: return "Transparency"
        case .adaptive: return "Adaptive Audio"
        }
    }

    /// First symbol this macOS has, falling back to plain headphones.
    var symbol: String {
        let candidates: [String]
        switch self {
        case .off: candidates = ["person.crop.circle", "headphones"]
        case .noiseCancellation: candidates = ["person.and.background.dotted", "ear.badge.waveform", "headphones"]
        case .transparency: candidates = ["person.wave.2.fill", "ear.and.waveform", "headphones"]
        case .adaptive: candidates = ["sparkles", "headphones"]
        }
        return candidates.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? "headphones"
    }
}

final class ListeningMode: NSObject {
    static let shared = ListeningMode()

    private var running = false
    private var connectNote: IOBluetoothUserNotification?
    private var disconnectNotes: [IOBluetoothUserNotification] = []
    private var watched: [IOBluetoothDevice] = []
    private var lastMode: [String: ListeningModeKind] = [:]      // address → last reading
    private var poll: Timer?

    func sync() {
        if Prefs.shared.listeningModeAlerts { start() } else { stop() }
    }

    private func start() {
        guard !running, !BluetoothAccess.waiting else { return }
        running = true
        connectNote = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(connected(_:device:)))
        // The connect notification also fires for devices already connected.
    }

    private func stop() {
        guard running else { return }
        running = false
        connectNote?.unregister(); connectNote = nil
        disconnectNotes.forEach { $0.unregister() }; disconnectNotes.removeAll()
        watched.removeAll(); lastMode.removeAll()
        updatePoll()
    }

    @objc private func connected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        guard Self.supportsNoiseControl(device), !watched.contains(where: { $0 === device }) else { return }
        watched.append(device)
        if let d = device.register(forDisconnectNotification: self, selector: #selector(disconnected(_:device:))) {
            disconnectNotes.append(d)
        }
        // Baseline: the mode it connects in is not a "change".
        if let addr = device.addressString, let m = Self.currentMode(of: device) { lastMode[addr] = m }
        updatePoll()
    }

    @objc private func disconnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        note.unregister()
        disconnectNotes.removeAll { $0 === note }
        watched.removeAll { $0 === device }
        if let addr = device.addressString { lastMode[addr] = nil }
        updatePoll()
    }

    private func updatePoll() {
        if running && !watched.isEmpty {
            guard poll == nil else { return }
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.tick() }
            t.tolerance = 0.3
            RunLoop.main.add(t, forMode: .common)
            poll = t
        } else {
            poll?.invalidate(); poll = nil
        }
    }

    private func tick() {
        for d in watched where d.isConnected() {
            guard let addr = d.addressString, let m = Self.currentMode(of: d) else { continue }
            let old = lastMode[addr]
            lastMode[addr] = m
            guard let old, old != m else { continue }     // first reading = baseline
            announce(m, device: d.name ?? "Headphones")
        }
    }

    func announce(_ m: ListeningModeKind, device name: String) {
        // Don't knock the connect card (battery + volume) off mid-show.
        if NotchState.shared.toast?.card == true { return }
        Toasts.shared.show(title: m.title, subtitle: name, icon: "device:" + m.symbol,
                           sound: nil, badge: nil, hold: 2.2, key: "listening")
    }

    // MARK: Detection (the one place that touches private API)

    /// The headset's current noise-control mode, or nil when it can't be read
    /// (no such selector on this macOS, not an Apple headset, or an unknown value).
    static func currentMode(of d: IOBluetoothDevice) -> ListeningModeKind? {
        guard let raw = u8(d, "listeningMode") else { return nil }
        return ListeningModeKind(rawValue: raw)
    }

    static func supportsNoiseControl(_ d: IOBluetoothDevice) -> Bool {
        guard d.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorAudio) else { return false }
        return bool(d, "isANCSupported") == true || bool(d, "isTransparencySupported") == true
    }

    private typealias U8Getter = @convention(c) (AnyObject, Selector) -> UInt8
    private typealias BoolGetter = @convention(c) (AnyObject, Selector) -> Bool

    /// Call a private getter only if it exists with the exact ObjC type we expect.
    private static func u8(_ d: IOBluetoothDevice, _ name: String) -> UInt8? {
        let sel = NSSelectorFromString(name)
        guard let m = class_getInstanceMethod(type(of: d), sel), typeIs(m, "C") else { return nil }
        return unsafeBitCast(method_getImplementation(m), to: U8Getter.self)(d, sel)
    }

    private static func bool(_ d: IOBluetoothDevice, _ name: String) -> Bool? {
        let sel = NSSelectorFromString(name)
        guard let m = class_getInstanceMethod(type(of: d), sel), typeIs(m, "B") else { return nil }
        return unsafeBitCast(method_getImplementation(m), to: BoolGetter.self)(d, sel)
    }

    private static func typeIs(_ m: Method, _ ret: String) -> Bool {
        guard let enc = method_getTypeEncoding(m) else { return false }
        return String(cString: enc).hasPrefix(ret)
    }

    /// Test hook (MYNOTCH_LMTEST=1): what each paired headset reports.
    static func describe() -> [String] {
        (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? [])
            .filter { $0.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorAudio) }
            .map { d in
                "\(d.name ?? "-") connected=\(d.isConnected()) noiseControl=\(supportsNoiseControl(d)) raw=\(u8(d, "listeningMode").map(String.init) ?? "nil") mode=\(currentMode(of: d)?.title ?? "nil")"
            }
    }
}
