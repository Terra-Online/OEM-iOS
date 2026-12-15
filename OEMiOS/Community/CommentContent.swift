import SwiftUI
import UIKit

/// OEM comment source is a restricted inline language, not arbitrary HTML.
indirect enum CommentInline {
    case text(String, Int), emoji(String), format(String, [CommentInline]), link(String, [CommentInline]), concealed(Int)
    static let delimiters = ["***", "___", "**", "__", "~~", "||", "`", "*"]
    var sourceCount: Int {
        switch self {
        case .text(_, let units): return units
        case .emoji: return 2
        case .format(let token, let children): return token.utf16.count * 2 + children.reduce(0) { $0 + $1.sourceCount }
        case .link(let href, let children): return href.utf16.count + 4 + children.reduce(0) { $0 + $1.sourceCount }
        case .concealed: return 0
        }
    }
    static func safeURL(_ value: String) -> URL? {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: URL(string: "https://oem.re")!)?.absoluteURL,
              ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
    static func parse(_ input: String, depth: Int = 0) -> [Self] {
        let source = input as NSString
        guard depth <= 16 else { return [.text(input, source.length)] }
        var result: [Self] = []; var cursor = 0
        func starts(_ token: String, _ offset: Int) -> Bool { offset >= 0 && offset + token.utf16.count <= source.length && source.substring(with: NSRange(location: offset, length: token.utf16.count)) == token }
        func escaped(_ offset: Int) -> Bool {
            var count = 0; var index = offset - 1
            while index >= 0 && starts("\\", index) { count += 1; index -= 1 }
            return count % 2 == 1
        }
        while cursor < source.length {
            if starts("\\", cursor), cursor + 1 < source.length {
                let next = source.substring(with: NSRange(location: cursor + 1, length: 1))
                if "\\*_`[]():~|".contains(next) { result.append(.text(next, 2)); cursor += 2; continue }
            }
            if starts(":sns_", cursor), cursor + 9 <= source.length {
                let token = source.substring(with: NSRange(location: cursor, length: 9))
                let number = String(token.dropFirst(5).prefix(3))
                if token.hasSuffix(":"), let value = Int(number), (1...38).contains(value) { result.append(.emoji(number)); cursor += 9; continue }
            }
            if starts("[", cursor) {
                let labelEnd = source.range(of: "](", range: NSRange(location: cursor + 1, length: source.length - cursor - 1))
                if labelEnd.location != NSNotFound {
                    let end = source.range(of: ")", range: NSRange(location: labelEnd.location + 2, length: source.length - labelEnd.location - 2))
                    if end.location != NSNotFound && labelEnd.location > cursor + 1 {
                        let href = source.substring(with: NSRange(location: labelEnd.location + 2, length: end.location - labelEnd.location - 2))
                        if safeURL(href) != nil {
                            let label = source.substring(with: NSRange(location: cursor + 1, length: labelEnd.location - cursor - 1))
                            result.append(.link(href, parse(label, depth: depth + 1))); cursor = end.location + 1; continue
                        }
                    }
                }
            }
            var matched = false
            for token in delimiters where starts(token, cursor) {
                if token.hasPrefix("*"), starts("*", cursor - 1) || starts("*", cursor + token.utf16.count) { continue }
                var closing = cursor + token.utf16.count
                while closing < source.length {
                    if starts(token, closing) && !escaped(closing) {
                        if token == "**" && starts("***", closing) { closing += 1; break }
                        if token.hasPrefix("*"), starts("*", closing - 1) || starts("*", closing + token.utf16.count) { closing += 1; continue }
                        break
                    }
                    closing += 1
                }
                if closing + token.utf16.count <= source.length && closing > cursor + token.utf16.count {
                    let inner = source.substring(with: NSRange(location: cursor + token.utf16.count, length: closing - cursor - token.utf16.count))
                    result.append(.format(token, token == "`" ? [.text(inner, inner.utf16.count)] : parse(inner, depth: depth + 1)))
                    cursor = closing + token.utf16.count; matched = true; break
                }
            }
            if matched { continue }
            let range = source.rangeOfComposedCharacterSequence(at: cursor)
            let length = min(range.length, source.length - cursor)
            result.append(.text(source.substring(with: NSRange(location: cursor, length: length)), length)); cursor += length
        }
        return result
    }
}

enum CommentPresentation {
    static func replyPreview(_ source: String) -> String {
        let text = previewText(visible(CommentInline.parse(source), revealed: []))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let limit = 80
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    private static func previewText(_ nodes: [CommentInline]) -> String {
        nodes.map { node in
            switch node {
            case .text(let text, _): return text
            case .format(_, let children), .link(_, let children): return previewText(children)
            case .concealed, .emoji: return "…"
            }
        }.joined()
    }

    static func visible(_ nodes: [CommentInline], revealed: Set<Int>,
                        measureHidden: (Int, [CommentInline]) -> Void = { _, _ in }) -> [CommentInline] {
        var nextID = 0
        func project(_ nodes: [CommentInline]) -> [CommentInline] {
            nodes.flatMap { node -> [CommentInline] in
                switch node {
                case .format("||", let children):
                    let id = nextID
                    nextID += 1
                    let projected = project(children)
                    if revealed.contains(id) { return [.format("||", projected)] }
                    measureHidden(id, projected)
                    return [.concealed(id)]
                case .format(let token, let children):
                    return [.format(token, project(children))]
                case .link(let href, let children):
                    let projected = project(children)
                    // Never activate an enclosing link while any part of its label is hidden.
                    return projected.contains(where: containsConcealment) ? projected : [.link(href, projected)]
                default:
                    return [node]
                }
            }
        }
        return project(nodes)
    }

    private static func containsConcealment(_ node: CommentInline) -> Bool {
        switch node {
        case .concealed: return true
        case .format(_, let children), .link(_, let children): return children.contains(where: containsConcealment)
        default: return false
        }
    }
}

struct CommunityContent: View {
    @Environment(MapState.self) private var map
    let source: String
    @State private var revealState: (source: String, ids: Set<Int>)?
    var body: some View {
        CommentTextView(source: source, spoilerLabel: map.ui("detail.comments.spoilerHidden"), revealed: Binding(
            get: { revealState?.source == source ? revealState?.ids ?? [] : [] },
            set: { revealState = (source, $0) }
        ))
    }
}

private struct CommentTextView: UIViewRepresentable {
    let source: String
    let spoilerLabel: String
    @Binding var revealed: Set<Int>
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false; view.isScrollEnabled = false; view.backgroundColor = .clear
        view.textContainerInset = .zero; view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.linkTextAttributes = [.foregroundColor: UIColor.label, .underlineStyle: NSUnderlineStyle.single.rawValue]
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        updateText(in: view, width: view.bounds.width, coordinator: context.coordinator)
    }
    private func updateText(in view: UITextView, width: CGFloat, coordinator: Coordinator) {
        let traits = view.traitCollection
        let input = RenderInput(source: source, spoilerLabel: spoilerLabel, revealed: revealed,
                                contentSizeCategory: traits.preferredContentSizeCategory, typeSize: typeSize,
                                interfaceStyle: traits.userInterfaceStyle, colorScheme: colorScheme, contrast: contrast)
        let previous = coordinator.input
        guard previous != input || (coordinator.maskWidth != nil && coordinator.maskWidth != width) else { return }
        coordinator.input = input
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        var hidden: [Int: [CommentInline]] = [:]
        let nodes = CommentPresentation.visible(CommentInline.parse(source), revealed: revealed) { hidden[$0] = $1 }
        let text = render(nodes, font: font, traits: traits, hidden: hidden)
        coordinator.maskWidth = hidden.isEmpty ? nil : width
        let display = hidden.isEmpty ? text : masked(text, width: width > 0 ? width : 320, font: font)
        if let previous, previous.source == source, previous.revealed.count < revealed.count,
           !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(with: view, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                view.attributedText = display
            }
        } else {
            view.attributedText = display
        }
        view.accessibilityCustomActions = hidden.keys.sorted().map { id in
            let name = hidden.count == 1 ? spoilerLabel : "\(spoilerLabel) \(id + 1)"
            return UIAccessibilityCustomAction(name: name) { [weak coordinator, source] _ in
                coordinator?.reveal(id, in: source) ?? false
            }
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        updateText(in: uiView, width: width, coordinator: context.coordinator)
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }
    private func render(_ nodes: [CommentInline], font: UIFont, traits: UITraitCollection, hidden: [Int: [CommentInline]]) -> NSAttributedString {
        let output = NSMutableAttributedString(string: "")
        let metrics = UIFontMetrics(forTextStyle: .body)
        for node in nodes {
            switch node {
            case .text(let text, _): output.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.label]))
            case .emoji(let id):
                let attachment = NSTextAttachment()
                attachment.image = OEMResources.image("Source/images/emoji/sns_emoji_\(id).webp")
                let size = metrics.scaledValue(for: 24, compatibleWith: traits)
                attachment.bounds = CGRect(x: 0, y: -size / 6, width: size, height: size)
                output.append(NSAttributedString(attachment: attachment))
            case .concealed(let id):
                let text = NSMutableAttributedString(attributedString: render(hidden[id] ?? [], font: font, traits: traits, hidden: hidden))
                text.addAttribute(.textItemTag, value: String(id), range: NSRange(location: 0, length: text.length))
                output.append(text)
            case .link(let href, let children):
                let text = NSMutableAttributedString(attributedString: render(children, font: font, traits: traits, hidden: hidden))
                if let url = CommentInline.safeURL(href) { text.addAttribute(.link, value: url, range: NSRange(location: 0, length: text.length)) }
                output.append(text)
            case .format(let token, let children):
                var nextFont = font
                if ["***", "___", "**", "*"].contains(token) {
                    var traits = font.fontDescriptor.symbolicTraits
                    if token != "*" { traits.insert(.traitBold) }
                    if token != "**" { traits.insert(.traitItalic) }
                    if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) { nextFont = UIFont(descriptor: descriptor, size: font.pointSize) }
                }
                if token == "`" {
                    nextFont = metrics.scaledFont(for: .monospacedSystemFont(ofSize: 15, weight: .regular), compatibleWith: traits)
                }
                let text = NSMutableAttributedString(attributedString: render(children, font: nextFont, traits: traits, hidden: hidden))
                let range = NSRange(location: 0, length: text.length)
                if token == "__" { text.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range) }
                if token == "~~" { text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range) }
                if token == "`" { text.addAttribute(.backgroundColor, value: UIColor.secondarySystemFill, range: range) }
                if token == "||" {
                    let highlight = UIColor(red: 1, green: 196 / 255, blue: 40 / 255, alpha: 0.2)
                    text.addAttribute(.backgroundColor, value: highlight, range: range)
                }
                output.append(text)
            }
        }
        return output
    }
    // Measure with the real fonts and emoji, but give UIKit selection, accessibility
    // and text interactions only the redacted string. A mask never carries a URL.
    private func masked(_ text: NSAttributedString, width: CGFloat, font: UIFont) -> NSAttributedString {
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let output = NSMutableAttributedString()
        layout.ensureLayout(for: container)
        storage.enumerateAttribute(.textItemTag, in: NSRange(location: 0, length: storage.length)) { tag, range, _ in
            guard let tag = tag as? String else {
                output.append(text.attributedSubstring(from: range))
                return
            }
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layout.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, line, _ in
                let part = NSIntersectionRange(line, glyphs)
                let chars = layout.characterRange(forGlyphRange: part, actualGlyphRange: nil)
                let newline = text.attributedSubstring(from: chars).string.last?.isNewline == true
                let rect = layout.boundingRect(forGlyphRange: part, in: container).intersection(used)
                if rect.width > 0, used.height > 0 {
                    let attachment = NSTextAttachment()
                    let baseline = layout.location(forGlyphAt: part.location).y
                    attachment.bounds = CGRect(x: 0, y: baseline - used.height, width: rect.width, height: used.height)
                    attachment.image = maskImage(size: attachment.bounds.size)
                    attachment.accessibilityLabel = spoilerLabel
                    let mask = NSMutableAttributedString(attachment: attachment)
                    mask.addAttributes([.font: font, .textItemTag: tag], range: NSRange(location: 0, length: mask.length))
                    output.append(mask)
                }
                if newline || NSMaxRange(part) < NSMaxRange(glyphs) {
                    output.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                }
            }
        }
        return output
    }

    private func maskImage(size: CGSize) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { _ in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0, dy: 1)
            let darkFill: CGFloat = contrast == .increased ? 0.46 : 0.30
            UIColor(white: colorScheme == .dark ? darkFill : 27 / 255, alpha: 1).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: size.height * 0.15).fill()
        }
    }

    struct RenderInput: Equatable {
        let source: String
        let spoilerLabel: String
        let revealed: Set<Int>
        let contentSizeCategory: UIContentSizeCategory
        let typeSize: DynamicTypeSize
        let interfaceStyle: UIUserInterfaceStyle
        let colorScheme: ColorScheme
        let contrast: ColorSchemeContrast
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CommentTextView
        var input: RenderInput?
        var maskWidth: CGFloat?
        init(_ parent: CommentTextView) { self.parent = parent }
        func reveal(_ id: Int, in source: String) -> Bool {
            guard parent.source == source else { return false }
            parent.revealed.insert(id)
            return true
        }

        private func spoilerID(_ item: UITextItem, in view: UITextView) -> Int? {
            guard item.range.location < view.textStorage.length,
                  let tag = view.textStorage.attribute(.textItemTag, at: item.range.location, effectiveRange: nil) as? String else { return nil }
            return Int(tag)
        }

        func textView(_ textView: UITextView, primaryActionFor item: UITextItem, defaultAction: UIAction) -> UIAction? {
            if let id = spoilerID(item, in: textView) {
                let source = parent.source
                return UIAction(title: parent.spoilerLabel) { [weak self] _ in
                    _ = self?.reveal(id, in: source)
                }
            }
            return allowsDefaultInteraction(item) ? defaultAction : nil
        }

        func textView(_ textView: UITextView, menuConfigurationFor item: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            guard spoilerID(item, in: textView) == nil, allowsDefaultInteraction(item) else { return nil }
            return .init(menu: defaultMenu)
        }

        private func allowsDefaultInteraction(_ item: UITextItem) -> Bool {
            guard case .link(let url) = item.content else { return true }
            return ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "")
        }
    }
}

struct PointCommentEditor {
    struct Focus {
        let id: UUID
        let isCurrent: @MainActor () -> Bool
        let reveal: @MainActor () -> Void
    }

    struct Context {
        let action: String
        let author: String?
        let excerpt: String?
        let cancelLabel: String
        let onCancel: () -> Void
    }

    let placeholder: String
    let focus: Focus?
    let context: Context?
    let submitLabel: String
    let canSubmit: Bool
    let submit: () -> Void
}

struct CommunityEditor: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.drawerScroll) private var pointScroll
    @ScaledMetric(relativeTo: .body) private var minimumHeight = 96.0
    @ScaledMetric(relativeTo: .body) private var maximumHeight = 160.0
    @ScaledMetric(relativeTo: .body) private var pointMinimumHeight = 36.0
    @ScaledMetric(relativeTo: .body) private var pointMaximumHeight = 120.0
    @Binding var text: String
    var pointDetail: PointCommentEditor? = nil
    @State private var selection = NSRange(location: 0, length: 0)
    @State private var showingFormat = false
    @State private var showingEmoji = false
    @State private var linkURL = "https://"
    @State private var addingLink = false
    private var count: Int { CommentInline.parse(text).reduce(0) { $0 + $1.sourceCount } }
    private var accent: Color { OEMPalette.interactiveAccent(in: scheme) }
    private var secondary: Color { contrast == .increased ? .primary : .secondary }
    private var overLimitColor: Color {
        contrast == .increased ? .red : Color(red: 189 / 255, green: 29 / 255, blue: 32 / 255)
    }
    private var trayAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let pointDetail {
                floatingComposer(pointDetail)
            } else {
                toolbar(includeEmoji: true)
                if showingEmoji {
                    PointDetailDivider()
                    CommentEmojiGrid { selectEmoji($0) }
                }
                CommentTextEditor(text: $text, selection: $selection)
                    .frame(minHeight: minimumHeight, maxHeight: maximumHeight)
                    .overlay(alignment: .bottom) { PointDetailDivider() }
                characterCount(font: .footnote).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .alert(map.ui("app.editor.insertLink"), isPresented: $addingLink) {
            TextField("URL", text: $linkURL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(map.ui("app.editor.insert")) { if CommentInline.safeURL(linkURL) != nil { insert(open: "[", close: "](\(linkURL))") } }
            Button(map.ui("language.cancel"), role: .cancel) {}
        }
    }

    private func floatingComposer(_ editor: PointCommentEditor) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let opaque = reduceTransparency || contrast == .increased
        let fill: Color = scheme == .dark
            ? Color(uiColor: .secondarySystemBackground).opacity(opaque ? 1 : 0.94)
            : Color(uiColor: .systemBackground).opacity(opaque ? 1 : 0.96)

        return VStack(alignment: .leading, spacing: 0) {
            if let context = editor.context {
                HStack(spacing: 8) {
                    Capsule().fill(accent).frame(width: 2.5, height: 14).accessibilityHidden(true)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(context.action)
                            .foregroundStyle(secondary)
                            .layoutPriority(2)
                        if let author = context.author, !author.isEmpty {
                            Text(verbatim: author)
                                .fontWeight(.semibold)
                                .layoutPriority(1)
                        }
                        if let excerpt = context.excerpt, !excerpt.isEmpty {
                            Text(verbatim: excerpt)
                                .foregroundStyle(secondary)
                        }
                    }
                    .font(.caption)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    Button(action: context.onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(context.cancelLabel)
                }
                .padding(.bottom, 4)
            }
            HStack(alignment: .bottom, spacing: 2) {
                CommentTextEditor(
                    text: $text,
                    selection: $selection,
                    placeholder: editor.placeholder,
                    focus: editor.focus,
                    pointScroll: pointScroll,
                    minHeight: pointMinimumHeight,
                    maxHeight: pointMaximumHeight
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(PointCommentScrollAnchor.editor)
                HStack(spacing: 0) {
                    Button {
                        withAnimation(trayAnimation) {
                            showingFormat.toggle()
                            if showingFormat { showingEmoji = false }
                        }
                    } label: {
                        Text("Aa")
                            .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(showingFormat ? accent : secondary.opacity(0.85))
                            .frame(width: 34, height: 36)
                            .contentShape(Rectangle())
                            .accessibilityHidden(true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(map.ui("app.editor.format"))
                    .accessibilityAddTraits(showingFormat ? .isSelected : [])
                    Button {
                        withAnimation(trayAnimation) {
                            showingEmoji.toggle()
                            if showingEmoji { showingFormat = false }
                        }
                    } label: {
                        OEMAssetImage(name: "emoji", template: true)
                            .scaledToFit()
                            .frame(width: 19, height: 19)
                            .foregroundStyle(showingEmoji ? accent : secondary.opacity(0.85))
                            .frame(width: 34, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(map.ui("detail.comments.emojiPicker"))
                    .accessibilityAddTraits(showingEmoji ? .isSelected : [])
                    Button {
                        withAnimation(trayAnimation) {
                            showingFormat = false
                            showingEmoji = false
                        }
                        editor.submit()
                    } label: {
                        OEMAssetImage(name: "submit", template: true)
                            .scaledToFit()
                            .frame(width: 20, height: 20)
                            .foregroundStyle(editor.canSubmit ? accent : secondary.opacity(0.35))
                            .shadow(color: editor.canSubmit ? accent.opacity(0.25) : .clear, radius: 4, y: 1.5)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!editor.canSubmit)
                    .accessibilityLabel(editor.submitLabel)
                    .accessibilityIdentifier("point.comments.submit")
                }
            }
            if count >= 400 {
                characterCount(font: .caption2)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.top, 4)
            }
            if showingFormat {
                PointDetailDivider().padding(.top, 6)
                Group { toolbar(includeEmoji: false) }
                    .padding(.top, 2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if showingEmoji {
                PointDetailDivider().padding(.top, 6)
                CommentEmojiGrid { selectEmoji($0) }
                    .padding(.top, 6)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background(fill, in: shape)
        .shadow(color: .black.opacity(scheme == .dark ? 0.28 : 0.09), radius: 10, x: 0, y: 4)
        .animation(trayAnimation, value: count >= 400)
    }

    private func selectEmoji(_ id: String) {
        insert(open: ":sns_\(id):", close: "")
    }

    private func characterCount(font: Font) -> some View {
        HStack(spacing: 4) {
            if count > 500 { Image(systemName: "exclamationmark.circle").accessibilityHidden(true) }
            Text("\(count) / 500").monospacedDigit()
        }
        .font(font)
        .foregroundStyle(count > 500 ? overLimitColor : secondary)
    }

    @ViewBuilder private func toolbar(includeEmoji: Bool) -> some View {
        if typeSize.isAccessibilitySize {
            ScrollView(.horizontal, showsIndicators: false) { toolbarRow(includeEmoji: includeEmoji) }
        } else {
            toolbarRow(includeEmoji: includeEmoji)
        }
    }

    private func toolbarRow(includeEmoji: Bool) -> some View {
        let iconHeight: CGFloat = pointDetail != nil ? 38 : 44
        let iconSize: CGFloat = pointDetail != nil ? 14 : 15
        let fixedWidth = typeSize.isAccessibilitySize
        func symbolLabel(_ symbol: String, key: String) -> some View {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .medium))
                .frame(minWidth: fixedWidth ? 44 : 0,
                       maxWidth: fixedWidth ? 44 : .infinity, minHeight: iconHeight)
                .contentShape(Rectangle())
                .accessibilityLabel(map.ui(key))
        }
        return HStack(spacing: 0) {
            ForEach([
                ("bold", "app.editor.bold", "**"),
                ("italic", "app.editor.italic", "*"),
                ("underline", "app.editor.underline", "__"),
                ("strikethrough", "app.editor.strikethrough", "~~"),
                ("chevron.left.forwardslash.chevron.right", "app.editor.code", "`"),
                ("eye.slash", "app.editor.spoiler", "||")
            ], id: \.0) { symbol, key, token in
                Button { insert(open: token, close: token) } label: {
                    symbolLabel(symbol, key: key)
                }
            }
            Button { addingLink = true } label: {
                symbolLabel("link", key: "app.editor.link")
            }
            if includeEmoji {
                Button { withAnimation(trayAnimation) { showingEmoji.toggle() } } label: {
                    OEMAssetImage(name: "emoji", template: true)
                        .scaledToFit()
                        .frame(width: 18, height: 18)
                        .foregroundStyle(showingEmoji ? accent : secondary)
                        .frame(minWidth: fixedWidth ? 44 : 0,
                               maxWidth: fixedWidth ? 44 : .infinity, minHeight: iconHeight)
                        .contentShape(Rectangle())
                        .accessibilityLabel(map.ui("detail.comments.emojiPicker"))
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(secondary)
    }

    private func insert(open: String, close: String) {
        let source = text as NSString
        let range = NSRange(location: min(selection.location, source.length), length: min(selection.length, max(0, source.length - selection.location)))
        let selected = source.substring(with: range)
        let replacement = source.replacingCharacters(in: range, with: open + selected + close)
        guard replacement.utf16.count <= CommentEditLimit.rawLimit else { return }
        text = replacement
        selection = NSRange(location: range.location + open.utf16.count, length: selected.utf16.count)
    }
}

private struct CommentEmojiGrid: View {
    let onSelect: (String) -> Void
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 8)

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(1...38, id: \.self) { number in
                    let id = String(format: "%03d", number)
                    Button { onSelect(id) } label: {
                        Group {
                            if let image = OEMResources.image("Source/images/emoji/sns_emoji_\(id).webp") {
                                Image(uiImage: image).resizable().scaledToFit()
                            } else {
                                Color.clear
                            }
                        }
                        .frame(width: 26, height: 26)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(":sns_\(id):")
                }
            }
            .padding(.bottom, 4)
        }
        .frame(maxHeight: 164)
    }
}

enum CommentEditLimit {
    static let rawLimit = 2250

    static func replacement(_ text: String, currentLength: Int, range: NSRange) -> String? {
        var remaining = max(0, rawLimit - (currentLength - range.length))
        if text.utf16.count <= remaining { return text }

        var end = text.startIndex
        while end < text.endIndex {
            let next = text.index(after: end)
            let length = text[end..<next].utf16.count
            guard length <= remaining else { break }
            remaining -= length
            end = next
        }
        return end == text.startIndex ? nil : String(text[..<end])
    }
}

private struct CommentTextEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    var placeholder: String? = nil
    var focus: PointCommentEditor.Focus? = nil
    var pointScroll: DrawerScrollCoordinator? = nil
    var minHeight: CGFloat = 36
    var maxHeight: CGFloat = 120
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.drawerContentVisible) private var drawerVisible

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let coordinator = context.coordinator
        let view: UITextView
        if placeholder != nil {
            let field = PointEditorView(frame: .zero, textContainer: nil)
            field.windowChanged = { [weak coordinator] in coordinator?.updateFocus(in: $0) }
            coordinator.editor = field

            // Let the text system handle caret placement and selection. A tap
            // that lands in unused space can still begin editing the field.
            let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.focusOnTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = coordinator
            field.addGestureRecognizer(tap)
            view = field
        } else {
            view = UITextView()
            view.backgroundColor = .clear
            view.textContainerInset = .zero
        }
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.delegate = coordinator
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        let field = view as? PointEditorView
        field?.setPlaceholder(placeholder)
        defer {
            field?.updatePlaceholderVisibility(animated: !UIAccessibility.isReduceMotionEnabled)
            coordinator.updateFocus(in: view)
        }
        guard view.markedTextRange == nil else { return }
        coordinator.updating = true
        defer { coordinator.updating = false }
        if view.text != text {
            view.text = text
            view.invalidateIntrinsicContentSize()
        }
        if view.selectedRange != selection && NSMaxRange(selection) <= (view.text as NSString).length { view.selectedRange = selection }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard placeholder != nil else { return nil }
        guard let width = proposal.width, width.isFinite, width > 0 else {
            return CGSize(width: max(120, uiView.bounds.width), height: minHeight)
        }
        let fitted = ceil(uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let height = min(maxHeight, max(minHeight, fitted))
        uiView.isScrollEnabled = fitted > maxHeight
        return CGSize(width: width, height: height)
    }
    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        (view as? PointEditorView)?.windowChanged = nil
        coordinator.parent.pointScroll?.endEditing(view)
        coordinator.editor = nil
        view.delegate = nil
    }

    private final class PointEditorView: UITextView {
        private let placeholderLabel = UILabel()
        var windowChanged: ((UITextView) -> Void)?

        override init(frame: CGRect, textContainer: NSTextContainer?) {
            super.init(frame: frame, textContainer: textContainer)
            backgroundColor = .clear
            isScrollEnabled = false
            textContainerInset = UIEdgeInsets(top: 7, left: 0, bottom: 7, right: 2)
            textColor = .label
            accessibilityIdentifier = "point.comments.editor"

            placeholderLabel.numberOfLines = 1
            placeholderLabel.lineBreakMode = .byTruncatingTail
            placeholderLabel.textAlignment = .natural
            placeholderLabel.isUserInteractionEnabled = false
            placeholderLabel.isAccessibilityElement = false
            addSubview(placeholderLabel)

            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self, UITraitPreferredContentSizeCategory.self]) {
                (field: PointEditorView, _) in field.updateAppearance()
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateAppearance()
            windowChanged?(self)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let inset = textContainerInset
            let width = max(0, bounds.width - inset.left - inset.right)
            updatePlaceholderFont()
            let height = max(20, ceil(bounds.height - inset.top - inset.bottom))
            placeholderLabel.frame = CGRect(x: inset.left, y: inset.top, width: width, height: height)
        }

        func setPlaceholder(_ text: String?) {
            guard placeholderLabel.text != text else { return }
            placeholderLabel.text = text
            accessibilityLabel = text
            setNeedsLayout()
        }

        func updatePlaceholderVisibility(animated: Bool = true) {
            let hidden = !text.isEmpty || isFirstResponder
            let targetAlpha: CGFloat = hidden ? 0 : 1
            guard placeholderLabel.alpha != targetAlpha else { return }
            if animated {
                UIView.animate(withDuration: 0.16) { self.placeholderLabel.alpha = targetAlpha }
            } else {
                placeholderLabel.alpha = targetAlpha
            }
        }

        func updateAppearance() {
            let increasedContrast = traitCollection.accessibilityContrast == .high
            placeholderLabel.textColor = increasedContrast ? .secondaryLabel : .tertiaryLabel
            updatePlaceholderFont()
        }

        private func updatePlaceholderFont() {
            let base = font ?? UIFont.preferredFont(forTextStyle: .body)
            if let descriptor = base.fontDescriptor.withSymbolicTraits(.traitItalic) {
                placeholderLabel.font = UIFont(descriptor: descriptor, size: base.pointSize)
            } else {
                placeholderLabel.font = base
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: CommentTextEditor
        var updating = false
        weak var editor: UITextView?
        private var scheduledFocusID: UUID?

        init(_ parent: CommentTextEditor) { self.parent = parent }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            parent.drawerVisible && parent.isEnabled && editor?.isFirstResponder == false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        @objc func focusOnTap(_ tap: UITapGestureRecognizer) {
            guard let view = tap.view as? UITextView, !view.isFirstResponder else { return }
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, editor === view, view.window != nil,
                      parent.drawerVisible, parent.isEnabled, view.isEditable, !view.isFirstResponder else { return }
                view.becomeFirstResponder()
            }
        }

        func updateFocus(in view: UITextView) {
            guard parent.drawerVisible else {
                scheduledFocusID = nil
                if view.isFirstResponder {
                    DispatchQueue.main.async { [weak self, weak view] in
                        guard let self, let view, editor === view, !parent.drawerVisible else { return }
                        view.resignFirstResponder()
                    }
                }
                return
            }
            guard let focus = parent.focus else {
                guard scheduledFocusID != nil else { return }
                scheduledFocusID = nil
                DispatchQueue.main.async { [weak self, weak view] in
                    guard let self, let view, editor === view, parent.focus == nil else { return }
                    view.resignFirstResponder()
                }
                return
            }
            guard view.window != nil, scheduledFocusID != focus.id else { return }
            let id = focus.id
            scheduledFocusID = id
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, editor === view, view.window != nil,
                      let focus = parent.focus, scheduledFocusID == id, focus.id == id,
                      parent.isEnabled, focus.isCurrent() else { return }
                focus.reveal()
                let wasFocused = view.isFirstResponder
                updating = true
                view.unmarkText()
                if view.text != parent.text {
                    view.text = parent.text
                    view.invalidateIntrinsicContentSize()
                }
                if !wasFocused { view.becomeFirstResponder() }
                let caret = NSRange(location: parent.text.utf16.count, length: 0)
                view.selectedRange = caret
                view.scrollRangeToVisible(caret)
                updating = false
                (view as? PointEditorView)?.updatePlaceholderVisibility(animated: !UIAccessibility.isReduceMotionEnabled)
                parent.selection = caret
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            (textView as? PointEditorView)?.updatePlaceholderVisibility(animated: !UIAccessibility.isReduceMotionEnabled)
            parent.pointScroll?.beginEditing(textView) { [weak self] in
                guard let self else { return }
                if let focus = parent.focus {
                    if focus.isCurrent() { focus.reveal() }
                } else {
                    parent.pointScroll?.proxy?.scrollTo(PointCommentScrollAnchor.editor, anchor: .center)
                }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.pointScroll?.endEditing(textView)
            (textView as? PointEditorView)?.updatePlaceholderVisibility(animated: !UIAccessibility.isReduceMotionEnabled)
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard textView.markedTextRange == nil else { return true }
            let source = textView.text as NSString
            guard let replacement = CommentEditLimit.replacement(text, currentLength: source.length, range: range) else { return false }
            guard replacement != text else { return true }
            updating = true
            textView.text = source.replacingCharacters(in: range, with: replacement)
            textView.selectedRange = NSRange(location: range.location + replacement.utf16.count, length: 0)
            updating = false
            textViewDidChange(textView)
            return false
        }

        func textViewDidChange(_ textView: UITextView) {
            defer {
                (textView as? PointEditorView)?.updatePlaceholderVisibility(animated: !UIAccessibility.isReduceMotionEnabled)
                textView.invalidateIntrinsicContentSize()
            }
            guard !updating, textView.markedTextRange == nil else { return }
            if textView.text.utf16.count > max(CommentEditLimit.rawLimit, parent.text.utf16.count) {
                // A committed IME composition can bypass shouldChangeTextIn. Restore the draft as a whole.
                updating = true
                textView.text = parent.text
                textView.selectedRange = parent.selection
                updating = false
                return
            }
            parent.text = textView.text
            parent.selection = textView.selectedRange
        }
        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !updating, textView.markedTextRange == nil, textView.text == parent.text else { return }
            parent.selection = textView.selectedRange
        }
    }
}
