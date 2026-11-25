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
        get { UserDefaults.standard.string(forKey: "preferredMac") }
        set { UserDefaults.standard.set(newValue, forKey: "preferredMac") }
    }

    private var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "deviceID") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "deviceID")
        return id
    }

    var isReady: Bool { if case .ready = status { return true }; return false }

    // MARK: Lifecycle

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: params)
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
            send(["t": "hello", "id": deviceID, "name": UIDevice.current.name])
        case .failed, .cancelled:
            dropped()
        default: break
        }
    }

    private func dropped() {
        conn = nil
        sendDone?(false); sendDone = nil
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
            case "ok": status = .ready(name)
            case "pair": status = .needsCode(connectedName ?? "Mac")
            case "bad": status = .wrongCode(connectedName ?? "Mac")
            case "done":
                sending = false; progress = 1
                sendDone?(true); sendDone = nil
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
        send(["t": "approach", "p": v])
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
