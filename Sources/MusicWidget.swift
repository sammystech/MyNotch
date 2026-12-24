import SwiftUI
import AppKit
import ImageIO

// MARK: - Now-playing source
//
// macOS 15.4+ restricts the private MediaRemote framework to Apple-signed
// apps. Primary source: NowPlayingStream (MediaRemote from inside Apple's
// /usr/bin/perl via our bridge dylib) — every player Control Center shows.
// Fallback (kept intact): script Music.app and Spotify directly (AppleScript),
// used until the stream has delivered a real track, or whenever it's down.

private struct Player {
    let name: String          // AppleScript app name
    let bundleID: String
    let durationIsMS: Bool     // Spotify reports track duration in ms
}

private let players = [
    Player(name: "Music", bundleID: "com.apple.Music", durationIsMS: false),
    Player(name: "Spotify", bundleID: "com.spotify.client", durationIsMS: true),
]

// MARK: - Model

struct NowPlaying: Equatable {
    var app = ""
    var bundleID = ""          // source app (system stream only; "" from AppleScript)
    var title = ""
    var artist = ""
    var album = ""
    var duration: Double = 0
    var elapsed: Double = 0
    var playing = false
    var rate: Double = 1       // playback speed, always > 0
    var sampledAt = Date.distantPast

    var isPlaying: Bool { playing }
    var trackKey: String { "\(app)|\(artist)|\(album)|\(title)" }

    func position(at now: Date) -> Double {
        guard playing else { return elapsed }
        let p = elapsed + now.timeIntervalSince(sampledAt) * rate
        return duration > 0 ? min(p, duration) : p
    }
}

// MARK: - Controller

// Physics-y record spin: velocity eases toward a target, so the disc spins
// UP smoothly when playback starts and coasts DOWN to a stop when it pauses —
// no abrupt freeze. Runs a 60 Hz timer only while it's actually turning.
final class Turntable: NSObject, ObservableObject {
    // NOT @Published: publishing at 60Hz made SwiftUI re-render the whole
    // record every frame (~20% CPU). The angle goes straight to a Core
    // Animation layer through `onAngle` instead — SwiftUI never sees it.
    private(set) var angle: Double = 0 { didSet { onAngle?(angle) } }
    var onAngle: ((Double) -> Void)?
    // Cruise: once at full speed, Core Animation spins the disc on its own
    // (a looping layer rotation) and the 60Hz timer stops entirely. The timer
    // only runs for spin-up, spin-down and jogging, where physics matters.
    var onCruise: ((Double, Double) -> Void)?     // (from angle, deg/sec)
    var cruiseAngle: (() -> Double?)?             // where the layer is right now
    private var cruising = false

    /// A fresh disc view attached mid-cruise: start its layer spinning too.
    func reattach() { if cruising { onCruise?(angle, targetSpeed) } }

    /// Leave cruise and resume frame-by-frame physics from where the disc is.
    private func leaveCruise() {
        guard cruising else { return }
        cruising = false
        angle = cruiseAngle?() ?? angle      // setting angle also cancels the layer spin
        velocity = targetSpeed
    }
    private var velocity: Double = 0            // deg/sec
    private let targetSpeed: Double = 46        // ~7.7 rpm, a calm spin
    private var timer: CADisplayLink?
    private var last = Date()

    var playing: Bool = false {
        didSet {
            guard playing != oldValue else { return }
            if !playing { leaveCruise() }
            ensureRunning()
        }
    }

    private func ensureRunning() {
        guard timer == nil, !cruising else { return }
        // Reduce Motion: the record only turns under the user's own hand.
        if NotchMotion.reduced { velocity = 0; return }
        last = Date()
        // Driven by the display's own refresh (120Hz on ProMotion), not a
        // fixed 60Hz timer. .common mode so it keeps running while the mouse
        // is held down (event tracking) — the default mode made it hitch.
        guard let screen = NSScreen.notch else { return }
        let link = screen.displayLink(target: self, selector: #selector(frame))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        timer = link
    }

    @objc private func frame() { tick() }

    func stop() { timer?.invalidate(); timer = nil }

    // MARK: Jog (grab & spin the record to scrub)
    private var jogLastCursor: Double?
    private var jogStartAngle: Double = 0
    private var jogAccum: Double = 0
    private var jogLastTime = Date()
    private(set) var jogVelocity: Double = 0     // smoothed deg/sec while jogging
    var jogTotal: Double { jogAccum }

    func beginJog(cursorAngle: Double) {
        leaveCruise()
        stop()                       // hand control of the angle to the user
        jogLastCursor = cursorAngle
        jogStartAngle = angle
        jogAccum = 0
        jogVelocity = 0
        jogLastTime = Date()
    }

    // Follow the cursor's angular position; return total degrees turned since
    // grab (accumulates across full revolutions).
    @discardableResult
    func updateJog(cursorAngle: Double) -> Double {
        guard let last = jogLastCursor else { return 0 }
        var step = cursorAngle - last
        if step > 180 { step -= 360 }
        if step < -180 { step += 360 }
        jogAccum += step
        jogLastCursor = cursorAngle
        let t = Date()
        let dt = max(0.001, t.timeIntervalSince(jogLastTime))
        jogLastTime = t
        jogVelocity = jogVelocity * 0.65 + (step / dt) * 0.35
        angle = (jogStartAngle + jogAccum).truncatingRemainder(dividingBy: 360)
        return jogAccum
    }

    func endJog() {
        jogLastCursor = nil
        // Hand the user's release speed to the physics so the record coasts
        // out of the spin instead of stopping dead, then eases to its target.
        velocity = min(720, max(-720, jogVelocity))
        jogVelocity = 0
        ensureRunning()
    }

    private func tick() {
        let now = Date()
        let dt = min(0.1, now.timeIntervalSince(last))
        last = now
        let target = playing ? targetSpeed : 0
        // Exponential ease toward target speed (spin-up / spin-down).
        velocity += (target - velocity) * min(1, dt * 2.6)
        angle = (angle + velocity * dt).truncatingRemainder(dividingBy: 360)
        if !playing && abs(velocity) < 0.3 {   // fully coasted to a stop
            velocity = 0
            stop()
        } else if playing && abs(velocity - targetSpeed) < 0.4, onCruise != nil {
            // Up to speed: hand the spin to Core Animation and go idle.
            velocity = targetSpeed
            stop()
            cruising = true
            onCruise?(angle, targetSpeed)
        }
    }
}

final class MusicController: ObservableObject {
    static let shared = MusicController()       // AppKit (notch clicks) reaches it too

    @Published var now: NowPlaying?
    @Published var artwork: NSImage? {
        // Sampled once per cover (a 12×12 downsample) — tints the EQ bars
        // and the panel glow to the album, like the iPhone's island.
        didSet { if artwork !== oldValue { accent = artwork?.accentColor() ?? .white } }
    }
    @Published private(set) var accent: Color = .white
    @Published var scrubbing: Double?           // 0…1 while dragging the bar
    private var timer: Timer?
    private var artworkKey = ""
    private var pollInFlight = false            // main-thread only
    private var pauseHideWork: DispatchWorkItem?
    private let pauseGrace: TimeInterval = 6     // keep the island this long after pausing

    // System-wide stream. `systemSource` turns true once it delivers a real
    // track; from then on it is authoritative and the AppleScript poll idles.
    private let stream = NowPlayingStream()
    private(set) var systemSource = false
    /// Has the stream ever delivered a track on this macOS version? Then its
    /// "nothing playing" can be believed too, without scripting the players
    /// (which polls forever and raises the Automation prompt).
    private var streamProven: Bool {
        get { UserDefaults.standard.string(forKey: "nowPlayingProvenOS") == Self.osVersion }
        set { UserDefaults.standard.set(newValue ? Self.osVersion : nil, forKey: "nowPlayingProvenOS") }
    }
    private static let osVersion = ProcessInfo.processInfo.operatingSystemVersionString

    init() {
        trackRunningPlayers()
        startStream()
        poll()
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // Only script apps that are actually running (so we never launch them).
    // `NSRunningApplication.bundleIdentifier` is a synchronous LaunchServices
    // XPC round trip per app — doing that for every running app on the main
    // thread every 1.5s showed up in samples and could stall the UI. Instead
    // keep a set of running player IDs, updated by launch/quit notifications.
    private var runningPlayerIDs = Set<String>()
    private var workspaceObservers: [NSObjectProtocol] = []

    private func trackRunningPlayers() {
        let wanted = Set(players.map(\.bundleID))
        let nc = NSWorkspace.shared.notificationCenter
        func app(_ n: Notification) -> String? {
            (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
        }
        workspaceObservers = [
            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
                if let id = app(n), wanted.contains(id) { self?.runningPlayerIDs.insert(id) }
            },
            nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
                if let id = app(n), wanted.contains(id) { self?.runningPlayerIDs.remove(id) }
            },
        ]
        // Seed it once, off the main thread (this is the slow part).
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ids = Set(wanted.filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty })
            DispatchQueue.main.async { self?.runningPlayerIDs.formUnion(ids) }
        }
    }

    private func runningPlayer() -> Player? {
        players.first { runningPlayerIDs.contains($0.bundleID) }
    }

    /// One transport command in flight at a time. If Music is hung (or its
    /// Automation prompt is up), clicks used to stack up on the script queue,
    /// the controls looked dead, then everything fired in a burst.
    private var commandInFlight = false   // main thread

    // MARK: System stream

    private func startStream() {
        guard ProcessInfo.processInfo.environment["MYNOTCH_NOMEDIAREMOTE"] != "1" else { return }
        stream.onState = { [weak self] st in self?.applyStream(st) }
        // Helper died: AppleScript takes over until the restarted one proves itself.
        stream.onExit = { [weak self] in self?.systemSource = false }
        guard stream.start() else { return }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.stream.stop()
        }
    }

    private func applyStream(_ st: NowPlayingStream.State) {
        guard !fake else { return }
        if st.empty || st.title.isEmpty {
            // Before it's proven, AppleScript decides.
            if systemSource || streamProven { systemSource = true; clear() }
            return
        }
        if !systemSource { systemSource = true; streamProven = true }
        var np = NowPlaying()
        np.app = st.appName.isEmpty ? st.bundleID : st.appName
        np.bundleID = st.bundleID
        np.title = st.title
        np.artist = st.artist
        np.album = st.album
        np.duration = st.duration
        np.playing = st.playing
        np.rate = st.rate
        // MediaRemote reports elapsed as of `timestamp`; bring it to now so
        // `position(at:)` extrapolates from a fresh sample.
        let since = max(0, Date().timeIntervalSince(st.timestamp))
        np.elapsed = st.playing ? st.elapsed + since * st.rate : st.elapsed
        if np.duration > 0 { np.elapsed = min(np.elapsed, np.duration) }
        np.sampledAt = Date()

        let changed = now?.trackKey != np.trackKey
        if changed { artworkKey = np.trackKey; artwork = nil }
        if st.artworkChanged { setStreamArtwork(st.artworkData, key: np.trackKey) }
        if changed && st.artworkData == nil {
            // Covers often trail the title by a moment; if none shows up,
            // use the player-specific lookups (Music/Spotify only, so a
            // YouTube video never gets a random album cover).
            let key = np.trackKey, snapshot = np
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.artworkKey == key, self.artwork == nil,
                      players.contains(where: { $0.name == snapshot.app }) else { return }
                self.fetchArtwork(for: snapshot)
            }
        }
        if let cur = now, !changed, cur.playing == np.playing, cur.rate == np.rate,
           abs(cur.duration - np.duration) < 0.5,
           abs(cur.position(at: np.sampledAt) - np.elapsed) < 1.0 {
            updateIsland(playing: np.playing)
            return
        }
        now = np
        updateIsland(playing: np.playing)
    }

    private func setStreamArtwork(_ data: Data?, key: String) {
        guard let data else {
            if artworkKey == key { artwork = nil }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let img = Self.decodeArtwork(data)
            DispatchQueue.main.async {
                guard let self, self.artworkKey == key, let img else { return }
                self.artwork = img
            }
        }
    }

    /// Routes an AppleScript transport verb through MediaRemote when the
    /// system stream is the source. Returns false → use AppleScript.
    private func streamTransport(_ verb: String) -> Bool {
        guard systemSource else { return false }
        let map = ["playpause": "toggle", "next track": "next", "previous track": "prev",
                   "pause": "pause", "play": "play"]
        guard let cmd = map[verb] else { return false }
        stream.send(cmd)
        return true
    }

    func command(_ verb: String) {
        if streamTransport(verb) { return }
        guard !commandInFlight else { return }
        guard let app = now?.app ?? runningPlayer()?.name else { return }
        commandInFlight = true
        Self.runScriptAsync("tell application \"\(app)\" to \(verb)") { [weak self] _ in
            DispatchQueue.main.async { self?.commandInFlight = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self?.poll() }
        }
    }

    func playPause() { command("playpause") }
    func next()      { command("next track") }
    func previous()  { command("previous track") }

    // MARK: Jog scrubbing (driven by rotating the record)
    //
    // Design: pause on grab, track the target position locally while spinning
    // (with the scratch-whir as feedback), then ONE authoritative seek and an
    // explicit `play` on release. Live-seeking a streaming track mid-spin made
    // Apple Music rebuffer — the old "doesn't resume right away" stutter.
    private(set) var jogging = false
    private var jogStartPos: Double = 0
    private var jogTargetPos: Double?
    private var jogKey: String?                 // the track that was grabbed
    private var wasPlayingBeforeJog = false
    let secondsPerRevolution = 25.0
    let scratch = ScratchAudio()

    func beginJog() {
        jogging = true
        wasPlayingBeforeJog = now?.playing ?? false
        jogStartPos = now?.position(at: Date()) ?? 0
        jogTargetPos = nil
        jogKey = now?.trackKey
        NotchState.shared.interacting = true
        if wasPlayingBeforeJog { command("pause") }   // clean scrub, no stutter
    }

    // total degrees turned since grab → target position; speed drives the whir.
    func jog(totalDegrees deg: Double, speed: Double) {
        guard jogging, let np = now else { return }
        if Prefs.shared.scratchSound { scratch.update(speed: speed) }
        guard np.trackKey == jogKey else { scrubbing = nil; return }   // song changed under the hand
        var target = jogStartPos + (deg / 360.0) * secondsPerRevolution
        if np.duration > 0 {
            target = min(np.duration, max(0, target))
            scrubbing = target / np.duration            // move the bar too
        } else {
            target = max(0, target)
        }
        jogTargetPos = target
    }

    func endJog(totalDegrees deg: Double) {
        guard jogging else { return }
        jogging = false
        scratch.beginFadeOut()
        let target = jogTargetPos
        let resume = wasPlayingBeforeJog
        scrubbing = nil
        jogTargetPos = nil
        NotchState.shared.interacting = false
        guard let app = now?.app else { return }

        // Micro-drag (an accidental wiggle while clicking): don't seek at all,
        // just make sure playback is back where it was. Same if the song
        // changed meanwhile: the position belonged to the old one.
        if abs(deg) < 4 || now?.trackKey != jogKey {
            if resume { resumePlayback(app) }
            return
        }
        let pos = max(0, target ?? jogStartPos)
        optimisticPosition(pos, playing: resume)
        if systemSource {
            stream.send("seek \(pos)")
            if resume { stream.send("play") }
            return
        }
        // Seek and resume in ONE event so `play` can never be separated from
        // (or reordered before) the seek by other queued work.
        let script = resume
            ? "tell application \"\(app)\"\nset player position to \(pos)\nplay\nend tell"
            : "tell application \"\(app)\" to set player position to \(pos)"
        Self.runScriptAsync(script) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.poll() }
        }
    }

    /// Recovery for a drag that was cancelled rather than ended (SwiftUI never
    /// delivers onEnded in that case). Restores playback if a jog had paused it,
    /// so music can't get stranded in a paused state.
    /// Set by the view that owns the Turntable: lets a cancelled jog put the
    /// record back under its own physics (otherwise it sat frozen).
    var onAbortJog: (() -> Void)?

    func abortInteraction() {
        scrubbing = nil
        scrubKey = nil
        guard jogging else { return }
        onAbortJog?()
        jogging = false
        jogTargetPos = nil
        scratch.beginFadeOut()
        if wasPlayingBeforeJog, let app = now?.app { resumePlayback(app) }
    }

    private func resumePlayback(_ app: String) {
        if streamTransport("play") { return }
        Self.runScriptAsync("tell application \"\(app)\" to play") { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self?.poll() }
        }
    }

    // Snap the UI to a position immediately instead of waiting for the next
    // poll — the bar and vinyl respond the instant you let go.
    private func optimisticPosition(_ secs: Double, playing: Bool) {
        guard var np = now else { return }
        np.elapsed = secs
        np.sampledAt = Date()
        if playing { np.playing = true }
        now = np
        if playing { updateIsland(playing: true) }
    }

    // Dragging the bar. A song that ends mid-drag must not have the old
    // position applied to the next one, so remember which track was grabbed.
    private var scrubKey: String?

    func scrub(to frac: Double) {
        if scrubKey == nil { scrubKey = now?.trackKey }
        NotchState.shared.interacting = true
        scrubbing = frac
    }

    func endScrub(at frac: Double) {
        if let np = now, np.duration > 0, scrubKey == nil || scrubKey == np.trackKey {
            seek(to: frac * np.duration)
        }
        scrubKey = nil
        scrubbing = nil
        NotchState.shared.interacting = false
    }

    /// VoiceOver's adjust action on the scrubber.
    func skip(by seconds: Double) {
        guard let np = now, np.duration > 0 else { return }
        seek(to: min(np.duration, np.position(at: Date()) + seconds))
    }

    // Scrub: jump playback to a time (seconds). Music & Spotify both accept
    // `set player position to <seconds>`.
    func seek(to seconds: Double) {
        guard let app = now?.app else { return }
        let secs = max(0, seconds)
        optimisticPosition(secs, playing: false)
        if systemSource { stream.send("seek \(secs)"); return }
        Self.runScriptAsync("tell application \"\(app)\" to set player position to \(secs)") { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self?.poll() }
        }
    }

    private func poll() {
        // Never let polls stack up. Without this the 1.5s timer keeps firing
        // while a slow Apple Event is still outstanding, and every queued poll
        // delays the user's own play/pause/seek behind it.
        // Not during first-run setup either: its own step asks for Automation.
        guard !pollInFlight, !fake, !systemSource, Prefs.shared.onboarded else { return }
        guard let player = runningPlayer() else { clear(); return }
        let sep = "\u{001F}"      // unit separator — won't appear in metadata
        let src = """
        tell application "\(player.name)"
          if player state is stopped then return "none"
          set t to current track
          return (player state as text) & "\(sep)" & (name of t) & "\(sep)" & (artist of t) & "\(sep)" & (album of t) & "\(sep)" & (duration of t as text) & "\(sep)" & (player position as text)
        end tell
        """
        pollInFlight = true
        Self.runScriptAsync(src) { [weak self] desc in
            let result = desc?.stringValue
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                self.apply(result, player: player)
            }
        }
    }

    private func apply(_ raw: String?, player: Player) {
        guard let raw, raw != "none" else { clear(); return }
        let parts = raw.components(separatedBy: "\u{001F}")
        guard parts.count >= 6 else { clear(); return }

        var np = NowPlaying()
        np.app = player.name
        np.playing = parts[0].lowercased().contains("playing")
        np.title = parts[1]
        np.artist = parts[2]
        np.album = parts[3]
        var dur = Double(parts[4].replacingOccurrences(of: ",", with: ".")) ?? 0
        if player.durationIsMS { dur /= 1000 }
        np.duration = dur
        np.elapsed = Double(parts[5].replacingOccurrences(of: ",", with: ".")) ?? 0
        np.sampledAt = Date()

        if np.title.isEmpty { clear(); return }

        let changed = now?.trackKey != np.trackKey
        // Publish only real changes. Re-assigning `now` every 1.5s poll (its
        // sampledAt always differs) re-rendered the music views forever, even
        // paused with the panel closed. Steady playback is extrapolated.
        if let cur = now, !changed, cur.playing == np.playing,
           abs(cur.duration - np.duration) < 0.5,
           abs(cur.position(at: np.sampledAt) - np.elapsed) < 1.0 {
            updateIsland(playing: np.playing)
            return
        }
        now = np
        if changed { fetchArtwork(for: np) }
        updateIsland(playing: np.playing)
    }

    // MYNOTCH_FAKEMUSIC=1 (testing): a made-up track with gradient art, so
    // the music UI can be screenshotted without playing anything.
    private var fake = false
    func debugFake() {
        fake = true
        var np = NowPlaying()
        np.app = "Music"; np.title = "Midnight City"; np.artist = "M83"; np.album = "Hurry Up, We're Dreaming"
        np.duration = 243; np.elapsed = 71; np.playing = true; np.sampledAt = Date()
        now = np
        artwork = NSImage(size: NSSize(width: 300, height: 300), flipped: false) { r in
            NSGradient(colors: [.systemPink, .systemPurple, .systemIndigo])?.draw(in: r, angle: -45)
            return true
        }
        updateIsland(playing: true)
    }

    private func clear() {
        pauseHideWork?.cancel(); pauseHideWork = nil
        if now != nil { now = nil; artwork = nil; artworkKey = "" }
        setIsland(false)
    }

    // Playing → show now. Paused → keep the island a few seconds so the user
    // can click to resume, then hide. (Never pops up for an already-paused track.)
    private func updateIsland(playing: Bool) {
        if playing {
            pauseHideWork?.cancel(); pauseHideWork = nil
            setIsland(true)
        } else if NotchState.shared.musicActive {
            guard pauseHideWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                self?.setIsland(false)
                self?.pauseHideWork = nil
            }
            pauseHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + pauseGrace, execute: work)
        } else {
            setIsland(false)
        }
    }

    /// "Music in the Notch" was switched: apply it now, not at the next track.
    func syncIsland() {
        pauseHideWork?.cancel(); pauseHideWork = nil
        setIsland(now?.playing ?? false)
    }

    private func setIsland(_ active: Bool) {
        let active = active && Prefs.shared.musicIsland
        guard NotchState.shared.musicActive != active else { return }
        withAnimation(NotchMotion.spring(0.36, 0.8)) {
            NotchState.shared.musicActive = active
        }
    }

    // Artwork: pull the real thing straight from the player (covers local
    // library + streaming); fall back to an iTunes cover-art lookup.
    private static let musicLog = ProcessInfo.processInfo.environment["MYNOTCH_MUSICLOG"] == "1"
    private static func mlog(_ s: String) {
        guard musicLog else { return }
        FileHandle.standardError.write(("MUSIC " + s + "\n").data(using: .utf8)!)
    }

    private func fetchArtwork(for np: NowPlaying) {
        let key = np.trackKey
        artworkKey = key
        artwork = nil
        let canScript = Prefs.shared.onboarded      // see poll()
        if canScript, np.app == "Music" {
            Self.runScriptAsync("tell application \"Music\" to get raw data of artwork 1 of current track") { [weak self] desc in
                guard let self else { return }
                let bytes = desc?.data.count ?? -1
                var img: NSImage?
                if let data = desc?.data { img = Self.decodeArtwork(data) }
                Self.mlog("rawdata bytes=\(bytes) image=\(img != nil)")
                if let img {
                    DispatchQueue.main.async { self.setFallbackArtwork(img, key: key) }
                } else {
                    self.fetchITunesArtwork(np, key: key)
                }
            }
        } else if canScript, np.app == "Spotify" {
            Self.runScriptAsync("tell application \"Spotify\" to get artwork url of current track") { [weak self] desc in
                guard let self else { return }
                guard let urlStr = desc?.stringValue, let u = URL(string: urlStr) else {
                    self.fetchITunesArtwork(np, key: key); return
                }
                // URLSession (not Data(contentsOf:)) so this can't pin a thread
                // for the 60s default timeout on a flaky/captive network.
                self.loadImage(u, key: key) { ok in
                    if !ok { self.fetchITunesArtwork(np, key: key) }
                }
            }
        } else {
            fetchITunesArtwork(np, key: key)
        }
    }

    // Shared image download with a real timeout; assigns on main if still current.
    private func loadImage(_ url: URL, key: String, done: ((Bool) -> Void)? = nil) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self, let data, let img = Self.decodeArtwork(data) else { done?(false); return }
            DispatchQueue.main.async {
                self.setFallbackArtwork(img, key: key)
            }
            done?(true)
        }.resume()
    }

    /// A looked-up cover never replaces the real one if that arrived meanwhile.
    private func setFallbackArtwork(_ img: NSImage, key: String) {
        if artworkKey == key, artwork == nil { artwork = img }
    }

    /// Decode + downscale cover art OFF the main thread. Apple Music hands
    /// back the original upload (often 3000px+); drawing that full-size into a
    /// record spinning at 60fps and a blurred backdrop was the heavy part of
    /// the Music tab. 600px is plenty for a 124pt disc on Retina.
    static func decodeArtwork(_ data: Data) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 600,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private func fetchITunesArtwork(_ np: NowPlaying, key: String) {
        guard !np.artist.isEmpty else { return }
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [
            URLQueryItem(name: "term", value: "\(np.artist) \(np.album.isEmpty ? np.title : np.album)"),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "limit", value: "1"),
        ]
        guard let url = comps.url else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self,
                  let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]],
                  let art = results.first?["artworkUrl100"] as? String,
                  let u = URL(string: art.replacingOccurrences(of: "100x100", with: "600x600")) else {
                Self.mlog("iTunes lookup failed")
                return
            }
            self.loadImage(u, key: key) { ok in Self.mlog("iTunes artwork set=\(ok)") }
        }.resume()
    }

    // MARK: AppleScript plumbing
    //
    // NSAppleScript is NOT thread-safe (Apple's docs), so every call is
    // serialized onto this one queue. Critically, callers must dispatch
    // ONTO this queue — never `global.async { scriptQueue.sync { … } }`.
    // That older pattern parked a blocked global-pool worker per call: a
    // slow Apple Event (Music.app stalls during library sync, and the
    // "control Music" consent dialog blocks until answered) meant the 1.5s
    // poll timer stacked up one blocked thread every 1.5s until the 64-thread
    // pool was exhausted — which also starved the camera and audio queues,
    // since they draw from that same pool. That was a real hang.
    private static let scriptQueue = DispatchQueue(label: "notchnook.applescript")

    // Bounds how long any single Apple Event can wedge the queue. Without
    // this, AppleScript's own default is ~60s.
    private static func withTimeout(_ body: String) -> String {
        """
        with timeout of 5 seconds
        \(body)
        end timeout
        """
    }

    /// Runs `source` on the script queue and hands the result back on the queue.
    /// Never blocks the caller's thread.
    private static func runScriptAsync(_ source: String,
                                       _ completion: ((NSAppleEventDescriptor?) -> Void)? = nil) {
        scriptQueue.async {
            let result = execute(withTimeout(source))
            completion?(result)
        }
    }

    /// Only ever called from `scriptQueue`.
    private static func execute(_ source: String) -> NSAppleEventDescriptor? {
        guard let script = NSAppleScript(source: source) else { return nil }
        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        return err == nil ? result : nil
    }
}

// MARK: - Shared pieces

struct ArtworkView: View {
    let image: NSImage?
    var body: some View {
        if let image {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
        } else {
            ZStack {
                LinearGradient(colors: [Color(white: 0.2), Color(white: 0.07)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white.opacity(0.5))
            }
        }
    }
}

/// The player's own app icon + name ("Music", "Spotify"), cached per app.
private enum SourceBadge {
    private static var cache: [String: NSImage?] = [:]   // misses cached too
    static func icon(for app: String, bundleID: String = "") -> NSImage? {
        let cacheKey = bundleID.isEmpty ? app : bundleID
        if let hit = cache[cacheKey] { return hit }
        guard let id = bundleID.isEmpty ? players.first(where: { $0.name == app })?.bundleID : bundleID,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            cache[cacheKey] = .some(nil); return nil
        }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        cache[cacheKey] = img
        return img
    }
    static func label(for app: String) -> String { app == "Music" ? "Apple Music" : app }
}

// Animated equalizer bars, run entirely by Core Animation: each bar gets a
// looping keyframe curve baked from the same layered motion as before (a beat
// "thump" rippling across the bars, a slower groove, a fast shimmer, mid bars
// running hotter). The render server plays them — zero per-frame work in the
// app, which matters because the island shows these all day while music plays.
// (The old TimelineView version re-ran SwiftUI 30×/s: ~7% CPU, constantly.)
struct EQBars: View {
    var playing: Bool
    var tint: Color = .white
    var barCount: Int = 5
    var maxHeight: CGFloat = 15
    var barWidth: CGFloat = 2.4

    var body: some View {
        // A platform view has no text baseline and would otherwise take
        // whatever height it's offered — pin it to exactly the bars' size.
        EQBarsLayer(playing: playing, tint: tint, barCount: barCount,
                    maxHeight: maxHeight, barWidth: barWidth)
            .frame(width: CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barWidth * 0.9,
                   height: maxHeight)
    }
}

private struct EQBarsLayer: NSViewRepresentable {
    var playing: Bool
    var tint: Color
    var barCount: Int
    var maxHeight: CGFloat
    var barWidth: CGFloat

    func makeNSView(context: Context) -> EQBarsView {
        EQBarsView(count: barCount, barWidth: barWidth, maxHeight: maxHeight)
    }
    func updateNSView(_ v: EQBarsView, context: Context) {
        v.setTint(NSColor(tint))
        v.setPlaying(playing)
    }
}

final class EQBarsView: NSView {
    private let count: Int, barWidth: CGFloat, maxHeight: CGFloat
    private var bars: [CALayer] = []
    private var playing: Bool?
    private static let loop: Double = 3.614          // exactly 3 beats at ~0.83 Hz
    private static let restScale: CGFloat = 0.22

    init(count: Int, barWidth: CGFloat, maxHeight: CGFloat) {
        self.count = count; self.barWidth = barWidth; self.maxHeight = maxHeight
        super.init(frame: .zero)
        wantsLayer = true
        for _ in 0..<count {
            let l = CALayer()
            l.cornerRadius = barWidth / 2
            l.backgroundColor = NSColor.white.cgColor
            l.transform = CATransform3DMakeScale(1, Self.restScale, 1)
            layer?.addSublayer(l)
            bars.append(l)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: CGFloat(count) * barWidth + CGFloat(count - 1) * barWidth * 0.9, height: maxHeight)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let gap = barWidth * 0.9
        let total = CGFloat(count) * barWidth + CGFloat(count - 1) * gap
        var x = (bounds.width - total) / 2 + barWidth / 2
        for l in bars {
            l.bounds = CGRect(x: 0, y: 0, width: barWidth, height: maxHeight)
            l.position = CGPoint(x: x, y: bounds.midY)     // grows from the centre
            x += barWidth + gap
        }
        CATransaction.commit()
    }

    func setTint(_ c: NSColor) {
        let cg = c.cgColor
        CATransaction.begin(); CATransaction.setAnimationDuration(0.6)   // fade to the new album colour
        bars.forEach { $0.backgroundColor = cg }
        CATransaction.commit()
    }

    // Real levels (AudioVisualizer.swift). While `real`, the baked loop is off
    // and each analysed frame sets the bar heights directly.
    private var real = false
    private var subscribed = false
    private var occlusionObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let o = occlusionObserver { NotificationCenter.default.removeObserver(o); occlusionObserver = nil }
        if let w = window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
                self?.updateSubscription()
            }
        }
        updateSubscription()
    }

    private func updateSubscription() {
        let want = playing == true && window?.occlusionState.contains(.visible) == true
        guard want != subscribed else { return }
        subscribed = want
        AudioVisualizer.shared.setActive(self, want)
    }

    func setPlaying(_ on: Bool) {
        guard on != playing else { return }
        playing = on
        defer { updateSubscription() }
        for (i, l) in bars.enumerated() {
            if on && real { continue }       // real frames drive it
            if on {
                l.add(Self.animation(bar: i, of: count), forKey: "eq")
                l.opacity = 1
            } else {
                // Freeze where it is, then settle down to rest.
                let current = l.presentation()?.transform ?? l.transform
                l.removeAnimation(forKey: "eq")
                l.transform = current
                CATransaction.begin(); CATransaction.setAnimationDuration(0.35)
                l.transform = CATransform3DMakeScale(1, Self.restScale, 1)
                l.opacity = 0.45
                CATransaction.commit()
            }
        }
    }

    // Bake the layered motion into a seamless loop of keyframes.
    private static func animation(bar i: Int, of n: Int) -> CAAnimation {
        let steps = 44
        let p = Double(i) * 1.37
        let shape = 1.0 - Double(abs(i - n / 2)) * 0.16
        var values: [NSValue] = []
        for k in 0...steps {
            let t = loop * Double(k) / Double(steps)
            let beat = pow(max(0, sin(t * 2 * .pi * 0.83 + p * 0.8)), 3)
            let groove = 0.5 + 0.5 * sin(t * 2 * .pi / loop * 2 + p * 2.1)     // 2 cycles / loop
            let shimmer = 0.5 + 0.5 * sin(t * 2 * .pi / loop * 11 + p * 4.7)   // 11 cycles / loop
            let level = min(1, 0.14 + (0.55 * beat + 0.24 * groove + 0.12 * shimmer) * shape)
            let scale = 0.2 + 0.8 * level
            values.append(NSValue(caTransform3D: CATransform3DMakeScale(1, scale, 1)))
        }
        let a = CAKeyframeAnimation(keyPath: "transform")
        a.values = values
        a.duration = loop
        a.calculationMode = .cubic
        a.repeatCount = .infinity
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        a.isRemovedOnCompletion = false
        return a
    }
}

extension EQBarsView: AudioLevelsConsumer {
    /// Main thread. nil = no real signal: back to the baked loop.
    func audioLevels(_ bands: [Float]?) {
        guard let bands, !bands.isEmpty else {
            guard real else { return }
            real = false
            let was = playing
            playing = nil
            if let was { setPlaying(was) }          // re-adds the loop (or settles to rest)
            return
        }
        guard playing == true else { return }
        if !real {
            real = true
            for l in bars {
                let current = l.presentation()?.transform ?? l.transform
                l.removeAnimation(forKey: "eq")
                l.transform = current
                l.opacity = 1
            }
        }
        // Resample the analyser's bands onto however many bars this view has.
        let n = bars.count
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.05)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        for (i, l) in bars.enumerated() {
            let pos = n == 1 ? 0 : Float(i) / Float(n - 1) * Float(bands.count - 1)
            let k = Int(pos), f = pos - Float(k)
            let v = bands[k] * (1 - f) + bands[min(k + 1, bands.count - 1)] * f
            l.transform = CATransform3DMakeScale(1, 0.2 + 0.8 * CGFloat(max(0, min(1, v))), 1)
        }
        CATransaction.commit()
    }
}

// MARK: - Collapsed island content (album thumb left, EQ right)

struct MusicIslandContent: View {
    @ObservedObject var controller: MusicController
    @ObservedObject private var state = NotchState.shared
    let notchGap: CGFloat

    var body: some View {
        let playing = controller.now?.isPlaying ?? false
        let art = RoundedRectangle(cornerRadius: 6.5, style: .continuous)
        HStack(spacing: 0) {
            // Album art doubles as a play/pause button — the control appears
            // only when the cursor is actually ON the art (state.hoveringArt),
            // not merely anywhere on the island.
            ZStack {
                ArtworkView(image: controller.artwork)
                    .frame(width: 22, height: 22)
                    .clipShape(art)
                    .overlay(art.strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5))
                if state.hoveringArt {
                    art.fill(Color.black.opacity(0.55)).frame(width: 22, height: 22)
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundColor(.white)
                        .transition(.opacity)
                }
            }
            .scaleEffect(playing || NotchMotion.reduced ? 1 : 0.9)
            .animation(NotchMotion.nudge, value: playing)
            .padding(.leading, 7)
            Spacer(minLength: notchGap)
            EQBars(playing: playing, tint: controller.accent)
                .padding(.trailing, 8)
        }
    }
}

// MARK: - Spinning disc (Core Animation)

/// The cover art on a single CALayer. Rotation is a layer transform set
/// directly from the Turntable's timer, so a spinning record costs the GPU
/// one texture rotate per frame and SwiftUI nothing.
struct SpinningDisc: NSViewRepresentable {
    let image: NSImage?
    let turntable: Turntable

    func makeNSView(context: Context) -> DiscView {
        let v = DiscView()
        v.setImage(image)
        wire(v)
        v.setAngle(turntable.angle)
        turntable.reattach()
        return v
    }
    func updateNSView(_ v: DiscView, context: Context) {
        v.setImage(image)
        wire(v)
    }
    private func wire(_ v: DiscView) {
        turntable.onAngle = { [weak v] a in v?.setAngle(a) }
        turntable.onCruise = { [weak v] a, speed in v?.cruise(from: a, degreesPerSecond: speed) }
        turntable.cruiseAngle = { [weak v] in v?.presentedAngle() }
    }
    static func dismantleNSView(_ v: DiscView, coordinator: ()) {}
}

final class DiscView: NSView {
    private let disc = CALayer()
    private var current: NSImage?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        disc.contentsGravity = .resizeAspectFill
        disc.masksToBounds = true
        disc.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor
        layer?.addSublayer(disc)
    }
    required init?(coder: NSCoder) { fatalError() }

    // Clicks belong to the SwiftUI jog gesture around this view.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        disc.bounds = bounds
        disc.position = CGPoint(x: bounds.midX, y: bounds.midY)
        disc.cornerRadius = min(bounds.width, bounds.height) / 2
        disc.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    func setImage(_ img: NSImage?) {
        guard img !== current else { return }
        current = img
        disc.contents = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    func setAngle(_ degrees: Double) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        disc.removeAnimation(forKey: "cruise")
        // AppKit layers are y-up: negate so it turns clockwise like SwiftUI's.
        disc.setAffineTransform(CGAffineTransform(rotationAngle: -degrees * .pi / 180))
        CATransaction.commit()
    }

    /// Endless constant-speed spin run by the render server — no app work.
    func cruise(from degrees: Double, degreesPerSecond: Double) {
        setAngle(degrees)
        let start = -degrees * .pi / 180
        let a = CABasicAnimation(keyPath: "transform.rotation.z")
        a.fromValue = start
        a.toValue = start - 2 * .pi                 // clockwise on screen
        a.duration = 360 / degreesPerSecond
        a.repeatCount = .infinity
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        a.isRemovedOnCompletion = false
        disc.add(a, forKey: "cruise")
    }

    /// The angle the disc is visibly at (mid-cruise), in SwiftUI degrees.
    func presentedAngle() -> Double? {
        guard let t = disc.presentation()?.transform else { return nil }
        let rad = atan2(Double(t.m12), Double(t.m11))
        var deg = -rad * 180 / .pi
        if deg < 0 { deg += 360 }
        return deg
    }
}

// MARK: - Expanded music panel (spinning record + track info + controls)

// A record pressed from the album art: cover printed across the disc, fine
// grooves, a spindle label, and a still light-sheen on top. The sheen stays
// fixed while the disc turns under it — that's what makes it read as a real
// spinning record. Isolated view so the 60 Hz rotation only re-renders this.
/// Apple Music's look: a rounded cover that sits up full-size while playing
/// and settles back smaller when paused, with a soft glow in its own colour.
struct AlbumArtView: View {
    let image: NSImage?
    let playing: Bool
    let accent: Color

    var body: some View {
        ArtworkView(image: image)
            .frame(width: 118, height: 118)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.6))
            .shadow(color: accent.opacity(playing ? 0.35 : 0.15), radius: playing ? 18 : 8, y: playing ? 8 : 3)
            .scaleEffect(playing || NotchMotion.reduced ? 1 : 0.86)
            .animation(NotchMotion.spring(0.5, 0.72), value: playing)
            .animation(.easeInOut(duration: 0.3), value: image)
            .frame(width: 124, height: 124)
    }
}

struct VinylView: View {
    @ObservedObject var turntable: Turntable
    @ObservedObject var controller: MusicController
    let image: NSImage?
    private let size: CGFloat = 124

    var body: some View {
        GeometryReader { geo in
            let cx = geo.size.width / 2, cy = geo.size.height / 2
            ZStack {
                // Shadow lives on a STILL disc underneath — never re-rendered.
                Circle().fill(Color.black)
                    .frame(width: size, height: size)
                    .shadow(color: .black.opacity(0.7), radius: 14, x: 0, y: 8)
                // The only thing that turns: one GPU layer holding the cover.
                SpinningDisc(image: image, turntable: turntable)
                    .frame(width: size, height: size)
                    .allowsHitTesting(false)
                // Grooves are concentric, so they needn't rotate at all.
                ForEach(0..<9, id: \.self) { i in
                    let d = size * (0.5 + CGFloat(i) * 0.058)
                    Circle()
                        .stroke(Color.black.opacity(i % 3 == 0 ? 0.3 : 0.16), lineWidth: 0.6)
                        .frame(width: d, height: d)
                }
                .allowsHitTesting(false)

                // Fixed light: two soft glints across the vinyl.
                Circle()
                    .fill(AngularGradient(
                        stops: [
                            .init(color: .white.opacity(0), location: 0.0),
                            .init(color: .white.opacity(0.16), location: 0.1),
                            .init(color: .white.opacity(0), location: 0.22),
                            .init(color: .white.opacity(0), location: 0.5),
                            .init(color: .white.opacity(0.1), location: 0.6),
                            .init(color: .white.opacity(0), location: 0.72),
                            .init(color: .white.opacity(0), location: 1.0),
                        ],
                        center: .center))
                    .frame(width: size, height: size)
                    .allowsHitTesting(false)

                // Rim: bright top edge, like the glass controls.
                Circle()
                    .strokeBorder(LinearGradient(colors: [.white.opacity(0.3), .white.opacity(0.06)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    .frame(width: size, height: size)
                // Spindle label + hole.
                Circle().fill(Color.black.opacity(0.5)).frame(width: 28, height: 28)
                Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.7).frame(width: 28, height: 28)
                Circle().fill(Color.black).frame(width: 9, height: 9)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.6))
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Circle())
            // Grab & spin to scrub: rotating the record seeks the song, with a
            // speed-tracked whir while you spin.
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { v in
                        let ang = atan2(Double(v.location.y - cy), Double(v.location.x - cx)) * 180 / .pi
                        if !controller.jogging {
                            controller.beginJog()
                            turntable.beginJog(cursorAngle: ang)
                        }
                        let turned = turntable.updateJog(cursorAngle: ang)
                        controller.jog(totalDegrees: turned, speed: turntable.jogVelocity)
                    }
                    .onEnded { _ in
                        Haptics.confirm()
                        let turned = turntable.jogTotal
                        turntable.endJog()          // coast from release speed
                        controller.endJog(totalDegrees: turned)
                    }
            )
        }
        .frame(width: size, height: size)
    }
}

struct MusicPanel: View {
    @ObservedObject var controller: MusicController
    let turntable: Turntable
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var lyrics = LyricsController.shared

    var body: some View {
        ZStack {
            backdrop
            if let np = controller.now {
                let synced = lyrics.current(for: np)
                HStack(spacing: 18) {
                    if prefs.vinyl {
                        VinylView(turntable: turntable, controller: controller, image: controller.artwork)
                    } else {
                        AlbumArtView(image: controller.artwork, playing: np.isPlaying, accent: controller.accent)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        // With lyrics, the artist moves up into the source row
                        // and the two lyric lines take the artist's place.
                        source(np, artist: synced == nil ? nil : (np.artist.isEmpty ? np.album : np.artist))
                            .padding(.bottom, synced == nil ? 6 : 4)
                        HStack(alignment: .center, spacing: 6) {
                            Text(np.title)
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            // A white (monochrome-cover) accent vanishes on the Light look.
                            EQBars(playing: np.isPlaying,
                                   tint: Theme.shared.look == .light && controller.accent == .white ? Color(white: 0.15) : controller.accent,
                                   barCount: 4, maxHeight: 11, barWidth: 2)
                                .opacity(np.isPlaying ? 1 : 0)
                                .animation(.easeInOut(duration: 0.25), value: np.isPlaying)
                        }
                        if let synced {
                            IslandLyrics(np: np, lyrics: synced)
                                .padding(.top, 1)
                        } else {
                            Text(np.artist.isEmpty ? np.album : np.artist)
                                .font(.system(size: 11.5))
                                .foregroundColor(.ink.opacity(0.55))
                                .lineLimit(1)
                                .padding(.top, 2)
                        }
                        Spacer(minLength: synced == nil ? 4 : 0)
                        progress(np)
                        controls(np)
                            .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
                }
                .padding(.horizontal, 14)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "music.note")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.ink.opacity(0.7))
                        .frame(width: 42, height: 42)
                        .darkGlass(Circle(), intensity: 0.8)
                    Text("Not Playing")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.ink.opacity(0.75))
                    GlassPillButton(title: "Open Music", symbol: "play.fill") {
                        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") {
                            NSWorkspace.shared.openApplication(at: u, configuration: .init())
                        }
                    }
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            AudioOutputPicker().padding(.top, 8).padding(.trailing, 8)
        }
        .background(Theme.panelFill)
    }

    // Faint cover wash + an album-coloured glow behind the record — the
    // panel takes on the song's colour without ever getting light.
    @ViewBuilder private var backdrop: some View {
        if let art = controller.artwork {
            GeometryReader { geo in
                ZStack {
                    Image(nsImage: art)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .opacity(0.16)
                        // Feathered, so the wash has no card edge — it just
                        // glows out of the black behind the record.
                        .mask(RadialGradient(colors: [.white, .white.opacity(0.4), .clear],
                                             center: UnitPoint(x: 0.25, y: 0.5),
                                             startRadius: 20, endRadius: geo.size.width * 0.62))
                    RadialGradient(colors: [controller.accent.opacity(0.22), .clear],
                                   center: UnitPoint(x: 0.22, y: 0.5),
                                   startRadius: 10, endRadius: geo.size.width * 0.55)
                    LinearGradient(colors: [Color.surface.opacity(0.2), Color.surface.opacity(0.7)],
                                   startPoint: .top, endPoint: .bottom)
                }
            }
            // The cover is scaled-to-FILL a wide panel, so it overflows far
            // above and below. Clipping only hides that overflow — it still
            // hit-tests, and it was sitting invisibly over the tab buttons
            // and the gear, swallowing every click ("can't click Camera").
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    private func source(_ np: NowPlaying, artist: String? = nil) -> some View {
        HStack(spacing: 4) {
            if let icon = SourceBadge.icon(for: np.app, bundleID: np.bundleID) {
                Image(nsImage: icon).resizable().frame(width: 11, height: 11)
            }
            Text((artist ?? SourceBadge.label(for: np.app)).uppercased())
                .lineLimit(1)
                .font(.system(size: 8.5, weight: .semibold))
                .tracking(0.6)
                .foregroundColor(.ink.opacity(0.4))
        }
    }

    // iOS-style scrubber: a slim bar that swells while you hold it. No knob.
    // No duration (radio, live streams): "LIVE", and nothing to drag.
    private func progress(_ np: NowPlaying) -> some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            let livePos = np.position(at: ctx.date)
            let active = controller.scrubbing != nil
            let frac: Double = controller.scrubbing
                ?? (np.duration > 0 ? min(1, livePos / np.duration) : 0)
            let shownPos = np.duration > 0 ? frac * np.duration : livePos
            VStack(spacing: 3) {
                GeometryReader { geo in
                    let w = geo.size.width
                    let h: CGFloat = active ? 8 : 5
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.ink.opacity(active ? 0.24 : 0.17))
                        Capsule().fill(Color.ink.opacity(active ? 1 : 0.85))
                            .frame(width: max(h, w * CGFloat(frac)))
                    }
                    .frame(height: h)
                    .frame(height: geo.size.height, alignment: .center)
                    .animation(NotchMotion.nudge, value: active)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { v in
                                controller.scrub(to: min(1, max(0, Double(v.location.x / w))))
                            }
                            .onEnded { v in
                                controller.endScrub(at: min(1, max(0, Double(v.location.x / w))))
                                Haptics.confirm()
                            }
                    )
                    .allowsHitTesting(np.duration > 0)
                }
                .frame(height: 14)
                HStack {
                    Text(np.duration > 0 ? Self.mmss(shownPos) : "LIVE")
                    Spacer()
                    Text(np.duration > 0 ? "-" + Self.mmss(max(0, np.duration - shownPos)) : "")
                }
                .font(.system(size: 9, weight: .semibold).monospacedDigit())
                .foregroundColor(.ink.opacity(active ? 0.8 : 0.42))
            }
            .accessibilityElement()
            .accessibilityLabel("Playback position")
            .accessibilityValue(np.duration > 0 ? "\(Self.mmss(shownPos)) of \(Self.mmss(np.duration))" : "Live")
            .accessibilityAdjustableAction { dir in
                switch dir {
                case .increment: controller.skip(by: 10)
                case .decrement: controller.skip(by: -10)
                @unknown default: break
                }
            }
        }
        .frame(height: 28)
    }

    // Apple Music-style transport: bare white glyphs, play the biggest.
    private func controls(_ np: NowPlaying) -> some View {
        HStack(spacing: 30) {
            ctrl("backward.fill", "Previous", size: 16) { controller.previous() }
            ctrl(np.isPlaying ? "pause.fill" : "play.fill", np.isPlaying ? "Pause" : "Play", size: 24) { controller.playPause() }
            ctrl("forward.fill", "Next", size: 16) { controller.next() }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func ctrl(_ symbol: String, _ label: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .contentTransition(NotchMotion.reduced ? .opacity : .symbolEffect(.replace))
                .foregroundColor(.ink)
                .frame(width: 38, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle(scale: 0.8))
        .accessibilityLabel(label)
    }

    private static func mmss(_ t: Double) -> String {
        let s = max(0, Int(t))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
