import SwiftUI
import AppKit
import Combine
import CryptoKit

// MARK: - Time-synced lyrics
//
// Synced lyrics come from LRCLIB (lrclib.net, free, no key). We ask by
// artist / title / album / duration, fall back to its search, parse the LRC
// `[mm:ss.xx]` lines, and cache per track in memory and on disk. Nothing is
// ever shown for a miss: no lyrics found = no lyrics view at all.
//
// LRC only times each LINE. For the lock screen's word-by-word highlight we
// spread a line's words over its duration, weighted by word length.

struct LyricLine: Codable, Equatable {
    let time: Double       // seconds into the track
    let text: String       // "" = instrumental break
}

struct SyncedLyrics: Equatable {
    let lines: [LyricLine]
    /// Every line start + every (estimated) word start, sorted — the moments
    /// the word-by-word view needs to redraw.
    let wordTimes: [Double]
    let lineTimes: [Double]

    init(lines: [LyricLine]) {
        self.lines = lines
        lineTimes = lines.map(\.time)
        var all: [Double] = []
        for i in lines.indices { all.append(contentsOf: Self.wordStarts(lines, i)) }
        wordTimes = (all + lineTimes).sorted()
    }

    /// The line playing at `t` (last line that has started), nil before the first.
    func index(at t: Double) -> Int? {
        var lo = 0, hi = lines.count - 1, found: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= t { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found
    }

    func words(_ i: Int) -> [String] {
        lines[i].text.split(separator: " ").map(String.init)
    }

    func wordStarts(_ i: Int) -> [Double] { Self.wordStarts(lines, i) }

    /// Which word of line `i` is being sung at `t`.
    func activeWord(line i: Int, at t: Double) -> Int {
        let starts = wordStarts(i)
        return max(0, (starts.lastIndex { $0 <= t }) ?? 0)
    }

    // Words get a share of the line's sung span in proportion to their length.
    // The span is the gap to the next line, capped by a rough singing pace so
    // a line before a long instrumental gap doesn't crawl.
    private static func wordStarts(_ lines: [LyricLine], _ i: Int) -> [Double] {
        let words = lines[i].text.split(separator: " ")
        guard !words.isEmpty else { return [] }
        let t0 = lines[i].time
        let gap = (i + 1 < lines.count ? lines[i + 1].time : t0 + 6) - t0
        let chars = Double(lines[i].text.count)
        let span = max(0.3, min(gap * 0.9, max(2.0, chars * 0.16)))
        let weights = words.map { Double($0.count + 1) }
        let total = weights.reduce(0, +)
        var acc = 0.0
        return weights.map { w in defer { acc += w }; return t0 + span * acc / total }
    }
}

// MARK: LRC parsing

enum LRC {
    static func parse(_ s: String) -> [LyricLine] {
        var out: [LyricLine] = []
        var offset = 0.0
        for raw in s.split(whereSeparator: \.isNewline) {
            var rest = Substring(raw)
            var stamps: [Double] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                if let t = time(tag) { stamps.append(t) }
                else if tag.lowercased().hasPrefix("offset:"),
                        let ms = Double(tag.dropFirst(7).trimmingCharacters(in: .whitespaces)) {
                    offset = ms / 1000
                }
                rest = rest[rest.index(after: close)...]
            }
            guard !stamps.isEmpty else { continue }
            // Enhanced LRC carries <mm:ss.xx> word stamps — drop them.
            let text = rest.replacingOccurrences(of: "<[0-9:.]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            for t in stamps { out.append(LyricLine(time: max(0, t - offset), text: text)) }
        }
        out.sort { $0.time < $1.time }
        // No leading break, no runs of empty lines.
        var cleaned: [LyricLine] = []
        for l in out {
            if l.text.isEmpty && (cleaned.isEmpty || cleaned.last!.text.isEmpty) { continue }
            cleaned.append(l)
        }
        if cleaned.last?.text.isEmpty == true { cleaned.removeLast() }
        return cleaned
    }

    /// "mm:ss", "mm:ss.xx", "mm:ss.xxx" → seconds.
    private static func time(_ tag: Substring) -> Double? {
        let parts = tag.split(separator: ":")
        guard parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
        return m * 60 + s
    }
}

// MARK: - Fetch + cache

struct LyricsQuery: Equatable {
    let artist: String, title: String, album: String
    let duration: Int
    init(_ np: NowPlaying) {
        artist = np.artist; title = np.title; album = np.album
        duration = Int(np.duration.rounded())
    }
    init(artist: String, title: String, album: String, duration: Int) {
        self.artist = artist; self.title = title; self.album = album; self.duration = duration
    }
    var key: String { "\(artist)|\(title)|\(album)|\(duration)".lowercased() }
}

enum LyricsStore {
    private struct DiskEntry: Codable { let lines: [LyricLine]; let fetched: Date }
    enum Source: String { case disk, network }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8
        c.timeoutIntervalForResource = 15
        // Generic agent only — never anything personal in these requests.
        c.httpAdditionalHeaders = ["User-Agent": "MyNotch (lyrics)"]
        return URLSession(configuration: c)
    }()

    private static let dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.sammittman.mynotch")
            .appendingPathComponent("lyrics", isDirectory: true)
    }()

    private static func file(_ q: LyricsQuery) -> URL {
        let hash = SHA256.hash(data: Data(q.key.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(hash + ".json")
    }

    /// Off the main thread. `lines` empty = no synced lyrics; `definitive`
    /// false = network trouble (don't remember the miss).
    static func load(_ q: LyricsQuery) async -> (lines: [LyricLine], definitive: Bool, source: Source) {
        let url = file(q)
        if let data = try? Data(contentsOf: url),
           let e = try? JSONDecoder().decode(DiskEntry.self, from: data),
           !e.lines.isEmpty || Date().timeIntervalSince(e.fetched) < 3 * 86400 {   // retry misses after 3 days
            return (e.lines, true, .disk)
        }
        let (lrc, definitive) = await fetch(q)
        let lines = lrc.map(LRC.parse) ?? []
        if definitive {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(DiskEntry(lines: lines, fetched: Date())) {
                try? data.write(to: url, options: .atomic)
            }
        }
        return (lines, definitive, .network)
    }

    /// The LRC text, if any. `definitive` is false when a request failed.
    private static func fetch(_ q: LyricsQuery) async -> (String?, Bool) {
        guard !q.title.isEmpty else { return (nil, true) }
        var ok = true
        if q.duration > 0 {
            let (r, good) = await get(q)
            ok = ok && good
            if let r { return (r, true) }
        }
        let (s, good) = await search(title: q.title, artist: q.artist, duration: q.duration)
        ok = ok && good
        if let s { return (s, true) }
        let t = clean(q.title), a = mainArtist(q.artist)
        if t != q.title || a != q.artist {
            let (s2, good2) = await search(title: t, artist: a, duration: q.duration)
            ok = ok && good2
            if let s2 { return (s2, true) }
        }
        return (nil, ok)
    }

    private static func request(_ path: String, _ items: [URLQueryItem]) async -> (Any?, Bool) {
        var c = URLComponents(string: "https://lrclib.net/api/" + path)!
        c.queryItems = items
        guard let url = c.url, let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse else { return (nil, false) }
        if http.statusCode == 404 { return (nil, true) }
        guard http.statusCode == 200 else { return (nil, false) }
        return (try? JSONSerialization.jsonObject(with: data), true)
    }

    private static func synced(_ d: [String: Any]) -> String? {
        guard let s = d["syncedLyrics"] as? String, !s.isEmpty else { return nil }
        return s
    }

    private static func get(_ q: LyricsQuery) async -> (String?, Bool) {
        let (json, ok) = await request("get", [
            .init(name: "artist_name", value: q.artist),
            .init(name: "track_name", value: q.title),
            .init(name: "album_name", value: q.album),
            .init(name: "duration", value: String(q.duration)),
        ])
        return ((json as? [String: Any]).flatMap(synced), ok)
    }

    private static func search(title: String, artist: String, duration: Int) async -> (String?, Bool) {
        var items = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty { items.append(.init(name: "artist_name", value: artist)) }
        let (json, ok) = await request("search", items)
        let hits = ((json as? [[String: Any]]) ?? []).filter { synced($0) != nil }
        guard !hits.isEmpty else { return (nil, ok) }
        guard duration > 0 else { return (synced(hits[0]), ok) }
        // Closest length wins; more than 4 s off is probably another version.
        let best = hits.min { abs(($0["duration"] as? Double ?? 0) - Double(duration))
                            < abs(($1["duration"] as? Double ?? 0) - Double(duration)) }!
        guard abs((best["duration"] as? Double ?? 0) - Double(duration)) <= 4 else { return (nil, ok) }
        return (synced(best), ok)
    }

    /// "Song (feat. X) - Remastered 2011" → "Song".
    static func clean(_ title: String) -> String {
        var t = title.replacingOccurrences(
            of: #"\s*[\(\[][^\)\]]*(feat|ft\.|with |remaster|version|edit|live|mono|stereo|mix)[^\)\]]*[\)\]]"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: #"\s+-\s+.*$"#, with: "", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }

    static func mainArtist(_ a: String) -> String {
        let r = a.range(of: #"\s*(,|&| feat\.?| ft\.?| x )\s*"#, options: [.regularExpression, .caseInsensitive])
        return r.map { String(a[..<$0.lowerBound]) } ?? a
    }
}

/// Follows the playing track and publishes its synced lyrics (main thread).
final class LyricsController: ObservableObject {
    static let shared = LyricsController()
    @Published private(set) var lyrics: SyncedLyrics?
    @Published private(set) var key = ""
    private var memory: [String: SyncedLyrics?] = [:]     // nil value = known miss
    private var inFlight = Set<String>()
    private var retries = 0                                // for the current key
    private var cancellable: AnyCancellable?

    private init() {
        cancellable = MusicController.shared.$now
            .map { $0.map(LyricsQuery.init) }
            .removeDuplicates()
            .sink { [weak self] q in self?.load(q) }
    }

    /// Re-check after the Lyrics setting changes.
    func sync() { load(MusicController.shared.now.map(LyricsQuery.init)) }

    /// The lyrics for `np`, if they're on and belong to this track.
    func current(for np: NowPlaying) -> SyncedLyrics? {
        guard Prefs.shared.lyrics, let l = lyrics, key == LyricsQuery(np).key else { return nil }
        return l
    }

    private func load(_ q: LyricsQuery?) {
        // No duration = a live stream (or it hasn't arrived yet): there is nothing
        // to match a recording against, so any hit would be a guess.
        guard Prefs.shared.lyrics, let q, !q.title.isEmpty, q.duration > 0 else {
            if lyrics != nil { lyrics = nil }
            key = ""; return
        }
        guard key != q.key || lyrics == nil else { return }
        if key != q.key { retries = 0 }
        key = q.key
        lyrics = nil
        if let hit = memory[q.key] { lyrics = hit; return }
        guard !inFlight.contains(q.key) else { return }
        inFlight.insert(q.key)
        Task.detached(priority: .utility) {
            let r = await LyricsStore.load(q)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlight.remove(q.key)
                let value = r.lines.isEmpty ? nil : SyncedLyrics(lines: r.lines)
                if r.definitive { self.memory[q.key] = .some(value) }
                guard self.key == q.key else { return }
                self.lyrics = value
                // Network trouble: the track won't be published again, so retry here.
                if !r.definitive, self.retries < 3 {
                    self.retries += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                        if self?.key == q.key { self?.load(q) }
                    }
                }
            }
        }
    }

    // MARK: Debug hook
    //
    // MYNOTCH_LYRICSTEST="Artist|Title|Album|durationSec": fetch, print the
    // synced line count and the line active at 30 s, then exit. Runs before
    // the app does anything else (no notch window, no quitting other copies).
    // MYNOTCH_LYRICSRENDER=<dir> also renders the lyric views to PNGs there.
    static func runDebugTestIfRequested() -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let spec = env["MYNOTCH_LYRICSTEST"] else { return false }
        let p = spec.components(separatedBy: "|")
        let q = LyricsQuery(artist: p.count > 0 ? p[0] : "", title: p.count > 1 ? p[1] : "",
                            album: p.count > 2 ? p[2] : "", duration: p.count > 3 ? Int(p[3]) ?? 0 : 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { print("LYRICS timeout"); exit(2) }
        Task.detached {
            let t0 = Date()
            let r = await LyricsStore.load(q)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            print("LYRICS source=\(r.source.rawValue) definitive=\(r.definitive) lines=\(r.lines.count) ms=\(ms)")
            if !r.lines.isEmpty {
                let s = SyncedLyrics(lines: r.lines)
                if let i = s.index(at: 30) {
                    print("LYRICS at 30s: [\(String(format: "%.2f", s.lines[i].time))] \(s.lines[i].text)")
                } else {
                    print("LYRICS at 30s: (before first line at \(String(format: "%.2f", s.lines[0].time))s)")
                }
                if let i = s.lines.firstIndex(where: { !$0.text.isEmpty }) {
                    let words = s.words(i), starts = s.wordStarts(i)
                    print("LYRICS words: " + zip(words, starts).map { "\($0)@\(String(format: "%.2f", $1))" }.joined(separator: " "))
                }
            }
            await MainActor.run {
                if let dir = env["MYNOTCH_LYRICSRENDER"], !r.lines.isEmpty {
                    renderPreviews(SyncedLyrics(lines: r.lines), q, dir)
                }
                exit(r.lines.isEmpty ? 1 : 0)
            }
        }
        return true
    }

    @MainActor private static func renderPreviews(_ s: SyncedLyrics, _ q: LyricsQuery, _ dir: String) {
        var np = NowPlaying()
        np.app = "Music"; np.title = q.title; np.artist = q.artist; np.album = q.album
        np.duration = Double(q.duration); np.playing = true; np.sampledAt = Date()
        np.elapsed = (s.lines.first { !$0.text.isEmpty }?.time ?? 0) + 0.8
        func save<V: View>(_ v: V, _ name: String) {
            let r = ImageRenderer(content: v.environment(\.colorScheme, .dark))
            r.scale = 2
            guard let cg = r.cgImage else { print("LYRICS render failed \(name)"); return }
            let rep = NSBitmapImageRep(cgImage: cg)
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            print("LYRICS rendered \(url.path)")
        }
        save(IslandLyrics(np: np, lyrics: s).frame(width: 220).padding(12).background(Color.black), "island.png")
        save(VStack { LockLyrics(np: np, lyrics: s, big: true) }.frame(width: 300).padding(20)
                .background(Color(red: 0.2, green: 0.1, blue: 0.3)), "lock.png")
    }
}

// MARK: - Redraw exactly when a line / word changes

/// Timeline entries at the given track times, mapped onto the clock through
/// the extrapolated playback position. No ticking in between; paused = static.
struct TrackTimeSchedule: TimelineSchedule {
    let np: NowPlaying
    let times: [Double]
    func entries(from start: Date, mode: TimelineScheduleMode) -> [Date] {
        guard np.playing else { return [start] }
        let pos = np.position(at: start)
        return [start] + times.lazy.filter { $0 > pos }.map { start.addingTimeInterval(($0 - pos) / np.rate) }
    }
}

/// Lines roll upward; with Reduce Motion they just cross-fade.
private var lyricTransition: AnyTransition {
    NotchMotion.reduced ? .opacity
        : .asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                      removal: .move(edge: .top).combined(with: .opacity))
}

// MARK: - Island: current line + dimmer next line

struct IslandLyrics: View {
    let np: NowPlaying
    let lyrics: SyncedLyrics

    var body: some View {
        TimelineView(TrackTimeSchedule(np: np, times: lyrics.lineTimes)) { ctx in
            let i = lyrics.index(at: np.position(at: ctx.date) + 0.05)
            let cur = i.map { lyrics.lines[$0].text }
            let nextIdx = (i ?? -1) + 1
            let next = nextIdx < lyrics.lines.count ? lyrics.lines[nextIdx].text : ""
            VStack(alignment: .leading, spacing: 0) {
                Text(cur.map { $0.isEmpty ? "♪" : $0 } ?? " ")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.ink.opacity(cur?.isEmpty == false ? 0.95 : 0.45))
                Text(next.isEmpty ? " " : next)
                    .font(.system(size: 10))
                    .foregroundColor(.ink.opacity(0.34))
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .id(i ?? -1)
            .transition(lyricTransition)
            .animation(NotchMotion.spring(0.45, 0.9), value: i)
        }
        .frame(height: 26)
        .clipped()
    }
}

// MARK: - Lock screen: words light up as they're sung

struct LockLyrics: View {
    let np: NowPlaying
    let lyrics: SyncedLyrics
    let big: Bool

    var body: some View {
        TimelineView(TrackTimeSchedule(np: np, times: lyrics.wordTimes)) { ctx in
            let pos = np.position(at: ctx.date) + 0.03
            let i = lyrics.index(at: pos)
            let nextIdx = (i ?? -1) + 1
            let next = nextIdx < lyrics.lines.count ? lyrics.lines[nextIdx].text : ""
            VStack(alignment: big ? .center : .leading, spacing: 4) {
                line(i, pos)
                    .font(.system(size: big ? 19 : 15, weight: .bold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .shadow(color: .white.opacity(0.25), radius: 6)
                Text(next.isEmpty ? " " : next)
                    .font(.system(size: big ? 13 : 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.32))
                    .lineLimit(1)
            }
            .multilineTextAlignment(big ? .center : .leading)
            .frame(maxWidth: .infinity, alignment: big ? .center : .leading)
            .id(i ?? -1)
            .transition(lyricTransition)
            .animation(NotchMotion.spring(0.5, 0.9), value: i)
        }
        .frame(height: big ? 70 : 56)
        .clipped()
    }

    private func line(_ i: Int?, _ pos: Double) -> Text {
        guard let i else { return Text(" ") }
        let words = lyrics.words(i)
        guard !words.isEmpty else { return Text("♪").foregroundColor(.white.opacity(0.45)) }
        let active = lyrics.activeWord(line: i, at: pos)
        var a = AttributedString()
        for (k, w) in words.enumerated() {
            var piece = AttributedString(k == 0 ? w : " " + w)
            piece.foregroundColor = k < active ? .white.opacity(0.85) : (k == active ? .white : .white.opacity(0.3))
            a.append(piece)
        }
        return Text(a)
    }
}

// MARK: - Lock screen: album art filling the screen

/// A borderless, click-through window behind the lock-screen card holding the
/// cover blown up full screen. The blur is plain image scaling (cover shrunk
/// to a few pixels, drawn back up smoothly) — no SwiftUI blur.
final class LockArtWindow {
    static let shared = LockArtWindow()
    private var panel: NSPanel?
    private var shown = false

    func present(on screen: NSScreen) -> NSWindow {
        let p = panel ?? make()
        p.setFrame(screen.frame, display: false)
        shown = true
        if !p.isVisible { p.alphaValue = 0 }
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.45; p.animator().alphaValue = 1 }
        return p
    }

    func dismiss() {
        shown = false
        guard let p = panel, p.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; p.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in
            guard let self, !self.shown else { return }      // locked again mid-fade
            p.orderOut(nil)
            self.panel = nil       // the clock's timer stops with it
        })
    }

    private func make() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)   // under the card
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView: LockArtBackdrop(controller: .shared))
        panel = p
        return p
    }
}

struct LockArtBackdrop: View {
    @ObservedObject var controller: MusicController
    @State private var soft: NSImage?

    var body: some View {
        ZStack {
            Color.black
            // Drawn in an overlay so the square art can't grow the backdrop
            // past the screen (that pushed the clock off the top).
            Color.clear.overlay {
                if let soft {
                    Image(nsImage: soft).resizable().interpolation(.high).scaledToFill()
                        .scaleEffect(1.15)
                        .transition(.opacity)
                }
            }
            .clipped()
            LinearGradient(stops: [.init(color: .black.opacity(0.45), location: 0),
                                   .init(color: .black.opacity(0.2), location: 0.4),
                                   .init(color: .black.opacity(0.55), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        // Fade out at the bottom so macOS's own avatar + password field show
        // through untouched: you always see where you're typing.
        .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                     .init(color: .black, location: 0.66),
                                     .init(color: .clear, location: 0.80)],
                             startPoint: .top, endPoint: .bottom))
        // The art covers the system clock, so draw the time in its place.
        .overlay(alignment: .top) { LockClock().padding(.top, 54) }
        .ignoresSafeArea()
        .opacity(controller.now == nil ? 0 : 1)
        .animation(.easeInOut(duration: 0.5), value: soft)
        .onAppear { refresh() }
        .onChange(of: controller.artwork) { _, _ in refresh() }
    }

    private func refresh() {
        guard let cg = controller.artwork?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            soft = nil; return
        }
        // A 20 px shrink is cheap: do it now so the art is there on the first frame.
        soft = Self.shrink(cg, to: 20)
    }

    /// Cover → a 20 px thumbnail; drawn back up full screen it reads as a deep blur.
    private static func shrink(_ cg: CGImage, to side: Int) -> NSImage? {
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: side, height: side))
    }
}

/// Date + big time at the top of the full-screen art, where macOS draws its
/// own lock-screen clock.
struct LockClock: View {
    @State private var date = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            Text(date.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
            Text(date.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()))
                .font(.system(size: 108, weight: .bold, design: .rounded))
                .foregroundColor(.white.opacity(0.92))
                .monospacedDigit()
        }
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
        .onReceive(tick) { date = $0 }
    }
}
