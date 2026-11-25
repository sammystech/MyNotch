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
| Portal: iPhone app throws photos/videos/files/clipboard with a chosen landing animation | DONE + multi-item stacks, share-sheet "Send to Mac", Shortcuts actions; TestFlight build 3 |
| File tray (drag and drop into the notch) | had it (shelf) |
| Smooth island motion | DONE: open spring matched to Canopy at 60 fps |
| Hides macOS volume/brightness HUD | had it; fixed the two-copies bug (newest launch wins) |
| Haptics | had it |
| Now Playing for every player (Apple Music, Spotify "and the rest") | TODO wave 2: MediaRemote via an Apple-signed helper (open-source mediaremote-adapter) |
| Time-synced lyrics: line by line in the island, word by word on the lock screen | DONE (merged; lock-screen look unverified on a real lock) |
| Lock screen player with album art full screen | DONE, off by default (check it on a real lock screen first) |
| Weather at a glance (+ alternate weather layout) | DONE (merged) |
| Focus mode at a glance | DONE (merged) |
| Rounded bottom screen corners | DONE (merged) |
| Three looks: Liquid Glass, Light, Dark | DONE (merged; not yet seen on screen) |
| Audio output picker (AirPods / HomePod / AirPlay) | DONE (merged; not yet seen on screen) |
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
