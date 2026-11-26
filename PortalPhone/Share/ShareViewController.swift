import UIKit
import SwiftUI
import UniformTypeIdentifiers

/// "Send to Mac" in any app's share sheet: the shared things appear as the
/// same card stack as in Portal, and a flick to the left sends them all —
/// without ever opening the Portal app.
final class ShareViewController: UIViewController {
    private let client = PortalClient()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let root = ShareView(client: client,
                             load: { [weak self] in await self?.loadItems() ?? [] },
                             done: { [weak self] in self?.finish() })
            .preferredColorScheme(.dark)
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.backgroundColor = .black
        view.addSubview(host.view)
        host.didMove(toParent: self)
        client.start()
    }

    private func finish() {
        client.stop()
        extensionContext?.completeRequest(returningItems: nil)
    }

    /// Everything the host app shared: files, photos, videos, links, text.
    private func loadItems() async -> [PortalItem] {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        var out: [PortalItem] = []
        for p in providers {
            if let it = await Self.item(from: p) { out.append(it) }
        }
        return out
    }

    private static func item(from p: NSItemProvider) async -> PortalItem? {
        // Real files first (photos, videos, documents) so they go full quality.
        for type in [UTType.movie, .image, .pdf, .data] where p.hasItemConformingToTypeIdentifier(type.identifier) {
            if let url = await copyFile(p, type: type) {
                let ut = UTType(filenameExtension: url.pathExtension)
                let kind: PortalItem.Kind = ut?.conforms(to: .image) == true ? .image
                    : ut?.conforms(to: .movie) == true ? .video : .file
                return await Loader.item(for: url, kind: kind)
            }
        }
        // Links and plain text land on the Mac's clipboard.
        if p.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let url = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL {
            return PortalItem(kind: .text, name: "Link", payload: .text(url.absoluteString))
        }
        if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let s = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
            return PortalItem(kind: .text, name: "Text", payload: .text(s))
        }
        return nil
    }

    private static func copyFile(_ p: NSItemProvider, type: UTType) async -> URL? {
        await withCheckedContinuation { cont in
            _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                // The file only exists inside this callback: copy it out now.
                cont.resume(returning: url.flatMap { try? Loader.copyToTemp($0) })
            }
        }
    }
}

// MARK: - The sheet

private struct ShareView: View {
    @ObservedObject var client: PortalClient
    let load: () async -> [PortalItem]
    let done: () -> Void

    @State private var items: [PortalItem] = []
    @State private var loading = true
    @State private var drag: CGSize = .zero
    @State private var flying = false
    @State private var sent = 0
    @State private var landed = false
    @State private var code = ""
    private var style: String { SharedStore.get("landingStyle") ?? "rainbow" }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 14) {
                HStack {
                    Button("Cancel") { cancel() }
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    status
                    Spacer()
                    Color.clear.frame(width: 56, height: 1)
                }
                .padding(.horizontal, 18).padding(.top, 14)

                ZStack {
                    if loading {
                        ProgressView().tint(.white)
                    } else if landed {
                        VStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(.green)
                            Text(sent > 1 ? "\(sent) landed on your Mac" : "Landed on your Mac")
                                .font(.system(size: 18, weight: .semibold))
                        }
                        .transition(.scale.combined(with: .opacity))
                    } else if let top = items.first {
                        ForEach(Array(items.dropFirst().prefix(2).enumerated().reversed()), id: \.element.id) { i, it in
                            BackCard()
                                .scaleEffect(1 - 0.05 * CGFloat(i + 1))
                                .offset(y: 14 * CGFloat(i + 1))
                                .opacity(flying ? 0 : 0.9)
                        }
                        CardView(item: top, progress: client.sending ? client.progress : nil)
                            .rotationEffect(.degrees(Double(drag.width / 18)), anchor: .bottom)
                            .offset(x: drag.width, y: drag.height * 0.3)
                            .gesture(flick(width: geo.size.width))
                    } else {
                        Text("Nothing here can be sent.").foregroundStyle(.white.opacity(0.5))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !items.isEmpty && !landed {
                    Text(items.count > 1 ? "Flick left to send all \(items.count)" : "Flick left to send")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                        .padding(.bottom, 18)
                }
            }
            .foregroundStyle(.white)
        }
        .background(Color.black)
        .task {
            items = await load()
            loading = false
        }
        .sheet(isPresented: pairing) {
            VStack(spacing: 18) {
                Text("Pair with your Mac").font(.system(size: 22, weight: .bold)).padding(.top, 30)
                Text("Enter the 4-digit code showing in the notch.").foregroundStyle(.secondary)
                CodeField(code: $code) { client.submitCode($0); code = "" }
                Spacer()
            }
            .presentationDetents([.medium])
        }
    }

    private var pairing: Binding<Bool> {
        Binding(get: { if case .needsCode = client.status { return true }
                       if case .wrongCode = client.status { return true }; return false },
                set: { _ in })
    }

    private var status: some View {
        HStack(spacing: 6) {
            Circle().fill(client.isReady ? Color.green : Color.orange).frame(width: 7, height: 7)
            Text(client.isReady ? macName : "Looking for your Mac…")
                .font(.system(size: 14, weight: .semibold)).lineLimit(1)
        }
    }

    private var macName: String { if case .ready(let n) = client.status { return n }; return "Mac" }

    private func flick(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { v in
                guard !flying else { return }
                drag = CGSize(width: v.translation.width < 0 ? v.translation.width : v.translation.width * 0.25,
                              height: v.translation.height)
                client.beginCarry(items.first, count: items.count, style: style)
                client.approach(Double(max(0, min(1, -drag.width / (width * 0.55)))))
            }
            .onEnded { v in
                guard !flying else { return }
                let thrown = v.predictedEndTranslation.width < -width * 0.6 || v.translation.width < -width * 0.38
                if thrown && client.isReady { send(width: width) }
                else {
                    if thrown { Haptic.error() }
                    client.approach(0)
                    client.cancelCarry()
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.7)) { drag = .zero }
                }
            }
    }

    private func send(width: CGFloat) {
        flying = true
        Haptic.rigid()
        withAnimation(.easeIn(duration: 0.2)) { drag = CGSize(width: -width * 1.5, height: drag.height - 40) }
        Task {
            let all = items
            sent = await client.sendAll(all, style: style)
            let ok = sent == all.count
            all.prefix(sent).forEach(Loader.cleanUp)
            if ok {
                Haptic.success()
                withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) { landed = true }
                try? await Task.sleep(nanoseconds: 900_000_000)
                done()
            } else {
                Haptic.error()
                withAnimation(.spring(response: 0.5, dampingFraction: 0.68)) {
                    items.removeFirst(min(sent, items.count)); drag = .zero
                }
                flying = false
            }
        }
    }

    private func cancel() {
        items.forEach(Loader.cleanUp)
        done()
    }
}
