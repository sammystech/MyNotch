import Foundation
import AppKit
import Network
import ImageIO

// MARK: - Portal: things thrown from the iPhone land on the Mac
//
// Wire protocol (TCP, Bonjour `_mynotchportal._tcp`). Every message is one
// line of JSON ending in "\n". An `item` message is followed by exactly
// `size` raw bytes.
//
//   phone → {"t":"hello","id":"<device uuid>","name":"Sammy's iPhone"}
//   mac   → {"t":"ok"}                      already paired
//         | {"t":"pair"}                    show code in the notch, phone asks for it
//   phone → {"t":"pair","code":"4821"}
//   mac   → {"t":"ok"} | {"t":"bad"}
//   phone → {"t":"approach","p":0.0…1.0}   finger dragging toward the left edge
//   phone → {"t":"item","kind":"image|video|file|text","name":"IMG.jpg",
//            "size":N,"style":"rainbow","clip":"optional clipboard text"} + N bytes
//   mac   → {"t":"done"}
//
// The connection stays open while the app is in the foreground so approach
// updates arrive with no handshake delay.

enum PortalStyle: String, CaseIterable, Codable {
    case rainbow, plane, volcano, glide
}

struct PortalArrival {
    enum Kind: String { case image, video, file, text }
    let kind: Kind
    var name: String = ""
    let url: URL?          // saved file (nil for pure clipboard text)
    let text: String?      // clipboard text, if any
    let style: PortalStyle
    let thumbnail: NSImage?

    /// A card-sized picture, decoded here (off the main thread) so a 48 MP
    /// photo never has to be decoded while the landing is animating.
    static func smallImage(_ url: URL) -> NSImage? {
        let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: 880] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }
}

/// Slows down code guessing: every 5 wrong codes, from any device, lock
/// pairing for 1 minute, then 2, 4… up to an hour.
struct PairLimiter {
    private var wrong = 0, lockedUntil = Date.distantPast

    func locked(_ now: Date = Date()) -> Bool { now < lockedUntil }

    /// Counts a wrong code; returns how long pairing is now locked, if it is.
    mutating func miss(_ now: Date = Date()) -> TimeInterval? {
        wrong += 1
        guard wrong % 5 == 0 else { return nil }
        let wait = min(3600, 60 * pow(2, Double(wrong / 5 - 1)))
        lockedUntil = now.addingTimeInterval(wait)
        return wait
    }
}

final class PortalReceiver: ObservableObject {
    static let shared = PortalReceiver()
    static let serviceType = "_mynotchportal._tcp"

    @Published private(set) var pairCode: String = PortalReceiver.newCode()
    @Published private(set) var pairedNames: [String: String] = [:]   // device id → name
    @Published private(set) var connectedName: String?
    @Published var approach: Double = 0            // 0…1, drives the edge glow

    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: PortalSession] = [:]
    private let queue = DispatchQueue(label: "mynotch.portal")
    private let pairedKey = "portalPaired"
    private var limiter = PairLimiter()                 // main thread
    private var lastPairToast = Date.distantPast        // main thread
    private var swept = false                           // on `queue`
    private static let maxUnpaired = 16

    static var dropFolder: URL {
        let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        return dl.appendingPathComponent("Portal", isDirectory: true)
    }
    /// Files stream in here and move to `dropFolder` once complete, so a half
    /// file never sits there under its real name.
    static var incomingFolder: URL { dropFolder.appendingPathComponent(".incoming", isDirectory: true) }

    private init() {
        pairedNames = (UserDefaults.standard.dictionary(forKey: pairedKey) as? [String: String]) ?? [:]
    }

    private static func newCode() -> String { String(format: "%04d", Int.random(in: 0...9999)) }

    // MARK: Listening

    func sync() {
        if Prefs.shared.portal { start() } else { stop() }
    }

    func start() {
        guard listener == nil else { return }
        do {
            // Keepalive notices a phone that vanished without saying goodbye.
            let tcp = NWProtocolTCP.Options()
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 15; tcp.keepaliveInterval = 5; tcp.keepaliveCount = 4
            let params = NWParameters(tls: nil, tcp: tcp)
            params.includePeerToPeer = true
            let l = try NWListener(using: params)
            var txt = NWTXTRecord()
            txt["v"] = "2"; txt["platform"] = "mac"; txt["name"] = Host.current().localizedName ?? "Mac"
            l.service = NWListener.Service(name: Host.current().localizedName ?? "Mac",
                                           type: Self.serviceType, txtRecord: txt)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { state in
                if case .failed(let err) = state {
                    NSLog("Portal listener failed: \(err)")
                    DispatchQueue.main.async {
                        self.listener?.cancel(); self.listener = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.sync() }
                    }
                }
            }
            // Leftovers from a quit mid-transfer. Only once something has paired:
            // before that there are none, and looking could ask for Downloads access.
            let sweep = !pairedNames.isEmpty
            queue.async {
                guard sweep, !self.swept else { return }
                self.swept = true
                try? FileManager.default.removeItem(at: Self.incomingFolder)
            }
            l.start(queue: queue)
            listener = l
        } catch {
            NSLog("Portal listener error: \(error)")
        }
    }

    func stop() {
        listener?.cancel(); listener = nil
        queue.async { [weak self] in
            self?.sessions.values.forEach { $0.close() }     // onClose removes each one
        }
    }

    private func accept(_ conn: NWConnection) {
        let s = PortalSession(conn: conn, queue: queue, receiver: self)
        sessions[ObjectIdentifier(s)] = s          // on `queue`
        s.onClose = { [weak self, weak s] in
            guard let self, let s else { return }
            self.sessions[ObjectIdentifier(s)] = nil
            let none = !self.sessions.values.contains { $0.authed }
            DispatchQueue.main.async {
                if none { self.connectedName = nil; self.approach = 0 }
            }
        }
        s.start()
        // Too many strangers: drop the oldest, so paired devices still get in.
        let unpaired = sessions.values.filter { !$0.authed }
        if unpaired.count > Self.maxUnpaired { unpaired.min { $0.opened < $1.opened }?.close() }
    }

    // MARK: Pairing (called from the session queue)

    func isPaired(_ id: String) -> Bool {
        DispatchQueue.main.sync { pairedNames[id] != nil }
    }

    func checkCode(_ code: String, id: String, name: String) -> Bool {
        DispatchQueue.main.sync {
            guard !limiter.locked() else { return false }
            guard code == pairCode else {
                if let wait = limiter.miss() {
                    pairCode = Self.newCode()
                    let min = Int(wait / 60)
                    Toasts.shared.show(title: "Too many wrong codes", subtitle: "Pair again in \(min) minute\(min == 1 ? "" : "s")",
                                       icon: "lock.fill", sound: nil, badge: nil)
                }
                return false
            }
            limiter = PairLimiter()
            pairedNames[id] = name
            UserDefaults.standard.set(pairedNames, forKey: pairedKey)
            pairCode = Self.newCode()               // single use
            Toasts.shared.show(title: "Paired", subtitle: name, icon: "iphone", sound: "Glass", badge: "check")
            return true
        }
    }

    func showPairCode(for name: String) {
        DispatchQueue.main.async {
            guard Date().timeIntervalSince(self.lastPairToast) > 10 else { return }
            self.lastPairToast = Date()
            Toasts.shared.show(title: "Pair \(name)", subtitle: "Code \(self.pairCode)", icon: "iphone",
                               sound: "Ping", badge: nil, hold: 30)
        }
    }

    func forget(_ id: String) {
        pairedNames[id] = nil
        UserDefaults.standard.set(pairedNames, forKey: pairedKey)
        queue.async { self.sessions.values.filter { $0.deviceID == id }.forEach { $0.close() } }
    }

    func connected(_ name: String) {
        DispatchQueue.main.async { self.connectedName = name }
    }

    func setApproach(_ p: Double) {
        DispatchQueue.main.async {
            let v = max(0, min(1, p))
            if abs(v - self.approach) > 0.004 || v == 0 { self.approach = v }
            PortalOverlay.shared.showApproach(v)
        }
    }

    // MARK: Arrival

    /// Where an incoming item is written while it streams in.
    func beginItem() -> URL {
        let dir = Self.incomingFolder
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return url
    }

    /// The whole file is here: give it its real name in the drop folder.
    func keepItem(_ temp: URL, name: String) throws -> URL {
        // Marked as downloaded, like AirDrop does, so Gatekeeper checks it when opened.
        var u = temp, v = URLResourceValues()
        v.quarantineProperties = [kLSQuarantineAgentNameKey as String: "My Notch Portal",
                                  kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        try? u.setResourceValues(v)
        let url = Self.uniqueURL(in: Self.dropFolder, name: Self.safeName(name))
        try FileManager.default.moveItem(at: temp, to: url)
        return url
    }

    /// Room for `size` more bytes, plus a little so the disk is never filled to the brim.
    static func hasRoom(for size: Int) -> Bool {
        let home = dropFolder.deletingLastPathComponent()
        // 0 or nil = this kind of disk doesn't say; let the write find out.
        guard let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free > 0 else { return true }
        return Int64(size) + 100 << 20 <= free
    }

    /// Called once every byte has arrived (`file` nil for clipboard text).
    func finishItem(kind: String, file: URL?, text: String?, style: String) {
        let k = PortalArrival.Kind(rawValue: kind) ?? .file
        let st = PortalStyle(rawValue: style) ?? .rainbow
        let thumb: NSImage? = (k == .image) ? file.flatMap(PortalArrival.smallImage) : nil
        let arrival = PortalArrival(kind: k, name: file?.lastPathComponent ?? "Clipboard",
                                    url: file, text: text, style: st, thumbnail: thumb)
        DispatchQueue.main.async {
            if let text, !text.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            self.approach = 0
            PortalOverlay.shared.land(arrival)
        }
    }

    // MARK: v2 (see PORTAL_PROTOCOL.md): preview first, file streams behind it

    struct Meta {
        let id: String, kind: PortalArrival.Kind, name: String, size: Int
        let style: PortalStyle, preview: NSImage?, index: Int
    }

    static func meta(from m: [String: Any]) -> Meta? {
        guard let id = m["id"] as? String else { return nil }
        var preview: NSImage?
        if let b64 = m["preview"] as? String, let d = Data(base64Encoded: b64) { preview = NSImage(data: d) }
        return Meta(id: id, kind: PortalArrival.Kind(rawValue: (m["kind"] as? String) ?? "file") ?? .file,
                    name: (m["name"] as? String) ?? "Portal", size: (m["size"] as? Int) ?? 0,
                    style: PortalStyle(rawValue: (m["style"] as? String) ?? "rainbow") ?? .rainbow,
                    preview: preview, index: (m["index"] as? Int) ?? 0)
    }

    /// Finger is dragging on the phone: the top card peeks in from the edge.
    func carry(_ meta: Meta?, p: Double) {
        DispatchQueue.main.async {
            self.approach = p
            PortalOverlay.shared.carry(preview: meta?.preview, kind: meta?.kind, p: p)
        }
    }

    func carryCancel() {
        DispatchQueue.main.async { self.approach = 0; PortalOverlay.shared.carryCancel() }
    }

    /// Released: the landing starts now, while the bytes are still on the way.
    func launch(_ meta: Meta) {
        DispatchQueue.main.async { self.approach = 0; PortalOverlay.shared.launch(meta) }
    }

    func progress(_ id: String, _ fraction: Double) {
        DispatchQueue.main.async { PortalOverlay.shared.progress[id] = fraction }
    }

    /// Every byte of a v2 item has arrived.
    func complete(_ meta: Meta, file: URL?, text: String?) {
        let thumb: NSImage? = meta.preview ?? ((meta.kind == .image) ? file.flatMap(PortalArrival.smallImage) : nil)
        let arrival = PortalArrival(kind: meta.kind, name: file?.lastPathComponent ?? meta.name,
                                    url: file, text: text, style: meta.style, thumbnail: thumb)
        DispatchQueue.main.async {
            if let text, !text.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            PortalOverlay.shared.complete(meta.id, arrival)
        }
    }

    /// The connection closed; `why` replaces the generic "Didn't arrive" when known.
    func abort(_ ids: [String], why: String?) {
        guard !ids.isEmpty || why != nil else { return }
        DispatchQueue.main.async {
            ids.forEach { PortalOverlay.shared.abort($0) }
            if let why {
                Toasts.shared.show(title: "Couldn't save it", subtitle: why, icon: "exclamationmark.triangle",
                                   sound: nil, badge: nil)
            }
        }
    }

    static func safeName(_ s: String) -> String {
        let cleaned = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix(".") ? "Portal-\(Int(Date().timeIntervalSince1970))" : trimmed
    }

    static func uniqueURL(in dir: URL, name: String) -> URL {
        var url = dir.appendingPathComponent(name)
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }
}

// MARK: - One phone connection

final class PortalSession {
    private let conn: NWConnection
    private let queue: DispatchQueue
    private unowned let receiver: PortalReceiver
    private var buffer = Data()
    private(set) var deviceID: String?
    let opened = Date()
    private var deviceName = "iPhone"
    private(set) var authed = false
    private var wrongCodes = 0
    private struct Incoming {
        let kind: String, name: String, style: String, clip: String?
        var remaining: Int
        let url: URL?              // nil = clipboard text, kept in memory
        let handle: FileHandle?
        var text = Data()
    }
    private var pending: Incoming?
    // v2
    private var metas: [String: PortalReceiver.Meta] = [:]
    private var carrying = false, released = false
    private var launched = Set<String>(), completed = Set<String>()
    private var pendingID: String?
    private var lastProgress = Date.distantPast
    private var idle: DispatchWorkItem?
    private var failure: String?                    // why the connection is being closed, for the toast
    private static let maxItem = 64 << 30           // 64 GB
    var onClose: (() -> Void)?

    init(conn: NWConnection, queue: DispatchQueue, receiver: PortalReceiver) {
        self.conn = conn; self.queue = queue; self.receiver = receiver
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        conn.start(queue: queue)
        read()
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            if let self, self.deviceID == nil { self.close() }      // never said hello
        }
    }

    /// On `queue`. Cleans up right away: once the receiver lets go of this
    /// session, the connection's own `.cancelled` has nobody left to tell.
    func close() { conn.cancel(); finish() }

    private func fail(_ why: String) { failure = why; close() }

    /// Mid-transfer silence means the phone is gone (same 30 s the senders use).
    private func armIdle() {
        idle?.cancel()
        guard !finished, pending != nil || !launched.isSubset(of: completed) else { return }
        let w = DispatchWorkItem { [weak self] in self?.close() }
        idle = w
        queue.asyncAfter(deadline: .now() + 30, execute: w)
    }

    private var finished = false
    private func finish() {
        guard !finished else { return }
        finished = true
        idle?.cancel()
        if let p = pending, let u = p.url {          // dropped mid-transfer: no half files
            try? p.handle?.close(); try? FileManager.default.removeItem(at: u)
        }
        pending = nil
        receiver.abort(Array(launched.subtracting(completed)), why: failure)
        if authed { receiver.carryCancel() }
        onClose?()
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4 << 20) { [weak self] data, _, done, err in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty { self.buffer.append(data); self.process(); self.armIdle() }
            if done || err != nil { self.close(); return }
            self.read()
        }
    }

    private func send(_ obj: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        conn.send(content: d, completion: .contentProcessed { _ in })
    }

    private func process() {
        while !finished {
            if var p = pending {
                guard !buffer.isEmpty || p.remaining == 0 else { return }
                let n = min(p.remaining, buffer.count)
                let chunk = buffer.prefix(n)
                buffer.removeFirst(n)
                p.remaining -= n
                if let h = p.handle {
                    // The throwing call: plain write(_:) crashes the app when the disk is full.
                    do { try h.write(contentsOf: chunk) } catch { fail(error.localizedDescription); return }
                } else { p.text.append(chunk) }
                if let id = pendingID, let m = metas[id], m.size > 0, Date().timeIntervalSince(lastProgress) > 0.05 {
                    lastProgress = Date()
                    receiver.progress(id, 1 - Double(p.remaining) / Double(m.size))
                }
                if p.remaining > 0 { pending = p; return }
                try? p.handle?.close()
                var file: URL?
                if let temp = p.url {
                    do { file = try receiver.keepItem(temp, name: p.name) } catch { fail(error.localizedDescription); return }
                }
                pending = nil
                let text = p.url == nil ? String(data: p.text, encoding: .utf8) : p.clip
                if let id = pendingID, let m = metas[id] {
                    pendingID = nil
                    completed.insert(id)
                    if !launched.contains(id) { launched.insert(id); receiver.launch(m) }
                    receiver.complete(m, file: file, text: text)
                    send(["t": "done", "id": id])
                } else {
                    receiver.finishItem(kind: p.kind, file: file, text: text, style: p.style)
                    send(["t": "done"])
                }
                continue
            }
            // Nothing before pairing needs more than a short hello or code.
            let maxLine = authed ? 2 << 20 : 8 << 10
            guard let nl = buffer.firstIndex(of: 0x0A) else {
                // A header line (including a meta's preview image) is never this
                // long; anything bigger is garbage. Lines arrive in pieces over
                // Wi-Fi, so this must allow a whole preview to accumulate.
                if buffer.count > maxLine { close() }
                return
            }
            let line = buffer[buffer.startIndex..<nl]
            guard line.count <= maxLine else { close(); return }
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let t = obj["t"] as? String else { continue }
            handle(t, obj)
        }
    }

    /// The temporary file for the next `size` bytes; nil = closed with the reason.
    private func openFile(_ size: Int) -> (URL, FileHandle)? {
        guard PortalReceiver.hasRoom(for: size) else { fail("Not enough space on this Mac"); return nil }
        let u = receiver.beginItem()
        guard let h = try? FileHandle(forWritingTo: u) else { fail("Can't write to Downloads"); return nil }
        return (u, h)
    }

    private func handle(_ t: String, _ m: [String: Any]) {
        switch t {
        case "hello":
            guard deviceID == nil else { return }            // one per connection
            guard let id = m["id"] as? String else { close(); return }
            deviceID = id
            deviceName = String(((m["name"] as? String) ?? "iPhone").prefix(40))
            if receiver.isPaired(id) {
                authed = true
                receiver.connected(deviceName)
                send(["t": "ok", "v": 2, "platform": "mac", "mac": Host.current().localizedName ?? "Mac"])
            } else {
                receiver.showPairCode(for: deviceName)
                send(["t": "pair"])
            }
        case "pair":
            guard !authed, let id = deviceID, let code = m["code"] as? String else { return }
            if receiver.checkCode(code, id: id, name: deviceName) {
                authed = true
                receiver.connected(deviceName)
                send(["t": "ok", "v": 2, "platform": "mac", "mac": Host.current().localizedName ?? "Mac"])
            } else {
                // Not after a few: the phone reconnects by itself and asks again.
                wrongCodes += 1
                if wrongCodes > 20 { close(); return }
                send(["t": "bad"])
            }
        case "approach":
            guard authed else { return }
            receiver.setApproach((m["p"] as? Double) ?? 0)
        case "item":
            guard authed, let size = m["size"] as? Int, size >= 0, size <= Self.maxItem else {
                close(); return
            }
            let kind = (m["kind"] as? String) ?? "file"
            var url: URL?, handle: FileHandle?
            if kind == "text" {
                guard size <= 8 << 20 else { close(); return }
            } else {
                guard let f = openFile(size) else { return }
                url = f.0; handle = f.1
            }
            pending = Incoming(kind: kind, name: (m["name"] as? String) ?? "Portal", style: (m["style"] as? String) ?? "rainbow",
                               clip: m["clip"] as? String, remaining: size, url: url, handle: handle)
        case "meta":
            guard authed, let meta = PortalReceiver.meta(from: m) else { return }
            metas[meta.id] = meta
            if released {
                if !launched.contains(meta.id) { launched.insert(meta.id); receiver.launch(meta) }
            } else if carrying, meta.index == 0 {
                receiver.carry(meta, p: receiver.approach)
            }
        case "carry":
            guard authed else { return }
            let top = metas.values.first { $0.index == 0 && !launched.contains($0.id) }
            switch (m["phase"] as? String) ?? "" {
            case "begin":
                carrying = true; released = false
                receiver.carry(top, p: (m["p"] as? Double) ?? 0)
            case "move":
                receiver.carry(top, p: (m["p"] as? Double) ?? 0)
            case "release":
                carrying = false; released = true
                for meta in metas.values.sorted(by: { $0.index < $1.index }) where !launched.contains(meta.id) {
                    launched.insert(meta.id); receiver.launch(meta)
                }
            case "cancel":
                carrying = false; released = false
                metas = metas.filter { launched.contains($0.key) }
                receiver.carryCancel()
            default: break
            }
        case "body":
            guard authed, let id = m["id"] as? String, let meta = metas[id],
                  let size = m["size"] as? Int, size >= 0, size <= Self.maxItem else { close(); return }
            var url: URL?, handle: FileHandle?
            if meta.kind == .text {
                guard size <= 8 << 20 else { close(); return }
            } else {
                guard let f = openFile(size) else { return }
                url = f.0; handle = f.1
            }
            pendingID = id
            pending = Incoming(kind: meta.kind.rawValue, name: meta.name, style: meta.style.rawValue, clip: nil,
                               remaining: size, url: url, handle: handle)
        case "ping":
            send(["t": "pong"])
        default:
            break
        }
    }
}
