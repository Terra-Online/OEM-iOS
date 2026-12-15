import SwiftUI
import UIKit

enum MapOverlayData {
    struct Region: Decodable {
        let labels: [Label]
        let boundaries: [Boundary]
    }
    struct Label: Decodable, Identifiable {
        let id: String
        let type: String
        let region: String
        let sub: String
        let site: String?
        let point: [Double]
    }
    struct Boundary: Decodable { let id: String; let rings: [[[Double]]] }
    static let regions: [String: Region] = {
        guard let url = Bundle.main.url(forResource: "map-overlays", withExtension: "json", subdirectory: "Assets"),
              let data = try? Data(contentsOf: url), let regions = try? JSONDecoder().decode([String: Region].self, from: data) else { return [:] }
        return regions
    }()

    @MainActor static func title(_ label: Label, map: MapState) -> String {
        let prefix = label.region + ".sub." + (map.messages.region[label.region + ".sub.name"] == nil ? label.sub + "." : "")
        return map.messages.region[prefix + (label.type == "sub" ? "name" : "site." + (label.site ?? ""))] ?? label.site ?? label.sub
    }
}

struct MapPlaceLabel: View {
    let artwork: MapLabelArtwork

    var body: some View {
        let isSub = artwork.isSub
        let value = isSub ? artwork.title : artwork.title.uppercased(with: Locale(identifier: artwork.language))
        let content = isSub
            ? OEMType.text(value, size: 18, emphasis: true, locale: artwork.language)
            : OEMType.mapSiteText(value, size: 15, locale: artwork.language)
        let text = Text(content).tracking(isSub ? -0.2 : -0.5)
            .multilineTextAlignment(.center)
            .frame(width: artwork.textWidth)
        let color = artwork.dark
            ? Color(red: 245 / 255, green: 240 / 255, blue: 235 / 255)
            : Color(red: 242 / 255, green: 242 / 255, blue: 235 / 255)
        text.foregroundStyle(color)
            .background {
                ZStack {
                    text.foregroundStyle(OEMPalette.charcoal).blur(radius: 2).offset(x: -0.5, y: -0.5)
                    text.foregroundStyle(OEMPalette.charcoal).blur(radius: 1)
                    text.foregroundStyle(.black.opacity(artwork.dark ? 1 : 0.8)).blur(radius: 1).offset(x: 1, y: 1)
                }.accessibilityHidden(true)
            }
    }
}

struct MapOverlayGeometry: View {
    let presentation: MapPresentation
    @Environment(MapState.self) private var map

    var body: some View {
        GeometryPlane(presentation: presentation, region: map.region,
                      boundaries: MapOverlayData.regions[map.region]?.boundaries ?? [],
                      enabled: map.boundaryEnabled, highlight: map.subregionHighlight)
            .task(id: map.subregionHighlight?.startedAt) {
                guard let highlight = map.subregionHighlight else { return }
                do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
                if map.subregionHighlight?.startedAt == highlight.startedAt { map.subregionHighlight = nil }
            }
    }

    private struct GeometryPlane: UIViewRepresentable {
        let presentation: MapPresentation
        let region: String
        let boundaries: [MapOverlayData.Boundary]
        let enabled: Bool
        let highlight: MapState.RegionHighlight?

        func makeUIView(context: Context) -> Plane { Plane() }
        func updateUIView(_ view: Plane, context: Context) {
            view.update(presentation: presentation, region: region, boundaries: boundaries, enabled: enabled, highlight: highlight)
        }
        static func dismantleUIView(_ view: Plane, coordinator: ()) { view.dispose() }
    }

    private final class Plane: UIView, MapCameraSink {
        private weak var presentation: MapPresentation?
        private var region = ""
        private var paths: [String: CGPath] = [:]
        private var boundaryShapes: [(CGPath, CAShapeLayer)] = []
        private var enabled = false
        private var highlight: MapState.RegionHighlight?
        private var highlightedPath: CGPath?
        private let boundaries = CALayer()
        private let fill = CAShapeLayer()
        private let stroke = CAShapeLayer()
        private let reveal = CAShapeLayer()
        private var link: CADisplayLink?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            isUserInteractionEnabled = false
            clipsToBounds = true
            stroke.fillColor = nil
            stroke.lineWidth = 4
            stroke.shadowOffset = .zero
            stroke.shadowRadius = 8
            stroke.shadowOpacity = 1
            fill.mask = reveal
            for child in [boundaries, fill, stroke] { layer.addSublayer(child) }
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        private static var pathsByRegion: [String: [String: CGPath]] = [:]

        func update(presentation: MapPresentation, region: String, boundaries: [MapOverlayData.Boundary],
                    enabled: Bool, highlight: MapState.RegionHighlight?) {
            if self.region != region {
                self.region = region
                paths.removeAll()
                for (_, shape) in boundaryShapes { shape.removeFromSuperlayer() }
                boundaryShapes.removeAll()
            }
            if paths.isEmpty, enabled || highlight?.region == region {
                if let cached = Self.pathsByRegion[region] { paths = cached }
                else {
                    paths = Dictionary(uniqueKeysWithValues: boundaries.map { boundary in
                        let path = CGMutablePath()
                        for ring in boundary.rings {
                            for (index, point) in ring.enumerated() {
                                let position = CGPoint(x: point[0], y: point[1])
                                if index == 0 { path.move(to: position) } else { path.addLine(to: position) }
                            }
                            path.closeSubpath()
                        }
                        return (boundary.id, path.copy()!)
                    })
                    Self.pathsByRegion[region] = paths
                }
            }
            if enabled, boundaryShapes.isEmpty {
                boundaryShapes = boundaries.compactMap { boundary in
                    guard let path = paths[boundary.id] else { return nil }
                    let shape = CAShapeLayer()
                    shape.fillRule = .evenOdd
                    shape.fillColor = UIColor(OEMPalette.accent).withAlphaComponent(0.12).cgColor
                    shape.strokeColor = UIColor(OEMPalette.accent).withAlphaComponent(0.8).cgColor
                    shape.lineWidth = 2
                    shape.lineDashPattern = [5, 3]
                    self.boundaries.addSublayer(shape)
                    return (path, shape)
                }
            }
            self.enabled = enabled
            self.highlight = highlight?.region == region ? highlight : nil
            if self.presentation !== presentation {
                self.presentation?.remove(self)
                self.presentation = presentation
                presentation.add(self)
            } else { present(presentation.camera, region: presentation.region) }
            startTimeline()
        }

        func present(_ camera: MapCamera, region: String) {
            guard region == self.region else { return }
            #if DEBUG
            let started = MapPanProbe.isActive ? CACurrentMediaTime() : 0
            defer { if started > 0 { MapPanProbe.record("overlays.geometry", seconds: CACurrentMediaTime() - started) } }
            #endif
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            let bounds = CGRect(origin: .zero, size: camera.size)
            for child in [boundaries, fill, stroke, reveal] { child.frame = bounds }
            var transform = CGAffineTransform(a: camera.factor, b: 0, c: 0, d: camera.factor,
                                              tx: camera.origin.x, ty: camera.origin.y)
            boundaries.isHidden = !enabled
            if enabled {
                for (path, shape) in boundaryShapes {
                    shape.frame = bounds
                    shape.path = path.copy(using: &transform)
                }
            }
            highlightedPath = highlight.flatMap { paths[$0.id]?.copy(using: &transform) }
            fill.path = highlightedPath
            stroke.path = highlightedPath
            renderHighlight(elapsed: highlightElapsed)
        }

        private var highlightElapsed: TimeInterval {
            highlight.map { Date().timeIntervalSince($0.startedAt) } ?? .infinity
        }

        private func renderHighlight(elapsed: TimeInterval) {
            guard elapsed < 1.9, let path = highlightedPath else {
                fill.isHidden = true; stroke.isHidden = true
                return
            }
            let progress = min(1, max(0, elapsed / 1.5))
            let bounds = path.boundingBoxOfPath
            let leading = max(0, progress * 2 - 1) * 1.25
            let trailing = min(1, progress * 2) * 1.25
            let mask = CGMutablePath()
            mask.move(to: CGPoint(x: bounds.minX + bounds.width * leading, y: bounds.minY))
            mask.addLine(to: CGPoint(x: bounds.minX + bounds.width * trailing, y: bounds.minY))
            mask.addLine(to: CGPoint(x: bounds.minX + bounds.width * (trailing - 0.25), y: bounds.maxY))
            mask.addLine(to: CGPoint(x: bounds.minX + bounds.width * (leading - 0.25), y: bounds.maxY))
            mask.closeSubpath()
            reveal.path = mask
            let retract = min(1, max(0, (elapsed - 1.5) / 0.4))
            let opacity = min(1, max(0, elapsed)) * (1 - retract)
            fill.isHidden = false; stroke.isHidden = false
            fill.fillColor = UIColor(red: 253 / 255, green: 1, blue: 149 / 255, alpha: 0.3 * sin(progress * .pi)).cgColor
            stroke.strokeColor = UIColor(OEMPalette.accent).withAlphaComponent(opacity).cgColor
            stroke.shadowColor = UIColor(OEMPalette.accent).withAlphaComponent(0.6 * opacity).cgColor
            stroke.lineDashPattern = retract > 0 ? [20, 10] : nil
            stroke.lineDashPhase = 90 * retract
        }

        private func startTimeline() {
            guard highlightedPath != nil, highlightElapsed < 1.9, window != nil else {
                link?.invalidate()
                link = nil
                return
            }
            guard link == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(tick))
            OEMDisplayRefresh.configure(link, for: self)
            self.link = link
            link.add(to: .main, forMode: .common)
        }
        @objc private func tick() {
            let elapsed = highlightElapsed
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            renderHighlight(elapsed: elapsed)
            CATransaction.commit()
            if elapsed >= 1.9 {
                link?.invalidate()
                link = nil
            }
        }
        override func didMoveToWindow() { super.didMoveToWindow(); startTimeline() }
        func dispose() {
            presentation?.remove(self)
            presentation = nil
            link?.invalidate()
            link = nil
        }
    }
}
