#if DEBUG
import SwiftUI
import UIKit

/// Isolated launch-only UI-test surface: production gestures and geometry, with
/// either cheap tile strips or the full map. It starts no account/sync services.
struct MapGestureFixture: View {
    @State private var map: MapState
    @State private var locator = LocatorState()
    @State private var preview = LayerPreviewState()
    @State private var scale: CGFloat = 1
    @State private var overdragged = false
    @State private var reset = 0
    @State private var sidebar = false

    init() {
        _map = State(initialValue: Self.makeMap())
    }

    static func makeMap() -> MapState {
        let defaults = UserDefaults(suiteName: "com.terraonline.oemios.gesture-fixture")!
        defaults.removePersistentDomain(forName: "com.terraonline.oemios.gesture-fixture")
        let state = MapState(defaults: defaults)
        state.region = LaunchOptions.value("--gesture-region=") ?? "Wuling"
        return state
    }

    var body: some View {
        SidebarPager(showingSidebar: $sidebar) {
            Color.gray.overlay(Text("Gesture fixture sidebar").accessibilityIdentifier("fixture.sidebar"))
        } content: {
            ZStack(alignment: .topLeading) {
                Color(white: 0.94)
                MapViewport(scale: $scale, overdragged: $overdragged, recenterToken: reset, cameraRevision: map.cameraRevision) { presentation in
                    ProbeTiles(presentation: presentation, region: map.region)
                }
                Button("Reset") { reset += 1 }
                    .accessibilityIdentifier("fixture.reset")
                    .padding(.top, 45).padding(.leading, 145)
                GesturePoseControls(map: map)

            }
        }
        .environment(map).environment(locator).environment(preview)
        .environment(AccountState()).environment(ProgressSync()).environment(NotificationsState())
        .ignoresSafeArea()
    }

}

struct GesturePoseControls: View {
    let map: MapState
    var body: some View {
        HStack(spacing: 2) {
            ForEach(["left", "right", "top", "bottom", "topLeft", "topRight", "bottomLeft", "bottomRight", "bay"], id: \.self) { name in
                Button(String(name.prefix(2))) { select(name) }
                    .font(.system(size: 11)).frame(width: 34, height: 32)
                    .background(.white).accessibilityIdentifier("pose." + name)
            }
        }.padding(.top, 135).padding(.leading, 20)
    }
    private func select(_ name: String) {
        let coverage = MapCoverage.load(region: map.region, source: "clips", layer: "")
        let requested = LaunchOptions.value("--gesture-factor=") ?? "4"
        let factor = requested == "max" ? coverage.maximumScale * 4
            : requested == "initial" ? CGFloat(pow(2, map.catalog.regions[map.region]?.initialZoom ?? 2)) : CGFloat(Double(requested) ?? 4)
        let point = GesturePose.point(name, coverage: coverage)
        map.focus(x: point.x, y: point.y, region: map.region, zoom: log2(factor))
    }
}

enum GesturePose {
    static func point(_ name: String, coverage: MapCoverage) -> CGPoint {
        let e = coverage.extent
        func middle(_ rects: [CGRect], horizontal: Bool) -> CGFloat {
            if horizontal { return ((rects.map(\.minX).min() ?? e.minX) + (rects.map(\.maxX).max() ?? e.maxX)) / 2 }
            return ((rects.map(\.minY).min() ?? e.minY) + (rects.map(\.maxY).max() ?? e.maxY)) / 2
        }
        switch name {
        case "left", "edge": return CGPoint(x: e.minX, y: middle(coverage.rects.filter { abs($0.minX - e.minX) < 1e-7 }, horizontal: false))
        case "right": return CGPoint(x: e.maxX, y: middle(coverage.rects.filter { abs($0.maxX - e.maxX) < 1e-7 }, horizontal: false))
        case "top": return CGPoint(x: middle(coverage.rects.filter { abs($0.minY - e.minY) < 1e-7 }, horizontal: true), y: e.minY)
        case "bottom": return CGPoint(x: middle(coverage.rects.filter { abs($0.maxY - e.maxY) < 1e-7 }, horizontal: true), y: e.maxY)
        case "topLeft": return CGPoint(x: e.minX, y: e.minY)
        case "bottomLeft": return CGPoint(x: e.minX, y: e.maxY)
        case "bottomRight": return CGPoint(x: e.maxX, y: e.maxY)
        case "bay": return CGPoint(x: 55.5 * 25, y: 48.5 * 25)
        default: return CGPoint(x: e.maxX, y: e.minY)
        }
    }
}

private struct ProbeTiles: UIViewRepresentable {
    let presentation: MapPresentation
    let region: String
    func makeUIView(context: Context) -> Plane { Plane() }
    func updateUIView(_ view: Plane, context: Context) {
        view.rectangles = MapCoverage.load(region: region, source: "clips", layer: "").imagery
        view.attach(presentation)
    }
    final class Plane: UIView, MapCameraSink {
        var rectangles: [CGRect] = []
        private weak var presentation: MapPresentation?
        private var camera = MapCamera(size: .zero, origin: .zero, factor: 1)
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false; backgroundColor = .clear }
        required init?(coder: NSCoder) { fatalError() }
        func attach(_ presentation: MapPresentation) {
            if self.presentation !== presentation { self.presentation?.remove(self); self.presentation = presentation; presentation.add(self) }
        }
        func present(_ camera: MapCamera, region: String) { self.camera = camera; setNeedsDisplay() }
        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            for (index, tile) in rectangles.enumerated() {
                let point = camera.project(tile.origin)
                let frame = CGRect(x: point.x, y: point.y, width: tile.width * camera.factor, height: tile.height * camera.factor)
                guard frame.intersects(bounds) else { continue }
                context.setFillColor((index % 2 == 0 ? UIColor.systemTeal : UIColor.systemBlue).cgColor)
                context.fill(frame)
                context.setStrokeColor(UIColor.white.cgColor)
                context.stroke(frame, width: 1)
            }
        }
    }
}
#endif
