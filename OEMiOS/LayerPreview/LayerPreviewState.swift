import SwiftUI

@MainActor @Observable final class LayerPreviewState {
    private(set) var active = false
    private(set) var mode: LayerRenderMode = .region
    // The dial canvas shows its dark backing color even before a frame is ready.
    var usesDarkChrome: Bool { active && mode == .dial }

    private(set) var scenes: [LayerSceneData] = []
    private(set) var dialPack: DialScenePack?
    private(set) var dialGeneration = 0
    private(set) var dialLegend: DialLegendMetadata?
    @ObservationIgnored private var dialReader: Task<Void, Never>?
    @ObservationIgnored private var dialPoses = [String: DialCamera.Snapshot]()

    var dialPose: DialCamera.Snapshot? { dialPoses[region] }

    func saveDialPose(_ pose: DialCamera.Snapshot) {
        guard active, mode == .dial else { return }
        dialPoses[region] = pose
    }

    func dialPresented(_ request: Int) {
        guard request == dialGeneration, mode == .dial, dialPack != nil else { return }
        loading = false
    }

    func dialFailed(_ request: Int) {
        guard request == dialGeneration, mode == .dial else { return }
        dialPack = nil
        loading = false
        failed = true
    }
    private(set) var failed = false
    private(set) var loading = false
    var floor: Int?
    var elevationSlice: Float?
    var showsLandmarks = true
    var playsMotion = false
    var normalizeElevation = true
    var hiddenFacilities: Set<String> = []
    var zoomStep = 0
    private(set) var resetToken = 0
    private(set) var focusPointID: String?

    struct PortalTravel {
        let id: Int
        let sourceLevel: String
        let portal: LayerPortal?
        let destination: LayerSceneData
        let locatorBinding: LocatorBinding?
    }

    private(set) var travel: PortalTravel?
    private(set) var trackerSample: TrackerSample?
    var trackerSampleBinding: LocatorBinding? { locatorResolved?.request.binding }
    private var interaction = false
    @ObservationIgnored private var lookup: Task<Void, Never>?
    @ObservationIgnored private var locatorLoad: Task<Void, Never>?
    private struct LocatorRequest: Equatable {
        let destination: LayerDestination
        let binding: LocatorBinding
        let mapId, levelId: String
    }
    private var locatorRequest: LocatorRequest?
    private var locatorResolved: (request: LocatorRequest, sequence: UInt64)?
    private var preparedLocator: (request: LocatorRequest, scene: LayerSceneData)?
    private weak var locator: LocatorState?

    func handleInteraction(_ active: Bool, map: MapState, locator: LocatorState) {
        guard interaction != active else { return }
        interaction = active
        if !active { updateLocator(locator, map: map) }
    }

    func detachLocator(_ locator: LocatorState) {
        guard active, mode == .region else { return }
        locator.detach()
        cancelLocatorTravel()
    }

    func updateLocator(_ locator: LocatorState, map: MapState) {
        self.locator = locator
        locator.ownsRegionNavigation = active && mode == .region
        lookup?.cancel()
        guard locator.ownsRegionNavigation, locator.viewMode != .off,
              let packet = locator.packet, locator.isCurrent(packet.binding),
              let source = scenes.first, let store else {
            trackerSample = nil
            locatorResolved = nil
            cancelLocatorTravel()
            return
        }
        let loaded = LayerDestination(source)
        if locator.viewMode == .tracking && (floor != nil || elevationSlice != nil) {
            selectFloor(nil)
        }
        let resolver = LayerLocatorResolver(destinations: store.destinations.map(LayerDestination.init),
            geometry: LocatorState.Rules.bundled.geometry, metadata: { try store.portalEntry(level: $0) })
        if let target = resolver.outdoor(packet) {
            receiveLocatorTarget(target, packet: packet, loaded: loaded, resolver: resolver, locator: locator, map: map)
            return
        }
        let compatible = locatorResolved.map {
            $0.request.binding == packet.binding && $0.request.mapId == packet.mapId &&
                $0.request.levelId == packet.levelId && $0.request.destination == loaded
        } ?? false
        if !compatible { trackerSample = nil }
        let sourceEntry = LayerSceneStore.PortalEntry(source)
        let task = Task.detached(priority: .userInitiated) { try resolver.resolve(packet, current: sourceEntry) }
        lookup = Task { [weak self] in
            let target = await withTaskCancellationHandler { try? await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, let self, let target, locator.isCurrent(packet.binding),
                  locator.packet == packet, active, mode == .region, scenes.first.map(LayerDestination.init) == loaded else { return }
            receiveLocatorTarget(target, packet: packet, loaded: loaded, resolver: resolver, locator: locator, map: map)
        }
    }

    private func receiveLocatorTarget(_ target: LayerLocatorTarget, packet: LocatorPacket, loaded: LayerDestination,
                                      resolver: LayerLocatorResolver, locator: LocatorState, map: MapState) {
        let returnID = locator.returnIntent
        switch target {
        case .unresolved:
            trackerSample = nil
            cancelLocatorTravel()
            locator.finishReturn(returnID)
        case .planar(let region):
            trackerSample = nil
            cancelLocatorTravel()
            guard locator.wantsRegionNavigation, !interaction else { return }
            close()
            locator.ownsRegionNavigation = false
            map.selectRegion(region)
            map.currentSubregion = nil
            map.focus(x: packet.lng, y: -packet.lat, region: region)
            locator.finishReturn(returnID)
        case .layers(let destination, let exact):
            let request = LocatorRequest(destination: destination, binding: packet.binding, mapId: packet.mapId, levelId: packet.levelId)
            locatorResolved = (request, packet.sequence)
            trackerSample = destination == loaded ? packet.sample(level: destination.level) : nil
            guard locator.wantsRegionNavigation else { cancelLocatorTravel(); return }
            if destination == loaded {
                cancelLocatorTravel()
                if !interaction { locator.finishReturn(returnID) }
            } else if exact || resolver.confirms(locator.previousPacket, destination: destination, current: packet) {
                locator.cancelConfirmation()
                guard !interaction else { return }
                beginLocatorTravel(request, loaded: loaded, store: store)
            } else {
                cancelLocatorTravel()
                locator.confirm(packet) { [weak self] in
                    self?.locatorResolved?.request == request && self?.scenes.first.map(LayerDestination.init) == loaded
                }
            }
        }
    }

    private func cancelLocatorTravel() {
        locatorLoad?.cancel()
        locatorLoad = nil
        locatorRequest = nil
        preparedLocator = nil
        if travel?.locatorBinding != nil { travel = nil }
    }

    private func live(_ request: LocatorRequest) -> Bool {
        guard active, mode == .region, let locator, locator.wantsRegionNavigation,
              locator.isCurrent(request.binding), let packet = locator.packet,
              packet.mapId == request.mapId, packet.levelId == request.levelId,
              locatorResolved?.request == request else { return false }
        if locatorResolved?.sequence == packet.sequence { return true }
        // A new shared-scene packet can cross an inferred polygon while a flight is in progress.
        let scene = packet.levelId.isEmpty ? packet.mapId : packet.levelId
        return scene != "map01" && scene != "map02"
    }

    func validTravel(_ id: Int) -> Bool {
        guard let travel, travel.id == id, generation == id, scenes.first?.level == travel.sourceLevel else { return false }
        guard travel.locatorBinding != nil else { return true }
        return locatorRequest.map(live) == true
    }

    private func beginLocatorTravel(_ request: LocatorRequest, loaded: LayerDestination, store: LayerSceneStore?) {
        guard let store else { return }
        if let preparedLocator, preparedLocator.request == request {
            publishLocatorTravel(preparedLocator.scene, request: request, loaded: loaded)
            return
        }
        guard locatorRequest != request else { return }
        cancelLocatorTravel()
        if let travel, LayerDestination(travel.destination) == request.destination {
            locatorRequest = request
            publishLocatorTravel(travel.destination, request: request, loaded: loaded)
            return
        }
        locatorRequest = request
        let work = Task.detached(priority: .userInitiated) { try store.load(level: request.destination.level) }
        locatorLoad = Task { [weak self] in
            let result = await withTaskCancellationHandler { try? await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, locatorRequest == request else { return }
            locatorLoad = nil
            guard let result, LayerDestination(result) == request.destination, live(request),
                  scenes.first.map(LayerDestination.init) == loaded else {
                locatorRequest = nil
                return
            }
            if interaction { preparedLocator = (request, result) }
            else { publishLocatorTravel(result, request: request, loaded: loaded) }
        }
    }

    private func publishLocatorTravel(_ scene: LayerSceneData, request: LocatorRequest, loaded: LayerDestination) {
        guard live(request), !interaction else { return }
        preparedLocator = nil
        generation += 1
        reader?.cancel()
        reader = nil
        loading = false
        failed = false
        travel = PortalTravel(id: generation, sourceLevel: loaded.level, portal: nil, destination: scene, locatorBinding: request.binding)
    }
    private let store = LayerSceneStore.bundled
    private var region = ""
    private var subregion: String?
    private var level = ""
    @ObservationIgnored private var reader: Task<[LayerSceneData], Error>?
    private var generation = 0

    // Keep the current region and its overview representations available for repeated mode switches.
    private final class SceneSet: NSObject {
        let scenes: [LayerSceneData]
        init(_ scenes: [LayerSceneData]) { self.scenes = scenes }
    }

    @ObservationIgnored private let recentScenes: NSCache<NSString, SceneSet> = {
        let cache = NSCache<NSString, SceneSet>()
        cache.countLimit = 3
        return cache
    }()

    func supports(region: String) -> Bool {
        store?.level(region: region, subregion: nil) != nil
    }

    func supports(point: Catalog.Point, region: String) -> Bool {
        supports(region: region) && store?.level(pointID: point.id) != nil
    }

    private func rememberedMode(for region: String) -> LayerRenderMode {
        switch UserDefaults.standard.string(forKey: "layerPreviewMode." + region) {
        case "mesh": .mesh
        case "dial": .dial
        default: .region
        }
    }

    func open(map: MapState, point: Catalog.Point? = nil, mode requestedMode: LayerRenderMode? = nil) {
        guard let store else { return }
        let area = point?.subregion ?? map.currentSubregion ?? closestArea(map)
        guard let destination = point.flatMap({ store.level(pointID: $0.id) })
                ?? store.level(region: map.region, subregion: area)
                ?? store.level(region: map.region, subregion: nil) else { return }
        active = true
        region = map.region
        subregion = map.currentSubregion
        level = destination
        mode = requestedMode ?? (point == nil ? rememberedMode(for: region) : .region)
        focusPointID = point?.id
        map.setSelected("tp_point", selected: true)
        if let point {
            map.setSelected(point.type, selected: true)
            map.detail = point
        }
        load()
    }

    private func closestArea(_ map: MapState) -> String? {
        guard let areas = map.catalog.regions[map.region]?.areas else { return nil }
        let position = map.planarCenter.flatMap { $0.region == map.region ? $0.position : nil }
        let initial = map.catalog.regions[map.region]?.initialCenter
        let x = position?.x ?? map.cameraTarget?.x ?? initial?.lng ?? 0
        let y = position?.y ?? map.cameraTarget?.y ?? -(initial?.lat ?? 0)
        return areas.min { hypot($0.x - x, $0.y - y) < hypot($1.x - x, $1.y - y) }?.id
    }

    func followMap(_ map: MapState) {
        guard active, region != map.region || subregion != map.currentSubregion else { return }
        guard let destination = store?.level(region: map.region, subregion: map.currentSubregion) else {
            close()
            return
        }
        if region == map.region && map.currentSubregion != nil { mode = .region }
        region = map.region
        subregion = map.currentSubregion
        level = destination
        focusPointID = nil
        map.detail = nil
        load()
    }

    func travel(through portal: LayerPortal) {
        guard let store, active, mode == .region, let source = scenes.first,
              source.portals.contains(where: { $0.id == portal.id && $0.target == portal.target }) else { return }
        cancelLocatorTravel()
        generation += 1
        let request = generation
        reader?.cancel()
        travel = nil
        failed = false
        loading = true
        let task = Task.detached(priority: .userInitiated) { [target = portal.target] in
            [try store.load(level: target)]
        }
        reader = task
        Task {
            let result = await task.result
            guard request == generation else { return }
            reader = nil
            loading = false
            if case .success(let data) = result, let destination = data.first {
                travel = PortalTravel(id: request, sourceLevel: source.level, portal: portal, destination: destination, locatorBinding: nil)
            } else {
                failed = true
            }
        }
    }

    func finishTravel(_ request: Int, success: Bool, map: MapState) {
        guard active, generation == request, let travel, travel.id == request else { return }
        let valid = validTravel(request)
        self.travel = nil
        locatorRequest = nil
        guard valid else { return }
        guard success else {
            if travel.locatorBinding == nil { failed = true }
            return
        }
        let area = travel.destination
        region = area.regionKey
        level = area.level
        map.selectSubregion(area.subregion, in: area.regionKey)
        subregion = map.currentSubregion
        map.detail = nil
        focusPointID = nil
        floor = nil
        elevationSlice = nil
        scenes = [area]
        if let locator, travel.locatorBinding != nil { updateLocator(locator, map: map) }
    }

    func portal(region: String, area: String, level: String, map: MapState) {
        map.selectSubregion(area, in: region)
        map.detail = nil
        self.region = region
        subregion = map.currentSubregion
        self.level = level
        focusPointID = nil
        mode = .region
        load()
    }

    func selectMode(_ value: LayerRenderMode) {
        guard mode != value else { return }
        mode = value
        #if DEBUG
        let remember = DialDebug.region == nil && !LaunchOptions.layerFixture
        #else
        let remember = true
        #endif
        if remember { UserDefaults.standard.set(value.rawValue, forKey: "layerPreviewMode." + region) }
        focusPointID = nil
        load()
    }

    func selectFloor(_ value: Int?) {
        focusPointID = nil
        elevationSlice = nil
        floor = value
    }

    func reset() {
        selectFloor(nil)
        resetToken += 1
    }

    func close(returningTo map: MapState? = nil) {
        if let map, mode == .region, let displayed = scenes.first,
           displayed.regionKey != map.region || displayed.subregion != map.currentSubregion {
            map.selectSubregion(displayed.subregion, in: displayed.regionKey)
        }
        cancelLocatorTravel()
        interaction = false
        lookup?.cancel()
        trackerSample = nil
        travel = nil
        generation += 1
        reader?.cancel()
        reader = nil
        clearDialLoad()
        recentScenes.removeAllObjects()
        active = false
        loading = false
        failed = false
        scenes = []
        focusPointID = nil
    }

    // Retry text from Atlos Layers' worldLabels.
    static let retryLabels = ["en-US": "Retry", "zh-CN": "重试", "zh-HK": "重試", "ja-JP": "再試行", "ko-KR": "다시 시도", "de-DE": "Erneut versuchen", "es-ES": "Reintentar", "fr-FR": "Réessayer", "pt-BR": "Tentar novamente", "ru-RU": "Повторить", "it-IT": "Riprova", "id-ID": "Coba lagi", "th-TH": "ลองอีกครั้ง", "vi-VN": "Thử lại", "ar-SA": "إعادة المحاولة", "ms-MY": "Cuba lagi", "pl-PL": "Spróbuj ponownie", "sv-SE": "Försök igen", "el-GR": "Δοκιμή ξανά", "hi-IN": "फिर से कोशिश करें", "uk-UA": "Повторити", "tr-TR": "Yeniden dene"]

    func load() {
        guard let store, active else { return }
        cancelLocatorTravel()
        interaction = false
        lookup?.cancel()
        trackerSample = nil
        travel = nil
        generation += 1
        let request = generation
        reader?.cancel()
        reader = nil
        clearDialLoad()
        scenes = []
        failed = false
        loading = true
        floor = nil
        elevationSlice = nil
        if mode == .dial {
            dialGeneration = request
            let region = region
            dialReader = Task {
                do {
                    let pack = try await DialSceneStore.bundled.load(region: region)
                    try Task.checkCancellation()
                    guard generation == request else { return }
                    dialPack = pack
                    let legend = await Task.detached(priority: .utility) {
                        DialLegendMetadata.load(from: store, region: region)
                    }.value
                    guard generation == request, !Task.isCancelled else { return }
                    dialLegend = legend
                    dialReader = nil
                } catch is CancellationError {
                    return
                } catch {
                    guard generation == request else { return }
                    dialReader = nil
                    #if DEBUG
                    DialDebug.failed(error)
                    #endif
                    dialFailed(request)
                }
            }
            return
        }
        let cacheKey = (mode.rawValue + "/" + (mode == .region ? level : region)) as NSString
        if let hit = recentScenes.object(forKey: cacheKey) {
            loading = false
            accept(hit.scenes)
            return
        }

        let task = Task.detached(priority: .userInitiated) { [mode, region, level] in
            if mode == .region { return [try store.load(level: level)] }
            return try store.overview(region: region)
        }
        reader = task
        Task {
            let result = await task.result
            guard generation == request else { return }
            reader = nil
            loading = false
            switch result {
            case .success(let data):
                if !data.isEmpty { recentScenes.setObject(SceneSet(data), forKey: cacheKey) }
                accept(data)
            case .failure:
                failed = true
            }
        }
    }

    private func clearDialLoad() {
        dialReader?.cancel()
        dialReader = nil
        dialPack = nil
        dialLegend = nil
    }

    private func accept(_ data: [LayerSceneData]) {
        scenes = data
        failed = data.isEmpty
        if let focusPointID, let scene = data.first, let anchor = scene.points[focusPointID] {
            floor = scene.floors.first { $0.id == anchor.floor && $0.number != 0 }?.number
        }
    }
}

struct DialLegendMetadata: Sendable {
    let elevation: SIMD2<Float>
    let facilities: Set<String>
    let mechanisms, mushroomTrack: Bool

    private struct Area: Decodable {
        struct Connection: Decodable {
            let kind: String
            let positions: [SIMD3<Float>]
        }

        struct Mechanism: Decodable {}
        let elevation: SIMD2<Float>
        let connections: [Connection]
        let mechanisms: [Mechanism]?
    }

    static func load(from store: LayerSceneStore, region: String) -> Self? {
        let decoder = JSONDecoder()
        var elevation = SIMD2<Float>(.infinity, -.infinity)
        var facilities: Set<String> = []
        var mechanisms = false
        var mushroomTrack = false
        for entry in store.destinations where entry.regionKey == region {
            let url = store.directory.appendingPathComponent(entry.level + ".json")
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let area = try? decoder.decode(Area.self, from: data) else { continue }
            elevation = SIMD2(min(elevation.x, area.elevation.x), max(elevation.y, area.elevation.y))
            facilities.formUnion(area.connections.map(\.kind))
            mechanisms = mechanisms || area.mechanisms?.isEmpty == false
            mushroomTrack = mushroomTrack || area.connections.contains { $0.kind == "launch" && $0.positions.count == 2 }
        }
        guard elevation.x.isFinite, elevation.y.isFinite else { return nil }
        return Self(elevation: elevation, facilities: facilities, mechanisms: mechanisms, mushroomTrack: mushroomTrack)
    }
}
