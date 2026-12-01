import SwiftUI

@MainActor @Observable final class LayerPreviewState {
    private(set) var active = false
    private(set) var mode: LayerRenderMode = .region
    private(set) var scenes: [LayerSceneData] = []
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
        let portal: LayerPortal
        let destination: LayerSceneData
    }

    private(set) var travel: PortalTravel?
    private let store = LayerSceneStore.bundled
    private var region = ""
    private var subregion: String?
    private var level = ""
    @ObservationIgnored private var reader: Task<[LayerSceneData], Error>?
    private var generation = 0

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

    func open(map: MapState, point: Catalog.Point? = nil) {
        guard let store else { return }
        let area = point?.subregion ?? map.currentSubregion ?? closestArea(map)
        guard let destination = point.flatMap({ store.level(pointID: $0.id) })
                ?? store.level(region: map.region, subregion: area)
                ?? store.level(region: map.region, subregion: nil) else { return }
        active = true
        region = map.region
        subregion = map.currentSubregion
        level = destination
        mode = point == nil ? rememberedMode(for: region) : .region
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
                travel = PortalTravel(id: request, sourceLevel: source.level, portal: portal, destination: destination)
            } else {
                failed = true
            }
        }
    }

    func finishTravel(_ request: Int, success: Bool, map: MapState) {
        guard active, generation == request, let travel, travel.id == request else { return }
        self.travel = nil
        guard success else { failed = true; return }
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
        UserDefaults.standard.set(value == .region ? "region" : value == .mesh ? "mesh" : "dial",
                                 forKey: "layerPreviewMode." + region)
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
        travel = nil
        generation += 1
        reader?.cancel()
        reader = nil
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
        travel = nil
        generation += 1
        let request = generation
        reader?.cancel()
        scenes = []
        failed = false
        loading = true
        floor = nil
        elevationSlice = nil
        let task = Task.detached(priority: .userInitiated) { [mode, region, level] in
            switch mode {
            case .region: return [try store.load(level: level)]
            case .mesh: return try store.overview(region: region)
            case .dial: return try store.diorama(region: region)
            }
        }
        reader = task
        Task {
            let result = await task.result
            guard generation == request else { return }
            reader = nil
            loading = false
            switch result {
            case .success(let data):
                scenes = data
                failed = data.isEmpty
                if let focusPointID, let scene = data.first, let anchor = scene.points[focusPointID] {
                    floor = scene.floors.first { $0.id == anchor.floor && $0.number != 0 }?.number
                }
            case .failure:
                failed = true
            }
        }
    }
}
