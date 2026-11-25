import SwiftUI
import UIKit

// MARK: - Card

struct CardView: View {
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

/// A card peeking out from behind the top one in a stack: just the shape.
struct BackCard: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 30, style: .continuous)
            .fill(Color(white: 0.13))
            .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 20, y: 12)
            .padding(.horizontal, 18)
    }
}

// MARK: - Code entry

struct CodeField: View {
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
