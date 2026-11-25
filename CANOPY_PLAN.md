# Canopy feature parity for MyNotch

Source of truth for "every Canopy feature": getcanopy.pro (v1.2.2) plus the module names in
/Applications/Canopy.app (compiled; no source). Every feature is our own code, with none of
Canopy's name, art or sounds. MyNotch keeps everything it already has.

## Already in MyNotch (keep)
Hover peek / click open, music island + vinyl/jog + scratch audio, Apple Music-style tab, calendar,
camera mirror, file shelf (drag in/out, AirDrop box), lock-screen Now Playing card, volume/brightness
HUD replacement, AirPods/charger/USB/Wi-Fi pop-ups with battery, notifications in the notch,
Claude/Codex pop-ups, auto-updater, haptics, settings panel.

## Canopy features → status
| Canopy feature | MyNotch status |
|---|---|
| Portal: iPhone app throws photos/videos/files/clipboard with a chosen landing animation | DONE (branch `portal`) |
| File tray (drag and drop into the notch) | had it (shelf) |
| Smooth island motion | DONE: open spring matched to Canopy at 60 fps |
| Hides macOS volume/brightness HUD | had it; fixed the two-copies bug (newest launch wins) |
| Haptics | had it |
| Now Playing for every player (Apple Music, Spotify "and the rest") | TODO wave 2: MediaRemote via an Apple-signed helper (Canopy bundles mediaremote-adapter) |
| Time-synced lyrics: line by line in the island, word by word on the lock screen | wave 1 (agent A) |
| Lock screen player with album art full screen | wave 1 (agent A): full-screen art mode |
| Weather at a glance (+ alternate weather layout) | wave 1 (agent B) |
| Focus mode at a glance | wave 1 (agent B) |
| Rounded bottom screen corners | wave 1 (agent B) |
| Three looks: Liquid Glass, Light, Dark | wave 1 (agent C) |
| Audio output picker (AirPods / HomePod / AirPlay) | wave 1 (agent C) |
| Charging pop-up | had it |
| AirPods battery + volume the moment they connect | had battery; volume level TODO wave 2 |
| AirPods listening mode (noise control) changes | TODO wave 2 |
| Real audio-reactive waveform visualizer | TODO wave 2 (needs audio capture permission) |
| Per-app EQ | TODO wave 3 (CoreAudio process taps) |
| Face ID unlock with liveness + auto-lock | TODO wave 3: hand off to Mac ID (Sammy's own Glance fork) |
| Notchless Macs: builds its own island | TODO wave 2 (check current fallback) |
| Animated (motion) album art from Apple Music | TODO wave 3 |
| Lock-screen clock with depth cut-out + Liquid Glass clock | TODO wave 3 |
| Guided first-run setup | TODO wave 2 |
