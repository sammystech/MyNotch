import Foundation
import Network
import Photos
import UIKit

/// The receiving side of Portal on the phone (PORTAL_PROTOCOL.md v2).
/// While the app is in front it advertises `_mynotchportal._tcp` and accepts
/// sends from a Mac: photos/videos → Photos, other files → Documents/Portal
/// (Files app), text → clipboard. Bodies stream straight to disk.
@MainActor
final class PortalInbox: ObservableObject {
    struct Arrival: Identifiable {
        let id: String
        var item: PortalItem
        let from: String
        let count: Int
        var progress: Double = 0
        var savedTo: String?        // "Photos", "Files", "Clipboard" once done
        var failed = false
    }

    struct PairRequest: Identifiable { let id = UUID(); let name: String; let code: String }

    @Published var arrival: Arrival?
    @Published var pairRequest: PairRequest?

    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: InboxSession] = [:]
    nonisolated let queue = DispatchQueue(label: "portal.inbox")
    private var hideTask: Task<Void, Never>?

    static let pairedKey = "portalPairedMacs"
    private var paired: [String: String] {
        get { (UserDefaults.standard.dictionary(forKey: Self.pairedKey) as? [String: String]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.pairedKey) }
    }

    nonisolated static var folder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let d = docs.appendingPathComponent("Portal", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    nonisolated static var incoming: URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("incoming", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // MARK: Listening

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        guard let l = try? NWListener(using: params) else { return }
        let name = UIDevice.current.name
        var txt = NWTXTRecord()
        txt["v"] = "2"; txt["platform"] = "ios"; txt["name"] = name
        l.service = NWListener.Service(name: name, type: PortalClient.serviceType, txtRecord: txt)
        l.newConnectionHandler = { [weak self] c in Task { @MainActor in self?.accept(c) } }
        l.stateUpdateHandler = { [weak self] st in
            if case .failed = st {
                Task { @MainActor in
                    self?.listener?.cancel(); self?.listener = nil
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    self?.start()
                }
            }
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel(); listener = nil
        sessions.values.forEach { $0.close() }
        sessions = [:]
        pairRequest = nil
    }

    private func accept(_ c: NWConnection) {
        let s = InboxSession(conn: c, inbox: self)
        let key = ObjectIdentifier(s)
        sessions[key] = s
        s.onClose = { [weak self] in Task { @MainActor in self?.sessions[key] = nil } }
        s.start()
    }

    // MARK: Pairing

    func isPaired(_ id: String) -> Bool { paired[id] != nil }

    func showCode(for name: String) -> String {
        let code = String(format: "%04d", Int.random(in: 0...9999))
        pairRequest = PairRequest(name: name, code: code)
        Haptic.soft()
        return code
    }

    func pairedOK(id: String, name: String) {
        var p = paired; p[id] = name; paired = p
        pairRequest = nil
        Haptic.success()
    }

    // MARK: Arrival UI

    func launch(id: String, item: PortalItem, from: String, count: Int) {
        hideTask?.cancel()
        arrival = Arrival(id: id, item: item, from: from, count: count)
        Haptic.soft()
    }

    func progress(id: String, _ p: Double) {
        if arrival?.id == id { arrival?.progress = p }
    }

    func finished(id: String, savedTo: String?, last: Bool) {
        if arrival?.id == id || last {
            arrival?.progress = 1
            if let savedTo { arrival?.savedTo = savedTo } else { arrival?.failed = true }
        }
        if savedTo == nil { Haptic.error() }
        guard last || savedTo == nil else { return }
        if savedTo != nil { Haptic.success() }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            self?.arrival = nil
        }
    }

    // MARK: Saving (called off the main thread once all bytes are on disk)

    nonisolated static func save(kind: String, file: URL?, text: String?) async -> String? {
        if kind == "text" {
            guard let text else { return nil }
            await MainActor.run { UIPasteboard.general.string = text }
            return "Clipboard"
        }
        guard let file else { return nil }
        if kind == "image" || kind == "video" {
            let st = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            if st == .authorized || st == .limited {
                let ok: Bool = await withCheckedContinuation { cont in
                    PHPhotoLibrary.shared().performChanges({
                        let req = PHAssetCreationRequest.forAsset()
                        let opts = PHAssetResourceCreationOptions()
                        opts.originalFilename = file.lastPathComponent
                        opts.shouldMoveFile = true
                        req.addResource(with: kind == "video" ? .video : .photo, fileURL: file, options: opts)
                    }) { ok, err in
                        if let err { NSLog("Portal: Photos save failed: \(err)") }
                        cont.resume(returning: ok)
                    }
                }
                if ok { try? FileManager.default.removeItem(at: file); return "Photos" }
            }
            // No permission or Photos refused it: keep it in Files instead.
        }
        let dst = uniqueURL(in: folder, name: file.lastPathComponent)
        do { try FileManager.default.moveItem(at: file, to: dst); return "Files" }
        catch { NSLog("Portal: move failed: \(error)"); return nil }
    }

    nonisolated static func safeName(_ s: String) -> String {
        let c = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return c.isEmpty || c.hasPrefix(".") ? "Portal-\(Int(Date().timeIntervalSince1970))" : c
    }

    nonisolated static func uniqueURL(in dir: URL, name: String) -> URL {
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

// MARK: - One Mac connection (runs on the inbox queue)

final class InboxSession: @unchecked Sendable {
    private struct Meta { let id, kind, name: String; let size, index, count: Int; let preview: UIImage? }
    private struct Body { let meta: Meta; var remaining: Int; let url: URL?; let handle: FileHandle?; var text = Data() }

    private let conn: NWConnection
    private weak var inbox: PortalInbox?
    private let queue: DispatchQueue
    private var buffer = Data()
    private var deviceID: String?
    private var peerName = "Mac"
    private var code: String?
    private var authed = false
    private var metas: [String: Meta] = [:]
    private var order: [String] = []
    private var released = false, launched = false
    private var body: Body?
    private var saving = 0, completed = 0
    private var lastProgress = Date.distantPast
    private var finished = false
    var onClose: (() -> Void)?

    init(conn: NWConnection, inbox: PortalInbox) {
        self.conn = conn; self.inbox = inbox; self.queue = inbox.queue
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] st in
            switch st { case .failed, .cancelled: self?.finish(); default: break }
        }
        conn.start(queue: queue)
        read()
    }

    func close() { conn.cancel() }

    private func finish() {
        guard !finished else { return }
        finished = true
        if let b = body, let u = b.url {          // dropped mid-body: no half files
            try? b.handle?.close(); try? FileManager.default.removeItem(at: u)
            let id = b.meta.id
            Task { @MainActor [inbox] in inbox?.finished(id: id, savedTo: nil, last: true) }
        }
        body = nil
        let hadCode = code != nil && !authed
        Task { @MainActor [inbox] in if hadCode { inbox?.pairRequest = nil } }
        onClose?()
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4 << 20) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data, !data.isEmpty { self.buffer.append(data); self.process() }
            if done || err != nil { self.conn.cancel(); return }
            self.read()
        }
    }

    private func send(_ obj: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        conn.send(content: d, completion: .contentProcessed { _ in })
    }

    private func process() {
        while true {
            if var b = body {
                guard !buffer.isEmpty || b.remaining == 0 else { return }
                let n = min(b.remaining, buffer.count)
                let chunk = buffer.prefix(n)
                buffer.removeFirst(n)
                b.remaining -= n
                if let h = b.handle { h.write(Data(chunk)) } else { b.text.append(chunk) }
                if b.meta.size > 0, Date().timeIntervalSince(lastProgress) > 0.05 {
                    lastProgress = Date()
                    let id = b.meta.id, p = 1 - Double(b.remaining) / Double(b.meta.size)
                    Task { @MainActor [inbox] in inbox?.progress(id: id, p) }
                }
                if b.remaining > 0 { body = b; return }
                body = nil
                try? b.handle?.close()
                complete(b)
                continue
            }
            guard let nl = buffer.firstIndex(of: 0x0A) else {
                if buffer.count > 64 << 10 { conn.cancel() }
                return
            }
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let t = obj["t"] as? String else { continue }
            handle(t, obj)
        }
    }

    private func okMessage() -> [String: Any] {
        let name = DispatchQueue.main.sync { UIDevice.current.name }
        return ["t": "ok", "v": 2, "platform": "ios", "mac": name, "name": name]
    }

    private func handle(_ t: String, _ m: [String: Any]) {
        switch t {
        case "hello":
            guard let id = m["id"] as? String else { conn.cancel(); return }
            deviceID = id
            peerName = (m["name"] as? String) ?? "Mac"
            let name = peerName
            let paired = DispatchQueue.main.sync { MainActor.assumeIsolated { inbox?.isPaired(id) ?? false } }
            if paired {
                authed = true
                send(okMessage())
            } else {
                code = DispatchQueue.main.sync { MainActor.assumeIsolated { inbox?.showCode(for: name) } }
                send(["t": "pair"])
            }
        case "pair":
            guard let id = deviceID, let want = code, let got = m["code"] as? String else { return }
            if got == want {
                authed = true; code = nil
                let name = peerName
                Task { @MainActor [inbox] in inbox?.pairedOK(id: id, name: name) }
                send(okMessage())
            } else {
                send(["t": "bad"])
            }
        case "meta":
            guard authed, let id = m["id"] as? String else { return }
            var preview: UIImage?
            if let b64 = m["preview"] as? String, let d = Data(base64Encoded: b64) { preview = UIImage(data: d) }
            let meta = Meta(id: id, kind: (m["kind"] as? String) ?? "file",
                            name: InboxSession.clean((m["name"] as? String) ?? "Portal"),
                            size: (m["size"] as? Int) ?? 0, index: (m["index"] as? Int) ?? 0,
                            count: (m["count"] as? Int) ?? 1, preview: preview)
            if metas[id] == nil { order.append(id) }
            metas[id] = meta
            if released { launchTop() }
        case "carry":
            guard authed else { return }
            switch (m["phase"] as? String) ?? "" {
            case "release": released = true; launched = false; completed = 0; launchTop()
            case "cancel": released = false; metas = [:]; order = []
            default: break
            }
        case "body":
            guard authed, let id = m["id"] as? String, let meta = metas[id],
                  let size = m["size"] as? Int, size >= 0, size <= 4 << 30 else { conn.cancel(); return }
            if meta.kind == "text" {
                guard size <= 8 << 20 else { conn.cancel(); return }
                body = Body(meta: meta, remaining: size, url: nil, handle: nil)
            } else {
                let dir = PortalInbox.incoming.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let u = dir.appendingPathComponent(meta.name)
                FileManager.default.createFile(atPath: u.path, contents: nil)
                guard let h = try? FileHandle(forWritingTo: u) else { conn.cancel(); return }
                body = Body(meta: meta, remaining: size, url: u, handle: h)
            }
        case "ping":
            send(["t": "pong"])
        default:
            break
        }
    }

    private static func clean(_ s: String) -> String { PortalInbox.safeName(s) }

    /// The top card drops in the moment the Mac lets go; bytes follow behind it.
    private func launchTop() {
        guard !launched, let id = order.first(where: { metas[$0]?.index == 0 }) ?? order.first,
              let meta = metas[id] else { return }
        launched = true
        let from = peerName
        let item: PortalItem
        if meta.kind == "text" {
            item = PortalItem(kind: .text, name: "Clipboard", payload: .text("…"), thumbnail: nil, detail: "Text")
        } else {
            let kind = PortalItem.Kind(rawValue: meta.kind) ?? .file
            item = PortalItem(kind: kind, name: meta.name, payload: .file(PortalInbox.incoming),
                              thumbnail: meta.preview,
                              detail: ByteCountFormatter.string(fromByteCount: Int64(meta.size), countStyle: .file))
        }
        Task { @MainActor [inbox] in inbox?.launch(id: id, item: item, from: from, count: meta.count) }
    }

    private func complete(_ b: Body) {
        let meta = b.meta
        let text = b.url == nil ? String(data: b.text, encoding: .utf8) : nil
        let url = b.url
        saving += 1
        Task.detached { [weak self] in
            let saved = await PortalInbox.save(kind: meta.kind, file: url, text: text)
            if let url { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            guard let self else { return }
            self.queue.async {
                self.saving -= 1
                self.completed += 1
                let last = self.completed >= meta.count
                if saved != nil { self.send(["t": "done", "id": meta.id]) } else { self.conn.cancel() }
                let shownText = (meta.kind == "text") ? text : nil
                Task { @MainActor [inbox = self.inbox] in
                    if let shownText, inbox?.arrival?.id == meta.id {
                        inbox?.arrival?.item = PortalItem(kind: .text, name: "Clipboard", payload: .text(shownText))
                    }
                    inbox?.finished(id: meta.id, savedTo: saved, last: last)
                }
                self.metas[meta.id] = nil
                self.order.removeAll { $0 == meta.id }
            }
        }
    }
}
