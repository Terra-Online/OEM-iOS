import SwiftUI
import UIKit
import CoreText

enum OEMPalette {
    static let panel = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.2, alpha: 1) : UIColor(white: 248 / 255, alpha: 1) })
    static let text = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 248 / 255, alpha: 1) : UIColor(white: 0.2, alpha: 1) })
    static let selection = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.4, alpha: 1) : UIColor(white: 217 / 255, alpha: 1) })
    static let accent = Color(red: 1, green: 196 / 255, blue: 40 / 255)
    static let accentWarm = Color(red: 1, green: 139 / 255, blue: 56 / 255)
    static let accentBlue = Color(red: 29 / 255, green: 72 / 255, blue: 189 / 255)
    static let accentYellow = Color(red: 1, green: 229 / 255, blue: 36 / 255)
    static let ink = Color(red: 32 / 255, green: 32 / 255, blue: 32 / 255)
    static let charcoal = Color(red: 51 / 255, green: 51 / 255, blue: 51 / 255)
    static let muted = Color(red: 102 / 255, green: 102 / 255, blue: 102 / 255)
    static let stats = Color(red: 108 / 255, green: 113 / 255, blue: 115 / 255)
    static let paper = Color(red: 248 / 255, green: 248 / 255, blue: 248 / 255)
    static let paperSecondary = Color(red: 228 / 255, green: 228 / 255, blue: 228 / 255)
    static let hairline = Color.black.opacity(0.14)
    static let controlGlass = Color.black.opacity(0.52)
    static let panelShadow = Color.black.opacity(0.24)
}

struct OEMAssetImage: View {
    let name: String
    var template = false
    var item = false

    @State private var loaded: (path: String, image: UIImage)?

    var body: some View {
        if !item, OEMResources.icon(name) != nil {
            Image("Icons/\(name)")
                .renderingMode(template ? .template : .original)
                .resizable()
        } else {
            let path = item ? "Source/images/item/\(name).webp" : "Rendered/\(name).png"
            let fallback = item ? "Source/images/marker/\(name).webp" : nil
            if let image = OEMResources.cachedImage(path)
                ?? fallback.flatMap(OEMResources.cachedImage)
                ?? (loaded?.path == path ? loaded?.image : nil) {
                Image(uiImage: image)
                    .renderingMode(template ? .template : .original)
                    .resizable()
            } else {
                Color.clear
                    .task(id: name) {
                        let image = await Task.detached(priority: .userInitiated) {
                            OEMResources.image(path) ?? fallback.flatMap(OEMResources.image)
                        }.value
                        if !Task.isCancelled, let image { loaded = (path, image) }
                    }
            }
        }
    }
}

extension View {
    @ViewBuilder
    func oemGlass<S: Shape>(
        in shape: S,
        interactive: Bool = false,
        tint: Color? = nil,
        clear: Bool = false,
        softening: Double = 0
    ) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(
                (clear ? Glass.clear : Glass.regular)
                    .tint(tint)
                    .interactive(interactive),
                in: shape
            )
            .background {
                if softening > 0 {
                    shape.fill(.ultraThinMaterial).opacity(softening)
                }
            }
        } else {
            background(.regularMaterial, in: shape)
                .overlay(shape.stroke(.white.opacity(0.3), lineWidth: 1))
        }
    }
}

struct OEMGlassEffectContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: Content

    init(spacing: CGFloat = 8, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    @ViewBuilder
    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

// All artwork and tile paths resolve through this bundle boundary.
enum OEMResources {
    static let hasLimitedMemory = ProcessInfo.processInfo.physicalMemory <= 4 * 1024 * 1024 * 1024

    static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = (hasLimitedMemory ? 24 : 32) * 1024 * 1024
        return cache
    }()
    static func icon(_ name: String) -> UIImage? {
        UIImage(named: "Icons/\(name)")
    }

    static func cachedImage(_ path: String) -> UIImage? {
        cache.object(forKey: path as NSString)
    }

    static func image(_ path: String) -> UIImage? {
        if path.hasPrefix("Rendered/"), path.hasSuffix(".png"),
           let icon = icon(String(path.dropFirst("Rendered/".count).dropLast(".png".count))) {
            return icon
        }
        if let cached = cachedImage(path) { return cached }
        guard let image = uncachedImage(path) else { return nil }
        cache.setObject(image, forKey: path as NSString, cost: Int(image.size.width * image.size.height * 4))
        return image
    }

    static func uncachedImage(_ path: String) -> UIImage? {
        guard let root = Bundle.main.resourceURL else { return nil }
        return UIImage(contentsOfFile: root.appendingPathComponent("Assets/" + path).path)
    }
}


enum OEMType {
    static func register() {
        for name in ["RobotoSlab-Regular.ttf", "RobotoSlab-Bold.ttf", "UDShinGo_HK_R.ttf", "UDShinGo_JP_R.otf", "UDShinGo_CN_R.otf", "Novecento-Medium.ttf", "UDShinGo_CN_M.otf", "UDShinGo_CN_DB.otf", "Novecento-WideMedium.otf", "Novecento-WideDemiBold.otf", "OEMSubregionBold.ttf", "HMSans_SC.ttf", "HMSans_TC.ttf", "UDShinGo_JP_DB.otf", "UDShinGo_JP_M.otf", "UDShinGo_HK_DB.ttf", "FedraSansPro-Book.ttf", "OEMCyrillic.otf", "OEMVietnamese.otf", "HMSans.otf", "LangOrigin.otf"] {
            if let url = Bundle.main.resourceURL?.appendingPathComponent("Assets/Fonts/" + name) {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }

    static func label(_ size: CGFloat, emphasis: Bool = false) -> Font {
        Font(latin(size, emphasis: emphasis))
    }

    static func body(_ locale: String, size: CGFloat = 14) -> Font {
        let name = ["zh-CN": "UDShinGoSCGbe-DeB", "zh-HK": "UDShinGo_HK_DB", "ja-JP": "ShinGoPr6N-DeBold"][locale] ?? "FedraSansPro-Book"
        return .custom(name, size: size, relativeTo: .body)
    }

    static func number(_ size: CGFloat) -> Font { Font(latin(size)) }
    static func countFont(_ size: CGFloat) -> UIFont { latin(size) }

    static func harmonyFont(size: CGFloat, weight: Int, locale: String) -> UIFont {
        let variation: [NSNumber: NSNumber] = [NSNumber(value: 0x77676874): NSNumber(value: weight)]
        func descriptor(_ name: String) -> UIFontDescriptor {
            UIFontDescriptor(name: name, size: size).addingAttributes([
                UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): variation
            ])
        }
        var fallbacks: [UIFontDescriptor] = []
        if let name = ["zh-CN": "HarmonyOS_Sans_SC", "zh-HK": "HarmonyOS_Sans_TC"][locale] {
            fallbacks.append(descriptor(name))
        }
        if locale == "ja-JP" {
            fallbacks.append(UIFontDescriptor(name: "ShinGoPr6N-Regular", size: size))
        }
        fallbacks.append(UIFont.systemFont(ofSize: size, weight: .medium).fontDescriptor)
        let face = descriptor("HarmonyOSSans-Regular").addingAttributes([.cascadeList: fallbacks])
        return UIFont(descriptor: face, size: size)
    }

    static func mapSiteText(_ value: String, size: CGFloat, locale: String) -> AttributedString {
        var result = AttributedString(value)
        result.font = Font(harmonyFont(size: size, weight: 560, locale: locale))
        return result
    }

    static func search(_ locale: String) -> Font {
        let fallback = locale == "zh-CN" ? "HarmonyOS_Sans_SC" : "HarmonyOSSans-Regular"
        let descriptor = UIFontDescriptor(name: "RobotoSlab-Regular", size: 16)
            .addingAttributes([.cascadeList: [UIFontDescriptor(name: fallback, size: 16)]])
        return Font(UIFont(descriptor: descriptor, size: 16))
    }


    private static func latin(_ size: CGFloat, emphasis: Bool = false) -> UIFont {
        lettering(emphasis ? "Novecentosanswide-DemiBold" : "Novecento-WideMedium", size: size)
    }

    // Web global.scss enables lining figures and case-sensitive punctuation.
    private static func lettering(_ name: String, size: CGFloat) -> UIFont {
        let descriptor = UIFontDescriptor(name: name, size: size)
            .addingAttributes([.featureSettings: [
                [UIFontDescriptor.FeatureKey.type: kNumberCaseType, .selector: kUpperCaseNumbersSelector],
                [UIFontDescriptor.FeatureKey.type: kCaseSensitiveLayoutType, .selector: kCaseSensitiveLayoutOnSelector]
            ]])
        return UIFont(descriptor: descriptor, size: size)
    }

    static func subregionText(_ value: String, size: CGFloat, locale: String, color: UIColor) -> NSAttributedString {
        let cjkName = locale == "ja-JP" ? "ShinGoPr6N-DeBold" : locale == "zh-HK" ? "UDShinGo_HK_DB" : "UDShinGoSCGbe-DeB"
        let primary = lettering("OEMSubregionBold", size: size)
        let fonts = [primary] + ["OEMCyrillic", cjkName].compactMap { UIFont(name: $0, size: size) }
        let coverage = fonts.map { CTFontCopyCharacterSet(CTFontCreateWithName($0.fontName as CFString, size, nil)) as CharacterSet }
        let result = NSMutableAttributedString(string: "")
        // The subregion stack starts with WideBold and omits the general UI's Vietnamese and Fedra faces.
        for character in value.uppercased(with: Locale(identifier: locale)) {
            let index = coverage.firstIndex { set in character.unicodeScalars.allSatisfy { set.contains($0) } }
            let font = index.map { fonts[$0] } ?? UIFont.systemFont(ofSize: size, weight: .bold)
            result.append(NSAttributedString(string: String(character), attributes: [.font: font, .foregroundColor: color]))
        }
        return result
    }

    static func text(_ value: String, size: CGFloat, emphasis: Bool = false, locale: String = "zh-CN") -> AttributedString {
        let latinFont = latin(size, emphasis: emphasis)
        let cjkName = locale == "ja-JP" ? "ShinGoPr6N-DeBold" : locale == "zh-HK" ? "UDShinGo_HK_DB" : "UDShinGoSCGbe-DeB"
        let fallbacks = ["OEMCyrillic", "OEMVietnamese", "FedraSansPro-Book", cjkName].compactMap { UIFont(name: $0, size: size) }
        let coverage = fallbacks.map { CTFontCopyCharacterSet(CTFontCreateWithName($0.fontName as CFString, size, nil)) as CharacterSet }
        let latinCharacters = CTFontCopyCharacterSet(CTFontCreateWithName(latinFont.fontName as CFString, size, nil)) as CharacterSet
        var result = AttributedString()
        // Bind each script explicitly to the faces resolved by the web font stack.
        for character in value {
            var run = AttributedString(String(character))
            let isLatin = character.unicodeScalars.allSatisfy { latinCharacters.contains($0) }
            let fallback = coverage.firstIndex { set in character.unicodeScalars.allSatisfy { set.contains($0) } }
            run.font = Font(isLatin ? latinFont : fallback.map { fallbacks[$0] } ?? UIFont.systemFont(ofSize: size))
            result.append(run)
        }
        return result
    }

}

struct OEMDisclosure: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}

struct ItemSelection: ViewModifier {
    let selected: Bool
    var progress: Double = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var progressColor: Color {
        if progress >= 1 { return scheme == .dark ? OEMPalette.accentWarm.opacity(0.7) : OEMPalette.accent }
        return scheme == .dark ? OEMPalette.accent.opacity(0.8) : OEMPalette.accentYellow
    }

    func body(content: Content) -> some View {
        let fill = selected ? min(1, max(0, progress)) : 0
        let accent = progress >= 1 ? (scheme == .dark ? OEMPalette.accent : OEMPalette.accentWarm) : OEMPalette.text
        content
            .foregroundStyle(OEMPalette.text)
            .background {
                Rectangle().fill(progressColor)
                    .scaleEffect(x: fill, y: 1, anchor: .leading)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: fill)
            }
            .background {
                Rectangle().fill(selected ? OEMPalette.selection : .clear)
                    .shadow(color: .black.opacity(selected ? 0.36 : 0), radius: 2, y: 3)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: selected)
            }
            .overlay(alignment: .leading) {
                Rectangle().fill(accent).frame(width: 3)
                    .scaleEffect(x: 1, y: selected ? 1 : 0, anchor: .top)
                    .animation(reduceMotion ? nil : .timingCurve(0.4, 0, 0.2, 1, duration: 0.22), value: selected)
                    .allowsHitTesting(false)
            }
    }
}

struct OEMPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(reduceMotion ? nil : configuration.isPressed
                       ? .easeOut(duration: 0.08) : .spring(response: 0.2, dampingFraction: 0.85),
                       value: configuration.isPressed)
    }
}

// Match the web selector's intersecting edge masks; retain the original icon pixels.
struct OEMItemImage: View {
    let name: String
    var body: some View {
        OEMAssetImage(name: name, item: true)
            .scaledToFit()
            .mask(LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing))
            .mask(LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom))
    }
    private var stops: [Gradient.Stop] {
        [.init(color: .clear, location: 0.04), .init(color: .black, location: 0.1),
         .init(color: .black, location: 0.9), .init(color: .clear, location: 0.96)]
    }
}


enum OEMMotion {
    static var standard: Animation? {
        UIAccessibility.isReduceMotionEnabled ? nil : .timingCurve(0.4, 0, 0.2, 1, duration: 0.35)
    }
    static var spring: Animation? {
        UIAccessibility.isReduceMotionEnabled ? nil : .spring(response: 0.36, dampingFraction: 0.86)
    }
}

extension View {
    /// A custom bar must participate in the scroll view's safe-area edge effect.
    /// A masked Material overlay only fades opacity; it does not vary the blur.
    @ViewBuilder func scrollBar<Bar: View>(edge: VerticalEdge, @ViewBuilder content: () -> Bar) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: edge, spacing: 0, content: content)
        } else {
            safeAreaInset(edge: edge, spacing: 0) {
                content().background(.regularMaterial)
            }
        }
    }

    @ViewBuilder func softScrollEdges(edges: Edge.Set = [.top, .bottom]) -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: edges)
                .scrollEdgeEffectHidden(!edges.contains(.bottom), for: .bottom)
        } else { self }
    }
}

struct OEMRichText: View {
    let html: String
    var body: some View {
        Text(Self.attributed(html)).textSelection(.enabled)
    }
    private static func attributed(_ html: String) -> AttributedString {
        var markdown = html
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<li[^>]*>", with: "\n• ", options: .regularExpression)
            .replacingOccurrences(of: "</(?:p|div|ul)>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<a\\b[^>]*href=[\"']([^\"']+)[\"'][^>]*>(.*?)</a>", with: "[$2]($1)", options: .regularExpression)
            .replacingOccurrences(of: "<(?:strong|b)>(.*?)</(?:strong|b)>", with: "**$1**", options: .regularExpression)
            .replacingOccurrences(of: "<span[^>]*class=[\"']keyword[\"'][^>]*>(.*?)</span>", with: "**$1**", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, value) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"] {
            markdown = markdown.replacingOccurrences(of: entity, with: value)
        }
        return (try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(markdown)
    }
}

struct OEMToggle: View {
    let label: String
    @Binding var enabled: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Button { withAnimation(OEMMotion.standard) { enabled.toggle() } } label: {
            HStack(spacing: 10) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(scheme == .dark ? OEMPalette.ink : OEMPalette.charcoal)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(enabled ? OEMPalette.accent : Color(white: 161 / 255))
                        .frame(width: 30, height: 30)
                        .shadow(color: .black.opacity(0.3), radius: 1, y: 1)
                        .offset(x: enabled ? 35 : 3)
                    HStack {
                        OEMAssetImage(name: "off", template: true).scaledToFit().frame(width: 20, height: 20)
                            .foregroundStyle(enabled ? OEMPalette.paper : OEMPalette.charcoal)
                        Spacer(minLength: 0)
                        OEMAssetImage(name: "on", template: true).scaledToFit().frame(width: 20, height: 20)
                            .foregroundStyle(enabled ? OEMPalette.charcoal : OEMPalette.paper)
                    }.padding(.horizontal, 6)
                }
                .frame(width: 68, height: 36)
                Text(label).foregroundStyle(OEMPalette.text).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityAddTraits(enabled ? .isSelected : [])
    }
}
