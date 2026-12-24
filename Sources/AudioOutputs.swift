import SwiftUI
import AppKit
import CoreAudio

// MARK: - Audio output picker
//
// Lists every CoreAudio device with output streams (built-in speakers,
// AirPods, displays, AirPlay / HomePod…) and switches the default output.
// Same rule as VolumeControl: EVERY HAL call runs on a private queue, never
// on main (HAL calls are synchronous IPC to coreaudiod and Bluetooth/AirPlay
// devices can take a long time to answer). Listeners live on that queue too.

struct AudioOutput: Identifiable, Equatable {
    let id: AudioObjectID
    let name: String
    let symbol: String
    let isDefault: Bool
}

final class AudioOutputs: ObservableObject {
    static let shared = AudioOutputs()
    @Published private(set) var devices: [AudioOutput] = []   // main only

    private let hal = DispatchQueue(label: "MyNotch.coreaudio.outputs", qos: .userInitiated)
    private var started = false   // main only

    private init() {}

    /// Start following the device list + default output. Idempotent.
    func start() {
        guard !started else { return }
        started = true
        hal.async { [weak self] in
            guard let self else { return }
            for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
                var a = Self.addr(sel)
                AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, self.hal) { [weak self] _, _ in
                    self?.refresh()
                }
            }
            self.refresh()
        }
    }

    /// Make `id` the output for music AND system sounds (alerts), like
    /// choosing it in Control Center.
    func select(_ id: AudioObjectID) {
        hal.async { [weak self] in
            for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
                var a = Self.addr(sel)
                var dev = id
                AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil,
                                           UInt32(MemoryLayout<AudioObjectID>.size), &dev)
            }
            self?.refresh()
        }
    }

    private func refresh() {   // hal queue
        let list = Self.list()
        DispatchQueue.main.async { [weak self] in
            if self?.devices != list { self?.devices = list }
        }
    }

    /// hal queue (or a test): every visible device that can play audio.
    static func list() -> [AudioOutput] {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var a = addr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return [] }

        var defID = AudioObjectID(0)
        var dsize = UInt32(MemoryLayout<AudioObjectID>.size)
        var da = addr(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectGetPropertyData(sys, &da, 0, nil, &dsize, &defID)

        return ids.compactMap { id in
            guard hasOutput(id), (uint(id, kAudioDevicePropertyIsHidden) ?? 0) == 0,
                  !isPrivateAggregate(id) else { return nil }
            let name = string(id, kAudioObjectPropertyName) ?? "Output"
            let t = uint(id, kAudioDevicePropertyTransportType) ?? 0
            return AudioOutput(id: id, name: name, symbol: symbol(transport: t, name: name), isDefault: id == defID)
        }
    }

    /// SF Symbol for the kind of output.
    static func symbol(transport t: UInt32, name: String) -> String {
        let n = name.lowercased()
        switch t {
        case kAudioDeviceTransportTypeBuiltIn:
            return n.contains("headphone") ? "headphones" : "laptopcomputer"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return VolumeControl.headphoneSymbol(for: name)
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "display"
        case kAudioDeviceTransportTypeAirPlay:
            return n.contains("homepod") ? "homepod.fill" : (n.contains("tv") ? "appletv.fill" : "airplayaudio")
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt:
            return "hifispeaker.fill"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate:
            return "waveform"
        default:
            return "speaker.wave.2.fill"
        }
    }

    private static func hasOutput(_ id: AudioObjectID) -> Bool {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                           mScope: kAudioDevicePropertyScopeOutput,
                                           mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr && size > 0
    }

    /// Our own helper devices (the visualizer's tap, AVAudioEngine's): private
    /// aggregates are hidden from other apps but not from the one that made them.
    private static func isPrivateAggregate(_ id: AudioObjectID) -> Bool {
        guard uint(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeAggregate else { return false }
        var a = addr(kAudioAggregateDevicePropertyComposition)
        var d: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &d) == noErr,
              let c = d?.takeRetainedValue() as? [String: Any] else { return false }
        return (c[kAudioAggregateDeviceIsPrivateKey] as? NSNumber)?.boolValue == true
    }

    private static func uint(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
        var a = addr(sel)
        guard AudioObjectHasProperty(id, &a) else { return nil }
        var v = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel)
        var s: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr else { return nil }
        return s?.takeRetainedValue() as String?
    }

    private static func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}

// MARK: - UI: one button, one compact list

/// AirPlay-style button for the Music tab. Tap → a small list of outputs
/// drops down inside the panel; tap one to switch to it.
struct AudioOutputPicker: View {
    @ObservedObject private var outputs = AudioOutputs.shared
    @State private var open = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Button { withAnimation(NotchMotion.nudge) { open.toggle() } } label: {
                Image(systemName: "airplayaudio")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.ink.opacity(open ? 1 : 0.55))
                    .frame(width: 24, height: 22)
                    .background { if open { Circle().fill(Color.clear).darkGlass(Circle(), intensity: 0.8) } }
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle(scale: 0.88))
            .help("Audio Output")
            .accessibilityLabel("Audio Output")

            if open {
                list
                    .transition(NotchMotion.reduced ? .opacity
                                : .scale(scale: 0.9, anchor: .topTrailing).combined(with: .opacity))
            }
        }
        .onAppear { outputs.start() }
    }

    private var list: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                ForEach(outputs.devices) { d in
                    Button {
                        if !d.isDefault { outputs.select(d.id) }
                        withAnimation(NotchMotion.nudge) { open = false }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: d.symbol)
                                .font(.system(size: 11, weight: .medium))
                                .symbolRenderingMode(.hierarchical)
                                .frame(width: 18)
                            Text(d.name)
                                .font(.system(size: 11, weight: d.isDefault ? .semibold : .regular))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if d.isDefault {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9, weight: .bold))
                            }
                        }
                        .foregroundColor(.ink.opacity(d.isDefault ? 1 : 0.8))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle(scale: 0.97))
                    .accessibilityAddTraits(d.isDefault ? .isSelected : [])
                }
                if outputs.devices.isEmpty {
                    Text("No outputs").font(.system(size: 11)).foregroundColor(.ink.opacity(0.5))
                        .padding(8)
                }
            }
            .padding(.vertical, 3)
        }
        .frame(width: 200)
        .frame(maxHeight: 128)
        .fixedSize(horizontal: false, vertical: true)
        .background(ThemedPanelFill(shape: shape))
        .glassCard(radius: 12)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }
}
