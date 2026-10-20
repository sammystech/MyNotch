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
        var done: [String] = []
        if claudePresent {
            write(claudeHook, to: claudeScript)
            if !claudeInstalled { addClaudeStopHook() }
            if claudeInstalled { done.append("Claude Code") }
        }
        if codexPresent {
            write(codexHook, to: codexScript)
            if !codexInstalled { setCodexNotify() }
            if codexInstalled { done.append("Codex") }
        }
        return done.isEmpty ? "Claude Code and Codex weren't found on this Mac."
                            : "Connected: " + done.joined(separator: " and ")
    }

    // MARK: Config edits (each backed up first)

    private static func addClaudeStopHook() {
        let fm = FileManager.default
        var root: [String: Any] = [:]
        if let d = fm.contents(atPath: claudeSettings) {
            guard let parsed = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }  // never clobber a file we can't read
            root = parsed
            try? fm.removeItem(atPath: claudeSettings + ".bak-mynotch")
            try? fm.copyItem(atPath: claudeSettings, toPath: claudeSettings + ".bak-mynotch")
        }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        var stop = hooks["Stop"] as? [Any] ?? []
        stop.append(["hooks": [["type": "command", "command": "~/.claude/hooks/notch-done.sh",
                                "timeout": 10, "async": true]]])
        hooks["Stop"] = stop
        root["hooks"] = hooks
        guard let out = try? JSONSerialization.data(withJSONObject: root,
                                                    options: [.prettyPrinted, .withoutEscapingSlashes]) else { return }
        try? fm.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        try? out.write(to: URL(fileURLWithPath: claudeSettings), options: .atomic)
    }

    /// Codex allows ONE notify program. If another one is set, keep it working:
    /// it's saved as notch-previous-notify.sh and our script runs it first.
    private static func setCodexNotify() {
        let fm = FileManager.default
        var text = (try? String(contentsOfFile: codexConfig, encoding: .utf8)) ?? ""
        if fm.fileExists(atPath: codexConfig) {
            try? fm.removeItem(atPath: codexConfig + ".bak-mynotch")
            try? fm.copyItem(atPath: codexConfig, toPath: codexConfig + ".bak-mynotch")
        }
        let ours = "notify = [\"\(codexScript)\"]"
        var lines = text.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { isTopLevelNotify($0) }) {
            if let args = parseTomlStringArray(lines[i]), !args.isEmpty {
                let quoted = args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
                write("#!/bin/bash\n# The notify program Codex had before My Notch; My Notch's hook runs it first.\nexec \(quoted) \"$@\"\n",
                      to: codexPrevious)
            }
            lines[i] = ours
        } else {
            // Top-level keys must come before the first [table].
            let at = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[") }) ?? lines.count
            lines.insert(ours, at: at)
        }
        text = lines.joined(separator: "\n")
        try? fm.createDirectory(atPath: home + "/.codex", withIntermediateDirectories: true)
        try? text.write(toFile: codexConfig, atomically: true, encoding: .utf8)
    }

    private static func isTopLevelNotify(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("notify") && t.dropFirst(6).trimmingCharacters(in: .whitespaces).hasPrefix("=")
    }

    /// The top-level `notify = [...]` line (before any [table]).
    private static func notifyLine(in toml: String) -> String? {
        for line in toml.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("[") { return nil }
            if isTopLevelNotify(line) { return line }
        }
        return nil
    }

    /// `notify = ["a", "b\"c"]` → ["a", "b\"c"]. TOML basic strings are
    /// JSON-compatible for what Codex writes, so parse the array as JSON.
    private static func parseTomlStringArray(_ line: String) -> [String]? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let rhs = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        guard let d = rhs.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String]
    }

    private static func write(_ script: String, to path: String) {
        let fm = FileManager.default
        if let cur = try? String(contentsOfFile: path, encoding: .utf8), cur == script { return }
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? script.write(toFile: path, atomically: true, encoding: .utf8)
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
      /usr/bin/osascript -e "display notification \"$MSG\" with title \"$TITLE\"" >/dev/null 2>&1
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
      /usr/bin/osascript -e "display notification \"$MSG\" with title \"$TITLE\"" >/dev/null 2>&1
    fi
    exit 0

    """#
}
