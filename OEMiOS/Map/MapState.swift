import SwiftUI

struct Catalog: Decodable {
    static let collectibleCategoryOrder = ["collection", "archives", "exploration"]
    static let collectibleCategories = Set(collectibleCategoryOrder)

    static func isCollectibleCategory(_ category: String) -> Bool {
        collectibleCategories.contains(category)
    }

    struct Region: Decodable {
        struct Area: Decodable, Identifiable { let id: String; let name: String; let x: Double; let y: Double }
        let subregions: [String]?
        let areas: [Area]?
        struct Center: Decodable { let lat: Double; let lng: Double }
        let initialCenter: Center
        let initialZoom: Double
        let layers: [String: [String]]
        let maxZoom: [String: [String: Int]]
    }
    struct Category: Decodable, Identifiable { let id: String; let title: String }
    struct Item: Decodable, Identifiable, Sendable {
        let id: String
        let title: String
        let category: String
        let icon: String
        let noFrame: Bool
        let subIcon: String?
        var isCollectible: Bool { Catalog.isCollectibleCategory(category) }
    }
    struct Group: Decodable, Identifiable {
        let id: String
        let category: String
        let title: String
        let icon: String
        let items: [String]
        var isCollectible: Bool { Catalog.isCollectibleCategory(category) }
    }
    struct Point: Decodable, Identifiable, Sendable {
        let id: String
        let x: Double
        let y: Double
        let tier: Int
        let type: String
        let subregion: String?
        let token: String?
        var shareURL: URL {
            if let token { return URL(string: "https://oem.re/" + token)! }
            var url = URLComponents(string: "https://opendfieldmap.org/")!
            url.queryItems = [URLQueryItem(name: "p", value: id), URLQueryItem(name: "s", value: subregion), URLQueryItem(name: "type", value: type)]
            return url.url!
        }
    }
    struct Translation: Decodable {
        let items: [String: String]
        let categories: [String: String]
    }
    struct ProgressManifest: Codable { let markerIndexHash: String; let pointIds: [String] }
    let routingTypes: [String]?
    let newlyAdded: [String: [String]]?
    let progress: ProgressManifest?
    let translations: [String: Translation]?
    let regions: [String: Region]
    let groups: [Group]
    let categories: [Category]
    let items: [Item]
    let points: [String: [Point]]

    static let bundled: Catalog = {
        guard let url = Bundle.main.url(forResource: "catalog", withExtension: "json", subdirectory: "Assets"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else {
            preconditionFailure("Missing OEM catalog; run scripts/sync-oem-resources.mjs")
        }
        return catalog
    }()
}

struct ProgressCount: Equatable {
    private(set) var collected = 0
    private(set) var total = 0

    var complete: Bool { total > 0 && collected == total }
    var percent: Int { collected * 100 / max(1, total) }
    var fraction: Double { Double(collected) / Double(max(1, total)) }

    mutating func add(collected: Bool) {
        total += 1
        if collected { self.collected += 1 }
    }
}

struct RegionPointIndex {
    let ids: Set<String>
    let typeTotals: [String: Int]
    let collectiblePoints: [String: Catalog.Point]
    // Offsets refer to the immutable region array. The same lists supply counts
    // for the overview and just the matching points for the detail statistics.
    let collectibleOffsets: [String: [Int]]
    let areaTotals: [String: Int]

    init(_ points: [Catalog.Point], collectibleTypes: Set<String>) {
        var ids: Set<String> = []
        var typeTotals: [String: Int] = [:]
        var collectiblePoints: [String: Catalog.Point] = [:]
        var collectibleOffsets: [String: [Int]] = [:]
        var areaTotals: [String: Int] = [:]
        for (offset, point) in points.enumerated() {
            ids.insert(point.id)
            typeTotals[point.type, default: 0] += 1
            if collectibleTypes.contains(point.type) {
                collectiblePoints[point.id] = point
                collectibleOffsets[point.type, default: []].append(offset)
                if let area = point.subregion { areaTotals[area, default: 0] += 1 }
            }
        }
        self.ids = ids
        self.typeTotals = typeTotals
        self.collectiblePoints = collectiblePoints
        self.collectibleOffsets = collectibleOffsets
        self.areaTotals = areaTotals
    }

    func forEachCollected(in collected: Set<String>, _ visit: (Catalog.Point) -> Void) {
        if collected.count <= collectiblePoints.count {
            for id in collected {
                if let point = collectiblePoints[id] { visit(point) }
            }
        } else {
            for point in collectiblePoints.values where collected.contains(point.id) { visit(point) }
        }
    }
}

enum AppPanel: String, Identifiable {
    case account, contributions, notifications, language, announcements, settings, locator
    var id: String { rawValue }
}

@MainActor @Observable final class MapState {
    var region = "Valley_4" { didSet { if region != oldValue { currentSubregion = nil; subregionHighlight = nil }; persist() } }
    var layer = "" { didSet { persist() } }
    var satellite = false { didSet { persist() } }
    var supportsSatellite: Bool { catalog.regions[region]?.maxZoom["satellite"]?[""] != nil }
    var tileSource: String {
        layer.isEmpty && satellite && supportsSatellite
            ? "satellite" : "clips"
    }
    var maximumMapScale: CGFloat {
        let levels = catalog.regions[region]?.maxZoom[tileSource]
        let native = max(levels?[""] ?? 0, levels?[layer] ?? 0)
        return pow(2, CGFloat(native) + MapCoverage.zoomAllowance(for: region)) / 4
    }
    var query = ""
    var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var theme = "auto" { didSet { persist() } }
    var language = "zh-CN" { didSet { persist() } }
    var boundaryEnabled = false { didSet { persist() } }
    var labelsEnabled = true { didSet { persist() } }
    var clusterEnabled = true { didSet { persist() } }
    var hideCompleted = false { didSet { persist() } }
    var categoryExpansion: [String: Bool] = [:] { didSet { persist() } }
    var categoryOrder: [String] = [] { didSet { persist() } }
    struct Viewport: Codable, Equatable { let scale: Double; let x: Double; let y: Double }
    private(set) var viewports: [String: Viewport] = [:]
    var interfaceVisible = true
    var drawerSnap = 0
    var panel: AppPanel?
    var currentSubregion: String? { didSet { persist() } }
    struct RegionHighlight { let id: String; let region: String; let startedAt: Date }
    var subregionHighlight: RegionHighlight?
    struct CameraTarget { let x: Double; let y: Double; let region: String; var zoom: Double? = nil }
    var cameraTarget: CameraTarget?
    var playerPosition: CameraTarget?
    @ObservationIgnored var planarCenter: (region: String, position: CGPoint)?
    var cameraRevision = 0
    private(set) var selected: Set<String> = ["crate_i", "crate_ii"]
    private(set) var selectionOrder = ["crate_i", "crate_ii"]
    private(set) var collected = Set<String>()
    private(set) var highlighted = Set<String>()
    private(set) var readArchives = Set<String>()
    var archiveProgressOwner: String? { didSet { persist() } }
    var locatorNearbyIDs = Set<String>()
    var locatorDetached = false
    var progressOwner: String? { didSet { persist() } }
    var navigationTarget: MarkerTarget?
    var detail: Catalog.Point?
    private(set) var detailNavigationRevision = 0
    let catalog: Catalog
    let itemsByID: [String: Catalog.Item]
    private let collectibleTypes: Set<String>
    let regionPointIndex: [String: RegionPointIndex]
    private var persistenceDepth = 0
    private var restoring = true
    private let defaults: UserDefaults

    private struct Saved: Codable {
        var region: String
        var subregion: String? = nil
        var layer: String
        var satellite: Bool
        var selection: [String]
        var collected: Set<String>
        var highlighted: Set<String>?
        var readArchives: Set<String>?
        var archiveProgressOwner: String?
        var progressOwner: String?
        var theme: String
        var language: String
        var hideCompleted: Bool
        var boundaryEnabled: Bool?
        var labelsEnabled: Bool?
        var clusterEnabled: Bool?
        var categoryExpansion: [String: Bool]?
        var categoryOrder: [String]?
        var viewports: [String: Viewport]?
    }

    init(defaults: UserDefaults = .standard, catalog: Catalog = .bundled) {
        self.defaults = defaults
        self.catalog = catalog
        itemsByID = Dictionary(catalog.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let collectibleTypes = Set(catalog.items.filter(\.isCollectible).map(\.id))
        self.collectibleTypes = collectibleTypes
        regionPointIndex = catalog.points.mapValues { RegionPointIndex($0, collectibleTypes: collectibleTypes) }
        defer { restoring = false }
        if let data = defaults.data(forKey: "mapState"), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            viewports = saved.viewports ?? [:]
            categoryExpansion = saved.categoryExpansion ?? [:]
            categoryOrder = saved.categoryOrder ?? []
            region = catalog.regions[saved.region] == nil ? "Valley_4" : saved.region
            currentSubregion = saved.subregion
            layer = saved.layer
            satellite = saved.satellite
            selectionOrder = saved.selection.filter { id in catalog.items.contains { $0.id == id } }
            selected = Set(selectionOrder)
            collected = saved.collected
            highlighted = saved.highlighted ?? []
            readArchives = saved.readArchives ?? []
            archiveProgressOwner = saved.archiveProgressOwner
            progressOwner = saved.progressOwner
            theme = saved.theme
            language = saved.language
            hideCompleted = saved.hideCompleted
            clusterEnabled = saved.clusterEnabled ?? true
            boundaryEnabled = saved.boundaryEnabled ?? false
            labelsEnabled = saved.labelsEnabled ?? true
        }
    }

    @ObservationIgnored var adjustingZoomSlider = false {
        didSet {
            if !adjustingZoomSlider, viewportNeedsSave { persist() }
        }
    }
    @ObservationIgnored private var viewportNeedsSave = false

    func saveViewport(scale: Double, offset: CGSize, in owner: String? = nil) {
        let key = owner ?? region
        let next = Viewport(scale: scale, x: offset.width, y: offset.height)
        guard viewports[key] != next else { return }
        viewports[key] = next
        if adjustingZoomSlider { viewportNeedsSave = true }
        else { persist() }
    }
    var orderedCategories: [Catalog.Category] {
        let order = categoryOrder + catalog.categories.map(\.id).filter { !categoryOrder.contains($0) }
        return order.compactMap { id in catalog.categories.first { $0.id == id } }
    }
    func moveCategory(_ source: String, before target: String) {
        guard source != target else { return }
        var order = orderedCategories.map(\.id).filter { $0 != source }
        guard let index = order.firstIndex(of: target) else { return }
        order.insert(source, at: index)
        categoryOrder = order
    }
    func moveCategory(_ source: String, to target: String) {
        guard source != target else { return }
        var order = orderedCategories.map(\.id)
        guard let from = order.firstIndex(of: source),
              let to = order.firstIndex(of: target) else { return }
        order.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        categoryOrder = order
    }
    var layoutDirection: LayoutDirection {
        Locale.Language(identifier: language).characterDirection == .rightToLeft ? .rightToLeft : .leftToRight
    }
    var colorScheme: ColorScheme? { theme == "auto" ? nil : theme == "dark" ? .dark : .light }
    func title(_ item: Catalog.Item) -> String {
        messages.game["markerType.key." + item.id] ?? item.title
    }
    func title(_ category: Catalog.Category) -> String {
        messages.game["markerType.category." + category.id] ?? category.title
    }
    func title(_ group: Catalog.Group) -> String {
        let parts = group.id.split(separator: ":").map(String.init)
        guard parts.count == 3 else { return group.title }
        let field = ["rsch": "researchId", "ctgr": "FileCtgr", "drop": "drop"][parts[1]] ?? parts[1]
        return messages.game["markerType." + field + "." + parts[2]] ?? group.title
    }
    var points: [Catalog.Point] { catalog.points[region] ?? [] }
    func isCollectible(type: String) -> Bool { collectibleTypes.contains(type) }
    func isCollectible(_ point: Catalog.Point) -> Bool { isCollectible(type: point.type) }
    func isCollected(_ point: Catalog.Point) -> Bool { isCollectible(point) && collected.contains(point.id) }
    func detailProgress(for point: Catalog.Point) -> [ProgressCount]? {
        var world = ProgressCount(), main = ProgressCount(), sub = ProgressCount()
        let ids = collected
        let activeRegion = region
        for (key, index) in regionPointIndex {
            guard let offsets = index.collectibleOffsets[point.type], let points = catalog.points[key] else { continue }
            for offset in offsets {
                let match = points[offset]
                let done = ids.contains(match.id)
                world.add(collected: done)
                if key == activeRegion {
                    main.add(collected: done)
                    if match.subregion == point.subregion { sub.add(collected: done) }
                }
            }
        }
        // The collection toggle already describes the whole type when there is only one.
        return world.total > 1 ? [world, main, sub] : nil
    }
    func toggle(_ id: String) { setSelected(id, selected: !selected.contains(id)) }

    func setSelected(_ id: String, selected enabled: Bool) {
        setSelected([id], selected: enabled)
    }

    func setSelected(_ ids: [String], selected enabled: Bool) {
        var next = selected
        var order = selectionOrder
        var changed = false
        for id in ids {
            if enabled {
                if next.insert(id).inserted { order.append(id); changed = true }
            } else if next.remove(id) != nil {
                order.removeAll { $0 == id }
                changed = true
            }
        }
        guard changed else { return }
        withDeferredPersistence {
            selected = next
            selectionOrder = order
        }
    }

    private func withDeferredPersistence(_ action: () -> Void) {
        persistenceDepth += 1
        action()
        persistenceDepth -= 1
        persist()
    }

    /// Map selection is independent of the open detail and of enabled type filters.
    func clickMarker(_ point: Catalog.Point) {
        withDeferredPersistence {
            navigationTarget = nil
            setSelected(point.type, selected: true)
            if isCollectible(point) {
                if collected.contains(point.id) {
                    collected.remove(point.id)
                    highlighted.remove(point.id)
                } else if highlighted.contains(point.id) {
                    collected.insert(point.id)
                    highlighted.remove(point.id)
                } else {
                    highlighted.insert(point.id)
                }
            } else if !highlighted.insert(point.id).inserted {
                highlighted.remove(point.id)
            }
            detail = point
            detailNavigationRevision += 1
            let target = point.tier == 0 ? "" : "_\(point.tier < 0 ? "b" : "l")\(abs(point.tier))"
            if target.isEmpty || (catalog.regions[region]?.layers[satellite ? "satellite" : "clips"] ?? []).contains(target) {
                layer = target
            }
        }
    }

    func replaceHighlighted(_ ids: Set<String>) {
        highlighted = ids
        persist()
    }

    func toggleCollected(_ point: Catalog.Point) {
        guard isCollectible(point) else { return }
        if !collected.insert(point.id).inserted { collected.remove(point.id) }
        highlighted.remove(point.id)
        persist()
    }

    private func region(containing pointID: String) -> String? {
        catalog.points.keys.first { regionPointIndex[$0]?.ids.contains(pointID) == true }
    }

    func point(withID id: String) -> Catalog.Point? {
        guard let owner = region(containing: id) else { return nil }
        return catalog.points[owner]?.first { $0.id == id }
    }

    func show(_ point: Catalog.Point) {
        withDeferredPersistence {
            navigationTarget = nil
            if let owner = region(containing: point.id) { region = owner }
            currentSubregion = point.subregion
            setSelected(point.type, selected: true)
            layer = point.tier == 0 ? "" : "_\(point.tier < 0 ? "b" : "l")\(abs(point.tier))"
            detail = point
            // Explicit navigation opens details even when the same point is already selected.
            detailNavigationRevision += 1
            focus(x: point.x, y: point.y, region: region, zoom: 3)
        }
    }

    func selectRegion(_ key: String) {
        guard catalog.regions[key] != nil, region != key else { return }
        cameraTarget = nil
        detail = nil
        withDeferredPersistence {
            region = key
            layer = ""
            satellite = false
        }
    }

    func selectMapLayer(_ suffix: String, satellite useSatellite: Bool) {
        guard satellite != useSatellite || layer != suffix else { return }
        withDeferredPersistence {
            satellite = useSatellite
            layer = suffix
        }
    }

    func selectSubregion(_ id: String, in key: String) {
        guard let area = catalog.regions[key]?.areas?.first(where: { $0.id == id }) else { return }
        selectRegion(key)
        if currentSubregion != id { currentSubregion = id }
        cameraTarget = CameraTarget(x: area.x, y: area.y, region: key, zoom: 1)
        subregionHighlight = RegionHighlight(id: id, region: key, startedAt: Date())
        cameraRevision += 1
    }

    func focus(x: Double, y: Double, region: String, zoom: Double? = nil) {
        cameraTarget = CameraTarget(x: x, y: y, region: region, zoom: zoom)
        if self.region != region {
            layer = ""
            satellite = false
            detail = nil
        }
        self.region = region
        cameraRevision += 1
    }

    func replaceReadArchives(_ ids: Set<String>) { readArchives = ids; persist() }

    func replaceCollected(_ ids: Set<String>) {
        collected = ids
        persist()
    }

    func mergeCollected(_ ids: Set<String>) {
        collected.formUnion(ids)
        persist()
    }

    private func persist() {
        guard !restoring, persistenceDepth == 0 else { return }
        viewportNeedsSave = false
        let saved = Saved(region: region, subregion: currentSubregion, layer: layer, satellite: satellite, selection: selectionOrder,
                          collected: collected, highlighted: highlighted, readArchives: readArchives, archiveProgressOwner: archiveProgressOwner, progressOwner: progressOwner, theme: theme, language: language, hideCompleted: hideCompleted, boundaryEnabled: boundaryEnabled, labelsEnabled: labelsEnabled, clusterEnabled: clusterEnabled, categoryExpansion: categoryExpansion, categoryOrder: categoryOrder, viewports: viewports)
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: "mapState") }
    }
}

struct Localization: Decodable {
    struct Language: Decodable, Identifiable {
        let id: String
        let label: String
        let code: String
        let full: Bool
    }
    struct Messages: Decodable {
        let ui: [String: String]
        let game: [String: String]
        let region: [String: String]
        let contentLanguage: String
    }
    let languages: [Language]
    let catalogs: [String: Messages]
    static let bundled: Localization = {
        guard let url = Bundle.main.url(forResource: "localization", withExtension: "json", subdirectory: "Assets"),
              let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(Localization.self, from: data) else {
            preconditionFailure("Run scripts/sync-localization.mjs to bundle the original locale catalogs")
        }
        return value
    }()
}

extension MapState {
    private static let regionCodes = ["Valley_4": "VL", "Wuling": "WL", "Dijiang": "DJ", "Weekraid_1": "ES"]

    func layerSiteName(_ site: String, region: String, subregion: String) -> String? {
        let code = Self.regionCodes[region] ?? region
        let area = catalog.regions[region]?.areas?.first { $0.id == subregion }
        let prefix = area.map { $0.name + "." } ?? ""
        return messages.region[code + ".sub." + prefix + "site." + site]
    }

    func regionTitle(_ key: String) -> String {
        let code = Self.regionCodes[key] ?? key
        return messages.region[code + ".main"] ?? key
    }

    func subregionTitle(_ area: Catalog.Region.Area, in region: String) -> String {
        let code = Self.regionCodes[region] ?? region
        return messages.region[code + ".sub." + area.name + ".name"] ?? area.name
    }

    var messages: Localization.Messages { Localization.bundled.catalogs[language] ?? Localization.bundled.catalogs["en-US"]! }
    func ui(_ key: String, _ values: [String: String] = [:]) -> String {
        MessageFormat.render(messages.ui[key] ?? key, locale: language, values: values)
    }
    // Resolve app catalog keys while preserving verbatim server and OS messages.
    func message(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            line.hasPrefix("app.") && messages.ui[line] != nil ? ui(line) : line
        }.joined(separator: "\n")
    }
    func communityMessage(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            messages.ui[line] != nil ? ui(line) : message(line)
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var docsLocale: String {
        switch language {
        case "zh-CN": "zh-cn"
        case "zh-HK": "zh-hk"
        case "ja-JP": "ja"
        case "ko-KR": "ko"
        case "ru-RU": "ru"
        default: "en"
        }
    }
    func docsURL(_ page: String) -> URL {
        URL(string: "https://blog.opendfieldmap.org/\(docsLocale)/docs/\(page)")!
    }
    var legalLinks: [String: String] {
        ["privacy": docsURL("privacy").absoluteString, "tos": docsURL("tos").absoluteString,
         "data": docsURL("data-collection").absoluteString, "disclaimer": docsURL("disclaimer").absoluteString]
    }
}
