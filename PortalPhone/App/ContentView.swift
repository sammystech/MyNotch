import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

@main
struct PortalApp: App {
    @StateObject private var client = PortalClient()
    @StateObject private var inbox = PortalInbox()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(client)
                .environmentObject(inbox)
                .preferredColorScheme(.dark)
                .onChange(of: phase) { _, p in
                    if p == .active { client.start(); inbox.start() }
                    else if p == .background { client.stop(); inbox.stop() }
                }
                .onAppear { client.start(); inbox.start() }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var client: PortalClient
    @EnvironmentObject private var inbox: PortalInbox
    @AppStorage("landingStyle") private var styleRaw = LandingStyle.rainbow.rawValue
    /// Deliver with real AirDrop (Apple's sheet, one tap on the Mac); My Notch
    /// on the Mac still plays the landing when the file arrives.
    @AppStorage("useAirDrop") private var useAirDrop = false
    private var style: LandingStyle { LandingStyle(rawValue: styleRaw) ?? .rainbow }
    // The share extension and Shortcuts read the style from the shared store.

    /// Everything picked, top card first. One flick sends the whole stack.
    @State private var items: [PortalItem] = []
    @State private var photoPicks: [PhotosPickerItem] = []
    @State private var sentCount = 0
    @State private var showFiles = false
    @State private var loading = false

    // Card physics
    @State private var drag: CGSize = .zero
    @State private var flying = false
    @State private var landed = false
    @State private var shake: CGFloat = 0
    @State private var code = ""
    @State private var pairDismissed = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                edgeGlow(width: geo.size.width)
                VStack(spacing: 0) {
                    statusBar
                        .padding(.top, 8)
                    Spacer(minLength: 12)
                    stage(width: geo.size.width)
                        .frame(height: geo.size.height * 0.52)
                    Spacer(minLength: 12)
                    styles
                    sources
                        .padding(.top, 18)
                        .padding(.bottom, 8)
                }
                .padding(.horizontal, 20)
                if landed { landedBadge.transition(.scale(scale: 0.6).combined(with: .opacity)) }
                if let a = inbox.arrival {
                    ArrivalView(arrival: a, height: geo.size.height * 0.46)
                        .id(a.id)
                        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                                removal: .move(edge: .top).combined(with: .opacity)))
                        .zIndex(10)
                }
            }
            .animation(.spring(response: 0.55, dampingFraction: 0.7), value: inbox.arrival?.id)
        }
        // A sheet covers the root, so the code shows from whichever is on top.
        .inboxPairAlert(inbox, active: !pairingBinding.wrappedValue)
        .photosPicker(isPresented: $showPhotos, selection: $photoPicks, maxSelectionCount: 50,
                      selectionBehavior: .ordered, matching: .any(of: [.images, .videos]),
                      preferredItemEncoding: .current)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                load { await withTaskGroup(of: (Int, PortalItem?).self) { g in
                    for (i, u) in urls.enumerated() { g.addTask { (i, await Loader.item(fromImported: u)) } }
                    var out: [(Int, PortalItem)] = []
                    for await (i, it) in g { if let it { out.append((i, it)) } }
                    return out.sorted { $0.0 < $1.0 }.map(\.1)
                } }
            }
        }
        .onChange(of: photoPicks) { _, picks in
            guard !picks.isEmpty else { return }
            photoPicks = []
            load { await withTaskGroup(of: (Int, PortalItem?).self) { g in
                for (i, p) in picks.enumerated() { g.addTask { (i, await Loader.item(fromPhoto: p)) } }
                var out: [(Int, PortalItem)] = []
                for await (i, it) in g { if let it { out.append((i, it)) } }
                return out.sorted { $0.0 < $1.0 }.map(\.1)
            } }
        }
        .sheet(isPresented: pairingBinding) { pairSheet }
    }

    @State private var showPhotos = false

    /// Picked items join the stack (on top of anything already there).
    private func load(_ work: @escaping () async -> [PortalItem]) {
        loading = true
        Task {
            let new = await work()
            loading = false
            guard !new.isEmpty else { Haptic.error(); return }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
                items = new + items; drag = .zero; flying = false
            }
            Haptic.soft()
        }
    }

    private func clearStack() {
        items.forEach(Loader.cleanUp)
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { items = []; drag = .zero }
        Haptic.soft()
    }

    // MARK: Status

    private var statusText: String {
        switch client.status {
        case .searching: "Looking for your Mac…"
        case .connecting(let n): "Connecting to \(n)…"
        case .needsCode(let n), .wrongCode(let n): "Pair with \(n)"
        case .ready(let n): n
        }
    }

    private var statusBar: some View {
        Menu {
            ForEach(client.macs, id: \.self) { mac in
                Button(mac) { client.choose(mac) }
            }
            Divider()
            Toggle(isOn: $useAirDrop) { Label("Send with AirDrop", systemImage: "airplayaudio") }
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(client.isReady ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                    .shadow(color: client.isReady ? .green : .orange, radius: 4)
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 14, weight: .semibold))
                Text(statusText)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                if client.macs.count > 1 {
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold)).opacity(0.5)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16).frame(height: 40)
            .glassCapsule()
        }
        .offset(x: shake)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: client.status)
    }

    // MARK: Stage

    @ViewBuilder
    private func stage(width: CGFloat) -> some View {
        ZStack {
            if let top = items.first {
                // Up to two cards peek out behind the top one.
                ForEach(Array(items.dropFirst().prefix(2).enumerated().reversed()), id: \.element.id) { i, it in
                    BackCard()
                        .scaleEffect(1 - 0.05 * CGFloat(i + 1))
                        .offset(y: 16 * CGFloat(i + 1))
                        .rotationEffect(.degrees(i == 0 ? -2.5 : 3))
                        .opacity(flying ? 0 : 0.9)
                        .allowsHitTesting(false)
                }
                card(top, width: width)
                    .id(top.id)
                    .transition(.asymmetric(insertion: .scale(scale: 0.85).combined(with: .opacity),
                                            removal: .opacity))
                if items.count > 1 { stackBadge }
            } else if loading {
                ProgressView().controlSize(.large).tint(.white)
            } else {
                emptyStage
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// "5 items" with a clear button, pinned above the stack.
    private var stackBadge: some View {
        VStack {
            HStack(spacing: 8) {
                Text(flying && client.sending ? "Sending \(min(client.sentCount + 1, items.count)) of \(items.count)"
                                              : "\(items.count) items")
                    .font(.system(size: 13, weight: .semibold))
                    .contentTransition(.numericText())
                if !flying {
                    Button { clearStack() } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                    }
                    .buttonStyle(.plain)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12).frame(height: 30)
            .glassCapsule()
            .offset(y: -18)
            Spacer()
        }
        .allowsHitTesting(!flying)
    }

    private var emptyStage: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.left.to.line.compact")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.white.opacity(0.35))
            Text("Pick photos or files, then flick left.")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
            Text("It lands on your Mac, right where you're looking.")
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.32))
                .multilineTextAlignment(.center)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 34, style: .continuous)
            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [7, 7]))
            .foregroundStyle(.white.opacity(0.14)))
    }

    private func approach(_ width: CGFloat) -> Double {
        Double(max(0, min(1, -drag.width / (width * 0.55))))
    }

    private func card(_ item: PortalItem, width: CGFloat) -> some View {
        let p = approach(width)
        return CardView(item: item, progress: client.sending ? client.progress : nil)
            .scaleEffect(1 - 0.08 * p)
            .rotationEffect(.degrees(Double(drag.width / 18)), anchor: .bottom)
            .offset(x: drag.width, y: drag.height * 0.35)
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { v in
                        guard !flying else { return }
                        // Free to the left, rubber-band to the right.
                        let x = v.translation.width < 0 ? v.translation.width : v.translation.width * 0.25
                        drag = CGSize(width: x, height: v.translation.height)
                        // First movement: the Mac gets the card's preview right away.
                        client.beginCarry(items.first, count: items.count, style: style.rawValue)
                        client.approach(approach(width))
                    }
                    .onEnded { v in
                        guard !flying else { return }
                        let thrown = v.predictedEndTranslation.width < -width * 0.6
                            || v.translation.width < -width * 0.38
                        if thrown && useAirDrop { airDropFling(width: width) }
                        else if thrown && client.isReady { fling(width: width) }
                        else {
                            if thrown { nudgeStatus() }
                            client.approach(0)
                            client.cancelCarry()
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.7)) { drag = .zero }
                        }
                    }
            )
    }

    /// Sends the whole stack, one item after another; each lands on the Mac.
    private func fling(width: CGFloat) {
        flying = true
        sentCount = 0
        Haptic.rigid()
        client.approach(1)
        withAnimation(.easeIn(duration: 0.2)) {
            drag = CGSize(width: -width * 1.5, height: drag.height - 40)
        }
        Task {
            let all = items
            let sent = await client.sendAll(all, style: style.rawValue)
            sentCount = sent
            let ok = sent == all.count
            all.prefix(sent).forEach(Loader.cleanUp)
            if ok {
                Haptic.success()
                withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) { items = []; landed = true }
                drag = .zero                       // card is gone; clear the edge glow too
                try? await Task.sleep(nanoseconds: 1_300_000_000)
                withAnimation(.easeOut(duration: 0.3)) { landed = false }
            } else {
                Haptic.error()
                // Whatever already landed leaves the stack; the rest comes
                // back from the left edge, so it's clear it didn't go.
                withAnimation(.spring(response: 0.5, dampingFraction: 0.68)) {
                    items.removeFirst(min(sent, items.count)); drag = .zero
                }
            }
            flying = false
        }
    }

    /// AirDrop mode: the card flies off, Apple's sheet opens with only AirDrop.
    private func airDropFling(width: CGFloat) {
        flying = true
        Haptic.rigid()
        client.approach(0); client.cancelCarry()
        withAnimation(.easeIn(duration: 0.2)) { drag = CGSize(width: -width * 1.5, height: drag.height - 40) }
        let all = items
        let payload: [Any] = all.map { it -> Any in
            switch it.payload { case .file(let url): return url; case .text(let s): return s }
        }
        AirDropSheet.present(payload) { done in
            Task { @MainActor in
                if done {
                    Haptic.success()
                    all.forEach(Loader.cleanUp)
                    sentCount = all.count
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) { items = []; landed = true }
                    drag = .zero
                    try? await Task.sleep(nanoseconds: 1_300_000_000)
                    withAnimation(.easeOut(duration: 0.3)) { landed = false }
                } else {
                    withAnimation(.spring(response: 0.5, dampingFraction: 0.68)) { drag = .zero }
                }
                flying = false
            }
        }
    }

    private func nudgeStatus() {
        Haptic.error()
        withAnimation(.spring(response: 0.12, dampingFraction: 0.2)) { shake = 10 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.4)) { shake = 0 }
        }
    }

    private func edgeGlow(width: CGFloat) -> some View {
        let p = flying ? 1 : approach(width)
        return HStack {
            LinearGradient(colors: [style.tint.opacity(0.75 * p), style.tint.opacity(0.18 * p), .clear],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: 30 + 90 * p)
                .blur(radius: 6)
            Spacer()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var landedBadge: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 22)).foregroundStyle(.green)
            Text(sentCount > 1 ? "\(sentCount) landed on your Mac" : "Landed on your Mac").font(.system(size: 17, weight: .semibold))
        }
        .padding(.horizontal, 22).frame(height: 54)
        .glassCapsule()
    }

    // MARK: Styles

    private var styles: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LandingStyle.allCases) { s in
                    let on = s == style
                    Button {
                        Haptic.select()
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { styleRaw = s.rawValue }
                        SharedStore.set("landingStyle", s.rawValue)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: s.symbol).font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(on ? s.tint : .white.opacity(0.6))
                            Text(s.title).font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(on ? .white : .white.opacity(0.6))
                        }
                        .padding(.horizontal, 14).frame(height: 36)
                        .background(Capsule().fill(on ? s.tint.opacity(0.22) : Color.white.opacity(0.06)))
                        .overlay(Capsule().strokeBorder(on ? s.tint.opacity(0.6) : .white.opacity(0.08), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: Sources

    private var sources: some View {
        HStack(spacing: 12) {
            sourceButton("Photos", "photo.on.rectangle.angled") { showPhotos = true }
            sourceButton("Files", "folder.fill") { showFiles = true }
            PasteButton(payloadType: String.self) { strings in
                guard let s = strings.first, !s.isEmpty else { return }
                Task { @MainActor in
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
                        items.insert(PortalItem(kind: .text, name: "Clipboard", payload: .text(s)), at: 0)
                        drag = .zero; flying = false
                    }
                    Haptic.soft()
                }
            }
            .labelStyle(.titleAndIcon)
            .buttonBorderShape(.roundedRectangle(radius: 18))
            .controlSize(.extraLarge)
            .tint(Color(white: 0.22))
            .frame(maxWidth: .infinity)
        }
    }

    private func sourceButton(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button { Haptic.soft(); action() } label: {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 21, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(height: 64)
            .glassRounded(18)
        }
        .buttonStyle(PressScale())
    }

    // MARK: Pairing

    private var pairingBinding: Binding<Bool> {
        Binding(get: {
            guard !pairDismissed else { return false }
            switch client.status { case .needsCode, .wrongCode: return true; default: return false }
        }, set: { if !$0 { pairDismissed = true } })
    }

    private var pairSheet: some View {
        VStack(spacing: 22) {
            Image(systemName: "lock.laptopcomputer")
                .font(.system(size: 44, weight: .medium))
                .padding(.top, 34)
            Text("Pair with your Mac").font(.system(size: 24, weight: .bold))
            Text("Enter the 4-digit code showing in the notch.")
                .font(.system(size: 16)).foregroundStyle(.secondary)
            if case .wrongCode = client.status {
                Text("That code didn't match. Try again.")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(.orange)
            }
            CodeField(code: $code) { full in client.submitCode(full); code = "" }
            Spacer()
            Button("Not now") { pairDismissed = true }
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)
        }
        .padding(.horizontal, 28)
        .presentationDetents([.medium])
        .inboxPairAlert(inbox, active: true)
    }
}

extension View {
    /// "Enter this code on your Mac" while a Mac asks to pair with this phone.
    func inboxPairAlert(_ inbox: PortalInbox, active: Bool) -> some View {
        alert(inbox.pairRequest.map { "Pair with \($0.name)" } ?? "Pair",
              isPresented: Binding(get: { active && inbox.pairRequest != nil },
                                   set: { if !$0 { inbox.pairRequest = nil } }),
              presenting: inbox.pairRequest) { _ in
            Button("Cancel", role: .cancel) { inbox.pairRequest = nil }
        } message: { r in
            Text("Enter this code on your Mac:\n\n\(r.code)")
        }
    }
}


// MARK: - Something arriving from the Mac

/// The incoming card drops in from the top edge, with who sent it.
struct ArrivalView: View {
    let arrival: PortalInbox.Arrival
    let height: CGFloat

    private var line: String {
        if arrival.failed { return "Didn't arrive" }
        if let s = arrival.savedTo {
            switch s {
            case "Photos": return "Saved to Photos"
            case "Clipboard": return "Copied to clipboard"
            default: return "Saved to Files › Portal"
            }
        }
        return arrival.count > 1 ? "\(arrival.count) items" : "Arriving…"
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "laptopcomputer").font(.system(size: 14, weight: .semibold))
                Text("From \(arrival.from)").font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Text("·").opacity(0.4)
                Text(line).font(.system(size: 15)).foregroundStyle(.white.opacity(arrival.failed ? 1 : 0.6))
                    .foregroundStyle(arrival.failed ? Color.orange : .white)
                if arrival.savedTo != nil {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16).frame(height: 40)
            .background(Capsule().fill(Color(white: 0.1)))   // covers the status pill under it
            .glassCapsule()
            CardView(item: arrival.item, progress: arrival.savedTo == nil ? arrival.progress : nil)
                .frame(height: height)
            Spacer()
        }
        .padding(.top, 8)
        .padding(.horizontal, 20)
        .allowsHitTesting(false)
    }
}

/// Apple's share sheet with everything but AirDrop switched off.
enum AirDropSheet {
    @MainActor
    static func present(_ items: [Any], done: @escaping (Bool) -> Void) {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.excludedActivityTypes = [.addToReadingList, .assignToContact, .copyToPasteboard, .mail, .message,
                                    .markupAsPDF, .openInIBooks, .postToFacebook, .postToFlickr, .postToTencentWeibo,
                                    .postToTwitter, .postToVimeo, .postToWeibo, .print, .saveToCameraRoll,
                                    .sharePlay, .collaborationCopyLink, .collaborationInviteWithLink,
                                    // System and our own extensions Apple lets us hide by id.
                                    UIActivity.ActivityType("com.samuelmittman.MyNotchPortal.Share"),
                                    UIActivity.ActivityType("com.apple.reminders.sharingextension"),
                                    UIActivity.ActivityType("com.apple.mobileslideshow.StreamShareService"),
                                    UIActivity.ActivityType("com.apple.NanoTimeKitCompanion.CreateWatchFace"),
                                    UIActivity.ActivityType("com.apple.DocumentManagerUICore.SaveToFiles"),
                                    UIActivity.ActivityType("com.apple.Preview.PreviewShareExtension"),
                                    UIActivity.ActivityType("com.apple.mobilenotes.SharingExtension"),
                                    UIActivity.ActivityType("com.apple.freeform.sharingextension")]
        vc.completionWithItemsHandler = { type, completed, _, _ in done(completed && type == .airDrop) }
        let top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?
            .rootViewController
        var p = top
        while let next = p?.presentedViewController { p = next }
        p?.present(vc, animated: true)
    }
}
