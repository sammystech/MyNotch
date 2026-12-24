import SwiftUI
import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

// MARK: - Model

struct ShelfItem: Identifiable, Equatable {
    let id = UUID()
    var url: URL
    var bookmark: Data?         // finds the file again after a move or rename
    var name: String { url.lastPathComponent }
    static func == (a: ShelfItem, b: ShelfItem) -> Bool { a.id == b.id && a.url == b.url }
}

/// What gets saved per tray file, and how it's found again.
struct ShelfRecord: Equatable {
    var path: String
    var bookmark: Data?

    enum Found: Equatable {
        case here(URL)
        case away           // on a drive that isn't mounted right now
        case gone           // deleted, or in the Trash
    }

    /// Can block on a slow disk; never mounts anything or shows UI.
    func find() -> Found {
        if FileManager.default.fileExists(atPath: path) { return .here(URL(fileURLWithPath: path)) }
        var stale = false
        if let bookmark,
           let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale),
           !url.pathComponents.contains(".Trash"), !url.pathComponents.contains(".Trashes"),
           FileManager.default.fileExists(atPath: url.path) { return .here(url) }
        return Self.volumeMissing(path) ? .away : .gone
    }

    /// /Volumes/<name>/… with nothing mounted there.
    static func volumeMissing(_ path: String) -> Bool {
        let c = URL(fileURLWithPath: path).pathComponents       // "/", "Volumes", name, …
        guard c.count > 2, c[1] == "Volumes" else { return false }
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []
        return !mounted.contains { $0.path == "/Volumes/" + c[2] }
    }

    // UserDefaults form. `shelfPaths` (plain paths) is what older versions saved.
    static let key = "shelfItems", oldKey = "shelfPaths"

    static func load(_ d: UserDefaults) -> [ShelfRecord] {
        if let saved = d.array(forKey: key) as? [[String: Any]] {
            return saved.compactMap { r in
                (r["path"] as? String).map { ShelfRecord(path: $0, bookmark: r["bookmark"] as? Data) }
            }
        }
        return (d.stringArray(forKey: oldKey) ?? []).map { ShelfRecord(path: $0, bookmark: nil) }
    }

    static func save(_ records: [ShelfRecord], _ d: UserDefaults) {
        d.set(records.map { r -> [String: Any] in
            var o: [String: Any] = ["path": r.path]
            o["bookmark"] = r.bookmark
            return o
        }, forKey: key)
        d.removeObject(forKey: oldKey)
    }
}

// MARK: - Controller

/// Holds files dropped on the notch. The panel lives on every Space
/// (canJoinAllSpaces), so you can drop here, switch desktops, and drag back out.
final class ShelfController: ObservableObject {
    static let shared = ShelfController()

    @Published private(set) var items: [ShelfItem] = []
    @Published private(set) var thumbs: [UUID: NSImage] = [:]
    @Published var landed: UUID?          // most recent arrival, for the drop pop

    /// Files just cleared, kept for a few seconds so "Undo" can bring them back.
    @Published private(set) var cleared: [ShelfItem] = []
    private var clearedWork: DispatchWorkItem?
    /// Saved files still being looked up by `restore()`; always saved along
    /// with `items`, so nothing is lost if the tray changes meanwhile.
    private var unrestored: [ShelfRecord] = []
    private var mountObserver: NSObjectProtocol?

    /// Where files dragged in as promises (Mail, Photos, browsers) are written.
    /// Files here that no longer have a tray item are deleted at the next launch.
    static let promiseDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MyNotch/Dropped", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    init() {
        restore()
        // A drive came back: its files get their pictures (and new places) again.
        mountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            for item in self.items where item.url.path.hasPrefix("/Volumes/") { self.loadThumb(for: item) }
        }
    }

    /// Springs, or short fades with Reduce Motion on.
    private static func motion(_ a: Animation) -> Animation { NotchMotion.reduced ? .easeOut(duration: 0.15) : a }

    func add(_ urls: [URL]) {
        var new: [ShelfItem] = []
        for url in urls {
            // Skip exact duplicates already on the shelf.
            guard !items.contains(where: { $0.url == url }) else { continue }
            new.append(ShelfItem(url: url))
        }
        guard !new.isEmpty else { return }

        // Bouncy spring so files visibly "land" on the shelf.
        withAnimation(Self.motion(.spring(response: 0.34, dampingFraction: 0.6))) {
            items.append(contentsOf: new)
        }
        new.forEach(loadThumb)
        makeBookmarks(new)
        landed = new.last?.id
        persist()
        syncState()
        if Prefs.shared.haptics {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .default)
        }
        // Clear the "just landed" marker after the pop finishes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if self?.landed == new.last?.id { self?.landed = nil }
        }
    }

    /// Mirrors emptiness into NotchState — drives hover-to-open and panel height.
    private func syncState() {
        // While "Undo" is showing the panel keeps its size, so the button stays put.
        let has = !items.isEmpty || !cleared.isEmpty
        if NotchState.shared.shelfHasFiles != has {
            withAnimation(Self.motion(.spring(response: 0.34, dampingFraction: 0.8))) {
                NotchState.shared.shelfHasFiles = has
            }
        }
    }

    func remove(_ item: ShelfItem) {
        withAnimation(Self.motion(.spring(response: 0.3, dampingFraction: 0.75))) {
            items.removeAll { $0.id == item.id }
        }
        thumbs[item.id] = nil
        persist()
        syncState()
    }

    func clear() {
        cleared = items
        clearedWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.forgetCleared() }
        clearedWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: w)
        unrestored = []
        withAnimation(Self.motion(.spring(response: 0.3, dampingFraction: 0.75))) {
            items.removeAll()
        }
        thumbs.removeAll()
        persist()
        syncState()
    }

    func undoClear() {
        let back = cleared.filter { c in !items.contains { $0.url == c.url } }
        withAnimation(Self.motion(.spring(response: 0.34, dampingFraction: 0.6))) { items = back + items }
        back.forEach(loadThumb)
        clearedWork?.cancel()
        forgetCleared()
        persist()
    }

    private func forgetCleared() {
        cleared = []
        syncState()
    }

    /// The file's place right now: follows a move or rename in Finder. Falls
    /// back to the last known place when it can't be found.
    func locate(_ item: ShelfItem) -> URL {
        guard case .here(let url) = ShelfRecord(path: item.url.path, bookmark: item.bookmark).find(),
              url.path != item.url.path else { return item.url }
        if let i = items.firstIndex(where: { $0.id == item.id }) {
            items[i].url = url
            persist()
        }
        return url
    }

    var locatedURLs: [URL] { items.map(locate) }

    /// Hand files to AirDrop — the system share sheet takes it from there.
    func airDrop(_ urls: [URL]) {
        guard !urls.isEmpty, let svc = NSSharingService(named: .sendViaAirDrop) else { return }
        NSApp.activate(ignoringOtherApps: true)   // the AirDrop picker needs a key app
        svc.perform(withItems: urls)
    }

    func open(_ item: ShelfItem) { NSWorkspace.shared.open(locate(item)) }

    func revealInFinder(_ item: ShelfItem) {
        NSWorkspace.shared.activateFileViewerSelecting([locate(item)])
    }

    // MARK: Thumbnails

    private func loadThumb(for item: ShelfItem) {
        // Generic icon immediately so a tile never renders empty…
        let icon = NSWorkspace.shared.icon(forFile: item.url.path)
        icon.size = NSSize(width: 64, height: 64)
        thumbs[item.id] = icon

        // …then upgrade to a real QuickLook preview when one exists.
        let req = QLThumbnailGenerator.Request(
            fileAt: item.url, size: CGSize(width: 128, height: 128),
            scale: 2, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { [weak self] rep, _ in
            guard let rep else { return }
            let img = rep.nsImage
            DispatchQueue.main.async {
                guard let self, self.items.contains(where: { $0.id == item.id }) else { return }
                self.thumbs[item.id] = img
            }
        }
    }

    // MARK: Persistence (survives relaunch; drops anything since deleted)

    private func persist() {
        ShelfRecord.save(unrestored + items.map { ShelfRecord(path: $0.url.path, bookmark: $0.bookmark) }, .standard)
    }

    /// Bookmarks are made in the background: a slow disk can take a while.
    private func makeBookmarks(_ list: [ShelfItem]) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let made = list.compactMap { item in (try? item.url.bookmarkData()).map { (item.id, $0) } }
            guard !made.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                for (id, data) in made {
                    if let i = self.items.firstIndex(where: { $0.id == id }) { self.items[i].bookmark = data }
                    if let i = self.cleared.firstIndex(where: { $0.id == id }) { self.cleared[i].bookmark = data }
                }
                self.persist()
            }
        }
    }

    /// Existence checks run in the background: a saved path on a sleeping
    /// external disk or a dropped network share can block for seconds.
    private func restore() {
        let saved = ShelfRecord.load(.standard)
        unrestored = saved
        // Listed now, before anything new can be dropped in.
        let promised = (try? FileManager.default.contentsOfDirectory(at: Self.promiseDir, includingPropertiesForKeys: nil)) ?? []
        guard !saved.isEmpty else { syncState(); Self.sweep(promised, keep: []); return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let alive = saved.compactMap { r -> ShelfItem? in
                switch r.find() {
                case .here(let url): return ShelfItem(url: url, bookmark: r.bookmark)
                case .away: return ShelfItem(url: URL(fileURLWithPath: r.path), bookmark: r.bookmark)
                case .gone: return nil
                }
            }
            Self.sweep(promised, keep: alive.map(\.url))
            DispatchQueue.main.async {
                guard let self, !self.unrestored.isEmpty else { return }      // cleared meanwhile
                self.unrestored = []
                let back = alive.filter { a in !self.items.contains { $0.url.path == a.url.path } }
                self.items = back + self.items
                back.forEach(self.loadThumb)
                self.makeBookmarks(back.filter { $0.bookmark == nil })        // saved by an older version
                self.persist()
                self.syncState()
            }
        }
    }

    /// Deletes promised files (only ever from `promiseDir`) no tray item points to.
    private static func sweep(_ promised: [URL], keep: [URL]) {
        guard !promised.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for url in orphans(promised, keep: keep) { try? FileManager.default.removeItem(at: url) }
        }
    }

    static func orphans(_ promised: [URL], keep: [URL]) -> [URL] {
        let kept = keep.map { $0.resolvingSymlinksInPath().path }
        return promised.filter { p in
            let path = p.resolvingSymlinksInPath().path
            return !kept.contains { $0 == path || $0.hasPrefix(path + "/") }
        }
    }
}

// MARK: - Panel
//
// Modelled on NotchNook's Tray: two drop boxes side by side — AirDrop on the
// left, the Files Tray on the right. While a file is dragged over, the box
// under it lights up; files sit in a two-row grid of big icons with their
// names underneath, and hovering one reveals its remove button.

struct ShelfPanel: View {
    @ObservedObject var controller: ShelfController
    @ObservedObject private var state = NotchState.shared
    @ObservedObject private var portal = PortalSender.shared

    var body: some View {
        HStack(spacing: 8) {
            // Phones with Portal open stack under AirDrop, one drop box each.
            VStack(spacing: 6) {
                AirDropBox(controller: controller, compact: !portal.peers.isEmpty)
                ForEach(portal.peers) { PhoneBox(peer: $0, controller: controller) }
            }
            .frame(width: 92)
            TrayBox(controller: controller)
        }
        .padding(.vertical, 2)
        .background(Theme.panelFill)
    }
}

/// Shared chrome for both drop boxes: faint fill, dashed rim at rest, solid
/// bright rim + lift when a drag is over it.
private struct DropBox: ViewModifier {
    let dragging: Bool      // a file drag is over the panel
    let targeted: Bool      // …and over THIS box
    let dashed: Bool
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(shape.fill(Color.ink.opacity(targeted ? 0.1 : (dragging ? 0.05 : 0.035))))
            .overlay(
                shape.strokeBorder(
                    Color.ink.opacity(targeted ? 0.55 : (dragging ? 0.22 : 0.12)),
                    style: StrokeStyle(lineWidth: targeted ? 1.5 : 1,
                                       dash: (dashed && !targeted) ? [5, 4] : []))
            )
            .scaleEffect(targeted && !NotchMotion.reduced ? 1.03 : 1)
            .animation(NotchMotion.nudge, value: targeted)
            .animation(NotchMotion.nudge, value: dragging)
    }
}

private struct AirDropBox: View {
    @ObservedObject var controller: ShelfController
    var compact = false
    @ObservedObject private var state = NotchState.shared

    var body: some View {
        let targeted = state.dropTarget == .airdrop
        Button {
            // Click = AirDrop everything on the tray.
            controller.airDrop(controller.locatedURLs)
        } label: {
            VStack(spacing: compact ? 4 : 8) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [Color(red: 0.25, green: 0.62, blue: 1),
                                                      Color(red: 0.1, green: 0.42, blue: 0.95)],
                                             startPoint: .top, endPoint: .bottom))
                        .opacity(targeted ? 1 : 0.9)
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                }
                .frame(width: compact ? 28 : 38, height: compact ? 28 : 38)
                .shadow(color: Color.blue.opacity(targeted ? 0.6 : 0.25), radius: targeted ? 10 : 5)
                .scaleEffect(targeted ? 1.1 : 1)
                Text("AirDrop")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.ink.opacity(targeted ? 1 : 0.75))
            }
            .modifier(DropBox(dragging: state.dragActive, targeted: targeted, dashed: true))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(PressStyle(scale: 0.96))
        .disabled(controller.items.isEmpty && !state.dragActive)
        .help(controller.items.isEmpty ? "Drop files here to AirDrop them" : "AirDrop everything on the tray")
        // Publish where the box is so AppKit's drop handler can hit-test it.
        .background(GeometryReader { g in
            Color.clear
                .onAppear { state.airDropRect = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, f in state.airDropRect = f }
                .onDisappear { state.airDropRect = .zero }
        })
    }
}

/// A phone running Portal: drop files on it to send them there; click sends
/// everything on the tray.
private struct PhoneBox: View {
    let peer: PortalPeer
    @ObservedObject var controller: ShelfController
    @ObservedObject private var state = NotchState.shared
    @ObservedObject private var portal = PortalSender.shared

    var body: some View {
        let targeted = state.dropTarget == .phone(peer.id)
        let busy = portal.busy.contains(peer.id)
        Button {
            portal.send(controller.locatedURLs, to: peer)
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    Circle().fill(Color.ink.opacity(targeted ? 0.22 : 0.1))
                    Image(systemName: busy ? "arrow.up.circle" : "iphone")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.ink.opacity(targeted ? 1 : 0.85))
                }
                .frame(width: 28, height: 28)
                .scaleEffect(targeted ? 1.1 : 1)
                Text(peer.name)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.ink.opacity(targeted ? 1 : 0.75))
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 6)
            }
            .modifier(DropBox(dragging: state.dragActive, targeted: targeted, dashed: true))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(PressStyle(scale: 0.96))
        .disabled(controller.items.isEmpty && !state.dragActive)
        .help(controller.items.isEmpty ? "Drop files here to send them to \(peer.name)"
                                       : "Send everything on the tray to \(peer.name)")
        .background(GeometryReader { g in
            Color.clear
                .onAppear { state.phoneRects[peer.id] = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, f in state.phoneRects[peer.id] = f }
                .onDisappear { state.phoneRects[peer.id] = nil }
        })
    }
}

private struct TrayBox: View {
    @ObservedObject var controller: ShelfController
    @ObservedObject private var state = NotchState.shared

    var body: some View {
        let targeted = state.dropTarget == .tray || (state.dragActive && state.dropTarget == nil)
        ZStack {
            if controller.items.isEmpty && !controller.cleared.isEmpty {
                VStack(spacing: 0) {
                    Spacer()
                    footer
                }
            } else if controller.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: targeted ? "arrow.down.doc.fill" : "tray.fill")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundColor(.ink.opacity(targeted ? 0.95 : 0.4))
                        .scaleEffect(targeted ? 1.12 : 1)
                        .offset(y: targeted ? 3 : 0)
                    Text(targeted ? "Drop to add" : "Files Tray")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.ink.opacity(targeted ? 0.95 : 0.7))
                    if !targeted {
                        Text("Drag files here to keep them handy")
                            .font(.system(size: 9.5))
                            .foregroundColor(.ink.opacity(0.35))
                    }
                }
                .animation(NotchMotion.nudge, value: targeted)
            } else {
                VStack(spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHGrid(rows: rows, alignment: .top, spacing: 6) {
                            ForEach(controller.items) { item in
                                TrayFileView(item: item,
                                             thumb: controller.thumbs[item.id],
                                             controller: controller,
                                             justLanded: controller.landed == item.id)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                    }
                    footer
                }
            }
        }
        .modifier(DropBox(dragging: state.dragActive, targeted: targeted,
                          dashed: controller.items.isEmpty))
    }

    private var footer: some View {
        HStack {
            Text(controller.items.isEmpty ? "Tray cleared" : "^[\(controller.items.count) file](inflect: true)")
            Spacer()
            // Clearing swaps the button for "Undo" for a few seconds.
            if controller.cleared.isEmpty {
                Button("Clear All") { controller.clear() }
                    .buttonStyle(PressStyle(scale: 0.92))
            } else {
                Button("Undo") { controller.undoClear() }
                    .buttonStyle(PressStyle(scale: 0.92))
                    .accessibilityLabel("Undo clearing the tray")
            }
        }
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundColor(.ink.opacity(0.4))
        .padding(.horizontal, 12)
        .padding(.bottom, 7)
    }

    // Two rows once the tray is roomy (NotchNook's default grid height), one
    // in the compact panel.
    private var rows: [GridItem] {
        let n = state.shelfHasFiles && !state.extended ? 2 : (state.extended ? 3 : 1)
        return Array(repeating: GridItem(.fixed(TrayFileView.height), spacing: 4), count: n)
    }
}

// Hover state without @State (SwiftUI's @State is a macro — unavailable
// without Xcode's plugin host).
private final class HoverBox: ObservableObject { @Published var on = false }

private struct TrayFileView: View {
    static let height: CGFloat = 86
    let item: ShelfItem
    let thumb: NSImage?
    @ObservedObject var controller: ShelfController
    var justLanded: Bool = false
    @StateObject private var hover = HoverBox()
    @ObservedObject private var portal = PortalSender.shared

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumb {
                        Image(nsImage: thumb).resizable().interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .shadow(color: .black.opacity(0.45), radius: 3, y: 2)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 54, height: 54)
                .padding(4)

                if hover.on {
                    Button { controller.remove(item) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 7, weight: .heavy))
                            .foregroundColor(.white)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(Color(white: 0.2)))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.6))
                            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel("Remove \(item.name)")
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
            }
            Text(item.name)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundColor(.ink.opacity(0.85))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(width: 70, height: 24, alignment: .top)
                // The remove button only exists while the pointer is over the tile.
                .accessibilityAction(named: "Open") { controller.open(item) }
                .accessibilityAction(named: "Remove \(item.name)") { controller.remove(item) }
        }
        .frame(width: 76, height: Self.height)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.ink.opacity(hover.on ? 0.08 : 0))
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { h in
            withAnimation(NotchMotion.press) { hover.on = h }
        }
        // Lands with a spring pop, then settles.
        .scaleEffect(justLanded && !NotchMotion.reduced ? 1.14 : 1)
        .animation(.spring(response: 0.32, dampingFraction: 0.5), value: justLanded)
        .transition(NotchMotion.reduced ? .opacity : .asymmetric(
            insertion: .modifier(active: BloomModifier(progress: 0), identity: BloomModifier(progress: 1))
                .combined(with: .offset(y: -18)),
            removal: .scale(scale: 0.6).combined(with: .opacity)))
        // Drag back OUT to Finder, Mail, anywhere.
        .onDrag { NSItemProvider(contentsOf: controller.locate(item)) ?? NSItemProvider() }
        .onTapGesture(count: 2) { Haptics.confirm(); controller.open(item) }
        .contextMenu {
            Button("Open") { controller.open(item) }
            Button("Show in Finder") { controller.revealInFinder(item) }
            Button("AirDrop") { controller.airDrop([controller.locate(item)]) }
            ForEach(portal.peers) { peer in
                Button("Send to \(peer.name)") { portal.send([controller.locate(item)], to: peer) }
            }
            Divider()
            Button("Remove from Tray") { controller.remove(item) }
        }
        .help(item.url.path)
    }
}
