# Portal protocol v2

One protocol for every device (Mac, iPhone, Windows PC). Any device can send and any device can
receive. Version 2 is built for speed: the receiver gets a small preview the moment you start
dragging, and the full file streams behind it, so the landing never waits for the transfer.

## Discovery
- Bonjour / DNS-SD service type `_mynotchportal._tcp`, on the normal network AND peer-to-peer Wi-Fi
  (`includePeerToPeer`), so devices find each other without a shared network.
- TXT record: `v=2`, `platform=mac|ios|windows`, `name=<device name>`.
- A device that can receive runs a TCP listener and advertises. The iPhone only receives while
  Portal is open (iOS doesn't allow background listeners).

## Framing
Each message is one line of UTF-8 JSON ending in `\n`. A `body` message is followed by exactly
`size` raw bytes. Unknown message types are ignored, so either side can add types later.

## Handshake and pairing
```
sender   → {"t":"hello","v":2,"id":"<stable device uuid>","name":"Sammy's iPhone","platform":"ios"}
receiver → {"t":"ok","v":2,"mac":"<receiver name>","platform":"mac"}   already paired
         | {"t":"pair"}                     receiver shows a 4-digit code on its own screen
sender   → {"t":"pair","code":"4821"}
receiver → {"t":"ok",...} | {"t":"bad"}
```
The Mac limits pairing: one `hello` per connection, lines of at most 8 KB until paired, and every
5 wrong codes change the code and lock pairing for 1 minute, then 2, 4… up to an hour (codes sent
meanwhile get `bad`).

Everything is plain TCP: nothing is encrypted, and the device id is what proves a sender is paired.

Pairing is remembered on the receiver by device id. One paired id per sender device (the iPhone app,
its share extension and its Shortcuts actions all use the same id).

## Sending (v2)
```
carry   {"t":"carry","phase":"begin","p":0.0}      drag started on the sender
meta    {"t":"meta","id":"<item uuid>","index":0,"count":3,"kind":"image|video|file|text",
         "name":"IMG_0001.HEIC","size":2808983,"style":"rainbow|plane|volcano|glide",
         "preview":"<base64 JPEG, ≤ 400 px, ≤ ~40 KB, optional>"}
carry   {"t":"carry","phase":"move","p":0.42}      0…1, how far toward the edge (throttled, ~50 steps)
carry   {"t":"carry","phase":"release"} | {"t":"carry","phase":"cancel"}
meta    … for every other item, right after release (all tiny)
body    {"t":"body","id":"<item uuid>","size":N} followed by N raw bytes; items back to back,
        the sender does NOT wait for an ack between items
done    receiver → sender {"t":"done","id":"<item uuid>"} once that item is fully saved
```
- The meta for the top item goes out at `begin`, so the receiver can show the real card peeking in
  from its edge while the finger is still moving, and start the landing the instant of `release`.
- Text items (clipboard, links): `kind":"text"`, the body is the UTF-8 text; the receiver puts it on
  its clipboard instead of saving a file.
- Senders stream bodies in 1 MB writes with up to 4 MB in flight; receivers write straight to disk
  as bytes arrive (never hold a whole video in memory).
- A dropped connection mid-body: the receiver deletes the partial file; the sender reports failure
  for the items without a `done`.
- 30 s without a byte mid-transfer counts as dropped (Mac receiver, and the Mac as sender).
- Largest item: 64 GB on the Mac, 4 GB on the iPhone. The Mac also refuses what doesn't fit its disk.

## v1 compatibility (Portal builds ≤ 4)
`{"t":"item",...}` = meta + body in one (no id; ack is `{"t":"done"}`), and
`{"t":"approach","p":…}` = carry move. Receivers keep accepting both.

## Where things land
- Mac: `~/Downloads/Portal`, then the notch shelf; text → clipboard. Files stream into
  `~/Downloads/Portal/.incoming` and move out, marked as downloaded (quarantine), once complete.
- iPhone: photos/videos → Photos (add-only permission), other files → Portal's folder in the Files app;
  text → clipboard.
- Windows: `Downloads\Portal`; text → clipboard.
