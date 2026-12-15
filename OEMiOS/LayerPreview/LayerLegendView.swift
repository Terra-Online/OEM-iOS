import SwiftUI
import simd

struct LayerLegendView: View {
    let compact: Bool
    let scene: LayerSceneData?
    let overviewElevation: SIMD2<Float>?
    @Bindable var preview: LayerPreviewState
    var overviewScenes: [LayerSceneData] = []

    @Environment(MapState.self) private var map
    @Environment(\.colorScheme) private var scheme
    @State private var statistics = FloorStatistics()

    private var labels: LegendLabels { LegendLabels.localized(map.language) }
    private var dark: Bool { scheme == .dark }
    private var ink: Color { Color(rgb: dark ? 0xe7eeea : 0x253837) }
    private var regional: Bool { preview.mode == .region }

    var body: some View {
        Group {
            if compact {
                modeBar.frame(maxWidth: 256)
            } else if preview.mode == .dial {
                if let metadata = preview.dialLegend {
                    panelContents(range: metadata.elevation, kinds: metadata.facilities, mechanisms: metadata.mechanisms,
                                  mushroomTrack: metadata.mushroomTrack, landmarks: false, motion: false)
                } else {
                    modeBar.frame(maxWidth: 256)
                }
            } else if let scene {
                panel(scene)
                    .task(id: regional ? scene.level : nil) {
                        guard regional else { return }
                        let result = await Task.detached(priority: .userInitiated) {
                            FloorStatistics(scene: scene)
                        }.value
                        if !Task.isCancelled { statistics = result }
                    }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(ink)
    }

    private var modeBar: some View {
        Picker(selection: Binding(get: { preview.mode }, set: preview.selectMode)) {
            ForEach(LayerRenderMode.allCases, id: \.self) { mode in
                Text(verbatim: labels.title(mode)).tag(mode)
            }
        } label: {
            Text(verbatim: labels.mode)
        }
        .pickerStyle(.segmented)
        .controlSize(.large)
        .frame(minHeight: 44)
        .oemGlass(in: Capsule())
        .accessibilityLabel(labels.mode)
    }

    private func legendText(_ text: String, size: CGFloat = 11.2) -> Text {
        if map.language == "ja-JP" {
            return Text(verbatim: text).font(.custom("ShinGoPr6N-Regular", fixedSize: size))
        }
        return Text(OEMType.mapSiteText(text, size: size, locale: map.language))
    }

    private func panel(_ scene: LayerSceneData) -> some View {
        let sources = regional || overviewScenes.isEmpty ? [scene] : overviewScenes
        let floorData = statistics.level == scene.level ? statistics : FloorStatistics()
        let slice = regional ? preview.elevationSlice : nil
        let band = slice.map { sliceBand($0, in: scene.elevation) }
        let activeFloors = floorData.activeFloors(in: band)
        let tier = regional ? preview.floor : nil
        let visibleIDs = tier.map { selected in Set(scene.floors.filter { $0.number == selected }.map(\.id)) }
        let links = sources.flatMap(\.connections).filter { link in
            if let band { return link.matches(band, floors: activeFloors) }
            return visibleIDs?.isDisjoint(with: link.floors) != true
        }
        let mechanisms = sources.contains { area in
            area.mechanisms.contains { mechanism in
                if let band { return mechanism.matches(band, floors: activeFloors) }
                return visibleIDs?.isDisjoint(with: mechanism.floors) != true
            }
        }
        let kinds = Set(links.map(\.kind))
        let mushroomTrack = links.contains { $0.kind == "launch" && $0.positions.count == 2 }
        let landmarks = scene.meshes.contains(where: \.landmark) || scene.mechanisms.contains { $0.kind == "wheel" }
        let motion = mechanisms || (preview.showsLandmarks && scene.meshes.contains { $0.rotor != nil })
        let localScale = preview.mode == .mesh && !preview.normalizeElevation && overviewElevation != nil
        let range = regional || localScale ? scene.elevation : overviewElevation ?? scene.elevation
        let center = localScale ? localizedName(scene.names, map.language) : ""
        return panelContents(range: range, kinds: kinds, mechanisms: mechanisms, mushroomTrack: mushroomTrack,
                             landmarks: landmarks, motion: motion, center: center, slice: slice,
                             scene: scene, floorData: floorData)
    }

    private func panelContents(range: SIMD2<Float>, kinds: Set<String>, mechanisms: Bool, mushroomTrack: Bool,
                               landmarks: Bool, motion: Bool, center: String = "", slice: Float? = nil,
                               scene: LayerSceneData? = nil, floorData: FloorStatistics = FloorStatistics()) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        return VStack(spacing: 6.4) {
            VStack(spacing: 8) {
                if !kinds.isEmpty || mechanisms {
                    LegendRows {
                        ForEach(FacilitySwatch.order.filter(kinds.contains), id: \.self) { kind in
                            facility(kind, mushroomTrack: mushroomTrack)
                        }
                        if mechanisms { facility("mechanism", mushroomTrack: false) }
                    }
                }
                VStack(spacing: regional ? 0.8 : 3.2) {
                    if regional, let scene {
                        LegendElevationTrack(range: range, presets: floorData.presets, language: map.language,
                                             title: labels.elevation, preview: preview)
                            .id(scene.level)
                    } else {
                        Capsule().fill(legendGradient).frame(height: 5.12)
                    }
                    ZStack {
                        legendText(slice.map { "\(Int($0.rounded())) m" } ?? (center.isEmpty ? labels.elevation : center),
                                   size: 10.08)
                            .fontWeight(slice == nil ? .medium : .bold)
                            .frame(maxWidth: 176)
                        HStack {
                            Text(verbatim: "\(Int(range.x.rounded())) m")
                            Spacer()
                            Text(verbatim: "\(Int(range.y.rounded())) m")
                        }
                        .font(OEMType.number(10.08)).monospacedDigit().opacity(0.82)
                    }.frame(minHeight: 12.6)
                }
            }
            VStack(spacing: 4.8) {
                Rectangle().fill(ink.opacity(0.18)).frame(height: 1)
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    check(labels.landmarks, $preview.showsLandmarks, enabled: regional && landmarks)
                    Spacer(minLength: 2.4)
                    check(labels.motion, $preview.playsMotion, enabled: regional && motion)
                    Spacer(minLength: 2.4)
                    check(labels.normalize, $preview.normalizeElevation, enabled: preview.mode == .mesh && !preview.loading && overviewElevation != nil)
                    Spacer(minLength: 0)
                }
            }
            modeBar
        }
        .padding(.horizontal, 11.4)
        .padding(.vertical, 9)
        .frame(maxWidth: 336)
        .background {
            shape.fill(.ultraThinMaterial)
                .overlay(shape.fill((dark ? OEMPalette.ink : OEMPalette.paper).opacity(0.79)))
                .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.06), .clear, .clear],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing)))
                .shadow(color: .black.opacity(dark ? 0.42 : 0.22), radius: 14, y: 10)
                .shadow(color: .black.opacity(dark ? 0.24 : 0.12), radius: 3, y: 2)
        }
        .overlay(shape.strokeBorder(dark ? OEMPalette.paperSecondary.opacity(0.38) : .white.opacity(0.78), lineWidth: 1))
    }

    private func check(_ title: String, _ value: Binding<Bool>, enabled: Bool) -> some View {
        Button { value.wrappedValue.toggle() } label: {
            HStack(spacing: 6.72) {
                let selected = value.wrappedValue
                RoundedRectangle(cornerRadius: 3)
                    .fill(selected ? OEMPalette.accentWarm.opacity(0.16) : ink.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(selected ? OEMPalette.accentWarm : ink.opacity(0.52)))
                    .overlay {
                        if selected { RoundedRectangle(cornerRadius: 1).fill(OEMPalette.accentWarm).padding(3) }
                    }
                    .frame(width: 12, height: 12).rotationEffect(.degrees(45))
                legendText(title)
            }
            .padding(.horizontal, 5.6)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .disabled(!enabled).opacity(enabled ? 1 : 0.48)
        .accessibilityAddTraits(value.wrappedValue ? .isSelected : [])
    }

    private func facility(_ kind: String, mushroomTrack: Bool) -> some View {
        let enabled = !preview.hiddenFacilities.contains(kind)
        return Button {
            if enabled { preview.hiddenFacilities.insert(kind) } else { preview.hiddenFacilities.remove(kind) }
        } label: {
            HStack(spacing: 4.8) {
                FacilitySwatch(kind: kind, mushroomTrack: mushroomTrack, dark: dark)
                legendText(labels.facility(kind, game: map.messages.game))
            }
            .frame(minHeight: 14).contentShape(Rectangle())
        }
        .disabled(preview.mode == .dial)
        .opacity(enabled && preview.mode != .dial ? 1 : 0.42)
        .accessibilityAddTraits(enabled ? .isSelected : [])
    }
}

private func localizedName(_ names: [String: String], _ language: String) -> String {
    names[language] ?? names["en-US"] ?? names["zh-CN"] ?? ""
}

private struct FloorPreset: Identifiable, Sendable {
    let id: Int
    let elevation: Float
    let names: [[String: String]]

    var tier: String { "\(id < 0 ? "B" : "L")\(abs(id))" }

    func localizedNames(_ language: String) -> String {
        var unique = [String]()
        for name in names.map({ localizedName($0, language) }) where !name.isEmpty && !unique.contains(name) {
            unique.append(name)
        }
        return unique.joined(separator: "\n")
    }
}

private func sliceBand(_ value: Float, in range: SIMD2<Float>) -> ClosedRange<Float> {
    let half = min(30, max(8, (range.y - range.x) * 0.06))
    return (value - half)...(value + half)
}

private struct FloorStatistics: Sendable {
    var level = ""
    var presets = [FloorPreset]()
    var bands = [Int: ClosedRange<Float>]()

    init() {}

    nonisolated init(scene: LayerSceneData) {
        level = scene.level
        var medians = [Int: (value: Float, count: Int)]()
        for mesh in scene.meshes {
            guard let floor = mesh.floor, floor > 0, !mesh.positions.isEmpty else { continue }
            if let statistics = mesh.terrainStatistics {
                let q = statistics.floorQuantiles
                bands[floor] = q.x...q.z
                medians[floor] = (q.y, mesh.positions.count)
                continue
            }
            let heights = mesh.positions.map(\.y).sorted()
            func percentile(_ fraction: Float) -> Float {
                let index = Float(heights.count - 1) * fraction
                let lower = Int(index)
                return heights[lower] + (heights[Int(ceil(index))] - heights[lower]) * (index - Float(lower))
            }
            bands[floor] = percentile(0.1)...percentile(0.9)
            medians[floor] = (percentile(0.5), heights.count)
        }
        let tiers = Dictionary(grouping: scene.floors.filter { $0.number != 0 }, by: \.number)
        for (tier, floors) in tiers {
            let batches = floors.compactMap { medians[$0.id] }.sorted { $0.value < $1.value }
            var remaining = Double(batches.reduce(0) { $0 + $1.count }) / 2
            var height = (scene.elevation.x + scene.elevation.y) / 2
            for (i, batch) in batches.enumerated() {
                remaining -= Double(batch.count)
                if remaining <= 0 {
                    height = remaining == 0 && i + 1 < batches.count ? (batch.value + batches[i + 1].value) / 2 : batch.value
                    break
                }
            }
            presets.append(FloorPreset(id: tier, elevation: min(scene.elevation.y, max(scene.elevation.x, height)),
                                       names: floors.map(\.names)))
        }
        presets.sort { ($0.elevation, $0.id) < ($1.elevation, $1.id) }
    }

    func activeFloors(in band: ClosedRange<Float>?) -> Set<Int> {
        guard let band else { return [] }
        return Set(bands.compactMap { band.overlaps($0.value) ? $0.key : nil })
    }
}

private extension LayerConnection {
    func matches(_ band: ClosedRange<Float>, floors active: Set<Int>) -> Bool {
        if let surface {
            for offset in stride(from: 0, to: surface.indices.count - min(2, surface.indices.count), by: 3) {
                let vertices = surface.indices[offset...offset + 2].compactMap { i in
                    Int(i) < positions.count ? positions[Int(i)].y : nil
                }
                if let low = vertices.min(), let high = vertices.max(),
                   band.overlaps((low - (surface.deck == true ? 0.5 : 0))...high) { return true }
            }
            return false
        }
        if !active.isDisjoint(with: floors) { return true }
        let heights = positions.map(\.y)
        guard let low = heights.min(), var high = heights.max() else { return false }
        if (kind == "launch" || kind == "jumpMachine") && heights.count == 2 {
            high = max(high, apex ?? high + 3)
        }
        return band.overlaps(low...high)
    }
}

private extension LayerMechanism {
    func matches(_ band: ClosedRange<Float>, floors active: Set<Int>) -> Bool {
        if !active.isDisjoint(with: floors) { return true }
        if kind == "wheel", let center, let axis, let radius, let halfWidth {
            let length = simd_length(axis)
            let y = length > 0 ? abs(axis.y / length) : 0
            let extent = (radius * sqrt(max(0, 1 - y * y)) + halfWidth * y) / 1.6
            return band.overlaps((center.y - extent)...(center.y + extent))
        }
        let heights = path?.map(\.y) ?? []
        guard let low = heights.min(), let high = heights.max() else { return false }
        return band.overlaps(low...high)
    }
}

private struct LegendElevationTrack: View {
    let range: SIMD2<Float>
    let presets: [FloorPreset]
    let language: String
    let title: String
    @Bindable var preview: LayerPreviewState
    @GestureState private var touching = false
    @State private var drag: Scrub?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Target {
        case floor(Int), cursor, ramp
    }

    private struct Scrub {
        let target: Target
        let offset: CGFloat
        var moved = false
    }

    private let edge = Color(rgb: 0x303036)
    private let accent = Color(rgb: 0xffcb4c)

    private func unit(_ height: Float) -> CGFloat {
        range.y > range.x ? CGFloat(min(1, max(0, (height - range.x) / (range.y - range.x)))) : 0.5
    }

    private func positions(_ width: CGFloat) -> [CGFloat] {
        guard !presets.isEmpty else { return [] }
        let gap = min(4, width / CGFloat(presets.count))
        var last = -gap
        return presets.enumerated().map { index, preset in
            let upper = width - CGFloat(presets.count - index - 1) * gap
            last = min(upper, max(last + gap, unit(preset.elevation) * width))
            return last
        }
    }

    private func selectFloor(_ id: Int) {
        preview.selectFloor(preview.floor == id ? nil : id)
    }

    private func setElevation(_ value: Float) {
        if preview.floor != nil || preview.focusPointID != nil { preview.selectFloor(nil) }
        preview.elevationSlice = min(range.y, max(range.x, value))
    }

    private func update(at x: CGFloat, width: CGFloat, offset: CGFloat) {
        guard width > 0 else { return }
        setElevation(range.x + (range.y - range.x) * Float((x - offset) / width))
    }

    private func gesture(width: CGFloat, positions: [CGFloat]) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .updating($touching) { _, active, _ in active = true }
            .onChanged { event in
                if drag == nil {
                    let point = event.startLocation
                    let floor = presets.indices.reversed().first { i in
                        point.y <= 20 && abs(point.x - positions[i]) <= 7
                    }
                    if let slice = preview.elevationSlice, point.y <= 22,
                       abs(point.x - unit(slice) * width) <= 12,
                       floor.map({ presets[$0].elevation <= slice }) ?? true {
                        drag = Scrub(target: .cursor, offset: point.x - unit(slice) * width)
                    } else if let floor {
                        drag = Scrub(target: .floor(presets[floor].id), offset: 0)
                    } else {
                        drag = Scrub(target: .ramp, offset: 0)
                        update(at: point.x, width: width, offset: 0)
                    }
                }
                guard var current = drag else { return }
                if case .floor = current.target { return }
                let slop: CGFloat = if case .cursor = current.target { 5 } else { 3 }
                if !current.moved && hypot(event.translation.width, event.translation.height) <= slop { return }
                current.moved = true
                drag = current
                update(at: event.location.x, width: width, offset: current.offset)
            }
            .onEnded { event in
                guard let current = drag else { return }
                switch current.target {
                case .floor(let id):
                    if hypot(event.translation.width, event.translation.height) <= 5 { selectFloor(id) }
                case .cursor:
                    if current.moved || hypot(event.translation.width, event.translation.height) > 5 {
                        update(at: event.location.x, width: width, offset: current.offset)
                    } else { preview.elevationSlice = nil }
                case .ramp:
                    update(at: event.location.x, width: width, offset: 0)
                }
                drag = nil
            }
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let positions = positions(width)
            ZStack(alignment: .topLeading) {
                Capsule().fill(legendGradient)
                    .overlay(Capsule().strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
                    .frame(height: drag?.moved == true ? 6.85 : 5.44)
                    .position(x: width / 2, y: 23)
                if let slice = preview.elevationSlice {
                    let band = sliceBand(slice, in: range)
                    let start = unit(band.lowerBound) * width
                    let end = unit(band.upperBound) * width
                    Capsule().fill(accent.opacity(0.82))
                        .overlay(Capsule().strokeBorder(edge))
                        .frame(width: max(1, end - start), height: 6.4)
                        .position(x: (start + end) / 2, y: 23)
                }
                ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                    let selected = preview.floor == preset.id
                    tag(selected: selected, tall: false)
                        .position(x: positions[index], y: selected ? 13.5 : 11.5)
                        .zIndex(Double(index + 1))
                        .accessibilityHidden(true)
                }
                if let value = preview.elevationSlice {
                    let rank = presets.prefix { $0.elevation <= value }.count
                    tag(selected: true, tall: true)
                        .position(x: unit(value) * width, y: drag?.moved == true ? 7.5 : 10.5)
                        .zIndex(Double(rank) + 0.5)
                        .transition(.opacity.combined(with: .offset(y: -6)))
                }
            }
            .frame(width: width, height: 32)
            .contentShape(Rectangle())
            .gesture(gesture(width: width, positions: positions))
            .onChange(of: touching) { _, active in if !active { drag = nil } }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: preview.elevationSlice == nil)
            .accessibilityRepresentation {
                ZStack(alignment: .topLeading) {
                    Slider(value: Binding(get: { Double(preview.elevationSlice ?? range.x) },
                                          set: { setElevation(Float($0)) }),
                           in: Double(range.x)...Double(max(range.x.nextUp, range.y))) {
                        Text(verbatim: title)
                    }
                    .accessibilityValue(Text(verbatim: "\(Int((preview.elevationSlice ?? range.x).rounded())) m"))
                    .position(x: width / 2, y: 23)
                    ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                        Button(preset.tier) { selectFloor(preset.id) }
                            .frame(width: 16, height: 20)
                            .accessibilityValue(Text(verbatim: preset.localizedNames(language)))
                            .accessibilityAddTraits(preview.floor == preset.id ? .isSelected : [])
                            .position(x: positions[index], y: 12)
                    }
                    if let slice = preview.elevationSlice {
                        Button(title) { preview.elevationSlice = nil }
                            .frame(width: 16, height: 20)
                            .accessibilityValue(Text(verbatim: "\(Int(slice.rounded())) m"))
                            .position(x: unit(slice) * width, y: 9)
                    }
                }
                .frame(width: width, height: 32)
            }
        }
        .frame(height: 32)
        .padding(.horizontal, 5)
        .environment(\.layoutDirection, .leftToRight)
    }

    private func tag(selected: Bool, tall: Bool) -> some View {
        let shape = LegendCursor()
        return shape.fill(selected ? accent : Color(rgb: 0xfffdf8))
            .overlay(shape.stroke(edge, lineWidth: 1.3))
            .frame(width: 10, height: tall ? 17 : 15)
            .shadow(color: .black.opacity(0.34), radius: 1.2, y: 1)
    }
}

private struct LegendCursor: Shape {
    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: 0.65, dy: 0.65)
        return Path { path in
            path.move(to: CGPoint(x: r.minX, y: r.minY))
            path.addLine(to: CGPoint(x: r.maxX, y: r.minY))
            path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - 2.9))
            path.addLine(to: CGPoint(x: r.midX, y: r.maxY - 0.2))
            path.addLine(to: CGPoint(x: r.minX, y: r.maxY - 2.9))
            path.closeSubpath()
        }
    }
}

private struct LegendRows: Layout {
    private let columnGap: CGFloat = 10.4
    private let rowGap: CGFloat = 5.6

    private func rows(_ views: Subviews, width: CGFloat) -> [[CGSize]] {
        var result = [[CGSize]]()
        var row = [CGSize]()
        var used: CGFloat = 0
        for view in views {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if !row.isEmpty, used + columnGap + size.width > width {
                result.append(row)
                row = []
                used = 0
            }
            used += (row.isEmpty ? 0 : columnGap) + size.width
            row.append(size)
        }
        if !row.isEmpty { result.append(row) }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 313.2
        let rows = rows(subviews, width: width)
        return CGSize(width: width, height: rows.reduce(0) { $0 + ($1.map(\.height).max() ?? 0) }
                      + CGFloat(max(0, rows.count - 1)) * rowGap)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        var index = 0
        for row in rows(subviews, width: bounds.width) {
            let height = row.map(\.height).max() ?? 0
            let width = row.reduce(0) { $0 + $1.width } + CGFloat(row.count - 1) * columnGap
            var x = bounds.midX - width / 2
            for size in row {
                subviews[index].place(at: CGPoint(x: x, y: y + (height - size.height) / 2),
                                      proposal: ProposedViewSize(size))
                x += size.width + columnGap
                index += 1
            }
            y += height + rowGap
        }
    }
}

private extension Color {
    init(rgb: Int) {
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

private let legendGradient = LinearGradient(colors: [0x9b72ac, 0x9a72ac, 0x9773ad, 0x9374ae, 0x8e75b0, 0x8877b1, 0x8078b3, 0x787ab4,
    0x707bb6, 0x687db7, 0x607eb9, 0x5a7fb9, 0x567fba, 0x587fba, 0x6382b7, 0x7386b2,
    0x868bac, 0x9891a3, 0xa9979a, 0xb89d8f, 0xc5a284, 0xd0a679, 0xd8aa6f, 0xddac68,
    0xdfad65].map(Color.init(rgb:)),
                                            startPoint: .leading, endPoint: .trailing)

private struct FacilitySwatch: View {
    static let order = ["rope", "lift", "waterLift", "launch", "jumpMachine", "zipline", "bridge", "rainbowBridge"]
    let kind: String
    let mushroomTrack: Bool
    let dark: Bool

    private var color: Color {
        switch kind {
        case "rope": dark ? Color(rgb: 0xfffc51) : OEMPalette.accentWarm
        case "lift": Color(rgb: 0xffa231)
        case "waterLift": dark ? OEMPalette.accentYellow : Color(rgb: 0xbd1d20)
        case "launch": Color(rgb: 0xac9edf)
        case "jumpMachine": Color(rgb: 0xd96248)
        case "zipline": OEMPalette.accent
        default: Color(rgb: 0x79c5c2)
        }
    }

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            if kind == "bridge" || kind == "rainbowBridge" {
                let box = bounds.insetBy(dx: 0.5, dy: 1.7)
                let bridgeColor = dark ? OEMPalette.paperSecondary : OEMPalette.charcoal
                let colors = dark ? [0xebbecf, 0xe8ddb0, 0xb3e3cc, 0xb8d6ed, 0xd5bff0]
                                  : [0xa86c82, 0x9e8a52, 0x5a947a, 0x6082a6, 0x876ea6]
                let paint: GraphicsContext.Shading = kind == "bridge" ? .color(bridgeColor) :
                    .linearGradient(Gradient(colors: colors.map(Color.init(rgb:))), startPoint: .zero,
                                    endPoint: CGPoint(x: size.width, y: 0))
                context.fill(Path(box), with: paint, style: FillStyle())
                context.blendMode = .destinationOut
                context.drawLayer { cut in
                    let inset = box.insetBy(dx: 1, dy: 1)
                    cut.clip(to: Path(inset))
                    var lines = Path()
                    for x in stride(from: -10.0, through: size.width + 10, by: 3.54) {
                        lines.move(to: CGPoint(x: x, y: box.minY))
                        lines.addLine(to: CGPoint(x: x + box.height, y: box.maxY))
                    }
                    cut.stroke(lines, with: .color(.black.opacity(0.85)), lineWidth: 1.5)
                }
            } else {
                if kind != "launch" || mushroomTrack {
                    let dashed = ["launch", "jumpMachine", "zipline", "mechanism"].contains(kind)
                    var line = Path()
                    line.move(to: CGPoint(x: 0, y: bounds.midY))
                    line.addLine(to: CGPoint(x: bounds.maxX, y: bounds.midY))
                    context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, dash: dashed ? [3, 2] : []))
                }
                guard kind != "mechanism" else { return }
                let point = CGRect(x: bounds.midX - 3.44, y: bounds.midY - 3.44, width: 6.88, height: 6.88)
                let shape: Path
                switch kind {
                case "lift", "zipline": shape = Path(ellipseIn: point)
                case "rope", "waterLift":
                    shape = Path { path in
                        path.move(to: CGPoint(x: point.midX, y: point.minY))
                        path.addLine(to: CGPoint(x: point.maxX, y: point.maxY))
                        path.addLine(to: CGPoint(x: point.minX, y: point.maxY))
                        path.closeSubpath()
                    }
                default: shape = Path(point)
                }
                context.fill(shape, with: .color(color))
            }
        }.frame(width: 17.28, height: 9.6).accessibilityHidden(true)
    }
}

private struct LegendLabels {
    let mode, region, mesh, dial, normalize, elevation, track, landmarks, motion, lift, bridge, rainbow: String

    init(_ mode: String, _ region: String, _ mesh: String, _ dial: String, _ normalize: String, _ elevation: String,
         _ track: String, _ landmarks: String, _ motion: String, _ lift: String, _ bridge: String, _ rainbow: String) {
        self.mode = mode
        self.region = region
        self.mesh = mesh
        self.dial = dial
        self.normalize = normalize
        self.elevation = elevation
        self.track = track
        self.landmarks = landmarks
        self.motion = motion
        self.lift = lift
        self.bridge = bridge
        self.rainbow = rainbow
    }

    func title(_ mode: LayerRenderMode) -> String {
        switch mode { case .region: region; case .mesh: mesh; case .dial: dial }
    }

    func facility(_ kind: String, game: [String: String]) -> String {
        switch kind {
        case "mechanism": return track
        case "waterLift": return lift
        case "bridge": return bridge
        case "rainbowBridge": return rainbow
        default:
            let key = ["rope": "rope", "lift": "elevator", "launch": "boing_mushroom",
                       "jumpMachine": "bounce_device", "zipline": "zipline_pylon"][kind] ?? kind
            return game["markerType.key." + key] ?? ""
        }
    }

    static func localized(_ language: String) -> Self { translations[language] ?? translations["en-US"]! }

    // Source: apps/layers/src/{worldLabels,legendLabels}.ts.
    private static let translations: [String: Self] = [
        "en-US": .init("Preview mode", "Region", "Terrain", "Diorama", "Normalize", "Elevation", "Mechanism paths", "Landmarks", "Motion", "Lift platforms", "Bridge", "Hyphal Rainbow Bridge"),
        "zh-CN": .init("预览模式", "分区预览", "全局预览", "白模预览", "海拔归一", "海拔", "机关轨迹", "地标", "播放运动", "升降台", "桥梁", "菌丝彩虹桥"),
        "zh-HK": .init("預覽模式", "分區預覽", "全局預覽", "白模預覽", "海拔歸一", "海拔", "機關軌跡", "地標", "播放運動", "升降台", "橋樑", "菌絲彩虹橋"),
        "ja-JP": .init("プレビューモード", "エリア", "地形", "ジオラマ", "正規化", "標高", "仕掛けの軌道", "ランドマーク", "動き", "昇降台", "橋", "菌糸でできた虹の橋"),
        "ko-KR": .init("미리 보기 모드", "지역", "지형", "디오라마", "정규화", "고도", "장치 이동 경로", "랜드마크", "움직임", "승강대", "다리", "균사 무지개 다리"),
        "de-DE": .init("Vorschaumodus", "Gebiet", "Gelände", "Diorama", "Normieren", "Höhe", "Bewegungsbahnen der Mechanismen", "Landmarken", "Bewegung", "Hebebühnen", "Brücke", "Hyphen-Regenbogenbrücke"),
        "es-ES": .init("Modo de vista previa", "Zona", "Terreno", "Diorama", "Normalizar", "Altitud", "Trayectorias de mecanismos", "Hitos", "Movimiento", "Plataformas elevadoras", "Puente", "Puente Arcoíris hifal"),
        "fr-FR": .init("Mode d’aperçu", "Zone", "Terrain", "Maquette", "Normaliser", "Altitude", "Trajectoires des mécanismes", "Repères", "Animation", "Plateformes élévatrices", "Pont", "Pont hyphal arc-en-ciel"),
        "pt-BR": .init("Modo de visualização", "Área", "Terreno", "Diorama", "Normalizar", "Altitude", "Trajetórias dos mecanismos", "Referências", "Movimento", "Plataformas elevatórias", "Ponte", "Ponte do Arco-Íris Hifal"),
        "ru-RU": .init("Режим просмотра", "Область", "Рельеф", "Макет", "Нормализация", "Высота", "Траектории механизмов", "Ориентиры", "Движение", "Подъёмные платформы", "Мост", "Гифальный радужный мост"),
        "it-IT": .init("Modalità di anteprima", "Zona", "Terreno", "Diorama", "Normalizza", "Altitudine", "Traiettorie dei meccanismi", "Riferimenti", "Movimento", "Piattaforme elevatrici", "Ponte", "Ponte arcobaleno miceliare"),
        "id-ID": .init("Mode pratinjau", "Area", "Medan", "Diorama", "Normalisasi", "Ketinggian", "Lintasan mekanisme", "Penanda", "Gerakan", "Platform pengangkat", "Jembatan", "Jembatan Pelangi Hifa"),
        "th-TH": .init("โหมดแสดงตัวอย่าง", "พื้นที่", "ภูมิประเทศ", "ไดโอรามา", "ปรับสเกล", "ระดับความสูง", "เส้นทางการเคลื่อนที่ของกลไก", "จุดสังเกต", "การเคลื่อนไหว", "แท่นยก", "สะพาน", "สะพานสายรุ้งเส้นใยรา"),
        "vi-VN": .init("Chế độ xem trước", "Khu vực", "Địa hình", "Sa bàn", "Chuẩn hóa", "Cao độ", "Quỹ đạo cơ cấu", "Địa danh", "Chuyển động", "Bệ nâng", "Cầu", "Cầu Vồng Sợi Nấm"),
        "ar-SA": .init("وضع المعاينة", "المنطقة", "التضاريس", "المجسم", "التوحيد", "الارتفاع", "مسارات الآليات", "المعالم", "الحركة", "منصات الرفع", "جسر", "جسر قوس قزح"),
        "ms-MY": .init("Mod pratonton", "Kawasan", "Rupa bumi", "Diorama", "Normalkan", "Ketinggian", "Laluan mekanisme", "Mercu tanda", "Gerakan", "Pelantar angkat", "Jambatan", "Jambatan pelangi"),
        "pl-PL": .init("Tryb podglądu", "Obszar", "Teren", "Diorama", "Normalizuj", "Wysokość", "Trajektorie mechanizmów", "Punkty orientacyjne", "Ruch", "Platformy podnośne", "Most", "Tęczowy most"),
        "sv-SE": .init("Förhandsvisningsläge", "Område", "Terräng", "Diorama", "Normalisera", "Höjd", "Mekanismernas rörelsebanor", "Landmärken", "Rörelse", "Lyftplattformar", "Bro", "Regnbågsbro"),
        "el-GR": .init("Λειτουργία προεπισκόπησης", "Περιοχή", "Έδαφος", "Διόραμα", "Κανονικοποίηση", "Υψόμετρο", "Τροχιές μηχανισμών", "Τοπόσημα", "Κίνηση", "Ανυψωτικές πλατφόρμες", "Γέφυρα", "Γέφυρα ουράνιου τόξου"),
        "hi-IN": .init("पूर्वावलोकन मोड", "क्षेत्र", "भूभाग", "डायोरामा", "सामान्यीकरण", "ऊँचाई", "तंत्रों के गति पथ", "स्थलचिह्न", "गति", "उठाने वाले मंच", "पुल", "इंद्रधनुषी पुल"),
        "uk-UA": .init("Режим перегляду", "Область", "Рельєф", "Макет", "Нормалізація", "Висота", "Траєкторії механізмів", "Орієнтири", "Рух", "Підйомні платформи", "Міст", "Веселковий міст"),
        "tr-TR": .init("Önizleme modu", "Bölge", "Arazi", "Diyorama", "Normalleştir", "Rakım", "Mekanizma yörüngeleri", "Simgeler", "Hareket", "Kaldırma platformları", "Köprü", "Gökkuşağı köprüsü"),
    ]
}
