import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

@main
struct PortalApp: App {
    @StateObject private var client = PortalClient()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(client)
                .preferredColorScheme(.dark)
                .onChange(of: phase) { _, p in
                    if p == .active { client.start() } else if p == .background { client.stop() }
                }
                .onAppear { client.start() }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var client: PortalClient
    @AppStorage("landingStyle") private var styleRaw = LandingStyle.rainbow.rawValue
    private var style: LandingStyle { LandingStyle(rawValue: styleRaw) ?? .rainbow }

    @State private var item: PortalItem?
    @State private var photoPick: PhotosPickerItem?
    @State private var showFiles = false
    @State private var loading = false

    // Card physics
    @State private var drag: CGSize = .zero
    @State private var flying = false
    @State private var landed = false
    @State private var shake: CGFloat = 0
    @State private var code = ""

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
            }
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoPick, matching: .any(of: [.images, .videos]),
                      preferredItemEncoding: .current)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result { load { await Loader.item(fromImported: url) } }
        }
        .onChange(of: photoPick) { _, pick in
            guard let pick else { return }
            photoPick = nil
            load { await Loader.item(fromPhoto: pick) }
        }
        .sheet(isPresented: pairingBinding) { pairSheet }
    }

    @State private var showPhotos = false

    private func load(_ work: @escaping () async -> PortalItem?) {
        loading = true
        Task {
            let new = await work()
            loading = false
            guard let new else { Haptic.error(); return }
            if let old = item { Loader.cleanUp(old) }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) { item = new; drag = .zero; flying = false }
            Haptic.soft()
        }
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
            if let item {
                card(item, width: width)
                    .id(item.id)
                    .transition(.asymmetric(insertion: .scale(scale: 0.85).combined(with: .opacity),
                                            removal: .opacity))
            } else if loading {
                ProgressView().controlSize(.large).tint(.white)
            } else {
                emptyStage
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyStage: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.left.to.line.compact")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.white.opacity(0.35))
            Text("Pick something, then flick it left.")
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
                        client.approach(approach(width))
                    }
                    .onEnded { v in
                        guard !flying else { return }
                        let thrown = v.predictedEndTranslation.width < -width * 0.6
                            || v.translation.width < -width * 0.38
                        if thrown && client.isReady { fling(item, width: width) }
                        else {
                            if thrown { nudgeStatus() }
                            client.approach(0)
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.7)) { drag = .zero }
                        }
                    }
            )
    }

    private func fling(_ item: PortalItem, width: CGFloat) {
        flying = true
        Haptic.rigid()
        client.approach(1)
        withAnimation(.easeIn(duration: 0.2)) {
            drag = CGSize(width: -width * 1.5, height: drag.height - 40)
        }
        Task {
            let ok = await client.send(item, style: style.rawValue)
            if ok {
                Haptic.success()
                Loader.cleanUp(item)
                withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) { self.item = nil; landed = true }
                drag = .zero                       // card is gone; clear the edge glow too
                try? await Task.sleep(nanoseconds: 1_300_000_000)
                withAnimation(.easeOut(duration: 0.3)) { landed = false }
            } else {
                Haptic.error()
                // Comes back from the left edge, so it's clear it didn't go.
                withAnimation(.spring(response: 0.5, dampingFraction: 0.68)) { drag = .zero }
            }
            flying = false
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
            Text("Landed on your Mac").font(.system(size: 17, weight: .semibold))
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
                    if let old = item { Loader.cleanUp(old) }
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
                        item = PortalItem(kind: .text, name: "Clipboard", payload: .text(s))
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
            switch client.status { case .needsCode, .wrongCode: true; default: false }
        }, set: { _ in })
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
        }
        .padding(.horizontal, 28)
        .presentationDetents([.medium])
        .interactiveDismissDisabled()
    }
}

// MARK: - Card

private struct CardView: View {
    let item: PortalItem
    let progress: Double?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let t = item.thumbnail {
                    // Fill without letting the photo's own size widen the card.
                    Color.clear.overlay(Image(uiImage: t).resizable().aspectRatio(contentMode: .fill))
                } else {
                    LinearGradient(colors: [Color(white: 0.16), Color(white: 0.08)], startPoint: .top, endPoint: .bottom)
                    if case .text(let s) = item.payload {
                        Text(s).font(.system(size: 18, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                            .lineLimit(9).padding(24)
                    } else {
                        Image(systemName: "doc.fill").font(.system(size: 64)).foregroundStyle(.white.opacity(0.8))
                    }
                }
                if item.kind == .video {
                    Image(systemName: "play.circle.fill").font(.system(size: 54))
                        .foregroundStyle(.white.opacity(0.9)).shadow(radius: 8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(item.subtitle).font(.system(size: 13)).foregroundStyle(.white.opacity(0.5))
                }
                Spacer()
                Image(systemName: "arrow.left").font(.system(size: 15, weight: .bold)).opacity(0.45)
            }
            .padding(.horizontal, 16).frame(height: 60)
            .background(Color(white: 0.09))
        }
        .overlay(alignment: .top) {
            if let progress {
                GeometryReader { g in
                    Capsule().fill(.white).frame(width: g.size.width * progress, height: 3)
                }
                .frame(height: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous)
            .strokeBorder(LinearGradient(colors: [.white.opacity(0.3), .white.opacity(0.05)],
                                         startPoint: .top, endPoint: .bottom), lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 30, y: 18)
        .padding(.horizontal, 18)
    }
}

// MARK: - Code entry

private struct CodeField: View {
    @Binding var code: String
    let onComplete: (String) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            TextField("", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .focused($focused)
                .opacity(0.01)
                .onChange(of: code) { _, v in
                    let digits = String(v.filter(\.isNumber).prefix(4))
                    if digits != v { code = digits }
                    if digits.count == 4 { onComplete(digits) }
                }
            HStack(spacing: 12) {
                ForEach(0..<4, id: \.self) { i in
                    let ch = i < code.count ? String(code[code.index(code.startIndex, offsetBy: i)]) : ""
                    Text(ch)
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .frame(width: 58, height: 68)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.08)))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(i == code.count ? Color.white.opacity(0.6) : .white.opacity(0.1), lineWidth: 1.5))
                }
            }
            .allowsHitTesting(false)
        }
        .onAppear { focused = true }
        .onTapGesture { focused = true }
    }
}

// MARK: - Glass + feedback

extension View {
    @ViewBuilder func glassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
        }
    }

    @ViewBuilder func glassRounded(_ r: CGFloat) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: r, style: .continuous))
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: r, style: .continuous))
        }
    }
}

struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

enum Haptic {
    static func soft() { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
    static func rigid() { UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.9) }
    static func select() { UISelectionFeedbackGenerator().selectionChanged() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func error() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}
