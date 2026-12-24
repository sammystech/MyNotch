import AppKit

// MARK: - System-wide Now Playing (every player)
//
// MediaRemote only answers Apple-signed processes on macOS 15.4+, so we run
// Apple's own /usr/bin/perl with a tiny DynaLoader stub that loads our
// MediaRemoteBridge.dylib (Helpers/MediaRemoteBridge.m, shipped in
// Resources) and calls into it. The bridge streams one JSON line per change
// on stdout and takes commands on stdin. See the .m file for the protocol.
//
// All pipe reading/JSON parsing happens on `queue`; `onState` is delivered on
// the main thread. If perl dies it is restarted with exponential backoff.

final class NowPlayingStream {
    struct State {
        var empty = false
        var title = "", artist = "", album = ""
        var duration: Double = 0, elapsed: Double = 0
        var timestamp = Date()
        var playing = false
        var rate: Double = 1         // playback speed (podcasts at 1.5×…)
        var bundleID = ""            // the app that owns playback (parent if any)
        var appName = ""
        var artworkChanged = false
        var artworkData: Data?       // nil + artworkChanged = no cover
    }

    var onState: ((State) -> Void)?          // main thread
    var onLine: ((String) -> Void)?          // raw JSON line, `queue` (tests)
    var onExit: (() -> Void)?                // main thread, each time perl dies

    private let queue = DispatchQueue(label: "mynotch.nowplaying.stream")
    private var process: Process?
    private var stdinPipe: Pipe?
    private var buffer = Data()
    private var stopped = false
    private var backoff: TimeInterval = 1
    private var startedAt = Date()

    private static let stub = """
    require DynaLoader; my $l = DynaLoader::dl_load_file($ARGV[0], 0) or die DynaLoader::dl_error();
    my $s = DynaLoader::dl_find_symbol($l, "mynotch_np_main") or die "no symbol";
    DynaLoader::dl_install_xsub("main::np", $s); np();
    """

    static var dylibPath: String? {
        if let p = ProcessInfo.processInfo.environment["MYNOTCH_MRBRIDGE"] { return p }
        return Bundle.main.path(forResource: "MediaRemoteBridge", ofType: "dylib")
    }

    /// False when the helper can't even be attempted (no dylib in the bundle).
    @discardableResult
    func start() -> Bool {
        guard Self.dylibPath != nil, FileManager.default.isExecutableFile(atPath: "/usr/bin/perl") else { return false }
        queue.async { self.stopped = false; self.launch() }
        return true
    }

    func stop() {
        queue.sync {
            stopped = true
            process?.terminationHandler = nil
            process?.terminate()
            process = nil
            stdinPipe = nil
        }
    }

    /// play | pause | toggle | next | prev | seek <seconds>
    func send(_ command: String) {
        queue.async {
            guard let pipe = self.stdinPipe, self.process?.isRunning == true else { return }
            try? pipe.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
        }
    }

    // MARK: Private (all on `queue`)

    private func launch() {
        guard !stopped, process == nil, let dylib = Self.dylibPath else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", Self.stub, dylib]
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardInput = inp
        p.standardError = FileHandle.nullDevice
        buffer.removeAll()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            self?.queue.async { self?.consume(d) }
        }
        p.terminationHandler = { [weak self] _ in
            out.fileHandleForReading.readabilityHandler = nil
            self?.queue.async { self?.handleExit() }
        }
        do {
            try p.run()
            process = p
            stdinPipe = inp
            startedAt = Date()
        } catch {
            process = nil
            scheduleRestart()
        }
    }

    private func handleExit() {
        process = nil
        stdinPipe = nil
        DispatchQueue.main.async { self.onExit?() }
        // A helper that ran a good while resets the backoff.
        if Date().timeIntervalSince(startedAt) > 30 { backoff = 1 }
        scheduleRestart()
    }

    private func scheduleRestart() {
        guard !stopped else { return }
        let delay = backoff
        backoff = min(backoff * 2, 60)
        queue.asyncAfter(deadline: .now() + delay) { self.launch() }
    }

    private func consume(_ data: Data) {
        guard !data.isEmpty else { return }
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty else { continue }
            if let s = String(data: line, encoding: .utf8) { onLine?(s) }
            if let st = parse(Data(line)) {
                DispatchQueue.main.async { self.onState?(st) }
            }
        }
    }

    private func parse(_ line: Data) -> State? {
        guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        var s = State()
        if o["empty"] as? Bool == true { s.empty = true; return s }
        s.title = o["title"] as? String ?? ""
        s.artist = o["artist"] as? String ?? ""
        s.album = o["album"] as? String ?? ""
        s.duration = (o["duration"] as? NSNumber)?.doubleValue ?? 0
        s.elapsed = (o["elapsed"] as? NSNumber)?.doubleValue ?? 0
        if let ts = (o["timestamp"] as? NSNumber)?.doubleValue, ts > 0 {
            s.timestamp = Date(timeIntervalSince1970: ts)
        }
        s.playing = o["playing"] as? Bool ?? false
        // Some players leave the rate at 0 while playing: treat that as normal speed.
        if let r = (o["rate"] as? NSNumber)?.doubleValue, r > 0 { s.rate = r }
        let parent = o["parent"] as? String ?? ""
        let bundle = o["bundle"] as? String ?? ""
        s.bundleID = parent.isEmpty ? bundle : parent
        s.appName = Self.appName(for: s.bundleID)
        if let art = o["artwork"] as? String {
            s.artworkChanged = true
            s.artworkData = art.isEmpty ? nil : Data(base64Encoded: art)
        }
        return s
    }

    // Display name per bundle id (LaunchServices work, so cached and kept on
    // `queue`). Music and Spotify keep the exact names the AppleScript path
    // uses, so their artwork/badge special cases still match.
    private static let fixedNames = ["com.apple.Music": "Music", "com.spotify.client": "Spotify"]

    private static func appName(for id: String) -> String { shared.name(for: id) }
    private static let shared = NameCache()
    private final class NameCache {
        private var cache: [String: String] = [:]
        func name(for id: String) -> String {
            if id.isEmpty { return "" }
            if let n = NowPlayingStream.fixedNames[id] { return n }
            if let n = cache[id] { return n }
            var n = id
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                n = FileManager.default.displayName(atPath: url.path)
                if n.hasSuffix(".app") { n = String(n.dropLast(4)) }
            }
            cache[id] = n
            return n
        }
    }
}

extension NowPlayingStream {
    static func runDebugTest() {
        let s = NowPlayingStream()
        var count = 0                 // touched only on the stream's queue
        func out(_ l: String) { print(l); fflush(stdout) }
        out("NOWPLAYING dylib=\(dylibPath ?? "missing")")
        s.onLine = { line in
            var l = line
            if let r = l.range(of: "\"artwork\":\""),
               let end = l[r.upperBound...].firstIndex(of: "\"") {
                let n = l.distance(from: r.upperBound, to: end)
                l.replaceSubrange(r.upperBound..<end, with: "<\(n) base64 chars>")
            }
            count += 1
            if count <= 3 { out("NOWPLAYING \(l)") }
            if count == 3 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { s.stop(); exit(0) } }
        }
        s.onState = { st in
            if !st.empty { out("NOWPLAYING parsed app=\(st.appName) bundle=\(st.bundleID) playing=\(st.playing) title=\(st.title)") }
        }
        guard s.start() else { out("NOWPLAYING none (helper unavailable)"); exit(1) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if count == 0 { out("NOWPLAYING none") }
            s.stop(); exit(0)
        }
    }
}
