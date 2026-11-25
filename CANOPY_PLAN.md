# Canopy feature parity plan for MyNotch (2026-11-24)

Base: this worktree (`~/notch-nook-canopy`, main @ v1.7.4). Canopy 1.2.2 is installed at
/Applications/Canopy.app. It is a compiled Swift binary, so there is no readable source. The
findings below come from getcanopy.pro plus file and class names pulled out of the binary.
Build original code only, and use none of Canopy's name, art or sounds.

## What MyNotch already has
Hover peek/click open, music island + vinyl, calendar, mirror, file shelf (drag & drop,
ShelfWidget.swift), lock-screen Now Playing, AirPods/charger pop-ups, system HUD, Claude toasts.
Face unlock already exists separately as Mac ID (~/mac-id).

## Phase 1 (what the user asked for first)
1. **Portal iPhone app** (new target, e.g. `~/notch-nook-canopy/PortalPhone`, xcodegen):
   - Pick a photo or video (PhotosPicker, full quality), a file (fileImporter), or the clipboard.
   - The item shows as a card. Flick it off the LEFT edge (DragGesture velocity) to send it.
   - Find the Mac with NWBrowser on Bonjour `_mynotchportal._tcp`. The phone and Mac pair once
     with a code shown on the Mac. Send a length-prefixed header (JSON) plus a byte stream.
   - Pick a landing style in the app: Rainbow, Paper Plane, Volcano, and more.
   - Info.plist: NSLocalNetworkUsageDescription, NSBonjourServices.
2. **Mac receiver** (`Sources/Portal*.swift`): NWListener and a pairing store. Save to
   ~/Downloads/Portal. Use a full-screen click-through overlay panel that plays the landing
   animation at the cursor's screen. After landing, the item goes into the shelf, and
   clipboard items go to NSPasteboard. Canopy's matching parts are CatchLink/Send/Wire/USB,
   CatchGlowOverlay, CatchApproachView and CatchRippleView.
3. **Animation parity:** measure Canopy's open and close and the peek timing (screen-record it
   with frame timing), then tune the `NotchMotion` springs (GlassStyle.swift:9) to match. The
   shelf should open while a drag hovers over the notch (Canopy has TrayDropView and a
   "tray peek").

## Phase 2: the rest of Canopy's features
Time-synced lyrics (island line by line, lock screen word by word); full-screen lock-screen
art; Liquid Glass/Light/Dark looks; per-app EQ (needs an audio tap); weather + Focus widgets;
rounded bottom screen corners; real audio spectrum visualiser; AirPods volume; a first-run
onboarding walkthrough.
