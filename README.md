# My Notch

Turns the area around your MacBook's camera into a small panel. Rest the pointer
on it to peek, click to open. Macs without a notch get a drawn one.

Needs macOS 14 or later.

## What it does

**In the open panel** (each tab can be switched off)

- **Mirror**: your front camera, mirrored.
- **Music**: what's playing in any player, with controls, time-synced lyrics and a
  speaker/AirPods picker. Optional vinyl record you can drag to scrub.
- **Tray**: drag files to the notch, drag them out again somewhere else, or drop
  them on AirDrop.
- **Calendar**: today's events, and the weather.

**On the closed notch**

- Album art and moving bars while music plays
- Volume and brightness, instead of macOS's own pop-ups
- Other apps' notifications
- Chargers, USB and Bluetooth devices, AirPods battery, Wi-Fi drops, Focus changes
- "Finished" pop-ups from Claude Code (5-hour limit used) and Codex (5-hour limit left)

**Elsewhere**

- A Now Playing card on the lock screen
- Rounded bottom screen corners
- **Portal**: send photos, files and the clipboard between this Mac and an iPhone
  or Windows PC. Off until you switch it on.

## Install

1. Download **MyNotch.dmg** from [Releases](../../releases/latest).
2. Drag MyNotch to **Applications** and open it from there. Updates can't install
   while it runs from the disk image.
3. A setup window lists the main features, each with a switch, and an **Allow**
   button where macOS needs your permission. Nothing asks until you press one.
   Run it again from Settings → About.

## Using it

| Do this | And |
| --- | --- |
| Rest the pointer on the notch | It grows a little; with files in the tray, it opens |
| Click it | Opens the panel, or clears the pop-up that's showing |
| Click a Claude or Codex pop-up | Opens that app |
| Move the pointer away | Closes |
| Click the album art on the closed notch | Play / pause |
| Drag files toward the notch | Opens the tray |
| ⌃⌥⌘N | Hides or shows the notch (can be switched off) |
| Menu bar icon | Hide Notch, Open at Login, Check for Updates, Settings, Quit |

While the notch is hidden, notifications, volume and AirPods pop-ups go back to
macOS. My Notch's own pop-ups don't show.

## Permissions

All of them are optional.

| Permission | What it's for | Without it |
| --- | --- | --- |
| Accessibility | Volume and brightness keys, reading and closing notification banners, moving macOS's AirPods banner away | macOS shows its own pop-ups and banners |
| Automation (Music, Spotify) | Controlling those two players | Other sources still show; some controls may not work |
| System Audio Recording | Bars that follow the real sound; nothing is recorded | The bars play a fixed animation |
| Calendar | Today's events | The Calendar tab has no events |
| Location | Weather where you are | Type a city instead |
| Camera | Mirror | The Mirror tab stays empty |
| Bluetooth | Bluetooth device and AirPods pop-ups | No Bluetooth or noise-control pop-ups; chargers, USB and Wi-Fi still work |
| Local Network | Portal | Portal can't find your devices |
| Downloads folder | Noticing AirDropped files; saving what Portal receives | No AirDrop animation; Portal can't save files |
| Full Disk Access | Reading which Focus is on | The Focus symbol and pop-up don't appear |

## Privacy

- **Portal is not encrypted.** Files, photos and clipboard text cross your network
  as plain data, so anyone able to watch that network could read them. A 4-digit code
  pairs each device once. Leave Portal off on networks you don't trust.
- Weather sends your location, rounded to about 1 km, or the city you typed to
  Open-Meteo. Lyrics look up the song's title and artist online. Update checks go
  to GitHub.
- The Claude Code pop-up asks Anthropic for your usage with the login Claude Code
  already has on this Mac.

## Claude Code and Codex pop-ups

Press **Set Up** in the setup window or Settings → Notifications. It adds a Stop hook to
`~/.claude/settings.json` and a `notify` line to `~/.codex/config.toml`, and
keeps a copy of each as `*.bak-mynotch`. If a file can't be edited safely it's left
alone and you're told what to add. A `notify` program Codex already had keeps running.

Any program can show a plain pop-up, at most one every 2 seconds:

```bash
open -g "mynotch://notify?title=Backup&subtitle=Done&sound=Glass"
```

## Updates

My Notch checks at launch and every 6 hours, and installs a new version when you're
not using it. With **Install Updates Automatically** off, it tells you once about each
new version. An update must be signed by the same developer to install.

## Building

Needs Xcode.

```bash
./setup_signing_identity.sh   # once: creates a local signing certificate
./build.sh                    # builds build/MyNotch.app
```

Without that certificate macOS forgets the app's permissions at every rebuild.

## Releasing

Needs Xcode, `xcodegen`, `gh` (logged in), and the team's Developer ID Application
certificate in the keychain.

To notarize with an App Store Connect API key, create `release.env` in this folder.
It's git-ignored; keep the key file itself somewhere else.

```bash
ASC_KEY_PATH="$HOME/.private_keys/AuthKey_XXXXXXXXXX.p8"
ASC_KEY_ID=XXXXXXXXXX
ASC_ISSUER_ID=00000000-0000-0000-0000-000000000000
```

Without it, Xcode has to be signed in to the team. Commit your work on `main`, then:

```bash
NO_PUBLISH=1 ./release.sh 1.9.0          # build, sign, notarize and package only
RESUME=1 ./release.sh 1.9.0 "What's new" # publish that build
./release.sh 1.9.0 "What's new"          # or everything in one go
```

If Apple is slow and the wait runs out, run it again with `RESUME=1`: it waits on the
same upload.

## License

MIT
