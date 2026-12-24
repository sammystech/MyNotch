import Foundation
import AppKit
import Network
import QuickLookThumbnailing
import UniformTypeIdentifiers

// MARK: - Portal, the other way: the Mac throws things at a phone
//
// Browses `_mynotchportal._tcp` for receivers that aren't Macs (the iPhone
// app advertises while it's open) and speaks the v2 sender side of
// PORTAL_PROTOCOL.md: hello → (pair) → carry release → metas → bodies
// pipelined with ≤ 4 MB in flight → one `done` per item.

struct PortalPeer: Identifiable, Equatable {
    let id: String          // Bonjour service name (unique on the network)
    let name: String
    let platform: String
    let endpoint: NWEndpoint
}

final class PortalSender: ObservableObject {
    static let shared = PortalSender()

    @Published private(set) var peers: [PortalPeer] = []
    @Published private(set) var busy: Set<String> = []     // peer ids with a send in flight

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "mynotch.portal.send")
    private var sessions: [ObjectIdentifier: PortalOutgoing] = [:]   // on `queue`
    /// This Mac's own Bonjour name, so it never lists itself.
    private let ownName = Host.current().localizedName ?? "Mac"

    /// Stable id the phone pairs with (one per Mac).
    static var deviceID: String {
        let key = "portalDeviceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    func sync() {
        if Prefs.shared.portal { start() } else { stop() }
    }

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: PortalReceiver.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in self?.update(results) }
        b.stateUpdateHandler = { [weak self] st in
            if Self.trace { print("PORTALSEND browser \(st)"); fflush(stdout) }
            if case .failed = st {
                DispatchQueue.main.async {
                    self?.browser?.cancel(); self?.browser = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.sync() }
                }
            }
        }
        b.start(queue: queue)
        browser = b
    }

    func stop() {
        browser?.cancel(); browser = nil
        peers = []
    }

    static let trace = ProcessInfo.processInfo.environment["MYNOTCH_SENDTEST"] != nil

    private func update(_ results: Set<NWBrowser.Result>) {
        if Self.trace { print("PORTALSEND results \(results.map { "\($0.endpoint) \($0.metadata)" })"); fflush(stdout) }
        var found: [PortalPeer] = []
        for r in results {
            guard case let .service(name, _, _, _) = r.endpoint else { continue }
            var txt: NWTXTRecord?
            if case let .bonjour(t) = r.metadata { txt = t }
            let platform = txt?["platform"] ?? ""
            // Only explicit non-Mac receivers (an old Mac build may have no TXT at all).
            guard !platform.isEmpty, platform != "mac", name != ownName else { continue }
            found.append(PortalPeer(id: name, name: txt?["name"] ?? name, platform: platform, endpoint: r.endpoint))
        }
        found.sort { $0.name < $1.name }
        DispatchQueue.main.async { if self.peers != found { self.peers = found } }
    }

    // MARK: Sending

    /// Clipboard text (or a link) as one `text` item.
    func sendClipboard(to peer: PortalPeer) {
        guard let s = NSPasteboard.general.string(forType: .string), !s.isEmpty else {
            Toasts.shared.show(title: "Clipboard is empty", subtitle: "Nothing to send", icon: "doc.on.clipboard",
                               sound: nil, badge: nil)
            return
        }
        send([.text(s)], to: peer)
    }

    func send(_ urls: [URL], to peer: PortalPeer) {
        // One unreadable item would end the connection and fail the whole send.
        let ok = urls.filter(Self.sendable)
        guard !ok.isEmpty else {
            guard !urls.isEmpty else { return }
            Toasts.shared.show(title: "Couldn't send to \(peer.name)", subtitle: urls.contains { FileManager.default.fileExists(atPath: $0.path) }
                                   ? "Folders need zipping first" : "The file isn't there anymore",
                               icon: "exclamationmark.triangle", sound: "Basso", badge: nil)
            return
        }
        send(ok.map { .file($0) }, to: peer, skipped: urls.count - ok.count)
    }

    /// A plain file that's still there (not a folder, app or package).
    static func sendable(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && !dir.boolValue
            && FileManager.default.isReadableFile(atPath: url.path)
    }

    func send(_ urls: [URL], toPeerID id: String) {
        guard let p = peers.first(where: { $0.id == id }) else { return }
        send(urls, to: p)
    }

    enum Source { case file(URL), text(String) }

    /// Main thread. `skipped`: files left out, mentioned at the end. `completion(sent, total)` on main once the phone confirmed (or it failed).
    func send(_ sources: [Source], to peer: PortalPeer, quiet: Bool = false, skipped: Int = 0,
              completion: ((Int, Int) -> Void)? = nil) {
        guard !sources.isEmpty else { return }
        busy.insert(peer.id)
        let n = sources.count
        if !quiet {
            Toasts.shared.show(title: "Sending to \(peer.name)",
                               subtitle: n == 1 ? Self.label(sources[0]) : "\(n) items",
                               icon: "iphone", sound: nil, badge: nil, hold: 30)
        }
        queue.async {
            let s = PortalOutgoing(peer: peer, sources: sources, queue: self.queue, macName: self.ownName)
            self.sessions[ObjectIdentifier(s)] = s
            s.onFinish = { [weak self, weak s] sent in
                guard let self else { return }
                if let s { self.sessions[ObjectIdentifier(s)] = nil }
                DispatchQueue.main.async {
                    self.busy.remove(peer.id)
                    if !quiet {
                        if sent == n {
                            Toasts.shared.show(title: "Sent to \(peer.name)",
                                               subtitle: (n == 1 ? Self.label(sources[0]) : "\(n) items")
                                                   + (skipped > 0 ? ", \(skipped) skipped" : ""),
                                               icon: "iphone", sound: "Pop", badge: "check")
                        } else {
                            Toasts.shared.show(title: "Couldn't send to \(peer.name)",
                                               subtitle: sent > 0 ? "\(sent) of \(n) arrived" : "Is Portal open on it?",
                                               icon: "exclamationmark.triangle", sound: "Basso", badge: nil)
                        }
                    }
                    completion?(sent, n)
                }
            }
            s.start()
        }
    }

    private static func label(_ s: Source) -> String {
        switch s {
        case .file(let u): return u.lastPathComponent
        case .text: return "Clipboard"
        }
    }

    /// The phone asked for its 4-digit code. Main thread; nil = cancelled.
    static func askCode(for name: String, wrong: Bool) -> String? {
        if let c = ProcessInfo.processInfo.environment["MYNOTCH_PAIRCODE"], !wrong { return c }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = wrong ? "That code didn't match" : "Pair with \(name)"
        a.informativeText = "Enter the 4-digit code showing in Portal on \(name)."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        field.placeholderString = "0000"
        field.alignment = .center
        field.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        a.accessoryView = field
        a.addButton(withTitle: "Pair")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let digits = field.stringValue.filter(\.isNumber)
        return digits.isEmpty ? nil : digits
    }
}

// MARK: - One send to one phone

final class PortalOutgoing {
    private struct Item {
        let id = UUID().uuidString
        let kind: String, name: String, size: Int
        let source: PortalSender.Source
        var preview: String?
    }

    private let peer: PortalPeer
    private let queue: DispatchQueue
    private let macName: String
    private var items: [Item] = []
    private var conn: NWConnection?
    private var buffer = Data()
    private var awaiting = Set<String>()
    private var doneCount = 0
    private var wrongTries = 0
    private var finished = false
    private var watchdog: DispatchWorkItem?
    var onFinish: ((Int) -> Void)?

    // Body pump state (all on `queue`)
    private var pumpIndex = 0
    private var handle: FileHandle?
    private var left = 0                  // bytes of the current file still to send
    private var inFlight = 0
    private static let window = 4 << 20, chunk = 1 << 20

    init(peer: PortalPeer, sources: [PortalSender.Source], queue: DispatchQueue, macName: String) {
        self.peer = peer; self.queue = queue; self.macName = macName
        items = sources.map(Self.item)
    }

    private static func item(_ s: PortalSender.Source) -> Item {
        switch s {
        case .text(let t):
            return Item(kind: "text", name: "Clipboard.txt", size: t.utf8.count, source: s)
        case .file(let url):
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            let type = UTType(filenameExtension: url.pathExtension)
            let kind = type?.conforms(to: .image) == true ? "image" : type?.conforms(to: .movie) == true ? "video" : "file"
            return Item(kind: kind, name: url.lastPathComponent, size: size, source: s)
        }
    }

    func start() {
        // Previews first (≤ 360 px JPEGs, a couple of seconds at most), then connect.
        let group = DispatchGroup()
        for (i, it) in items.enumerated() {
            guard case .file(let url) = it.source else { continue }
            group.enter()
            Self.preview(url) { [weak self] b64 in
                self?.queue.async { self?.items[i].preview = b64; group.leave() }
            }
        }
        group.notify(queue: queue) { [weak self] in self?.connectOnce() }
        queue.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.connectOnce() }   // slow previews: go without
    }

    private var connecting = false
    private func connectOnce() {
        guard !connecting else { return }
        connecting = true
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let c = NWConnection(to: peer.endpoint, using: params)
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.send(["t": "hello", "v": 2, "id": PortalSender.deviceID, "name": self.macName, "platform": "mac"])
            case .failed, .cancelled:
                self.finish()
            default: break
            }
        }
        c.start(queue: queue)
        receive()
        armWatchdog(12)
    }

    /// Fails the send if the phone goes quiet (app backgrounded, out of range).
    private func armWatchdog(_ seconds: Double) {
        watchdog?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.conn?.cancel() }
        watchdog = w
        queue.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        watchdog?.cancel()
        try? handle?.close(); handle = nil
        conn?.cancel()
        onFinish?(doneCount)
    }

    private func receive() {
        conn?.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data, !data.isEmpty { self.buffer.append(data); self.parse() }
            if done || err != nil { self.conn?.cancel(); return }
            if !self.finished { self.receive() }
        }
    }

    private func send(_ obj: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        conn?.send(content: d, completion: .contentProcessed { _ in })
    }

    private func parse() {
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let t = obj["t"] as? String else { continue }
            switch t {
            case "ok": beginTransfer()
            case "pair", "bad": askForCode(wrong: t == "bad")
            case "done":
                guard let id = obj["id"] as? String, awaiting.remove(id) != nil else { break }
                doneCount += 1
                armWatchdog(30)
                if awaiting.isEmpty { finish() }
            default: break
            }
        }
    }

    private func askForCode(wrong: Bool) {
        watchdog?.cancel()
        if wrong { wrongTries += 1 }
        guard wrongTries < 3 else { conn?.cancel(); return }
        // Test hook: MYNOTCH_SENDTEST reads the code from stdin instead of an alert.
        if ProcessInfo.processInfo.environment["MYNOTCH_SENDTEST"] != nil,
           ProcessInfo.processInfo.environment["MYNOTCH_PAIRCODE"] == nil {
            print("SENDTEST pair-needed\(wrong ? " (wrong code)" : "")"); fflush(stdout)
            DispatchQueue.global().async { [weak self] in
                let code = readLine()?.trimmingCharacters(in: .whitespaces)
                self?.queue.async {
                    guard let self, let code, !code.isEmpty else { self?.conn?.cancel(); return }
                    self.armWatchdog(12)
                    self.send(["t": "pair", "code": code])
                }
            }
            return
        }
        // Not DispatchQueue.main: the main queue stands still while one of its own
        // blocks runs an alert, and the whole notch would freeze with it.
        RunLoop.main.perform { [weak self] in
            guard let self else { return }
            let code = PortalSender.askCode(for: self.peer.name, wrong: wrong)
            self.queue.async {
                guard let code else { self.conn?.cancel(); return }
                self.armWatchdog(12)
                self.send(["t": "pair", "code": code])
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func beginTransfer() {
        guard awaiting.isEmpty, doneCount == 0, pumpIndex == 0 else { return }
        armWatchdog(30)
        send(["t": "carry", "phase": "release"])
        for (i, it) in items.enumerated() {
            var m: [String: Any] = ["t": "meta", "id": it.id, "index": i, "count": items.count, "kind": it.kind,
                                    "name": it.name, "size": it.size, "style": "glide"]
            if let p = it.preview { m["preview"] = p }
            send(m)
        }
        awaiting = Set(items.map(\.id))
        pump()
    }

    /// Bodies back to back, file bytes in 1 MB writes with ≤ 4 MB in flight.
    private func pump() {
        while !finished, pumpIndex < items.count, inFlight < Self.window {
            let it = items[pumpIndex]
            if handle == nil {
                // Start of this item's body.
                send(["t": "body", "id": it.id, "size": it.size])
                switch it.source {
                case .text(let s):
                    conn?.send(content: Data(s.utf8), completion: .contentProcessed { _ in })
                    pumpIndex += 1
                    continue
                case .file(let url):
                    guard let fh = try? FileHandle(forReadingFrom: url) else { conn?.cancel(); return }
                    handle = fh; left = Int(it.size)
                }
            }
            guard let fh = handle else { return }
            // Exactly the size announced, even if the file grew since: extra
            // bytes would be read as the next message. If it shrank, give up —
            // the other side drops the half file.
            let data = left > 0 ? (try? fh.read(upToCount: min(left, Self.chunk))) ?? Data() : Data()
            if data.isEmpty, left > 0 { conn?.cancel(); return }
            left -= data.count
            if data.isEmpty {
                try? fh.close(); handle = nil
                pumpIndex += 1
                continue
            }
            inFlight += data.count
            let n = data.count
            conn?.send(content: data, completion: .contentProcessed { [weak self] err in
                guard let self else { return }            // completions arrive on `queue`
                self.inFlight -= n
                if err != nil { self.conn?.cancel(); return }
                self.armWatchdog(30)
                self.pump()
            })
        }
    }

    /// Small JPEG (≤ 360 px, base64) of a file for the phone's arrival card.
    private static func preview(_ url: URL, _ done: @escaping (String?) -> Void) {
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 360, height: 360), scale: 1,
                                               representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            guard let cg = rep?.cgImage else { done(nil); return }
            let rep = NSBitmapImageRep(cgImage: cg)
            let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6])
            done(jpg?.base64EncodedString())
        }
    }
}
