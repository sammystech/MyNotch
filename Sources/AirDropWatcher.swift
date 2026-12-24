import Foundation
import AppKit

/// Real AirDrop does the moving; this makes it look like Portal. When a file
/// AirDropped to this Mac appears in ~/Downloads, it gets the Portal landing
/// (flies in, lands under the cursor, drops into the notch shelf).
///
/// AirDropped files are marked by the system: their com.apple.quarantine
/// attribute names `sharingd` (the AirDrop daemon) as the agent.
final class AirDropWatcher {
    static let shared = AirDropWatcher()

    // Everything below is used on `queue` only.
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private let queue = DispatchQueue(label: "mynotch.airdrop", qos: .utility)
    private var seen = Set<String>()
    private var scanWork: DispatchWorkItem?

    static let dbg = ProcessInfo.processInfo.environment["MYNOTCH_AIRDROPLOG"] == "1"
    static func log(_ m: String) { if dbg { FileHandle.standardError.write(("AIRDROP " + m + "\n").data(using: .utf8)!) } }

    private var downloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    }

    func sync() {
        // Off the main thread: the first look into Downloads can wait on a permission prompt.
        let on = Prefs.shared.airDropLanding
        queue.async { if on { self.start() } else { self.stop() } }
    }

    private func start() {
        guard source == nil else { return }
        // Everything already here is old news.
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: downloads.path) else { return }
        seen = Set(names)
        fd = open(downloads.path, O_EVTONLY)
        Self.log("start fd=\(fd) seen=\(seen.count)")
        guard fd >= 0 else { return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename], queue: queue)
        s.setEventHandler { [weak self] in self?.scheduleScan() }
        s.setCancelHandler { [fd] in close(fd) }
        s.resume()
        source = s
    }

    private func stop() {
        scanWork?.cancel()
        source?.cancel(); source = nil; fd = -1
    }

    /// AirDrop writes a temporary item, then renames it into place: wait for
    /// the folder to settle before looking.
    private func scheduleScan() {
        scanWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.scan() }
        scanWork = w
        queue.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private func scan() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: downloads.path) else { return }
        let fresh = names.filter { !seen.contains($0) && !$0.hasPrefix(".") }
        Self.log("scan names=\(names.count) fresh=\(fresh)")
        seen = Set(names)          // a name that left can land again
        for name in fresh {
            let url = downloads.appendingPathComponent(name)
            Self.log("check \(url.lastPathComponent) airdrop=\(Self.isAirDrop(url))")
            guard Self.isAirDrop(url), !Self.isPartial(url) else { continue }
            land(url)
        }
    }

    static func isAirDrop(_ url: URL) -> Bool {
        let size = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0)
        guard size > 0 else { return false }
        var buf = [UInt8](repeating: 0, count: size)
        guard getxattr(url.path, "com.apple.quarantine", &buf, size, 0, 0) == size else { return false }
        return String(decoding: buf, as: UTF8.self).contains(";sharingd;")
    }

    /// Still being written (AirDrop's in-progress bundles end in .download).
    private static func isPartial(_ url: URL) -> Bool {
        url.pathExtension == "download" || url.lastPathComponent.hasSuffix(".partial")
    }

    private func land(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        let kind: PortalArrival.Kind = ["jpg", "jpeg", "heic", "png", "gif", "tiff", "webp"].contains(ext) ? .image
            : ["mov", "mp4", "m4v"].contains(ext) ? .video : .file
        let thumb: NSImage? = kind == .image ? PortalArrival.smallImage(url) : nil
        let style = PortalStyle(rawValue: Prefs.shared.airDropStyle) ?? .rainbow
        let arrival = PortalArrival(kind: kind, name: url.lastPathComponent, url: url, text: nil,
                                    style: style, thumbnail: thumb)
        DispatchQueue.main.async {
            guard !Prefs.shared.notchHidden else { return }
            PortalOverlay.shared.land(arrival, from: "AirDrop")
        }
    }
}
