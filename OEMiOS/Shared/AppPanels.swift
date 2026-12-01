import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct AppPanels: View {
    let panel: AppPanel
    @Environment(\.dismiss) private var dismiss
    @Environment(MapState.self) private var map
    @Environment(AccountState.self) private var account
    var body: some View {
        NavigationStack {
            Group {
                switch panel {
                case .account: AccountPanel()
                case .contributions: UserCenterPanel()
                case .notifications: NotificationsPanel()
                case .announcements: AnnouncementsPanel()
                case .settings: SettingsPanel()
                case .language: LanguagePanel()
                case .locator: LocatorPanel()
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: {
                        Text(map.ui("common.close"))
                    }
                }
            }
        }
        .environment(\.locale, Locale(identifier: map.language))
        .environment(\.layoutDirection, map.layoutDirection)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(.regularMaterial)
        .font(panel == .language ? .body : OEMType.body(map.language))
    }
}

private struct FadingText: View {
    let text: String
    var alignment: Alignment = .leading
    var sizingTexts: [String] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Measure every localized title so the toolbar host keeps the same
        // intrinsic width while the outgoing and incoming text crossfade.
        ZStack(alignment: alignment) {
            ForEach(sizingTexts, id: \.self) { sample in
                Text(sample).hidden().accessibilityHidden(true)
            }
            Text(text)
                .id(text)
                .transition(.opacity)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityAddTraits(.isStaticText)
    }
}

private struct SettingsPanel: View {
    @Environment(MapState.self) private var map
    @State private var importing = false
    @State private var exporting = false
    @State private var document: MarkerDocument?
    @State private var storageError: String?
    @State private var availableWidth: CGFloat = 0
    private var wide: Bool { availableWidth > 576 }

    var body: some View {
        @Bindable var map = map
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                section(title: "settings.mapPrefs.title") {
                    preferenceGrid([
                        ("settings.mapPrefs.hideCompleted", $map.hideCompleted),
                        ("trigger.clusterMode", $map.clusterEnabled),
                        ("trigger.boundaryMode", $map.boundaryEnabled),
                        ("trigger.labelName", $map.labelsEnabled),
                    ])
                }
                section(title: "settings.theme.title", hint: "settings.theme.hint") {
                    if wide {
                        HStack(spacing: 9.6) {
                            ForEach(["light", "dark", "auto"], id: \.self) { theme in themeCard(theme) }
                        }
                    } else {
                        VStack(spacing: 9.6) {
                            HStack(spacing: 9.6) {
                                themeCard("light")
                                themeCard("dark")
                            }
                            themeCard("auto")
                        }
                    }
                }
                section(title: "storage.title") {
                    HStack(alignment: .firstTextBaseline) {
                        Text(map.ui("storage.filtersAndMarkers"))
                        Spacer(minLength: 8)
                        Text(map.ui("sync.conflict.total") + ": " + String(map.collected.count))
                            .font(OEMType.number(14))
                    }.font(.custom("HarmonyOSSans-Regular", size: 14.4))
                    HStack(spacing: 8) {
                        storageAction("storage.export") {
                            storageError = nil
                            document = MarkerDocument(collected: map.collected, filters: map.selectionOrder, highlighted: map.highlighted)
                            exporting = true
                        }
                        storageAction("storage.import") {
                            storageError = nil
                            importing = true
                        }
                    }
                    if let storageError {
                        Text(map.message(storageError)).font(.custom("HarmonyOSSans-Regular", size: 13.6))
                            .foregroundStyle(.red)
                            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.08))
                    }
                    OEMRichText(html: map.ui("storage.policy").components(separatedBy: "</p>").dropFirst().joined(separator: "</p>"))
                        .font(.custom("HarmonyOSSans-Regular", size: 13.6))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(OEMPalette.panel)
        .foregroundStyle(OEMPalette.text)
        .background(GeometryReader { geometry in
            Color.clear.onAppear { availableWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { _, width in availableWidth = width }
        })
        .navigationTitle(map.ui("settings.title"))
        .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: "oem-marker-data") { result in
            if case .failure(let error) = result { storageError = error.localizedDescription }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let imported = try MarkerDocument(data: Data(contentsOf: url))
                map.mergeCollected(imported.collected)
                map.replaceHighlighted(map.highlighted.union(imported.highlighted).union(imported.collected))
                for id in imported.filters where map.catalog.items.contains(where: { $0.id == id }) {
                    map.setSelected(id, selected: true)
                }
                storageError = nil
            } catch { storageError = error.localizedDescription }
        }
    }
    private func section<Content: View>(title: String, hint: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(OEMType.text(map.ui(title), size: 16, emphasis: true, locale: map.language))
                    .tracking(-0.3)
                if let hint {
                    OEMRichText(html: map.ui(hint))
                        .font(.custom("HarmonyOSSans-Regular", size: 13.6).weight(.semibold))
                        .tracking(-0.2)
                }
            }
            content()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func preferenceGrid(_ items: [(key: String, enabled: Binding<Bool>)]) -> some View {
        // Each column retains its own vertical guide, including at the single-column breakpoint.
        HStack(alignment: .top, spacing: 8) {
            preferenceColumn(wide ? items.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element) : items)
            if wide {
                preferenceColumn(items.enumerated().filter { !$0.offset.isMultiple(of: 2) }.map(\.element))
            }
        }
    }

    private func preferenceColumn(_ items: [(key: String, enabled: Binding<Bool>)]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items, id: \.key) { item in
                OEMToggle(label: map.ui(item.key), enabled: item.enabled)
                .font(.custom("HarmonyOSSans-Regular", size: 14.4).weight(.semibold))
                .padding(.vertical, 3.2)
                .padding(.leading, 8)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1).fill(OEMPalette.text.opacity(0.75)).frame(width: 3)
            }
    }

    private func themeCard(_ mode: String) -> some View {
        SettingsThemeCard(mode: mode, title: map.ui("settings.theme." + mode), currentLabel: map.ui("language.current"), selected: map.theme == mode) {
            map.theme = mode
        }
    }

    private func storageAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(OEMType.text(map.ui(title), size: 14.4, emphasis: true, locale: map.language))
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(OEMPalette.selection, in: RoundedRectangle(cornerRadius: 3))
                .overlay(alignment: .leading) { Rectangle().fill(OEMPalette.accent).frame(width: 3) }
        }.buttonStyle(.plain)
    }
}

private struct SettingsThemeCard: View {
    let mode: String
    let title: String
    let currentLabel: String
    let selected: Bool
    let select: () -> Void
    @State private var hovered = false
    private var foreground: Color { mode == "light" ? OEMPalette.charcoal : OEMPalette.paper }
    private var background: Color {
        switch mode {
        case "light": return hovered ? Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255) : OEMPalette.paper
        case "dark": return selected || hovered ? OEMPalette.charcoal : OEMPalette.ink
        default: return Color(white: hovered ? 102 / 255 : 161 / 255)
        }
    }
    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.custom("HarmonyOSSans-Regular", size: 18.4).weight(.bold))
                        .tracking(-0.3).lineLimit(1).minimumScaleFactor(0.75)
                    Text(currentLabel).font(.custom("LangOrigin-DB", size: 13.6))
                        .foregroundStyle(OEMPalette.charcoal)
                        .padding(.horizontal, 5).frame(height: 20)
                        .background(OEMPalette.accent, in: RoundedRectangle(cornerRadius: 4))
                        .opacity(selected ? 1 : 0)
                }.frame(maxWidth: .infinity, alignment: .leading)
                OEMAssetImage(name: "darkmode", template: true).scaledToFit()
                    .frame(width: 32, height: 32)
                    .rotation3DEffect(.degrees(mode == "dark" ? 180 : 0), axis: (x: 2, y: 1, z: 0))
                    .shadow(color: .black.opacity(0.3), radius: 1.5)
            }
            .padding(.leading, 14).padding(.trailing, 8)
            .frame(maxWidth: .infinity).frame(height: 57.6)
            .foregroundStyle(foreground)
            .background(background, in: RoundedRectangle(cornerRadius: 3))
            .overlay(alignment: .leading) {
                Rectangle().fill(selected ? OEMPalette.accent : hovered ? Color(red: 1, green: 229 / 255, blue: 36 / 255) : foreground)
                    .frame(width: 4, height: 46.08).padding(.leading, 5)
            }
            .shadow(color: .black.opacity(hovered ? 0.35 : 0.25), radius: 4)
        }.buttonStyle(.plain).onHover { hovered = $0 }
            .accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct LanguagePanel: View {
    @Environment(MapState.self) private var map
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let titleSamples = Array(Set(Localization.bundled.catalogs.values.compactMap {
        $0.ui["language.title"]
    })).sorted()

    var body: some View {
        List {
            languageSection(full: true)
            languageSection(full: false)
        }
        // Direction changes require a fresh native list container; reused cells
        // can otherwise retain the opposite direction's mirroring transform.
        .id(map.layoutDirection)
        .listStyle(.insetGrouped)
        .font(.body)
        .navigationTitle(map.ui("language.title"))
        .toolbar {
            ToolbarItem(placement: .principal) {
                FadingText(text: map.ui("language.title"), alignment: .center, sizingTexts: Self.titleSamples)
                    .font(.headline)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    private func languageSection(full: Bool) -> some View {
        let key = full ? "fullSupport" : "uiOnly"
        return Section {
            ForEach(Localization.bundled.languages.filter { $0.full == full }) { language in
                languageRow(language)
            }
        } header: {
            VStack(alignment: .leading, spacing: 4) {
                FadingText(text: map.ui("language." + key))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                FadingText(text: map.ui("language." + key + "Hint"))
                    .font(.footnote)
                    .foregroundStyle(Color.primary.opacity(0.72))
            }
            .textCase(nil)
        } footer: {
            if !full {
                OEMRichText(html: map.ui("language.fyi"))
                    .foregroundStyle(Color.primary.opacity(0.72))
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: map.language)
            }
        }
    }

    private func languageRow(_ language: Localization.Language) -> some View {
        let selected = map.language == language.id
        return Button {
            map.language = language.id
        } label: {
            HStack {
                Text(language.label).foregroundStyle(Color.primary)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(language.label)
        .accessibilityIdentifier("language." + language.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct AnnouncementsPanel: View {
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @State private var items: [OEMAPI.Announcement] = []
    @State private var selectedID: String?
    @State private var loading = false
    @State private var width: CGFloat = 0
    @State private var requestID = UUID()
    private static let blog = URL(string: "https://blog.opendfieldmap.org")!
    private var selected: OEMAPI.Announcement? { items.first { $0.id == selectedID } ?? items.first }
    var body: some View {
        VStack(spacing: 0) {
            if !items.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(items) { item in
                            Button { selectedID = item.id } label: {
                                Text(OEMType.text(item.title, size: 14.4, emphasis: true, locale: map.language))
                                    .tracking(-0.2).lineLimit(1).padding(.horizontal, 10).padding(.vertical, 6)
                                    .foregroundStyle(selected?.id == item.id ? OEMPalette.ink : scheme == .dark ? OEMPalette.charcoal : Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255))
                                    .background(selected?.id == item.id ? OEMPalette.accent : scheme == .dark ? Color(white: 0.8) : OEMPalette.stats)
                                    .overlay(alignment: .bottom) {
                                        if selected?.id == item.id {
                                            OEMDisclosure().fill(OEMPalette.accent).frame(width: 6, height: 12)
                                                .rotationEffect(.degrees(-90)).offset(y: 6)
                                        }
                                    }
                            }.buttonStyle(.plain).help(item.description)
                                .accessibilityAddTraits(selected?.id == item.id ? .isSelected : [])
                        }
                    }.padding(.bottom, 6)
                }
                if let selected {
                    Text(OEMType.text(selected.description, size: width <= 768 ? 16 : 18, emphasis: true, locale: map.language))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .foregroundStyle(Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255))
                        .background(scheme == .dark ? OEMPalette.ink : OEMPalette.charcoal)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if loading { ProgressView().frame(maxWidth: .infinity).padding(12) }
                    if let selected {
                        if let date = selected.date {
                            Text(date).font(OEMType.number(12)).foregroundStyle(OEMPalette.text.opacity(0.7))
                        }
                        AnnouncementBody(markdown: selected.content, baseURL: Self.blog, availableWidth: max(0, width - 16))
                        if let raw = selected.url, let url = URL(string: raw, relativeTo: Self.blog)?.absoluteURL,
                           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                            Link(selected.title, destination: url).font(.custom("HarmonyOSSans-Regular", size: 14.8))
                        }
                    } else if !loading {
                        Text(map.ui("announcement.empty")).font(.custom("HarmonyOSSans-Regular", size: 14.8))
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 16)
                    }
                }.padding(.horizontal, 8).padding(.top, 8).padding(.bottom, max(32, width * 0.3))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(selected?.id)
            .refreshable { await load() }
        }
        .padding(.horizontal, 10).padding(.top, 10)
        .background(scheme == .dark ? OEMPalette.ink : Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255))
        .foregroundStyle(OEMPalette.text)
        .tint(scheme == .dark ? OEMPalette.accent : Color(red: 217 / 255, green: 98 / 255, blue: 72 / 255))
        .background(GeometryReader { geometry in
            Color.clear.onAppear { width = geometry.size.width - 20 }
                .onChange(of: geometry.size.width) { _, value in width = value - 20 }
        })
        .navigationTitle(map.ui("announcement.title"))
        .task(id: map.language) { await load() }
    }
    private func load() async {
        let request = UUID()
        requestID = request
        loading = true
        defer { if requestID == request { loading = false } }
        do {
            let locale = map.docsLocale
            let response: [OEMAPI.Announcement] = try await OEMAPI.request("api/\(locale)/announcements", base: Self.blog)
            guard requestID == request, !Task.isCancelled else { return }
            items = response
            if !items.contains(where: { $0.id == selectedID }) { selectedID = items.first?.id }
        } catch {}
    }
}

/// Announcement payloads are Markdown, unlike the community HTML contract.
/// Keep the block layout here until a shared document renderer owns both formats.
private struct AnnouncementBody: View {
    let markdown: String
    let baseURL: URL
    let availableWidth: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(AnnouncementBlock.parse(markdown, baseURL: baseURL).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let value):
                    inline(value).font(.custom("HarmonyOSSans-Regular", size: level == 1 ? 25.6 : level == 2 ? 18 : 15.2).weight(.bold))
                        .padding(.top, level == 1 ? 0 : level == 2 ? 16 : 12.8)
                case .paragraph(let value):
                    inline(value)
                case .listItem(let marker, let value):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(marker).frame(minWidth: 14, alignment: .trailing)
                        inline(value).frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(.leading, 7)
                case .divider:
                    Rectangle().fill(Color(white: 0.8)).frame(height: 2).padding(.vertical, 12.8)
                case .image(let url, let alt):
                    AnnouncementImage(url: url, alt: alt)
                        .frame(maxWidth: availableWidth * (availableWidth <= 768 ? 0.8 : 0.6))
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
            }
        }
        .font(.custom("HarmonyOSSans-Regular", size: 14.8).weight(.semibold))
        .tracking(-0.2)
        .textSelection(.enabled)
    }
    private func inline(_ value: String) -> Text {
        var text = (try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(value)
        // Match the safe schemes rendered by the web Markdown surface.
        for run in Array(text.runs) {
            if let url = run.link, !["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                text[run.range].link = nil
            }
        }
        return Text(text)
    }
}

private struct AnnouncementImage: View {
    let url: URL
    let alt: String
    @State private var attempt = 0
    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image): image.resizable().scaledToFit()
            case .failure:
                Button { attempt += 1 } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.clockwise")
                        if !alt.isEmpty { Text(alt) }
                    }.frame(maxWidth: .infinity, minHeight: 96)
                }.buttonStyle(.plain)
            default: ProgressView().frame(maxWidth: .infinity, minHeight: 96)
            }
        }
        .id(attempt)
        .accessibilityLabel(alt)
        .overlay(Rectangle().strokeBorder(Color(red: 245 / 255, green: 240 / 255, blue: 235 / 255), lineWidth: 2))
        .shadow(color: .black.opacity(0.6), radius: 4)
    }
}

private enum AnnouncementBlock {
    case heading(Int, String), paragraph(String), listItem(String, String), divider, image(URL, String)

    static func parse(_ markdown: String, baseURL: URL) -> [Self] {
        var blocks: [Self] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
        }
        let imagePattern = try? NSRegularExpression(pattern: #"^!\[([^\]]*)\]\(([^\s]+)\)$"#)
        let listPattern = try? NSRegularExpression(pattern: #"^(\d+\.|[-*+])\s+(.+)$"#)
        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { flush(); continue }
            if ["---", "***", "___"].contains(line) { flush(); blocks.append(.divider); continue }
            let headingCount = line.prefix(while: { $0 == "#" }).count
            if (1...6).contains(headingCount), line.dropFirst(headingCount).first == " " {
                flush(); blocks.append(.heading(headingCount, String(line.dropFirst(headingCount + 1)))); continue
            }
            let range = NSRange(line.startIndex..., in: line)
            if let match = imagePattern?.firstMatch(in: line, range: range),
               let altRange = Range(match.range(at: 1), in: line), let urlRange = Range(match.range(at: 2), in: line),
               let url = URL(string: String(line[urlRange]), relativeTo: baseURL)?.absoluteURL,
               ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                flush(); blocks.append(.image(url, String(line[altRange]))); continue
            }
            if let match = listPattern?.firstMatch(in: line, range: range),
               let markerRange = Range(match.range(at: 1), in: line), let textRange = Range(match.range(at: 2), in: line) {
                flush(); let marker = String(line[markerRange]); blocks.append(.listItem(marker.last == "." ? marker : "•", String(line[textRange]))); continue
            }
            paragraph.append(line)
        }
        flush()
        return blocks
    }
}

struct ArchiveContent: View {
    @Environment(MapState.self) private var map
    let type: String
    let language: String
    @State private var content: String?
    private struct File: Decodable { let content: String }
    var body: some View {
        Group {
            if let content {
                DisclosureGroup(map.ui("detail.readFullText")) { OEMRichText(html: content).padding(.vertical, 12) }
                    .padding(12).background(OEMPalette.panel, in: RoundedRectangle(cornerRadius: 6))
            }
        }.task(id: type + language) {
            content = nil
            let locale = map.messages.contentLanguage
            guard let url = Bundle.main.resourceURL?.appendingPathComponent("Assets/files/text/\(locale)/\(type).json") else { return }
            let loaded = await Task.detached {
                guard let data = try? Data(contentsOf: url) else { return Optional<String>.none }
                return try? JSONDecoder().decode(File.self, from: data).content
            }.value
            if !Task.isCancelled { content = loaded }
        }
    }
}

struct PointSearchResults: View {
    @Environment(MapState.self) private var map
    @State private var results: [SearchIndex.Result] = []
    @State private var loading = false
    @State private var generation = UUID()
    private var requestKey: String { map.query + "|" + map.messages.contentLanguage + "|" + map.region + "|" + (map.currentSubregion ?? "") }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(map.ui("search.results", ["count": String(results.count)])).font(OEMType.number(14.4))
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }
            ForEach(results) { result in
                Button {
                    if let id = result.pointID, let point = map.catalog.points.values.joined().first(where: { $0.id == id }) {
                        map.show(point)
                    } else { map.setSelected(result.id, selected: !map.selected.contains(result.id)) }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        OEMItemImage(name: map.catalog.items.first(where: { $0.id == result.id })?.icon ?? result.id)
                            .frame(width: 40, height: 40)
                        VStack(alignment: .leading, spacing: 5) {
                            if result.binderMatched && !result.binder.isEmpty {
                                Text(highlight(result.binder)).font(OEMType.body(map.language, size: 13)).foregroundStyle(OEMPalette.muted)
                            }
                            Text(highlight(title(result))).font(OEMType.body(map.language, size: 14.4)).multilineTextAlignment(.leading)
                            if !result.snippet.isEmpty {
                                Text(highlight(result.snippet)).font(OEMType.body(map.language, size: 12)).lineLimit(3).multilineTextAlignment(.leading)
                            } else {
                                Text("\(map.ui("detail.stat.world")): \(result.world) · \(map.ui("detail.stat.main")): \(result.main) · \(map.ui("detail.stat.sub")): \(result.sub)")
                                    .font(OEMType.number(12)).foregroundStyle(OEMPalette.stats)
                            }
                            HStack(spacing: 6) {
                                ForEach(result.regions, id: \.self) { region in
                                    OEMAssetImage(name: "_" + region, template: true).scaledToFit().frame(width: 18, height: 18)
                                        .help(result.subregions.joined(separator: " · "))
                                        .accessibilityLabel(regionName(region))
                                }
                                if let point = result.pointID { Text(point).font(OEMType.number(10)).foregroundStyle(OEMPalette.muted) }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(8).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .modifier(ItemSelection(selected: map.selected.contains(result.id)))
            }
        }
        .foregroundStyle(OEMPalette.text)
        .padding(12).background(OEMPalette.panel, in: RoundedRectangle(cornerRadius: 3))
        .task(id: requestKey) { await search() }
    }
    private func title(_ result: SearchIndex.Result) -> String {
        map.catalog.items.first(where: { $0.id == result.id }).map { map.title($0) } ?? result.title
    }
    private func regionName(_ key: String) -> String {
        let code = ["Valley_4": "VL", "Wuling": "WL", "Dijiang": "DJ"][key] ?? key
        return map.messages.region[code + ".main"] ?? key
    }
    private func highlight(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        let needle = map.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return value }
        var start = value.startIndex
        while start < value.endIndex, let range = value[start...].range(of: needle, options: [.caseInsensitive, .widthInsensitive]) {
            value[range].foregroundColor = OEMPalette.accentWarm
            value[range].inlinePresentationIntent = .stronglyEmphasized
            start = range.upperBound
        }
        return value
    }
    @MainActor private func search() async {
        let token = UUID(), key = requestKey, query = map.query
        generation = token; loading = true
        defer { if generation == token { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(180))
            let found = try await SearchIndex.shared.search(query, locale: map.messages.contentLanguage, region: map.region, subregion: map.currentSubregion)
            guard generation == token, key == requestKey, !Task.isCancelled else { return }
            results = found
        } catch {
            if generation == token && !Task.isCancelled { results = [] }
        }
    }
}

/// Uses the web client's version-3 export, including legacy numeric marker IDs.
private struct MarkerDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let collected: Set<String>
    let filters: [String]
    let highlighted: Set<String>
    init(collected: Set<String>, filters: [String], highlighted: Set<String>) {
        self.collected = collected
        self.highlighted = highlighted
        self.filters = filters
    }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        try self.init(data: data)
    }
    init(data: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["version"] is NSNumber,
              let active = object["activePoints"] as? [Any],
              let selected = object["selectedPoints"] as? [Any],
              let filters = object["filter"] as? [String] else { throw CocoaError(.fileReadCorruptFile) }
        func ids(_ values: [Any]) throws -> [String] {
            try values.map { value in
                if let string = value as? String { return string }
                if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.stringValue }
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        let activeIDs = try ids(active)
        let selectedIDs = try ids(selected)
        // Match the web import recovery for older exports with incomplete activePoints.
        collected = Set(Double(activeIDs.count) < Double(selectedIDs.count) * 0.3 ? activeIDs + selectedIDs : activeIDs)
        self.filters = filters
        highlighted = Set(selectedIDs)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try encodedData())
    }
    func encodedData() throws -> Data {
        let points = collected.sorted()
        return try JSONSerialization.data(withJSONObject: [
            "version": 3, "timestamp": Date().timeIntervalSince1970 * 1000,
            "activePoints": points, "filter": filters, "selectedPoints": highlighted.sorted()
        ], options: [.prettyPrinted, .sortedKeys])
    }
}
