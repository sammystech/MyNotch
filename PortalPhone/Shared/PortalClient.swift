import Foundation
import Network
import UIKit

/// Finds My Notch on the local network (Bonjour) and keeps one connection
/// open while the app is in front, so a flick sends instantly.
/// Protocol: see Sources/PortalReceiver.swift in the Mac app.
@MainActor
final class PortalClient: ObservableObject {
    enum Status: Equatable {
        case searching
        case connecting(String)
        case needsCode(String)
        case wrongCode(String)
        case ready(String)
    }

    @Published private(set) var status: Status = .searching
    @Published private(set) var macs: [String] = []
    @Published private(set) var sending = false
    @Published private(set) var progress: Double = 0
    /// Items confirmed saved on the other side during the current send.
    @Published private(set) var sentCount = 0
    /// The receiver speaks protocol v2 (preview-first, pipelined). See PORTAL_PROTOCOL.md.
    private(set) var peerV2 = false
    private var carryBegan = false
    private var metaSent = Set<UUID>()
    private var awaitingDone = Set<String>()
    private var allDone: ((Bool) -> Void)?

    static let serviceType = "_mynotchportal._tcp"

    private var browser: NWBrowser?
    private var results: [String: NWEndpoint] = [:]
    private var conn: NWConnection?
    private var connectedName: String?
    private var buffer = Data()
    private var sendDone: ((Bool) -> Void)?
    private let io = DispatchQueue(label: "portal.io")
    private var lastApproach: Double = -1
    private var reconnectTask: Task<Void, Never>?

    private var preferredMac: String? {
        get { SharedStore.get("preferredMac") }
        set { SharedStore.set("preferredMac", newValue) }
    }

    private var deviceID: String { SharedStore.deviceID }

    var isReady: Bool { if case .ready = status { return true }; return false }

    // MARK: Lifecycle

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in self?.update(results) }
        }
        b.stateUpdateHandler = { [weak self] st in
            if case .failed = st { Task { @MainActor in self?.restartBrowser() } }
        }
        b.start(queue: io)
        browser = b
    }

    func stop() {
        browser?.cancel(); browser = nil
        reconnectTask?.cancel()
        conn?.cancel(); conn = nil
        connectedName = nil
        results = [:]; macs = []
        status = .searching
    }

    private func restartBrowser() {
        browser?.cancel(); browser = nil
        Task { try? await Task.sleep(nanoseconds: 1_000_000_000); start() }
    }

    private func update(_ found: Set<NWBrowser.Result>) {
        var r: [String: NWEndpoint] = [:]
        for res in found {
            // Phones advertise too now (to receive from the Mac); only connect to non-phones.
            if case let .bonjour(txt) = res.metadata, txt["platform"] == "ios" { continue }
            if case let .service(name, _, _, _) = res.endpoint { r[name] = res.endpoint }
        }
        results = r
        macs = r.keys.sorted()
        if conn == nil, let pick = (preferredMac.flatMap { r[$0] != nil ? $0 : nil }) ?? macs.first {
            connect(to: pick)
        }
        if conn == nil, r.isEmpty { status = .searching }
    }

    func choose(_ name: String) {
        preferredMac = name
        conn?.cancel(); conn = nil
        connect(to: name)
    }

    // MARK: Connection

    private func connect(to name: String) {
        guard let ep = results[name] else { return }
        status = .connecting(name)
        connectedName = name
        buffer = Data()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let c = NWConnection(to: ep, using: params)
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            Task { @MainActor in self?.stateChanged(st, c) }
        }
        c.start(queue: io)
        receive(c)
    }

    private func stateChanged(_ st: NWConnection.State, _ c: NWConnection) {
        guard c === conn else { return }
        switch st {
        case .ready:
            send(["t": "hello", "v": 2, "id": deviceID, "name": UIDevice.current.name, "platform": "ios"])
        case .failed, .cancelled:
            dropped()
        default: break
        }
    }

    private func dropped() {
        conn = nil
        sendDone?(false); sendDone = nil
        allDone?(false); allDone = nil
        carryBegan = false; metaSent = []; awaitingDone = []
        sending = false
        status = .searching
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !Task.isCancelled, self.conn == nil else { return }
            if let name = self.connectedName, self.results[name] != nil { self.connect(to: name) }
            else if let first = self.macs.first { self.connect(to: first) }
        }
    }

    private nonisolated func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] data, _, done, err in
            Task { @MainActor in
                guard let self, c === self.conn else { return }
                if let data { self.buffer.append(data); self.parse() }
                if done || err != nil { c.cancel(); return }
                self.receive(c)
            }
        }
    }

    private func parse() {
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let t = obj["t"] as? String else { continue }
            let name = (obj["mac"] as? String) ?? connectedName ?? "Mac"
            switch t {
            case "ok":
                peerV2 = ((obj["v"] as? Int) ?? 1) >= 2
                status = .ready(name)
            case "pair": status = .needsCode(connectedName ?? "Mac")
            case "bad": status = .wrongCode(connectedName ?? "Mac")
            case "done":
                if let id = obj["id"] as? String {
                    awaitingDone.remove(id)
                    sentCount += 1
                    if awaitingDone.isEmpty { allDone?(true); allDone = nil }
                } else {
                    sending = false; progress = 1
                    sendDone?(true); sendDone = nil
                }
            default: break
            }
        }
    }

    private func send(_ obj: [String: Any]) {
        guard let c = conn, var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        c.send(content: d, completion: .contentProcessed { _ in })
    }

    func submitCode(_ code: String) {
        send(["t": "pair", "code": code])
    }

    /// 0…1 while the card is dragged toward the left edge.
    func approach(_ p: Double) {
        guard isReady else { return }
        let v = (max(0, min(1, p)) * 50).rounded() / 50       // ~50 steps is plenty
        guard v != lastApproach else { return }
        lastApproach = v
        send(peerV2 ? ["t": "carry", "phase": "move", "p": v] : ["t": "approach", "p": v])
    }

    // MARK: v2: preview first, then everything streams back to back

    /// The finger started dragging the top card: the Mac shows it peeking in.
    func beginCarry(_ top: PortalItem?, count: Int, style: String) {
        guard isReady, peerV2, !carryBegan, !sending else { return }
        carryBegan = true
        metaSent = []
        send(["t": "carry", "phase": "begin", "p": 0])
        if let top { sendMeta(top, index: 0, count: count, style: style) }
    }

    func cancelCarry() {
        guard carryBegan else { return }
        carryBegan = false; metaSent = []
        lastApproach = -1
        send(["t": "carry", "phase": "cancel"])
    }

    private func sendMeta(_ it: PortalItem, index: Int, count: Int, style: String) {
        guard !metaSent.contains(it.id) else { return }
        metaSent.insert(it.id)
        var m: [String: Any] = ["t": "meta", "id": it.id.uuidString, "index": index, "count": count,
                                "kind": it.kind.rawValue, "name": it.kind == .text ? "Clipboard.txt" : it.name,
                                "size": Self.size(of: it), "style": style]
        if let p = Self.preview(it) { m["preview"] = p }
        send(m)
    }

    private static func size(of it: PortalItem) -> Int {
        switch it.payload {
        case .text(let s): return s.utf8.count
        case .file(let url): return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        }
    }

    /// Small JPEG (≤ 360 px) of the card, so the receiver can draw it instantly.
    private static func preview(_ it: PortalItem) -> String? {
        guard let img = it.thumbnail else { return nil }
        // Real pixels, not points: the default renderer uses the screen scale
        // (3x), which made a "360 px" preview 1080 px and well over the size a
        // receiver accepts for one line.
        let px = CGSize(width: img.size.width * img.scale, height: img.size.height * img.scale)
        let scale = min(1, 360 / max(px.width, px.height, 1))
        let size = CGSize(width: max(1, (px.width * scale).rounded()), height: max(1, (px.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            img.draw(in: CGRect(origin: .zero, size: size))
        }
        // Keep it small whatever the photo looks like (≈ 48 KB of JPEG at most).
        for q in [0.6, 0.45, 0.3] {
            if let d = small.jpegData(compressionQuality: q), d.count <= 48_000 { return d.base64EncodedString() }
        }
        return nil
    }

    /// Sends every item. v2: release → metas → bodies pipelined, one ack per
    /// item; v1 receivers get the old one-at-a-time path. Returns how many landed.
    func sendAll(_ items: [PortalItem], style: String) async -> Int {
        guard let c = conn, isReady, !sending, !items.isEmpty else { return 0 }
        sentCount = 0
        guard peerV2 else {
            var n = 0
            for it in items {
                guard await send(it, style: style) else { break }
                n += 1; sentCount = n
            }
            return n
        }
        sending = true; progress = 0
        lastApproach = -1
        send(["t": "carry", "phase": "release"])
        for (i, it) in items.enumerated() { sendMeta(it, index: i, count: items.count, style: style) }
        carryBegan = false
        awaitingDone = Set(items.map { $0.id.uuidString })
        let total = max(1, items.reduce(0) { $0 + Self.size(of: $1) })
        let ok: Bool = await withCheckedContinuation { cont in
            allDone = { cont.resume(returning: $0) }
            let jobs = items.map { ($0.id.uuidString, $0.payload, Self.size(of: $0)) }
            Task.detached(priority: .userInitiated) { [weak self] in
                let flow = Flow()
                var sentBytes = 0
                for (id, payload, size) in jobs {
                    guard var h = try? JSONSerialization.data(withJSONObject: ["t": "body", "id": id, "size": size]) else { continue }
                    h.append(0x0A)
                    c.send(content: h, completion: .contentProcessed { _ in })
                    switch payload {
                    case .text(let s):
                        c.send(content: Data(s.utf8), completion: .contentProcessed { _ in })
                    case .file(let url):
                        guard let fh = try? FileHandle(forReadingFrom: url) else { c.cancel(); return }
                        while let chunk = try? fh.read(upToCount: 1 << 20), !chunk.isEmpty {
                            await flow.waitBelow(4 << 20)
                            if flow.failed { try? fh.close(); return }
                            flow.add(chunk.count)
                            c.send(content: chunk, completion: .contentProcessed { err in flow.sent(chunk.count, err: err != nil) })
                            sentBytes += chunk.count
                            let p = Double(sentBytes) / Double(total)
                            await MainActor.run { self?.progress = p }
                        }
                        try? fh.close()
                    }
                }
            }
        }
        sending = false
        progress = 1
        return ok ? items.count : sentCount
    }

    // MARK: Sending

    func send(_ item: PortalItem, style: String) async -> Bool {
        guard let c = conn, isReady, !sending else { return false }
        sending = true; progress = 0
        lastApproach = -1
        let header: [String: Any]
        let source: Source
        switch item.payload {
        case .text(let s):
            let d = Data(s.utf8)
            header = ["t": "item", "kind": "text", "name": "Clipboard.txt", "size": d.count, "style": style]
            source = .data(d)
        case .file(let url):
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            header = ["t": "item", "kind": item.kind.rawValue, "name": item.name, "size": size, "style": style]
            source = .file(url, size)
        }
        guard var h = try? JSONSerialization.data(withJSONObject: header) else { sending = false; return false }
        h.append(0x0A)

        return await withCheckedContinuation { cont in
            sendDone = { ok in cont.resume(returning: ok) }
            c.send(content: h, completion: .contentProcessed { _ in })
            switch source {
            case .data(let d):
                c.send(content: d, completion: .contentProcessed { _ in })
            case .file(let url, let size):
                guard let fh = try? FileHandle(forReadingFrom: url) else { c.cancel(); return }
                Self.pump(fh, size: size, sent: 0, conn: c) { [weak self] p in
                    Task { @MainActor in self?.progress = p }
                }
            }
        }
    }

    private enum Source { case data(Data), file(URL, Int) }

    /// Streams a file in 512 KB chunks, each sent only after the previous one
    /// was handed to the network, so memory stays flat for any file size.
    private nonisolated static func pump(_ fh: FileHandle, size: Int, sent: Int, conn: NWConnection,
                                         progress: @escaping (Double) -> Void) {
        let chunk = (try? fh.read(upToCount: 512 << 10)) ?? nil
        guard let chunk, !chunk.isEmpty else { try? fh.close(); return }
        conn.send(content: chunk, completion: .contentProcessed { err in
            guard err == nil else { try? fh.close(); return }
            let now = sent + chunk.count
            progress(size > 0 ? Double(now) / Double(size) : 1)
            pump(fh, size: size, sent: now, conn: conn, progress: progress)
        })
    }
}

/// Back-pressure for pipelined sends: at most N bytes handed to the network
/// but not yet processed, so a huge video never sits in memory.
private final class Flow: @unchecked Sendable {
    private let lock = NSLock()
    private var outstanding = 0
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var failed = false

    func add(_ n: Int) { lock.lock(); outstanding += n; lock.unlock() }

    func sent(_ n: Int, err: Bool) {
        lock.lock()
        outstanding -= n
        if err { failed = true }
        let w = waiter; waiter = nil
        lock.unlock()
        w?.resume()
    }

    func waitBelow(_ limit: Int) async {
        while true {
            lock.lock()
            if outstanding < limit || failed { lock.unlock(); return }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                waiter = c
                lock.unlock()
            }
        }
    }
}
