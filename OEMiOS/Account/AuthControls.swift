import SwiftUI
import UIKit

struct AuthBrandMark: View {
    var body: some View {
        if let logo = UIImage(named: "AuthBrand") {
            Image(uiImage: logo).resizable().scaledToFit()
        } else {
            Image(systemName: "map").resizable().scaledToFit()
        }
    }
}

enum AuthPalette {
    static func page(_ scheme: ColorScheme) -> Color { color(scheme == .dark ? 0x212121 : 0xF8F8F7) }
    static func sheet(_ scheme: ColorScheme) -> Color { color(scheme == .dark ? 0x1C1C1D : 0xFFFFFF) }
    static func ink(_ scheme: ColorScheme) -> Color { color(scheme == .dark ? 0xFFFFFF : 0x161616) }
    static func muted(_ scheme: ColorScheme) -> Color { color(scheme == .dark ? 0xCDCDCD : 0x595959) }
    static func divider(_ scheme: ColorScheme) -> Color { color(scheme == .dark ? 0x38383A : 0xDFDFE1) }
    static func primary(_ scheme: ColorScheme) -> Color { color(scheme == .dark ? 0xFFFFFF : 0x161616) }
    static func primaryInk(_ scheme: ColorScheme) -> Color { color(scheme == .dark ? 0x161616 : 0xFFFFFF) }
    static func error(_ scheme: ColorScheme) -> Color { color(scheme == .dark ? 0xFF958B : 0xB42318) }

    static func outline(_ scheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        switch (scheme, contrast) {
        case (.dark, .increased): color(0x929294)
        case (.light, .increased): color(0x767679)
        case (.dark, _): color(0x505052)
        default: color(0xC7C7CA)
        }
    }

    private static func color(_ rgb: UInt32) -> Color {
        Color(red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }
}

extension View {
    func authCapsule(primary: Bool = false, minHeight: CGFloat = 52, verticalPadding: CGFloat = 12,
                     expands: Bool = true) -> some View {
        modifier(AuthCapsule(primary: primary, minHeight: minHeight, verticalPadding: verticalPadding, expands: expands))
    }
}

private struct AuthCapsule: ViewModifier {
    let primary: Bool
    let minHeight: CGFloat
    let verticalPadding: CGFloat
    let expands: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 18)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: expands ? .infinity : nil, minHeight: minHeight)
            .background(primary ? AuthPalette.primary(scheme) : .clear, in: Capsule())
            .overlay { Capsule().strokeBorder(AuthPalette.outline(scheme, contrast: contrast), lineWidth: 1).allowsHitTesting(false) }
            .contentShape(Capsule())
            .foregroundStyle(primary ? AuthPalette.primaryInk(scheme) : AuthPalette.ink(scheme))
    }
}

struct AuthButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.5)
    }
}

struct AuthActionButton: View {
    let title: String
    var primary = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
                .authCapsule(primary: primary)
        }
        .buttonStyle(AuthButtonStyle())
    }
}

struct AuthProviderButton: View {
    let method: AuthMethod
    var remembered: LastAuthMethod? = nil
    let action: () -> Void
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .headline) private var iconSize = 19.0

    private var title: String {
        if method == .email { return map.ui("app.auth.continueEmail") }
        let names: [AuthMethod: String] = [.apple: "Apple", .google: "Google", .discord: "Discord", .github: "GitHub"]
        return map.ui("app.auth.continueWith", ["provider": names[method] ?? method.rawValue])
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: remembered == nil ? 10 : 16) {
                icon.frame(width: iconSize, height: iconSize).accessibilityHidden(true)
                if let remembered {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.headline)
                        if let subtitle = remembered.displaySubtitle {
                            AuthIdentifier(value: subtitle, isEmail: remembered.normalizedEmail != nil)
                                .font(.subheadline)
                                .foregroundStyle(AuthPalette.muted(scheme))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.forward")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AuthPalette.muted(scheme))
                        .accessibilityHidden(true)
                } else {
                    Text(title).font(.headline).multilineTextAlignment(.center)
                }
            }
            .authCapsule(minHeight: remembered == nil ? 52 : 64)
        }
        .buttonStyle(AuthButtonStyle())
    }

    @ViewBuilder private var icon: some View {
        switch method {
        case .email: Image(systemName: "envelope").resizable().scaledToFit()
        case .google: providerIcon("AuthGoogle", fallback: "globe").scaledToFit()
        case .discord: providerIcon("AuthDiscord", fallback: "bubble.left.and.bubble.right").scaledToFit()
        case .github:
            if UIImage(named: "Icons/ghicon") != nil {
                OEMAssetImage(name: "ghicon", template: true).scaledToFit()
            } else {
                Image(systemName: "chevron.left.forwardslash.chevron.right").resizable().scaledToFit()
            }
        case .apple: EmptyView()
        }
    }
    private func providerIcon(_ name: String, fallback: String) -> Image {
        if let icon = UIImage(named: name) {
            return Image(uiImage: icon).resizable()
        }
        return Image(systemName: fallback).resizable()
    }
}

struct AppleContinueButton: View {
    var remembered = false
    let action: (UIWindow) -> Void
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .headline) private var iconSize = 19.0
    @ScaledMetric(relativeTo: .headline) private var scaledHeight = 52.0
    @State private var windowReference = WindowAnchor.Reference()

    var body: some View {
        Button {
            if let window = windowReference.window ?? foregroundKeyWindow { action(window) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "apple.logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    // Balance the narrower Apple silhouette in the shared icon slot.
                    .scaleEffect(1.10)
                    .accessibilityHidden(true)
                Text(map.ui("app.auth.continueWith", ["provider": "Apple"]))
                    .font(.headline)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity)
            .frame(height: max(remembered ? 64 : 52, scaledHeight))
            .background(scheme == .dark ? Color.black : Color.white, in: Capsule())
            .foregroundStyle(scheme == .dark ? Color.white : Color.black)
            .overlay { Capsule().strokeBorder(AuthPalette.outline(scheme, contrast: contrast), lineWidth: 1).allowsHitTesting(false) }
            .contentShape(Capsule())
        }
        .background { WindowAnchor(reference: windowReference) }
        .buttonStyle(AuthButtonStyle())
        .accessibilityIdentifier("auth.apple")
    }

    private var foregroundKeyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.lazy
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .compactMap(\.keyWindow)
            .first
    }

    private struct WindowAnchor: UIViewRepresentable {
        let reference: Reference

        final class Reference {
            weak var window: UIWindow?
        }

        func makeUIView(context: Context) -> AnchorView {
            let view = AnchorView()
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
            return view
        }

        func updateUIView(_ view: AnchorView, context: Context) {
            view.reference = reference
            reference.window = view.window
        }

        final class AnchorView: UIView {
            weak var reference: Reference?

            override func didMoveToWindow() {
                super.didMoveToWindow()
                reference?.window = window
            }
        }
    }
}

struct AuthIdentifier: View {
    let value: String
    var isEmail = true

    var body: some View {
        Text(verbatim: isEmail ? "\u{2066}\(value)\u{2069}" : value)
    }
}

struct AuthDivider: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(spacing: 12) {
            line
            Text(map.ui("app.auth.or")).font(.caption.weight(.semibold))
            line
        }
        .accessibilityHidden(true)
    }

    private var line: some View { Rectangle().fill(AuthPalette.divider(scheme)).frame(height: 1 / displayScale) }
}

struct AuthLegalText: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(acknowledgement)
            .font(.footnote)
            .foregroundStyle(AuthPalette.muted(scheme))
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("auth.legal")
    }

    private var acknowledgement: AttributedString {
        var text = AttributedString(oemHTML: map.ui("idcard.auth.ack") + map.ui("idcard.auth.ackLink", map.legalLinks))
        let links = text.runs.filter { $0[AttributeScopes.FoundationAttributes.LinkAttribute.self] != nil }.map(\.range)
        for range in links {
            text[range][AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
            text[range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = AuthPalette.ink(scheme)
        }
        return text
    }
}

struct AuthToolbarButton: View {
    let icon: String
    let title: String
    let action: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Button(action: action) {
            let image = Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
            Group {
                if reduceTransparency {
                    image.background(AuthPalette.divider(scheme), in: Circle())
                } else if #available(iOS 26.0, *) {
                    image.oemGlass(in: Circle(), interactive: true)
                } else {
                    image.background(.regularMaterial, in: Circle())
                        .overlay { Circle().strokeBorder(AuthPalette.outline(scheme, contrast: contrast), lineWidth: 1 / displayScale) }
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(AuthButtonStyle())
        .accessibilityLabel(title)
    }
}

struct AuthFeedback: View {
    let error: String?
    let notice: String?
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if notice != nil || error != nil {
            VStack(alignment: .center, spacing: 6) {
                if let notice { Text(map.ui(notice)).foregroundStyle(AuthPalette.muted(scheme)) }
                if let error { Text(map.ui(error)).foregroundStyle(AuthPalette.error(scheme)) }
            }
            .font(.footnote)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, alignment: .center)
            .onChange(of: error ?? notice, initial: true) { _, message in
                if let message { AccessibilityNotification.Announcement(map.ui(message)).post() }
            }
        }
    }
}

struct AuthRequestProgress: View {
    @State private var visible = false

    var body: some View {
        ProgressView()
            .opacity(visible ? 1 : 0)
            .accessibilityHidden(!visible)
            .allowsHitTesting(false)
            .task {
                // Brief requests can finish before a spinner would be readable.
                do {
                    try await Task.sleep(for: .milliseconds(180))
                    visible = true
                } catch {}
            }
    }
}
