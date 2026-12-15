import ImageIO
import SwiftUI
import UIKit

struct AnnouncementsPanel: View {
    let close: () -> Void
    @Binding var selectedID: String?
    @Binding var path: [String]

    @Environment(MapState.self) private var map
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var loadedLocale: String?
    @State private var documents: [AnnouncementDocument] = []
    @State private var loading = true
    @State private var requestID = UUID()

    private var items: [AnnouncementDocument] {
        loadedLocale == map.docsLocale ? documents : []
    }

    var body: some View {
        Group {
            if sizeClass == .regular {
                splitView
            } else {
                stack
            }
        }
        .task(id: map.docsLocale) { await load() }
        .onChange(of: path) { _, path in
            if let id = path.last { selectedID = id }
        }
        .onChange(of: sizeClass) { oldSize, newSize in
            if newSize == .regular {
                selectFirstIfNeeded()
            } else if oldSize == .regular,
                      let selectedID, items.contains(where: { $0.id == selectedID }) {
                path = [selectedID]
            }
        }
    }

    private var stack: some View {
        NavigationStack(path: $path) {
            Group {
                if items.isEmpty {
                    unavailable
                } else {
                    List { sections }
                        .listStyle(.insetGrouped)
                }
            }
            .navigationTitle(map.ui("announcement.title"))
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await load(force: true) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { blogLink }
                ToolbarItem(placement: .topBarTrailing) { closeButton }
            }
            .navigationDestination(for: String.self) { id in
                if let document = items.first(where: { $0.id == id }) {
                    AnnouncementDetailView(document: document)
                } else {
                    unavailable
                }
            }
        }
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List { splitSections }
                .listStyle(.sidebar)
                .navigationTitle(map.ui("announcement.title"))
                .navigationBarTitleDisplayMode(.inline)
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 380)
                .refreshable { await load(force: true) }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { blogLink }
                }
        } detail: {
            if let document = items.first(where: { $0.id == selectedID }) {
                AnnouncementDetailView(document: document, close: close)
                    .id(document.id)
            } else {
                unavailable
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) { closeButton }
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    @ViewBuilder private var sections: some View {
        Section {
            ForEach(items) { document in
                NavigationLink(value: document.id) {
                    rowContent(document)
                }
                .accessibilityIdentifier("announcement.row.\(document.id)")
            }
        }
        SupportChannelsSection()
    }

    @ViewBuilder private var splitSections: some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { document in
                    let isSelected = selectedID == document.id
                    Button {
                        selectedID = document.id
                    } label: {
                        rowContent(document)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isSelected ? Color(uiColor: .secondarySystemFill) : .clear)
                    )
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("announcement.row.\(document.id)")
                }
            }
        }
        SupportChannelsSection()
    }

    private func rowContent(_ document: AnnouncementDocument) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(document.item.title)
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Text(document.item.description)
                .panelSupportingText()
                .lineLimit(2)
            if let date = document.formattedDate(language: map.language) {
                Text(date)
                    .panelSupportingText(.caption)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var unavailable: some View {
        if loading || loadedLocale != map.docsLocale {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label(map.ui("announcement.empty"), systemImage: "megaphone")
            } actions: {
                Button(map.ui("userHub.retry")) { Task { await load(force: true) } }
            }
        }
    }

    private var closeButton: some View {
        PanelCloseButton(label: map.ui("common.close"), action: close)
            .accessibilityIdentifier("announcement.close")
    }

    private var blogLink: some View {
        Link(destination: AnnouncementDocument.blog.appendingPathComponent("blogs")) {
            Image(systemName: "safari")
        }
        .accessibilityLabel(map.ui("app.announcement.openBlog"))
        .accessibilityIdentifier("announcement.blog")
    }

    private func selectFirstIfNeeded() {
        if !items.contains(where: { $0.id == selectedID }) {
            selectedID = items.first?.id
        }
    }

    private func load(force: Bool = false) async {
        let locale = map.docsLocale
        let request = UUID()
        requestID = request
        loading = true
        defer { if requestID == request { loading = false } }

        #if DEBUG
        if LaunchOptions.announcementsEmpty {
            apply([], locale: locale)
            return
        }
        #endif

        if loadedLocale != locale {
            let cached = await AnnouncementStore.shared.cached(locale: locale)
            guard requestID == request, map.docsLocale == locale, !Task.isCancelled else { return }
            if let cached {
                apply(cached, locale: locale)
            } else {
                documents = []
                loadedLocale = locale
            }
        }
        do {
            let fresh = try await AnnouncementStore.shared.refresh(locale: locale, force: force)
            guard requestID == request, map.docsLocale == locale, !Task.isCancelled else { return }
            apply(fresh, locale: locale)
        } catch {
            // Keep the cached reader available when the feed is unreachable.
        }
    }

    private func apply(_ documents: [AnnouncementDocument], locale: String) {
        self.documents = documents
        loadedLocale = locale
        if sizeClass == .regular { selectFirstIfNeeded() }
        if let id = path.last, !documents.contains(where: { $0.id == id }) {
            path.removeAll()
        }
    }
}

private struct AnnouncementDetailView: View {
    let document: AnnouncementDocument
    var close: (() -> Void)? = nil

    @Environment(MapState.self) private var map
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    if let date = document.formattedDate(language: map.language) {
                        Text(date)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Text(document.item.title)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("announcement.reader.title")
                    Text(document.item.description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .textSelection(.enabled)

                Divider()

                ForEach(document.blocks.indices, id: \.self) { index in
                    blockView(document.blocks[index])
                }

                AnnouncementSupportFooter()
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .softScrollEdges(edges: .top)
        .background(Color(uiColor: .systemBackground))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let url = document.articleURL {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    ShareLink(item: url, subject: Text(document.item.title))
                        .accessibilityIdentifier("announcement.share")
                    Link(destination: url) { Image(systemName: "safari") }
                        .accessibilityLabel("\(map.ui("notification.visit")) \(document.item.title)")
                }
            }
            if let close {
                ToolbarItem(placement: .topBarTrailing) {
                    PanelCloseButton(label: map.ui("common.close"), action: close)
                        .accessibilityIdentifier("announcement.close")
                }
            }
        }
    }

    @ViewBuilder private func blockView(_ block: AnnouncementBlock) -> some View {
        switch block {
        case let .heading(level, text):
            Text(text)
                .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
                .textSelection(.enabled)
        case .paragraph(let text):
            paragraph(text)
        case let .listItem(marker, paragraphs):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(paragraphs.indices, id: \.self) { index in
                        paragraph(paragraphs[index])
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 4)
        case .divider:
            Divider()
        case let .image(url, alt):
            AnnouncementImage(url: url, alt: alt)
        }
    }

    private func paragraph(_ value: AttributedString) -> some View {
        Text(value)
            .font(.body)
            .lineSpacing(4)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SupportChannelsSection: View {
    var body: some View {
        Section {
            SupportChannelDock(surface: Color(uiColor: .secondarySystemGroupedBackground))
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets(top: 10, leading: 0, bottom: 12, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
    }
}

private struct SupportChannelDock: View {
    let surface: Color
    @Environment(MapState.self) private var map

    var body: some View {
        VStack(spacing: 8) {
            Text(map.ui("notification.support"))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 2) {
                    channelButtons
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(surface, in: Capsule())
                .overlay(Capsule().strokeBorder(Color(uiColor: .separator).opacity(0.28), lineWidth: 0.5))

                LazyVGrid(columns: Array(repeating: GridItem(.fixed(42), spacing: 4), count: 3), spacing: 4) {
                    channelButtons
                }
                .padding(8)
                .background(surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color(uiColor: .separator).opacity(0.28), lineWidth: 0.5)
                )
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var channelButtons: some View {
        ForEach(SupportChannel.all) { channel in
            Link(destination: channel.url) {
                channel.icon
                    .foregroundStyle(.primary.opacity(0.74))
                    .frame(width: 40, height: 34)
                    .contentShape(Capsule())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(map.ui("notification.visit")) \(channel.name)")
        }
    }
}

struct SupportChannel: Identifiable {
    let name: String
    let asset: String
    let url: URL
    private let iconSize: CGSize
    private let cropLeadingMark: Bool

    var id: String { name }
    @MainActor @ViewBuilder var icon: some View {
        if cropLeadingMark {
            // Bilibili's bundled asset places its TV emblem ahead of the wordmark;
            // keep LTR cropping so RTL locales do not slice the emblem off.
            OEMAssetImage(name: asset, template: true)
                .scaledToFill()
                .frame(width: iconSize.width, height: iconSize.height, alignment: .leading)
                .clipped()
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityHidden(true)
        } else {
            OEMAssetImage(name: asset, template: true)
                .scaledToFit()
                .frame(width: iconSize.width, height: iconSize.height)
                .accessibilityHidden(true)
        }
    }

    private init(_ name: String, _ asset: String, _ url: String, width: CGFloat, height: CGFloat,
                 cropLeadingMark: Bool = false) {
        self.name = name
        self.asset = asset
        self.url = URL(string: url)!
        self.iconSize = CGSize(width: width, height: height)
        self.cropLeadingMark = cropLeadingMark
    }

    static let all = [
        Self("Discord", "discordicon", "https://discord.gg/BFMAKZSUG7", width: 20, height: 16),
        Self("GitHub", "ghicon", "https://github.com/Terra-Online/Atlos", width: 17.5, height: 17.5),
        Self("Bilibili", "bilibili", "https://space.bilibili.com/9667080", width: 18.5, height: 16.5,
             cropLeadingMark: true),
        Self("X", "x", "https://x.com/OpenEndfieldMap", width: 15, height: 15),
        Self("Bluesky", "bluesky", "https://bsky.app/profile/opendfieldmap.bsky.social", width: 18, height: 16.5),
        Self("QQ", "qqicon", "https://qm.qq.com/q/JHOUzDFnus", width: 22, height: 22)
    ]
}

private struct AnnouncementSupportFooter: View {
    var body: some View {
        VStack(spacing: 16) {
            Divider()
            SupportChannelDock(surface: Color(uiColor: .secondarySystemBackground))
        }
        .padding(.top, 8)
    }
}

private struct AnnouncementDocument: Identifiable, Sendable {
    static let blog = URL(string: "https://blog.opendfieldmap.org")!

    let item: OEMAPI.Announcement
    let blocks: [AnnouncementBlock]
    let articleURL: URL?
    private let date: Date?

    var id: String { item.id }

    init(item: OEMAPI.Announcement, reusing previous: Self?) {
        self.item = item
        if let previous, previous.item.content == item.content {
            blocks = previous.blocks
        } else {
            blocks = AnnouncementBlock.parse(item.content)
        }
        articleURL = item.url.flatMap(Self.webURL)
        let style = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().dateSeparator(.dash)
        date = item.date.flatMap { try? style.parse($0) }
    }

    func formattedDate(language: String) -> String? {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
            .locale(Locale(identifier: language))
        style.timeZone = .gmt
        return date?.formatted(style) ?? item.date
    }

    static func webURL(_ value: String) -> URL? {
        guard !value.isEmpty, let url = URL(string: value, relativeTo: blog)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

private actor AnnouncementStore {
    static let shared = AnnouncementStore()

    private var memory: [String: [AnnouncementDocument]] = [:]
    private var requests: [String: UUID] = [:]
    private let defaults = UserDefaults.standard

    func cached(locale: String) -> [AnnouncementDocument]? {
        if let documents = memory[locale] { return documents }
        guard let data = defaults.data(forKey: cacheKey(locale)), let documents = try? decode(data, locale: locale) else { return nil }
        memory[locale] = documents
        return documents
    }

    func refresh(locale: String, force: Bool) async throws -> [AnnouncementDocument] {
        try Task.checkCancellation()
        let id = UUID()
        requests[locale] = id
        defer { if requests[locale] == id { requests[locale] = nil } }

        let url = AnnouncementDocument.blog.appendingPathComponent("api/\(locale)/announcements")
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if force { request.cachePolicy = .reloadIgnoringLocalCacheData }
        let (data, response) = try await OEMAPI.session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        try Task.checkCancellation()
        guard requests[locale] == id else { throw CancellationError() }
        let documents = try decode(data, locale: locale)
        try Task.checkCancellation()
        memory[locale] = documents
        defaults.set(data, forKey: cacheKey(locale))
        return documents
    }

    private func decode(_ data: Data, locale: String) throws -> [AnnouncementDocument] {
        let items = try JSONDecoder().decode([OEMAPI.Announcement].self, from: data)
        let previous = Dictionary(uniqueKeysWithValues: (memory[locale] ?? []).map { ($0.id, $0) })
        var seen: Set<String> = []
        return items.compactMap { item in
            guard seen.insert(item.id).inserted else { return nil }
            return AnnouncementDocument(item: item, reusing: previous[item.id])
        }
    }

    private func cacheKey(_ locale: String) -> String { "announcement.feed.v1.\(locale)" }
}

private enum AnnouncementBlock: Sendable {
    case heading(Int, AttributedString)
    case paragraph(AttributedString)
    case listItem(marker: String, paragraphs: [AttributedString])
    case divider
    case image(URL, String)

    static func parse(_ markdown: String) -> [Self] {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let end = lines.lastIndex { !trim($0).isEmpty }.map { $0 + 1 } ?? 0
        var blocks: [Self] = []
        var index = 0

        while index < end {
            let line = trim(lines[index])
            if line.isEmpty {
                index += 1
            } else if let standaloneLine = standalone(line) {
                if let block = standaloneLine { blocks.append(block) }
                index += 1
            } else if let first = listMarker(lines[index]) {
                let start = index
                var list: [Self] = []
                while index < end, standalone(trim(lines[index])) == nil,
                      let marker = listMarker(lines[index]), marker.kind == first.kind {
                    list.append(parseItem(lines, index: &index, end: end, marker: marker))
                    while index < end, trim(lines[index]).isEmpty { index += 1 }
                }
                let raw = lines[start..<index].joined(separator: "\n")
                let legacy = index == end && first.bullet &&
                    raw.contains("](https://discord.gg/BFMAKZSUG7)") &&
                    raw.contains("](mailto:support@opendfieldmap.org)")
                if !legacy { blocks.append(contentsOf: list) }
            } else {
                var paragraph = [line]
                index += 1
                while index < end {
                    let next = trim(lines[index])
                    guard !next.isEmpty, standalone(next) == nil, listMarker(lines[index]) == nil else { break }
                    paragraph.append(next)
                    index += 1
                }
                blocks.append(.paragraph(inline(paragraph.joined(separator: "\n"))))
            }
        }
        return blocks
    }

    private struct ListMarker {
        let kind: Character
        let bullet: Bool
        let indent: Int
        let label: String
        let content: String
    }

    private static func listMarker(_ line: Substring) -> ListMarker? {
        guard let match = line.wholeMatch(of: #/^([ ]{0,3})([-*+]|\d{1,9}[.)])([ \t]+)(.+)$/#),
              let kind = match.2.last else { return nil }
        let bullet = "-*+".contains(kind)
        return ListMarker(kind: kind, bullet: bullet, indent: match.1.count + match.2.count + match.3.count,
                          label: bullet ? "•" : String(match.2), content: trim(match.4))
    }

    private static func parseItem(_ lines: [Substring], index: inout Int, end: Int, marker: ListMarker) -> Self {
        var paragraphs: [AttributedString] = []
        var current = [marker.content]
        index += 1
        while index < end {
            let raw = lines[index]
            let line = trim(raw)
            if line.isEmpty {
                if !current.isEmpty {
                    paragraphs.append(inline(current.joined(separator: "\n")))
                    current.removeAll()
                }
            } else if raw.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0, { $0 + ($1 == "\t" ? 4 : 1) }) >= marker.indent {
                current.append(line)
            } else if !current.isEmpty, standalone(line) == nil, listMarker(raw) == nil {
                current.append(line)
            } else {
                break
            }
            index += 1
        }
        if !current.isEmpty { paragraphs.append(inline(current.joined(separator: "\n"))) }
        return .listItem(marker: marker.label, paragraphs: paragraphs)
    }

    private static func standalone(_ line: String) -> Self?? {
        if ["---", "***", "___"].contains(line) { return .some(.divider) }
        if let match = line.wholeMatch(of: #/^(#{1,6})[ \t]+(.+)$/#) {
            return .some(.heading(match.1.count, inline(String(match.2))))
        }
        if let match = line.wholeMatch(of: #/^!\[([^\]]*)\]\((\S+)\)$/#) {
            if let url = AnnouncementDocument.webURL(String(match.2)) {
                return .some(.image(url, String(match.1)))
            }
            let alt = String(match.1).trimmingCharacters(in: .whitespaces)
            return .some(alt.isEmpty ? nil : .paragraph(AttributedString(alt)))
        }
        return nil
    }

    private static func trim(_ text: Substring) -> String {
        text.trimmingCharacters(in: .whitespaces)
    }

    private static func inline(_ markdown: String) -> AttributedString {
        var text = (try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(markdown)
        let link = AttributeScopes.FoundationAttributes.LinkAttribute.self
        let image = AttributeScopes.FoundationAttributes.ImageURLAttribute.self
        for run in Array(text.runs) {
            if let url = run[link] {
                if url.relativeString.hasPrefix("/blogs/") {
                    text[run.range][link] = AnnouncementDocument.webURL(url.relativeString)
                } else if !["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                    text[run.range][link] = nil
                }
            }
            if let url = run[image] {
                text[run.range][image] = url.relativeString.hasPrefix("/blogs/")
                    ? AnnouncementDocument.webURL(url.relativeString)
                    : AnnouncementDocument.webURL(url.absoluteString)
            }
        }
        return text
    }
}

private struct AnnouncementImage: View {
    let url: URL
    let alt: String

    @Environment(MapState.self) private var map
    @Environment(\.displayScale) private var scale
    @State private var width: CGFloat = 0
    @State private var attempt = 0
    @State private var phase = Phase.loading
    @State private var inspecting = false

    private enum Phase {
        case loading, loaded(UIImage), failed
    }

    private struct Request: Equatable {
        let url: URL
        let pixels: Int
        let attempt: Int
    }

    var body: some View {
        let request = Request(url: url, pixels: Int((width * scale).rounded(.up)), attempt: attempt)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(spacing: 8) {
            Group {
                switch phase {
                case .loading:
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 120)
                case .loaded(let image):
                    Button { inspecting = true } label: {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .accessibilityHidden(true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(alt.isEmpty ? Text(Image(systemName: "photo")) : Text(alt))
                    .accessibilityIdentifier("announcement.figure")
                    .fullScreenCover(isPresented: $inspecting) {
                        AnnouncementImagePreview(url: url, alt: alt, thumbnail: image)
                    }
                case .failed:
                    Button { attempt += 1 } label: {
                        Label(map.ui("userHub.retry"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            .background(Color(uiColor: .secondarySystemBackground))
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.08)).allowsHitTesting(false) }

            if !alt.isEmpty {
                Text(alt)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .task(id: request) {
            guard request.pixels > 0 else { return }
            if case .failed = phase { phase = .loading }
            do {
                let image = try await AnnouncementMedia.shared.image(url, pixels: request.pixels)
                guard !Task.isCancelled else { return }
                phase = .loaded(image)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed
            }
        }
    }
}

private actor AnnouncementMedia {
    static let shared = AnnouncementMedia()
    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 32
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    func image(_ url: URL, pixels: Int) async throws -> UIImage {
        let key = "\(pixels):\(url.absoluteString)" as NSString
        if let image = cache.object(forKey: key) { return image }
        let (data, response) = try await URLSession.shared.data(from: url)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw URLError(.cannotDecodeContentData) }
        let image = UIImage(cgImage: thumbnail)
        cache.setObject(image, forKey: key, cost: thumbnail.bytesPerRow * thumbnail.height)
        return image
    }
}

private struct AnnouncementImagePreview: View {
    let url: URL
    let alt: String
    let thumbnail: UIImage

    @Environment(MapState.self) private var map
    @Environment(\.dismiss) private var dismiss
    @State private var largerImage: UIImage?

    var body: some View {
        NavigationStack {
            ZoomableAnnouncementImage(image: largerImage ?? thumbnail, alt: alt)
                .background(Color(uiColor: .systemBackground))
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        PanelCloseButton(label: map.ui("common.close")) { dismiss() }
                            .accessibilityIdentifier("announcement.figure.close")
                    }
                }
        }
        .task(id: url) {
            if let image = try? await AnnouncementMedia.shared.image(url, pixels: 4096), !Task.isCancelled {
                largerImage = image
            }
        }
    }
}

private struct ZoomableAnnouncementImage: UIViewRepresentable {
    let image: UIImage
    let alt: String

    func makeUIView(context: Context) -> ZoomScrollView { ZoomScrollView() }

    func updateUIView(_ view: ZoomScrollView, context: Context) {
        if view.imageView.image !== image {
            view.imageView.image = image
            view.setNeedsLayout()
        }
        view.imageView.accessibilityLabel = alt.isEmpty ? nil : alt
    }

    final class ZoomScrollView: UIScrollView, UIScrollViewDelegate {
        let imageView = UIImageView()
        private var fittedSize: CGSize = .zero
        private var viewportSize: CGSize = .zero

        init() {
            super.init(frame: .zero)
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 4
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            imageView.isAccessibilityElement = true
            imageView.accessibilityTraits = .image
            imageView.contentMode = .scaleAspectFit
            addSubview(imageView)
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(zoomOnDoubleTap))
            doubleTap.numberOfTapsRequired = 2
            addGestureRecognizer(doubleTap)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let size = imageView.image?.size, size.width > 0, size.height > 0,
                  bounds.width > 0, bounds.height > 0 else { return }
            let fit = min(bounds.width / size.width, bounds.height / size.height)
            let fitted = CGSize(width: size.width * fit, height: size.height * fit)
            if viewportSize != bounds.size || abs(fitted.width - fittedSize.width) > 1 || abs(fitted.height - fittedSize.height) > 1 {
                viewportSize = bounds.size
                fittedSize = fitted
                setZoomScale(1, animated: false)
                imageView.frame = CGRect(origin: .zero, size: fitted)
                contentSize = fitted
            }
            centerImage()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

        private func centerImage() {
            imageView.center = CGPoint(x: max(contentSize.width, bounds.width) / 2,
                                       y: max(contentSize.height, bounds.height) / 2)
        }

        @objc private func zoomOnDoubleTap(_ gesture: UITapGestureRecognizer) {
            if zoomScale > minimumZoomScale {
                setZoomScale(minimumZoomScale, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
                zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                width: size.width, height: size.height), animated: true)
            }
        }
    }
}
