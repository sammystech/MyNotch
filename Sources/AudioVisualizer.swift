import AppKit
import CoreAudio
import AudioToolbox
import Accelerate

// MARK: - Real audio-reactive EQ bars
//
// A Core Audio process tap (macOS 14.2+) on the global output mix, wrapped in
// a private aggregate device whose IOProc hands us the samples. A 1024-point
// FFT (vDSP) per buffer → 8 log-spaced bands → per-band auto-gain + smoothing
// → main thread, ~45 Hz, straight into the EQBarsView layers (no SwiftUI
// re-render; same isolation as the fake bars).
//
// Runs ONLY while at least one EQBarsView is on a visible window AND playing,
// and the "Real Audio Visualizer" pref is on. Every CoreAudio call happens on
// `ctl` (setup/teardown) or `io` (the IOProc) — never on main, never from a
// SwiftUI render/gesture path (see ScratchAudio.swift on why that freezes).
//
// Degrades silently: no tap API (pre-14.2), tap creation fails, or the user
// denied "System Audio Recording" (the tap then delivers pure zeros) → the
// consumers get `nil` and fall back to the baked fake animation.

/// Something that draws the bands. Called on main; nil = no real signal, use the fake bars.
protocol AudioLevelsConsumer: AnyObject {
    func audioLevels(_ bands: [Float]?)
}

final class AudioVisualizer {
    static let shared = AudioVisualizer()
    static let bandCount = 8

    // main-thread state
    private struct Weak { weak var c: AudioLevelsConsumer? }
    private var consumers: [ObjectIdentifier: Weak] = [:]
    private var live = false                 // last thing we told consumers
    private var stopWork: DispatchWorkItem?
    private var wantRunning = false

    // ctl-queue state
    private let ctl = DispatchQueue(label: "MyNotch.visualizer.ctl", qos: .userInitiated)
    private var tap: AnyObject?              // ProcessTap (typed AnyObject for the 14.0 deployment target)
    private var lastFailure = Date.distantPast
    private var outputListener: AudioObjectPropertyListenerBlock?

    /// For MYNOTCH_VISTEST: raw notification of every analysed frame (any thread).
    var debugTap: (([Float], Float) -> Void)?

    // MARK: Consumers (main thread)

    func setActive(_ c: AudioLevelsConsumer, _ on: Bool) {
        let id = ObjectIdentifier(c)
        if on { consumers[id] = Weak(c: c) } else { consumers[id] = nil }
        if !on || !live { c.audioLevels(nil) }
        sync()
    }

    /// Re-evaluate whether the tap should run (pref toggled, consumers changed).
    func sync() {
        consumers = consumers.filter { $0.value.c != nil }
        let should = Prefs.shared.realVisualizer && !consumers.isEmpty
        if should {
            stopWork?.cancel(); stopWork = nil
            if !wantRunning {
                wantRunning = true
                let ask = Prefs.shared.onboarded     // during setup, its own step asks
                ctl.async { self.startTap(ask: ask) }
            }
        } else if wantRunning, stopWork == nil {
            // Debounce: play/pause flicker or a quick island transition must not
            // tear down and rebuild the aggregate device each time.
            let w = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.stopWork = nil
                self.wantRunning = false
                self.publish(nil)
                self.ctl.async { self.stopTap() }
            }
            stopWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: w)
        }
        if !should { publish(nil) }
    }

    /// Headless test: run regardless of consumers/prefs.
    func forceStart() { wantRunning = true; ctl.async { self.startTap(ask: true) } }

    private func publish(_ bands: [Float]?) {   // main
        live = bands != nil
        for w in consumers.values { w.c?.audioLevels(bands) }
    }

    // MARK: Tap lifecycle (ctl queue)

    /// Creating the tap raises the System Audio Recording prompt if it hasn't
    /// been answered; `ask: false` stays on the fake bars instead.
    private func startTap(ask: Bool) {
        guard tap == nil else { return }
        guard #available(macOS 14.2, *) else { return }
        // Denied = a tap that only ever delivers zeros: don't run it for nothing.
        let access = AudioCaptureAccess.state
        guard access != .denied, ask || access == .granted else { return }
        // A failed tap (no permission / driver trouble) isn't retried in a loop.
        guard Date().timeIntervalSince(lastFailure) > 20 else { return }
        let t = ProcessTap(onFrame: { [weak self] bands, raw in
            self?.debugTap?(bands, raw)
        }, onSignal: { [weak self] bands in
            DispatchQueue.main.async {
                guard let self, self.wantRunning else { return }
                self.publish(bands)
            }
        })
        if t.start() {
            tap = t
            watchOutput()
        } else {
            lastFailure = Date()
            NSLog("MyNotch visualizer: process tap unavailable, using fake bars")
        }
    }

    private func stopTap() {
        unwatchOutput()
        if #available(macOS 14.2, *) { (tap as? ProcessTap)?.stop() }
        tap = nil
    }

    /// The aggregate is clocked by the current output; rebuild when it changes
    /// (AirPods connect/disconnect).
    private func watchOutput() {
        guard outputListener == nil else { return }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            if #available(macOS 14.2, *) { (self.tap as? ProcessTap)?.stop() }
            self.tap = nil
            // Fake bars until the new tap delivers, or they'd freeze mid-height.
            DispatchQueue.main.async { self.publish(nil) }
            self.rebuild(tries: 3)
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, ctl, block) == noErr {
            outputListener = block
        }
    }

    /// A device that just connected may not be ready yet: a few tries, not a loop.
    private func rebuild(tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.wantRunning else { return }
            self.ctl.async {
                self.lastFailure = .distantPast
                self.startTap(ask: true)
                if self.tap == nil, tries > 1 { self.rebuild(tries: tries - 1) }
            }
        }
    }

    private func unwatchOutput() {
        guard let block = outputListener else { return }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, ctl, block)
        outputListener = nil
    }

    // MARK: Headless check (MYNOTCH_VISTEST=seconds)

    /// Starts the tap with no UI, prints band levels ~4×/s, then exits.
    static func runDebugTestIfRequested() -> Bool {
        guard let secs = Double(ProcessInfo.processInfo.environment["MYNOTCH_VISTEST"] ?? "") else { return false }
        func out(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
        let v = AudioVisualizer.shared
        let lock = NSLock()
        var latest: ([Float], Float)?
        var frames = 0
        v.debugTap = { b, raw in lock.lock(); latest = (b, raw); frames += 1; lock.unlock() }
        if #available(macOS 14.2, *) { out("VIS starting process tap (global output mix)") }
        else { out("VIS macOS < 14.2: no process taps, fake bars only"); exit(0) }
        v.forceStart()
        let started = Date()
        let t = Timer(timeInterval: 0.25, repeats: true) { _ in
            lock.lock(); let l = latest; let n = frames; lock.unlock()
            let el = Date().timeIntervalSince(started)
            if let (b, raw) = l {
                let bars = b.map { String(format: "%.2f", $0) }.joined(separator: " ")
                out(String(format: "VIS t=%.2f frames=%d rms=%.4f bands=[%@]", el, n, raw, bars))
            } else {
                out(String(format: "VIS t=%.2f no frames yet (running=%@)", el, v.tap == nil ? "no" : "yes"))
            }
            if el >= secs {
                v.ctl.sync { v.stopTap() }
                out("VIS done, tap stopped")
                exit(0)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        return true
    }
}

// MARK: - The tap itself

@available(macOS 14.2, *)
private final class ProcessTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let io = DispatchQueue(label: "MyNotch.visualizer.io", qos: .userInteractive)
    private let analyzer: BandAnalyzer

    init(onFrame: @escaping ([Float], Float) -> Void, onSignal: @escaping ([Float]?) -> Void) {
        analyzer = BandAnalyzer(onFrame: onFrame, onSignal: onSignal)
    }

    func start() -> Bool {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.name = "MyNotch Visualizer"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        guard AudioHardwareCreateProcessTap(desc, &tapID) == noErr, tapID != kAudioObjectUnknown else {
            tapID = AudioObjectID(kAudioObjectUnknown); return false
        }
        // Tap format (sample rate for the FFT bin → Hz mapping).
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &size, &asbd) == noErr, asbd.mSampleRate > 0 {
            analyzer.sampleRate = Float(asbd.mSampleRate)
        }
        guard let outUID = Self.defaultOutputUID() else { stop(); return false }
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MyNotch Visualizer",
            kAudioAggregateDeviceUIDKey: "com.sammittman.mynotch.vis." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggID) == noErr,
              aggID != kAudioObjectUnknown else { aggID = AudioObjectID(kAudioObjectUnknown); stop(); return false }
        let a = analyzer
        let err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, io) { _, input, _, _, _ in
            a.consume(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)))
        }
        guard err == noErr, procID != nil else { stop(); return false }
        guard AudioDeviceStart(aggID, procID) == noErr else { stop(); return false }
        return true
    }

    func stop() {
        if aggID != kAudioObjectUnknown {
            if let p = procID {
                AudioDeviceStop(aggID, p)
                AudioDeviceDestroyIOProcID(aggID, p)
            }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        procID = nil
        aggID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        io.sync { analyzer.reset() }     // after any buffer still in flight
    }

    private static func defaultOutputUID() -> String? {
        var dev = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr,
              dev != 0 else { return nil }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &uid) == noErr, let u = uid else { return nil }
        return u.takeRetainedValue() as String
    }
}

// MARK: - FFT → bands (io queue only)

private final class BandAnalyzer {
    var sampleRate: Float = 48_000
    private let n = 1024
    private let log2n: vDSP_Length = 10
    private let fft: FFTSetup
    private var window: [Float]
    private var ring: [Float]
    private var filled = 0
    private var real: [Float], imag: [Float], mags: [Float]
    private var smooth = [Float](repeating: 0, count: AudioVisualizer.bandCount)
    private var peak = [Float](repeating: -120, count: AudioVisualizer.bandCount)   // dB
    private var silentSince: CFTimeInterval?
    private var signalling = false
    private var lastPublish: CFTimeInterval = 0
    private let onFrame: ([Float], Float) -> Void
    private let onSignal: ([Float]?) -> Void

    init(onFrame: @escaping ([Float], Float) -> Void, onSignal: @escaping ([Float]?) -> Void) {
        self.onFrame = onFrame; self.onSignal = onSignal
        fft = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2))!
        window = [Float](repeating: 0, count: 1024)
        vDSP_hann_window(&window, vDSP_Length(1024), Int32(vDSP_HANN_NORM))
        ring = [Float](repeating: 0, count: 1024)
        real = [Float](repeating: 0, count: 512); imag = real; mags = real
    }
    deinit { vDSP_destroy_fftsetup(fft) }

    func reset() { filled = 0; signalling = false; silentSince = nil }

    func consume(_ abl: UnsafeMutableAudioBufferListPointer) {
        guard let buf = abl.first, let data = buf.mData else { return }
        let ch = max(1, Int(buf.mNumberChannels))
        let frames = Int(buf.mDataByteSize) / (MemoryLayout<Float>.size * ch)
        let p = data.assumingMemoryBound(to: Float.self)
        // If the tap delivers non-interleaved stereo, the second buffer is the right channel.
        let right: UnsafeMutablePointer<Float>? = (ch == 1 && abl.count > 1) ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil
        var i = 0
        while i < frames {
            var s = p[i * ch]
            if ch > 1 { s = 0.5 * (s + p[i * ch + 1]) } else if let r = right { s = 0.5 * (s + r[i]) }
            ring[filled] = s
            filled += 1
            if filled == n { analyse(); filled = 0 }
            i += 1
        }
    }

    private func analyse() {
        var rms: Float = 0
        vDSP_rmsqv(ring, 1, &rms, vDSP_Length(n))
        var windowed = [Float](repeating: 0, count: n)
        vDSP_vmul(ring, 1, window, 1, &windowed, 1, vDSP_Length(n))
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBufferPointer { wp in
                    wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(n / 2))
            }
        }
        // 8 log-spaced bands, 50 Hz … 14 kHz.
        let bands = AudioVisualizer.bandCount
        let binHz = sampleRate / Float(n)
        let lo: Float = 50, hi: Float = min(14_000, sampleRate / 2 - binHz)
        var out = [Float](repeating: 0, count: bands)
        for b in 0..<bands {
            let f0 = lo * pow(hi / lo, Float(b) / Float(bands))
            let f1 = lo * pow(hi / lo, Float(b + 1) / Float(bands))
            let k0 = max(1, Int(f0 / binHz)), k1 = max(k0 + 1, min(n / 2, Int(f1 / binHz)))
            var sum: Float = 0
            for k in k0..<k1 { sum += mags[k] }
            let db = 10 * log10(max(sum / Float(k1 - k0), 1e-12))
            // Per-band auto-gain in dB: each band's own decaying peak (~6 dB/s)
            // sits at the top of a 20 dB window, so bass can't pin every bar
            // while the treble sits at zero, and steady tones still move.
            peak[b] = max(db, peak[b] - 0.13, -60)     // floor: near-silence stays low, not amplified
            let level = pow(max(0, min(1, 1 - (peak[b] - db) / 20)), 1.6)
            let a: Float = level > smooth[b] ? 0.55 : 0.18      // fast attack, slower release
            smooth[b] += (level - smooth[b]) * a
            out[b] = smooth[b]
        }
        onFrame(out, rms)

        // Permission denied → the tap delivers exact zeros. Treat ~2.5s of
        // (near-)silence as "no signal" and hand the bars back to the fake loop.
        let now = CACurrentMediaTime()
        if rms > 1e-5 {
            silentSince = nil
            signalling = true
        } else {
            if silentSince == nil { silentSince = now }
            if signalling, now - silentSince! > 2.5 { signalling = false; onSignal(nil) }
        }
        if signalling, now - lastPublish > 1.0 / 50 {
            lastPublish = now
            onSignal(out)
        }
    }
}
