import Foundation

// MARK: - Claude Code / Codex "finished" pop-ups
//
// Both tools can run a program when they finish: Claude Code a "Stop" hook
// (~/.claude/settings.json), Codex a `notify` program (~/.codex/config.toml).
// My Notch ships those programs. "Set Up" (Settings) installs them once, with
// a backup of each config it touches; after that, every launch refreshes the
// scripts in place, so updates (like the 5-hour usage line) reach everyone.
//
// The scripts use only what every Mac has (bash, plutil, curl, osascript) —
// no jq or python, which older/fresh Macs may lack.

enum HookInstaller {
    private static let home = NSHomeDirectory()
    static let claudeScript = home + "/.claude/hooks/notch-done.sh"
    static let codexScript  = home + "/.codex/hooks/notch-done.sh"
    private static let claudeSettings = home + "/.claude/settings.json"
    private static let codexConfig    = home + "/.codex/config.toml"
    private static let codexPrevious  = home + "/.codex/hooks/notch-previous-notify.sh"

    static var codexPresent: Bool { FileManager.default.fileExists(atPath: home + "/.codex") }
    static var claudePresent: Bool { FileManager.default.fileExists(atPath: home + "/.claude") }

    static var claudeInstalled: Bool {
        guard let d = FileManager.default.contents(atPath: claudeSettings),
              let s = String(data: d, encoding: .utf8) else { return false }
        return s.contains("notch-done.sh") && FileManager.default.fileExists(atPath: claudeScript)
    }

    static var codexInstalled: Bool {
        guard let s = try? String(contentsOfFile: codexConfig, encoding: .utf8) else { return false }
        return notifyLine(in: s)?.contains("notch-done.sh") == true && FileManager.default.fileExists(atPath: codexScript)
    }

    /// Everything that's on this Mac is hooked up.
    static var allInstalled: Bool {
        (!claudePresent || claudeInstalled) && (!codexPresent || codexInstalled) && (claudePresent || codexPresent)
    }

    /// Launch: keep already-installed scripts current. Never adds a hook the
    /// user hasn't set up.
    static func refreshInstalledScripts() {
        DispatchQueue.global(qos: .utility).async {
            if claudeInstalled { write(claudeHook, to: claudeScript) }
            if codexInstalled { write(codexHook, to: codexScript) }
        }
    }

    /// Settings → Set Up. Returns a short message for the UI.
    @discardableResult
    static func install() -> String {
        guard claudePresent || codexPresent else { return "Claude Code and Codex weren't found on this Mac." }
        var done: [String] = [], failed: [String] = []
        if claudePresent {
            write(claudeHook, to: claudeScript)
            if !claudeInstalled { addClaudeStopHook() }
            if claudeInstalled { done.append("Claude Code") }
            else { failed.append("Couldn't add to ~/.claude/settings.json (is it valid JSON?). Nothing in it was changed.") }
        }
        if codexPresent {
            write(codexHook, to: codexScript)
            if !codexInstalled { setCodexNotify() }
            if codexInstalled { done.append("Codex") }
            else { failed.append("My Notch can't safely edit ~/.codex/config.toml, so it wasn't changed. To connect Codex, set this in it: \(codexNotifyLine)") }
        }
        return ((done.isEmpty ? [] : ["Connected: " + done.joined(separator: " and ") + "."]) + failed).joined(separator: " ")
    }

    // MARK: Config edits (each backed up first)

    private static func addClaudeStopHook() {
        let fm = FileManager.default
        var root: [String: Any] = [:]
        if fm.fileExists(atPath: claudeSettings) {
            guard let d = fm.contents(atPath: claudeSettings),
                  let parsed = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }  // never clobber a file we can't read
            root = parsed
        }
        // Same for a hooks section in a shape we don't know.
        guard root["hooks"] == nil || root["hooks"] is [String: Any] else { return }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        guard hooks["Stop"] == nil || hooks["Stop"] is [Any] else { return }
        var stop = hooks["Stop"] as? [Any] ?? []
        stop.append(["hooks": [["type": "command", "command": "~/.claude/hooks/notch-done.sh",
                                "timeout": 10, "async": true]]])
        hooks["Stop"] = stop
        root["hooks"] = hooks
        guard let out = try? JSONSerialization.data(withJSONObject: root,
                                                    options: [.prettyPrinted, .withoutEscapingSlashes]) else { return }
        backUp(claudeSettings)
        try? out.write(to: realFile(claudeSettings), options: .atomic)
    }

    /// Codex allows ONE notify program. If another one is set, keep it working:
    /// it's saved as notch-previous-notify.sh and our script runs it first.
    private static func setCodexNotify() {
        var text = ""
        if FileManager.default.fileExists(atPath: codexConfig) {
            guard let t = try? String(contentsOfFile: codexConfig, encoding: .utf8) else { return }   // never clobber a file we can't read
            text = t
        }
        guard let edit = settingNotify(in: text) else { return }
        if !edit.previous.isEmpty {
            let quoted = edit.previous.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
            write("#!/bin/bash\n# The notify program Codex had before My Notch; My Notch's hook runs it first.\nexec \(quoted) \"$@\"\n",
                  to: codexPrevious)
        }
        backUp(codexConfig)
        try? edit.text.write(to: realFile(codexConfig), atomically: true, encoding: .utf8)
    }

    private static var codexNotifyLine: String { "notify = [\"\(codexScript)\"]" }

    /// The config with our notify line in it, and the program that was there
    /// before (empty = none). nil = there is one, but not on a single line we
    /// fully understand (spread over several lines, a comment, '…' strings):
    /// a wrong edit would stop Codex from starting, so leave the file alone.
    static func settingNotify(in toml: String) -> (text: String, previous: [String])? {
        var lines = toml.components(separatedBy: "\n")
        guard lines.contains(where: isNotify) else {
            // The very top is always outside every [table] and array.
            return ((toml.isEmpty ? [codexNotifyLine, ""] : [codexNotifyLine] + lines).joined(separator: "\n"), [])
        }
        // With multi-line strings around, a "notify =" line might be just text.
        guard !toml.contains("\"\"\""), !toml.contains("\u{27}\u{27}\u{27}") else { return nil }
        guard let i = topLevelNotify(lines) else {      // only inside a [table]: not Codex's setting
            return (([codexNotifyLine] + lines).joined(separator: "\n"), [])
        }
        guard let args = parseTomlStringArray(lines[i]) else { return nil }
        lines[i] = codexNotifyLine
        return (lines.joined(separator: "\n"), args)
    }

    private static func isNotify(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("notify") && t.dropFirst(6).trimmingCharacters(in: .whitespaces).hasPrefix("=")
    }

    /// The `notify = [...]` line before any [table]. A line inside a multi-line
    /// array can start with "[" too, so a table's name has to start with a letter.
    private static func topLevelNotify(_ lines: [String]) -> Int? {
        for (i, line) in lines.enumerated() {
            if line.range(of: #"^\s*\[\[?\s*(?!(true|false)\b)[A-Za-z_]"#, options: .regularExpression) != nil { return nil }
            if isNotify(line) { return i }
        }
        return nil
    }

    private static func notifyLine(in toml: String) -> String? {
        let lines = toml.components(separatedBy: "\n")
        return topLevelNotify(lines).map { lines[$0] }
    }

    /// `notify = ["a", "b\"c"]` → ["a", "b\"c"]. TOML basic strings are
    /// JSON-compatible for what Codex writes, so parse the array as JSON.
    private static func parseTomlStringArray(_ line: String) -> [String]? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let rhs = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        guard let d = rhs.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String]
    }

    private static func backUp(_ path: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return }
        try? fm.removeItem(atPath: path + ".bak-mynotch")
        try? fm.copyItem(at: realFile(path), to: URL(fileURLWithPath: path + ".bak-mynotch"))
    }

    /// Follows a symlink (dotfiles setups): an atomic write to the link itself
    /// would replace it with a plain file.
    private static func realFile(_ path: String) -> URL {
        URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }

    private static func write(_ script: String, to path: String) {
        let fm = FileManager.default
        if let cur = try? String(contentsOfFile: path, encoding: .utf8), cur == script { return }
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? script.write(to: realFile(path), atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    // MARK: The scripts

    static let claudeHook = #"""
    #!/bin/bash
    # My Notch hook (Claude Code "Stop"). Installed and kept up to date by My Notch.
    # Pops "Claude finished · <project>" out of the notch with how much of the
    # 5-hour limit is used — the same number the Claude app shows.
    INPUT=$(cat)
    [ "$(defaults read com.sammittman.mynotch prefClaudePopups 2>/dev/null)" = "0" ] && exit 0

    # Usage: Claude Code's own login (keychain, or the credentials file on some
    # setups), sent only to Anthropic's usage endpoint — what /usage reads.
    CREDS=$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null)
    [ -z "$CREDS" ] && [ -f "$HOME/.claude/.credentials.json" ] && CREDS=$(cat "$HOME/.claude/.credentials.json")
    TOKEN=$(printf '%s' "$CREDS" | plutil -extract claudeAiOauth.accessToken raw -o - - 2>/dev/null)
    USAGE=""
    [ -n "$TOKEN" ] && USAGE=$(curl -s -m 3 https://api.anthropic.com/api/oauth/usage \
        -H "Authorization: Bearer $TOKEN" -H "anthropic-beta: oauth-2025-04-20" 2>/dev/null)

    OUT=$(/usr/bin/osascript -l JavaScript - "$INPUT" "$USAGE" "$HOME" <<'JS'
    function run(argv) {
      var cwd = ""; try { cwd = JSON.parse(argv[0]).cwd || "" } catch (e) {}
      var home = argv[2], name = (cwd || home).replace(/\/+$/, "").split("/").pop()
      if ((cwd || home).replace(/\/+$/, "") === home) name = "Home"
      var msg = "Conversation finished"
      try {
        var f = JSON.parse(argv[1]).five_hour
        var used = Math.min(100, Math.max(0, Math.round(f.utilization)))
        var mins = Math.floor((new Date(f.resets_at.replace(/(\.\d{3})\d+/, "$1")) - new Date()) / 60000)
        msg = used + "% of 5-hr used"
        if (mins > 0) msg += " · resets in " + (mins >= 60 ? Math.floor(mins / 60) + "h " + (mins % 60) + "m" : mins + "m")
      } catch (e) {}
      return "Claude finished · " + name + "\n" + msg
    }
    JS
    )
    TITLE=$(printf '%s\n' "$OUT" | sed -n 1p); MSG=$(printf '%s\n' "$OUT" | sed -n 2p)
    enc() { /usr/bin/osascript -l JavaScript -e 'function run(a){return encodeURIComponent(a[0])}' "$1"; }

    if pgrep -xq MyNotch; then
      /usr/bin/open -g "mynotch://notify?title=$(enc "$TITLE")&subtitle=$(enc "$MSG")&icon=claude&sound=Ping&source=claude"
    else
      /usr/bin/afplay /System/Library/Sounds/Ping.aiff &
      # As arguments, never pasted into the script: a folder's name must not run as code.
      /usr/bin/osascript -e 'on run a' -e 'display notification (item 2 of a) with title (item 1 of a)' -e 'end run' "$TITLE" "$MSG" >/dev/null 2>&1
    fi
    exit 0

    """#

    static let codexHook = #"""
    #!/bin/bash
    # My Notch hook (Codex "notify"). Installed and kept up to date by My Notch.
    # Codex passes the event JSON as the last argument. Pops "Codex finished ·
    # <project>" out of the notch with how much of the 5-hour limit is left.
    PREV="$HOME/.codex/hooks/notch-previous-notify.sh"
    [ -x "$PREV" ] && "$PREV" "$@" >/dev/null 2>&1 &     # the notify program Codex had before

    JSON="${@: -1}"
    [ "$(defaults read com.sammittman.mynotch prefCodexPopups 2>/dev/null)" = "0" ] && exit 0

    # Codex logs its rate limits into the session file after every turn.
    LATEST=$(ls -t "$HOME"/.codex/sessions/*/*/*/*.jsonl 2>/dev/null | head -1)
    LIMITS=""
    [ -n "$LATEST" ] && LIMITS=$(tail -c 400000 "$LATEST" | grep '"rate_limits"' | tail -1)

    OUT=$(/usr/bin/osascript -l JavaScript - "$JSON" "$LIMITS" "$HOME" <<'JS'
    function find(o) {
      if (!o || typeof o !== "object") return null
      if (o.rate_limits && typeof o.rate_limits === "object") return o.rate_limits
      for (var k in o) { var r = find(o[k]); if (r) return r }
      return null
    }
    function run(argv) {
      var ev = {}; try { ev = JSON.parse(argv[0]) } catch (e) {}
      if (ev.type && ev.type !== "agent-turn-complete") return ""
      var home = argv[2], cwd = (ev.cwd || "").replace(/\/+$/, "")
      var name = cwd === home ? "Home" : cwd.split("/").pop()
      var msg = "Turn finished"
      try {
        var rl = find(JSON.parse(argv[1]))
        var w = [rl.primary, rl.secondary].filter(function (x) { return x && x.window_minutes === 300 })[0]
        if (w) {
          var mins = Math.floor((w.resets_at * 1000 - Date.now()) / 60000)
          if (mins <= 0) msg = "100% of 5-hr left"
          else msg = Math.max(0, 100 - Math.round(w.used_percent)) + "% of 5-hr left · resets in " +
                     (mins >= 60 ? Math.floor(mins / 60) + "h " + (mins % 60) + "m" : mins + "m")
        }
      } catch (e) {}
      return "Codex finished" + (name ? " · " + name : "") + "\n" + msg
    }
    JS
    )
    [ -z "$OUT" ] && exit 0
    TITLE=$(printf '%s\n' "$OUT" | sed -n 1p); MSG=$(printf '%s\n' "$OUT" | sed -n 2p)
    enc() { /usr/bin/osascript -l JavaScript -e 'function run(a){return encodeURIComponent(a[0])}' "$1"; }

    if pgrep -xq MyNotch; then
      /usr/bin/open -g "mynotch://notify?title=$(enc "$TITLE")&subtitle=$(enc "$MSG")&icon=app:$(enc /Applications/Codex.app)&sound=Ping&source=codex"
    else
      /usr/bin/afplay /System/Library/Sounds/Ping.aiff &
      # As arguments, never pasted into the script: a folder's name must not run as code.
      /usr/bin/osascript -e 'on run a' -e 'display notification (item 2 of a) with title (item 1 of a)' -e 'end run' "$TITLE" "$MSG" >/dev/null 2>&1
    fi
    exit 0

    """#
}
