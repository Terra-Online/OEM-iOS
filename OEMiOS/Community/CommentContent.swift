import SwiftUI
import UIKit

/// OEM comment source is a restricted inline language, not arbitrary HTML.
indirect enum CommentInline {
    case text(String, Int), emoji(String), format(String, [CommentInline]), link(String, [CommentInline])
    static let delimiters = ["***", "___", "**", "__", "~~", "||", "`", "*"]
    var sourceCount: Int {
        switch self {
        case .text(_, let units): return units
        case .emoji: return 2
        case .format(let token, let children): return token.utf16.count * 2 + children.reduce(0) { $0 + $1.sourceCount }
        case .link(let href, let children): return href.utf16.count + 4 + children.reduce(0) { $0 + $1.sourceCount }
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

struct CommunityContent: View {
    @Environment(MapState.self) private var map
    let source: String
    @State private var revealed: Set<Int> = []
    var body: some View {
        CommentTextView(source: source, spoilerLabel: map.ui("detail.comments.spoilerHidden"), revealed: $revealed)
            .onChange(of: source) { _, _ in revealed = [] }
    }
}

private struct CommentTextView: UIViewRepresentable {
    let source: String
    let spoilerLabel: String
    @Binding var revealed: Set<Int>
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false; view.isScrollEnabled = false; view.backgroundColor = .clear
        view.textContainerInset = .zero; view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.linkTextAttributes = [.foregroundColor: UIColor.systemOrange, .underlineStyle: NSUnderlineStyle.single.rawValue]
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        guard context.coordinator.source != source || context.coordinator.revealed != revealed || context.coordinator.spoilerLabel != spoilerLabel else { return }
        context.coordinator.source = source
        context.coordinator.spoilerLabel = spoilerLabel
        context.coordinator.revealed = revealed
        var spoiler = 0
        view.attributedText = render(CommentInline.parse(source), font: .systemFont(ofSize: 16), spoiler: &spoiler)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }
    private func render(_ nodes: [CommentInline], font: UIFont, spoiler: inout Int) -> NSAttributedString {
        let output = NSMutableAttributedString(string: "")
        for node in nodes {
            switch node {
            case .text(let text, _): output.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.label]))
            case .emoji(let id):
                let attachment = NSTextAttachment()
                attachment.image = OEMResources.image("Source/images/emoji/sns_emoji_\(id).webp")
                attachment.bounds = CGRect(x: 0, y: -4, width: 24, height: 24)
                output.append(NSAttributedString(attachment: attachment))
            case .link(let href, let children):
                let text = NSMutableAttributedString(attributedString: render(children, font: font, spoiler: &spoiler))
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
                if token == "`" { nextFont = .monospacedSystemFont(ofSize: 15, weight: .regular) }
                let text = NSMutableAttributedString(attributedString: render(children, font: nextFont, spoiler: &spoiler))
                let range = NSRange(location: 0, length: text.length)
                if token == "__" { text.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range) }
                if token == "~~" { text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range) }
                if token == "`" { text.addAttribute(.backgroundColor, value: UIColor.secondarySystemFill, range: range) }
                if token == "||" {
                    let id = spoiler; spoiler += 1
                    if !revealed.contains(id) {
                        // A hidden link must reveal the spoiler first, not open its destination.
                        text.setAttributedString(NSAttributedString(string: spoilerLabel, attributes: [.font: font, .foregroundColor: UIColor.secondaryLabel, .backgroundColor: UIColor.tertiarySystemFill, .link: URL(string: "oem-spoiler://\(id)")!]))
                    }
                }
                output.append(text)
            }
        }
        return output
    }
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CommentTextView
        var source: String?
        var spoilerLabel: String?
        var revealed: Set<Int> = []
        init(_ parent: CommentTextView) { self.parent = parent }
        func textView(_ textView: UITextView, primaryActionFor item: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = item.content, url.scheme == "oem-spoiler",
               let host = url.host, let id = Int(host) {
                return UIAction { [weak self] _ in self?.parent.revealed.insert(id) }
            }
            return allowsDefaultInteraction(item) ? defaultAction : nil
        }

        func textView(_ textView: UITextView, menuConfigurationFor item: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            allowsDefaultInteraction(item) ? .init(menu: defaultMenu) : nil
        }

        private func allowsDefaultInteraction(_ item: UITextItem) -> Bool {
            guard case .link(let url) = item.content else { return true }
            return ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "")
        }
    }
}

struct CommunityEditor: View {
    @Environment(MapState.self) private var map
    @Binding var text: String
    @State private var selection = NSRange(location: 0, length: 0)
    @State private var linkURL = "https://"
    @State private var addingLink = false
    private var count: Int { CommentInline.parse(text).reduce(0) { $0 + $1.sourceCount } }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach([("B", "**"), ("I", "*"), ("U", "__"), ("S", "~~"), (map.ui("app.editor.code"), "`"), (map.ui("app.editor.spoiler"), "||")], id: \.0) { title, token in
                        Button(title) { insert(open: token, close: token) }
                    }
                    Button(map.ui("app.editor.link")) { addingLink = true }
                    Menu(map.ui("detail.comments.emojiPicker")) {
                        ForEach(1...38, id: \.self) { number in
                            let id = String(format: "%03d", number)
                            Button(":sns_\(id):") { insert(open: ":sns_\(id):", close: "") }
                        }
                    }
                }
            }
            CommentTextEditor(text: $text, selection: $selection).frame(minHeight: 96, maxHeight: 160)
                .padding(8).background(.background, in: RoundedRectangle(cornerRadius: 8))
            Text("\(count) / 500").font(.caption).foregroundStyle(count > 500 ? .red : .secondary)
        }
        .alert(map.ui("app.editor.insertLink"), isPresented: $addingLink) {
            TextField("URL", text: $linkURL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(map.ui("app.editor.insert")) { if CommentInline.safeURL(linkURL) != nil { insert(open: "[", close: "](\(linkURL))") } }
            Button(map.ui("language.cancel"), role: .cancel) {}
        }
    }
    private func insert(open: String, close: String) {
        let source = text as NSString
        let range = NSRange(location: min(selection.location, source.length), length: min(selection.length, max(0, source.length - selection.location)))
        let selected = source.substring(with: range)
        text = source.replacingCharacters(in: range, with: open + selected + close)
        selection = NSRange(location: range.location + open.utf16.count, length: selected.utf16.count)
    }
}

private struct CommentTextEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.font = .preferredFont(forTextStyle: .body); view.backgroundColor = .clear
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        guard view.markedTextRange == nil else { return }
        context.coordinator.updating = true
        defer { context.coordinator.updating = false }
        if view.text != text { view.text = text }
        if view.selectedRange != selection && NSMaxRange(selection) <= (view.text as NSString).length { view.selectedRange = selection }
    }
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CommentTextEditor
        var updating = false
        init(_ parent: CommentTextEditor) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) { guard !updating else { return }; parent.text = textView.text; parent.selection = textView.selectedRange }
        func textViewDidChangeSelection(_ textView: UITextView) { guard !updating else { return }; parent.selection = textView.selectedRange }
    }
}
