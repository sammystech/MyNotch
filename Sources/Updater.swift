import AppKit

// MARK: - Auto update (GitHub Releases)
//
// Sparkle would be the usual choice, but it needs a framework embedded and
// signed, which is painful without Xcode. This does the same job against the
// GitHub Releases API: compare the latest tag to our bundle version, download
// the .dmg asset, swap the app in place, relaunch.

final class Updater {
    static let shared = Updater()

    static let repo = "sammystech/MyNotch"
    private let lastCheckKey = "lastUpdateCheck"
    private let skipKey = "skipVersion"
    private let attemptedKey = "updateAttempted"    // version we last quit to install by ourselves
    private let announcedKey = "updateAnnounced"    // version the "is available" pop-up already named
    private var checking = false
    private var waitingToInstall = false            // main thread

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    // MARK: Entry points

    private var periodic: Timer?

    /// Silent check shortly after launch and then every 6 hours for as long
    /// as the app runs (it lives for days, so a launch-only check went stale).
    /// With "Install Updates Automatically" on, a new version installs itself;
    /// off, each new version is announced once.
    func checkInBackgroundIfDue() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.check(interactive: false)
        }
        if periodic == nil {
            let t = Timer(timeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
                self?.check(interactive: false)
            }
            RunLoop.main.add(t, forMode: .common)
            periodic = t
        }
    }

    /// From the menu: always reports the outcome, even "you're up to date".
    func checkNow() { check(interactive: true) }

    // MARK: Check

    private func check(interactive: Bool) {
        guard !checking else { return }
        checking = true
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckKey)

        guard let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest") else {
            checking = false; return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
            guard let self else { return }
            defer { self.checking = false }

            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String else {
                if interactive {
                    self.alert("Couldn't check for updates",
                               error?.localizedDescription ?? "No release information came back from GitHub.")
                }
                return
            }

            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            let notes = (json["body"] as? String) ?? ""
            let assets = (json["assets"] as? [[String: Any]]) ?? []
            let dmg = assets.first { ($0["name"] as? String)?.hasSuffix(".dmg") == true }
            let dmgURL = (dmg?["browser_download_url"] as? String).flatMap(URL.init(string:))

            guard Self.isNewer(latest, than: self.currentVersion) else {
                if interactive {
                    self.alert("You're up to date", "MyNotch \(self.currentVersion) is the latest version.")
                }
                return
            }
            guard let dmgURL else {
                if interactive {
                    self.alert("Update available", "Version \(latest) is out, but it has no .dmg attached yet.")
                }
                return
            }
            // Respect a previous "Skip this version" unless they asked explicitly.
            if !interactive, UserDefaults.standard.string(forKey: self.skipKey) == latest { return }
            // One automatic try per version: if we already quit to install it and
            // are still on the old one, trying again would quit and relaunch forever.
            let d = UserDefaults.standard
            if !interactive && Prefs.shared.autoUpdate && Self.installBlocker == nil
                && d.string(forKey: self.attemptedKey) != latest {
                self.installWhenIdle(dmgURL, version: latest)
            } else {
                if interactive {
                    self.offer(version: latest, notes: notes, dmg: dmgURL)
                } else {
                    // Unprompted: never a modal alert. runModal() blocks every
                    // window of the app — the notch included — and from a
                    // background accessory app it can open behind other
                    // windows, so the notch just looked frozen.
                    guard d.string(forKey: self.announcedKey) != latest else { return }
                    DispatchQueue.main.async {
                        guard Prefs.shared.onboarded, !Prefs.shared.notchHidden else { return }   // unseen: say it next time
                        d.set(latest, forKey: self.announcedKey)
                        Toasts.shared.show(title: "My Notch \(latest) is available",
                                           subtitle: "Settings → Check for Updates to install",
                                           icon: "device:arrow.down.circle.fill", sound: nil, badge: nil, key: "update")
                    }
                }
            }
        }.resume()
    }

    /// Numeric, component-wise compare so 1.10 > 1.9 (a plain string compare gets this wrong).
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    // MARK: UI

    private func alert(_ title: String, _ body: String) {
        DispatchQueue.main.async {
            let a = NSAlert()
            a.messageText = title
            a.informativeText = body
            a.alertStyle = .informational
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
    }

    private func offer(version: String, notes: String, dmg: URL) {
        DispatchQueue.main.async {
            let a = NSAlert()
            a.messageText = "MyNotch \(version) is available"
            a.informativeText = notes.isEmpty
                ? "You have \(self.currentVersion). Install the update now?"
                : "You have \(self.currentVersion).\n\n\(notes.prefix(600))"
            a.addButton(withTitle: "Install & Relaunch")
            a.addButton(withTitle: "Later")
            a.addButton(withTitle: "Skip This Version")
            NSApp.activate(ignoringOtherApps: true)
            switch a.runModal() {
            case .alertFirstButtonReturn:  self.download(dmg, version: version)
            case .alertThirdButtonReturn:  UserDefaults.standard.set(version, forKey: self.skipKey)
            default: break
            }
        }
    }

    // MARK: Automatic install

    /// Don't yank the app out from under someone mid-use: wait until the
    /// notch is closed, nothing is being dragged/scrubbed and no window (setup,
    /// Settings, an alert) is open, then install.
    private func installWhenIdle(_ url: URL, version: String) {
        DispatchQueue.main.async {
            guard !self.waitingToInstall else { return }      // an earlier check is already waiting
            self.waitingToInstall = true
            self.installIfIdle(url, version: version)
        }
    }

    private func installIfIdle(_ url: URL, version: String) {
        guard Prefs.shared.autoUpdate else { waitingToInstall = false; return }     // switched off meanwhile
        let s = NotchState.shared
        let windowOpen = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
        if s.expanded || s.interacting || s.fileDragArmed || s.hud != nil || s.toast != nil
            || windowOpen || !Prefs.shared.onboarded {
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { self.installIfIdle(url, version: version) }
            return
        }
        waitingToInstall = false
        NSLog("MyNotch auto-updating to \(version)")
        download(url, version: version, interactive: false)
    }

    // MARK: Download + install

    /// Failures only become a modal alert when the user asked for this
    /// update; an automatic one fails quietly (logged) and retries later.
    private func fail(_ title: String, _ body: String, interactive: Bool) {
        NSLog("MyNotch update: \(title) — \(body)")
        if interactive { alert(title, body) }
    }

    /// Why this copy can't replace itself, or nil. Checked before downloading.
    static var installBlocker: String? {
        let path = Bundle.main.bundlePath, fm = FileManager.default
        let writable = fm.isWritableFile(atPath: (path as NSString).deletingLastPathComponent) && fm.isWritableFile(atPath: path)
        // Opened straight from the disk image, or run by macOS from a
        // temporary read-only copy ("translocated") because it was never moved.
        if path.contains("/AppTranslocation/") || (path.hasPrefix("/Volumes/") && !writable) {
            return "Move My Notch to your Applications folder, open it from there, then try again."
        }
        if !writable {
            return "This account isn't allowed to replace My Notch. Download the new version from github.com/\(repo)/releases."
        }
        return nil
    }

    private func download(_ url: URL, version: String, interactive: Bool = true) {
        if let why = Self.installBlocker { fail("Can't update this copy", why, interactive: interactive); return }
        URLSession.shared.downloadTask(with: url) { [weak self] tmp, _, error in
            guard let self else { return }
            guard let tmp else {
                self.fail("Download failed", error?.localizedDescription ?? "Couldn't download the update.", interactive: interactive)
                return
            }
            // Move off the URLSession temp path before it's reaped.
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("MyNotch-\(version).dmg")
            try? FileManager.default.removeItem(at: dest)
            do { try FileManager.default.moveItem(at: tmp, to: dest) }
            catch { self.fail("Download failed", error.localizedDescription, interactive: interactive); return }
            // Verify the image BEFORE quitting to install it: a truncated or
            // corrupt download used to make the install script bail out after
            // the app had already quit — and nothing relaunched it.
            let verify = Process()
            verify.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            verify.arguments = ["verify", "-quiet", dest.path]
            do { try verify.run(); verify.waitUntilExit() } catch {}
            guard verify.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: dest)
                self.fail("Update download was damaged", "It will be retried later.", interactive: interactive)
                return
            }
            self.install(dmg: dest, version: version, interactive: interactive)
        }.resume()
    }

    /// Hands the swap to a detached script: we can't replace our own bundle
    /// while running, so the script waits for us to quit, copies, and reopens.
    private func install(dmg: URL, version: String, interactive: Bool = true) {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("mynotch-update.sh")
        do {
            try Self.swapScript.write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        } catch {
            fail("Update failed", error.localizedDescription, interactive: interactive); return
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [path.path, dmg.path, Bundle.main.bundlePath]
        do { try task.run() } catch {
            fail("Update failed", error.localizedDescription, interactive: interactive); return
        }
        UserDefaults.standard.set(version, forKey: attemptedKey)
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    /// $1 = the .dmg, $2 = the installed app.
    static let swapScript = #"""
    #!/bin/bash
    # No `set -e`: any failure must still reach the relaunch below. The
    # EXIT trap guarantees the app comes back whatever happens.
    DMG="$1"
    APP="$2"
    MOUNT=$(mktemp -d /tmp/mynotch-update-XXXXXX)
    trap 'hdiutil detach "$MOUNT" -quiet 2>/dev/null; open "$APP"' EXIT

    # Wait for the running copy to actually exit (max ~10s).
    for _ in $(seq 1 50); do
      pgrep -f "$APP/Contents/MacOS/" >/dev/null || break
      sleep 0.2
    done

    hdiutil attach "$DMG" -nobrowse -quiet -mountpoint "$MOUNT"
    NEW=$(find "$MOUNT" -maxdepth 1 -name "*.app" -print -quit)
    # Only ever swap in a build that's intact AND signed by our own
    # Developer ID team — updates can install without anyone clicking.
    if [ -n "$NEW" ] && ! { codesign --verify --deep --strict "$NEW" 2>/dev/null          && codesign -dv "$NEW" 2>&1 | grep -q "TeamIdentifier=CH6CSBA54G"; }; then
      NEW=""
    fi
    if [ -n "$NEW" ]; then
      # Copy next to it first, then trade places by renaming: whatever step
      # fails, a complete working app is still there under the old name.
      rm -rf "$APP.new" "$APP.old"
      if cp -R "$NEW" "$APP.new" && mv "$APP" "$APP.old"; then
        if mv "$APP.new" "$APP"; then
          rm -rf "$APP.old"
          xattr -dr com.apple.quarantine "$APP" 2>/dev/null
        else
          mv "$APP.old" "$APP"
        fi
      fi
      rm -rf "$APP.new"
    fi
    hdiutil detach "$MOUNT" -quiet
    rmdir "$MOUNT" 2>/dev/null
    rm -f "$DMG"

    """#
}
