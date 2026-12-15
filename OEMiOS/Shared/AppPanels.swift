import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PanelCloseButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
        }
        .accessibilityLabel(label)
    }
}

let panelSupportingColor = Color.primary.opacity(0.72)

extension View {
    func panelSectionTitle() -> some View {
        font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.primary)
            .textCase(nil)
    }

    func panelSupportingText(_ size: Font = .footnote) -> some View {
        font(size)
            .foregroundStyle(panelSupportingColor)
    }
}

struct AppPanels: View {
    let panel: AppPanel
    @Environment(\.dismiss) private var dismiss
    @Environment(MapState.self) private var map
    @Environment(AuthFlowCoordinator.self) private var auth
    @Environment(AccountState.self) private var account
    @State private var announcementSelectedID: String?
    @State private var announcementPath: [String] = []
    var body: some View {
        Group {
            if #available(iOS 18.0, *) {
                content.presentationSizing(.page)
            } else {
                content.presentationDetents([.large])
            }
        }
        .environment(\.locale, Locale(identifier: map.language))
        .environment(\.layoutDirection, map.layoutDirection)
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
        .font(.body)
    }

    @ViewBuilder private var content: some View {
        switch panel {
        case .announcements:
            AnnouncementsPanel(close: { dismiss() }, selectedID: $announcementSelectedID, path: $announcementPath)
        case .notifications:
            NotificationsPanel(close: { dismiss() })
        case .account: standardPanel { AccountPanel() }
        case .contributions: standardPanel { UserCenterPanel() }
        case .settings: standardPanel { SettingsPanel() }
        case .language: standardPanel { LanguagePanel() }
        case .locator: standardPanel { LocatorPanel() }
        }
    }

    private func standardPanel<PanelContent: View>(@ViewBuilder _ panelContent: () -> PanelContent) -> some View {
        NavigationStack {
            panelContent()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    PanelCloseButton(label: map.ui("common.close")) {
                        if panel == .account { auth.dismiss() }
                        else { dismiss() }
                    }
                    .disabled(panel == .account && account.busy)
                }
            }
        }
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
    var body: some View {
        @Bindable var map = map
        Form {
            Section {
                Toggle(map.ui("settings.mapPrefs.hideCompleted"), isOn: $map.hideCompleted)
                Toggle(map.ui("trigger.clusterMode"), isOn: $map.clusterEnabled)
                Toggle(map.ui("trigger.boundaryMode"), isOn: $map.boundaryEnabled)
                Toggle(map.ui("trigger.labelName"), isOn: $map.labelsEnabled)
            } header: {
                Text(map.ui("settings.mapPrefs.title")).panelSectionTitle()
            }
            Section {
                Picker(map.ui("settings.theme.title"), selection: $map.theme) {
                    Text(map.ui("app.settings.theme.system")).tag("auto")
                    Text(map.ui("settings.theme.light")).tag("light")
                    Text(map.ui("settings.theme.dark")).tag("dark")
                }
                .pickerStyle(.segmented)
                .accessibilityLabel(map.ui("settings.theme.title"))
                .accessibilityIdentifier("settings.theme")
                .listRowBackground(Color.clear)
            } header: {
                Text(map.ui("settings.theme.title")).panelSectionTitle()
            }
            Section {
                LabeledContent(map.ui("storage.filtersAndMarkers"), value: "\(map.collected.count)")
                    .monospacedDigit()
                Button {
                    storageError = nil
                    document = MarkerDocument(collected: map.collected, filters: map.selectionOrder, highlighted: map.highlighted)
                    exporting = true
                } label: {
                    Label(map.ui("storage.export"), systemImage: "square.and.arrow.up")
                }
                Button {
                    storageError = nil
                    importing = true
                } label: {
                    Label(map.ui("storage.import"), systemImage: "square.and.arrow.down")
                }
                if let storageError {
                    Text(map.message(storageError)).foregroundStyle(.red)
                }
            } header: {
                Text(map.ui("storage.title")).panelSectionTitle()
            } footer: {
                OEMRichText(html: map.ui("storage.policy").components(separatedBy: "</p>").dropFirst().joined(separator: "</p>"))
                    .panelSupportingText()
            }
        }
        .formStyle(.grouped)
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
                    .panelSectionTitle()
                FadingText(text: map.ui("language." + key + "Hint"))
                    .panelSupportingText()
            }
            .textCase(nil)
        } footer: {
            if !full {
                OEMRichText(html: map.ui("language.fyi"))
                    .foregroundStyle(panelSupportingColor)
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

enum PointArchiveText {
    private struct File: Decodable { let content: String }

    static func load(type: String, language: String, resources: URL? = Bundle.main.resourceURL) async -> String? {
        guard let url = resources?.appendingPathComponent("Assets/files/text/\(language)/\(type).json") else { return nil }
        let content = await Task.detached {
            guard let data = try? Data(contentsOf: url) else { return Optional<String>.none }
            return try? JSONDecoder().decode(File.self, from: data).content
        }.value
        guard !Task.isCancelled, let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return content
    }
}

struct ArchiveContent: View {
    @Environment(MapState.self) private var map
    let content: String
    let followedByPreview: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DisclosureGroup(isExpanded: $expanded) {
                OEMRichText(html: content, linkColor: Color(uiColor: .label)).font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label(map.ui("detail.readFullText"), systemImage: "doc.text").frame(minHeight: 44)
            }
            .tint(.primary)
            if followedByPreview { PointDetailDivider().padding(.top, expanded ? 8 : 0) }
        }
    }
}

struct PointSearchResults: View {
    var inDrawer = false
    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @State private var results: [SearchIndex.Result] = []
    @State private var completed: Request?

    private struct Request: Equatable {
        let query: String
        let language: String
        let region: String
        let subregion: String?
    }

    var body: some View {
        let request = Request(query: map.searchTerm,
                              language: map.messages.contentLanguage, region: map.region, subregion: map.currentSubregion)
        LazyVStack(alignment: .leading, spacing: inDrawer ? 0 : 8) {
            Group {
                if completed == request {
                    Text(map.ui("search.results", ["count": String(results.count)]))
                        .font(inDrawer ? .footnote.weight(.semibold) : OEMType.number(14.4))
                        .foregroundStyle(inDrawer ? Color.secondary : OEMPalette.text)
                        .accessibilityAddTraits(.isHeader)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(minHeight: inDrawer ? 32 : 18)
            ForEach(results) { result in
                if inDrawer && result.id != results.first?.id { Divider().padding(.leading, 52) }
                row(result).disabled(completed != request)
            }
        }
        .foregroundStyle(inDrawer ? Color.primary : OEMPalette.text)
        .padding(.horizontal, inDrawer ? 4 : 12)
        .padding(.vertical, inDrawer ? 0 : 12)
        .background {
            if !inDrawer { RoundedRectangle(cornerRadius: 3).fill(OEMPalette.panel) }
        }
        .task(id: request) { await search(request) }
    }

    @ViewBuilder private func row(_ result: SearchIndex.Result) -> some View {
        let item = map.itemsByID[result.id]
        let selected = map.selected.contains(result.id)
        let accent = OEMPalette.interactiveAccent(in: scheme)
        let button = Button {
            if let id = result.pointID, let point = map.point(withID: id) {
                map.show(point)
            } else {
                map.toggle(result.id)
            }
        } label: {
            HStack(alignment: .center, spacing: 12) {
                OEMItemImage(name: item?.icon ?? result.id).frame(width: 40, height: 40)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    if result.binderMatched && !result.binder.isEmpty {
                        Text(highlight(result.binder))
                            .font(inDrawer ? .footnote : OEMType.body(map.language, size: 13))
                            .foregroundStyle(inDrawer ? Color.secondary : OEMPalette.muted)
                    }
                    PlaceName(text: Text(highlight(item.map { map.title($0) } ?? result.title, accent: accent)))
                        .font(inDrawer ? .body.weight(.semibold) : OEMType.body(map.language, size: 14.4))
                    if !result.snippet.isEmpty {
                        Text(highlight(result.snippet))
                            .font(inDrawer ? .footnote : OEMType.body(map.language, size: 12))
                            .lineLimit(3)
                    } else if !inDrawer || result.pointID == nil {
                        scopeCounts(result)
                            .font(inDrawer ? .caption.monospacedDigit() : OEMType.number(12))
                    }
                    if !inDrawer || result.pointID != nil {
                        HStack(spacing: 6) {
                            regions(result)
                            if let region = result.pointRegion {
                                location(of: result, in: region)
                                    .font(inDrawer ? .footnote : OEMType.body(map.language, size: 12))
                                    .foregroundStyle(inDrawer ? Color.secondary : OEMPalette.muted)
                            }
                        }
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                if inDrawer {
                    if result.pointID != nil {
                        Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 6) { regions(result) }
                        Image(systemName: "checkmark").font(.footnote.bold())
                            .foregroundStyle(accent).opacity(selected ? 1 : 0)
                    }
                }
            }
            .padding(.horizontal, inDrawer ? 0 : 8)
            .padding(.vertical, inDrawer ? 12 : 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if inDrawer {
            button.accessibilityAddTraits(selected && result.pointID == nil ? .isSelected : [])
        } else {
            button.modifier(ItemSelection(selected: selected))
        }
    }

    private func regions(_ result: SearchIndex.Result) -> some View {
        ForEach(result.regions, id: \.self) { region in
            OEMAssetImage(name: "_" + region, template: true).scaledToFit().frame(width: 18, height: 18)
                .accessibilityLabel(map.regionTitle(region))
                .accessibilityHidden(result.pointID != nil)
        }
    }

    @ViewBuilder private func location(of result: SearchIndex.Result, in region: String) -> some View {
        let title = map.regionTitle(region)
        let area = map.catalog.regions[region]?.areas?.first { $0.id == result.subregions.first }
        if let area, map.subregionTitle(area, in: region) != title {
            let place = Text(map.subregionTitle(area, in: region)).fontWeight(.medium)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    Text(title)
                    Image(systemName: "chevron.forward").font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                    place
                }
                .fixedSize()
                VStack(alignment: .leading, spacing: 2) {
                    PlaceName(text: Text(title))
                    PlaceName(text: place)
                }
            }
        } else {
            PlaceName(text: Text(title))
        }
    }

    private func scopeCounts(_ result: SearchIndex.Result) -> some View {
        let counts = Group {
            scope("world", result.world)
            scope("main", result.main)
            if map.currentSubregion != nil { scope("sub", result.sub) }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { counts }.fixedSize()
            VStack(alignment: .leading, spacing: 4) { counts }
        }
    }

    private func scope(_ key: String, _ count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(map.ui("detail.stat." + key))
                .foregroundStyle(inDrawer ? Color.secondary : OEMPalette.stats)
            Text(count, format: .number).fontWeight(.semibold)
        }
        .accessibilityElement(children: .combine)
    }

    private func highlight(_ text: String, accent: Color? = nil) -> AttributedString {
        var value = AttributedString(text)
        let needle = map.searchTerm
        guard !needle.isEmpty else { return value }
        var start = value.startIndex
        while start < value.endIndex, let range = value[start...].range(of: needle, options: [.caseInsensitive, .widthInsensitive]) {
            value[range].foregroundColor = inDrawer ? accent : OEMPalette.accentWarm
            value[range].inlinePresentationIntent = .stronglyEmphasized
            start = range.upperBound
        }
        return value
    }

    @MainActor private func search(_ request: Request) async {
        let matches: [SearchIndex.Result]
        do {
            try await Task.sleep(for: .milliseconds(100))
            matches = try await SearchIndex.shared.search(request.query, locale: request.language,
                                                           region: request.region, subregion: request.subregion)
        } catch is CancellationError {
            return
        } catch {
            matches = []
        }
        guard !Task.isCancelled else { return }
        results = matches
        completed = request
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
