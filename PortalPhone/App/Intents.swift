import AppIntents
import UIKit
import UniformTypeIdentifiers

/// "Send to Mac" for Shortcuts, so it can live on the Action button or Back
/// Tap: e.g. "Get Latest Screenshot → Send to Mac". Runs without opening Portal.
struct SendToMacIntent: AppIntent {
    static var title: LocalizedStringResource = "Send to Mac"
    static var description = IntentDescription("Throws files or photos onto your computer with Portal.")
    static var openAppWhenRun = false

    @Parameter(title: "Files", supportedContentTypes: [.item])
    var files: [IntentFile]

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        var items: [PortalItem] = []
        for f in files {
            let name = f.filename.isEmpty ? "Portal" : f.filename
            let url = Loader.tempDir.appendingPathComponent(UUID().uuidString.prefix(6) + "-" + name)
            try f.data.write(to: url)
            let ut = UTType(filenameExtension: url.pathExtension)
            let kind: PortalItem.Kind = ut?.conforms(to: .image) == true ? .image
                : ut?.conforms(to: .movie) == true ? .video : .file
            items.append(await Loader.item(for: url, kind: kind))
        }
        let n = try await PortalOneShot.send(items)
        return .result(dialog: "\(n) sent to your Mac")
    }
}

/// Sends whatever text is on the iPhone clipboard to the Mac's clipboard.
struct SendClipboardIntent: AppIntent {
    static var title: LocalizedStringResource = "Send Clipboard to Mac"
    static var description = IntentDescription("Copies your phone's clipboard onto your computer.")
    static var openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let s = UIPasteboard.general.string, !s.isEmpty else {
            return .result(dialog: "The clipboard is empty")
        }
        _ = try await PortalOneShot.send([PortalItem(kind: .text, name: "Clipboard", payload: .text(s))])
        return .result(dialog: "Clipboard sent to your Mac")
    }
}

struct PortalShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SendToMacIntent(), phrases: ["Send to Mac with \(.applicationName)"],
                    shortTitle: "Send to Mac", systemImageName: "laptopcomputer.and.arrow.down")
        AppShortcut(intent: SendClipboardIntent(), phrases: ["Send my clipboard with \(.applicationName)"],
                    shortTitle: "Send Clipboard", systemImageName: "doc.on.clipboard")
    }
}

/// Connect, wait until paired-and-ready (or give up), send everything, close.
@MainActor
enum PortalOneShot {
    struct NotReady: LocalizedError {
        var errorDescription: String? { "Couldn't reach your Mac. Open Portal once to pair, and check My Notch is running." }
    }

    static func send(_ items: [PortalItem]) async throws -> Int {
        let client = PortalClient()
        client.start()
        defer { client.stop() }
        for _ in 0..<60 where !client.isReady {          // up to ~6 s to find and greet the Mac
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard client.isReady else { items.forEach(Loader.cleanUp); throw NotReady() }
        let style = SharedStore.get("landingStyle") ?? "rainbow"
        var n = 0
        for it in items {
            guard await client.send(it, style: style) else { break }
            Loader.cleanUp(it)
            n += 1
        }
        return n
    }
}
