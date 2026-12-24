import SwiftUI
import AppKit

// MARK: - Focus at a glance
//
// macOS has no public API for the active Focus. The Focus daemon keeps its
// state in ~/Library/DoNotDisturb/DB: Assertions.json (which mode is on
// right now) and ModeConfigurations.json (each mode's name, symbol, tint).
// Recent macOS puts that folder behind Full Disk Access. We only ever READ
// it, poll it cheaply (mtime check every 3 s, off the main thread), and if
// it can't be read the feature just stays hidden. Focus modes that turn on
// from a schedule aren't always written there, so they may not show.

struct FocusMode: Equatable {
    var id: String
    var name: String
    var symbol: String
    var tintHex: String
}

final class FocusMonitor: ObservableObject {
    static let shared = FocusMonitor()

    @Published private(set) var active: FocusMode?

    private let queue = DispatchQueue(label: "mynotch.focus", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastStamp: Date?
    private var first = true

    private static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/DoNotDisturb/DB")

    func sync() {
        if Prefs.shared.focusInNotch { start() } else { stop() }
    }

    private func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 3, leeway: .seconds(1))
        t.setEventHandler { [weak self] in self?.poll() }
        timer = t
        t.resume()
    }

    private func stop() {
        timer?.cancel(); timer = nil
        queue.async { self.lastStamp = nil; self.first = true }
        active = nil
    }

    /// Runs on `queue`.
    private func poll() {
        let url = Self.dir.appendingPathComponent("Assertions.json")
        let stamp = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard stamp == nil || stamp != lastStamp else { return }
        lastStamp = stamp
        let mode = Self.read()        // nil = no Focus on, or unreadable
        let announce = !first
        first = false
        DispatchQueue.main.async {
            guard Prefs.shared.focusInNotch, mode != self.active else { return }
            let previous = self.active
            self.active = mode
            if announce { Self.announce(on: mode, off: previous) }
        }
    }

    private static func announce(on mode: FocusMode?, off previous: FocusMode?) {
        if let m = mode {
            Toasts.shared.show(title: m.name, subtitle: "On", icon: "device:\(m.symbol)#\(m.tintHex)",
                               sound: nil, badge: nil, key: "focus")
        } else if let p = previous {
            Toasts.shared.show(title: p.name, subtitle: "Off", icon: "device:\(p.symbol)#8E8E93",
                               sound: nil, badge: nil, key: "focus")
        }
    }

    // MARK: Reading the Focus database

    enum ReadResult { case unreadable, none, mode(FocusMode) }

    static func read() -> FocusMode? {
        if case .mode(let m) = readDetailed() { return m }
        return nil
    }

    static func readDetailed() -> ReadResult {
        guard let aData = try? Data(contentsOf: dir.appendingPathComponent("Assertions.json")),
              let a = try? JSONSerialization.jsonObject(with: aData) as? [String: Any]
        else { return .unreadable }
        let records = (a["data"] as? [[String: Any]] ?? [])
            .flatMap { $0["storeAssertionRecords"] as? [[String: Any]] ?? [] }
        // Newest assertion wins if there are several.
        let latest = records.max { stamp($0) < stamp($1) }
        guard let id = (latest?["assertionDetails"] as? [String: Any])?["assertionDetailsModeIdentifier"] as? String
        else { return .none }

        var mode = FocusMode(id: id, name: "Focus", symbol: "moon.fill", tintHex: "5E5CE6")
        if let mData = try? Data(contentsOf: dir.appendingPathComponent("ModeConfigurations.json")),
           let m = try? JSONSerialization.jsonObject(with: mData) as? [String: Any],
           let configs = (m["data"] as? [[String: Any]])?.first?["modeConfigurations"] as? [String: Any],
           let info = (configs[id] as? [String: Any])?["mode"] as? [String: Any] {
            if let n = info["name"] as? String, !n.isEmpty { mode.name = n }
            if let s = info["symbolImageName"] as? String, NSImage(systemSymbolName: s, accessibilityDescription: nil) != nil {
                mode.symbol = s
            }
            if let t = info["tintColorName"] as? String { mode.tintHex = tint(t) }
        } else if id.hasSuffix(".default") {
            mode.name = "Do Not Disturb"
        }
        return .mode(mode)
    }

    private static func stamp(_ r: [String: Any]) -> Double {
        (r["assertionStartDateTimestamp"] as? NSNumber)?.doubleValue ?? 0
    }

    private static func tint(_ name: String) -> String {
        let map = ["systemIndigoColor": "5E5CE6", "systemPurpleColor": "BF5AF2", "systemOrangeColor": "FF9F0A",
                   "systemGreenColor": "30D158", "systemBlueColor": "0A84FF", "systemTealColor": "40C8E0",
                   "systemPinkColor": "FF375F", "systemRedColor": "FF453A", "systemYellowColor": "FFD60A",
                   "systemMintColor": "63E6E2", "systemCyanColor": "64D2FF", "systemBrownColor": "AC8E68",
                   "systemGrayColor": "8E8E93"]
        return map[name] ?? "5E5CE6"
    }
}

/// The small symbol shown in the open panel while a Focus is on.
struct FocusBadge: View {
    @ObservedObject private var focus = FocusMonitor.shared

    var body: some View {
        if let m = focus.active {
            Image(systemName: m.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Color(hex: m.tintHex))
                .frame(width: 28, height: 22)
                .padding(.trailing, -7)
                .help("\(m.name) is on")
                .transition(.scale(scale: 0.6).combined(with: .opacity))
        }
    }
}
