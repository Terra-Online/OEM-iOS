import Foundation
import CoreGraphics

/// Camera admission in map coordinates (x right, y down), independent of scrolling physics.
struct MapCoverage {
    typealias Levels = [String: [String: [String: [Int]]]]

    let rects: [CGRect]
    let extent: CGRect
    /// The app's scale is one quarter of the screen-points-per-map-unit factor.
    let maximumScale: CGFloat
    private let grid: [Rect]
    private let nativeZoom: Int

    init(coverage: Levels, suffixes: [String], maxNativeZoom: Int, zoomAllowance: CGFloat) {
        let unit = 200 / CGFloat(pow(2, Double(maxNativeZoom)))
        nativeZoom = maxNativeZoom
        maximumScale = CGFloat(pow(2, Double(maxNativeZoom) + Double(zoomAllowance))) / 4
        let rows = Self.rows(coverage[String(maxNativeZoom)] ?? [:], suffixes: suffixes)
        grid = Self.rectangles(Self.envelope(rows))
        rects = grid.map { $0.cgRect(multiplier: unit) }
        extent = Self.union(rects)
    }

    func domain(viewport: CGSize, factor: CGFloat) -> Domain {
        guard viewport.width > 0, viewport.height > 0, factor.isFinite, factor > 0 else {
            return Domain(hard: [], soft: [], factor: 1, projectionScale: 1)
        }
        // Keep admission in the reference tile grid. Rescaling rectangle edges
        // first can change the chosen sliding edge at a floating-point tie.
        let projectionScale = 200 * CGFloat(pow(2, log2(Double(factor)) - Double(nativeZoom)))
        let size = CGSize(width: viewport.width / projectionScale, height: viewport.height / projectionScale)
        let desired = CGSize(width: size.width / 2, height: size.height / 2)
        let fit = grid.reduce(CGFloat.zero) {
            max($0, min(1, $1.width / desired.width, $1.height / desired.height))
        }
        let patch = CGSize(width: desired.width * fit, height: desired.height * fit)
        let hard = cameraRects(viewport: size, patch: patch, padding: 0)
        let soft = cameraRects(viewport: size, patch: patch, padding: 96 / projectionScale)
        return Domain(hard: hard, soft: soft.isEmpty ? hard : soft, factor: factor, projectionScale: projectionScale)
    }

    private func cameraRects(viewport: CGSize, patch: CGSize, padding: CGFloat) -> [Rect] {
        let spare = CGSize(width: (viewport.width - patch.width) / 2,
                           height: (viewport.height - patch.height) / 2)
        let half = CGSize(width: patch.width / 2 + max(0, padding - spare.width),
                          height: patch.height / 2 + max(0, padding - spare.height))
        let slack = CGSize(width: max(0, spare.width - padding), height: max(0, spare.height - padding))
        return grid.compactMap { rect in
            guard rect.width + 1e-8 >= half.width * 2, rect.height + 1e-8 >= half.height * 2 else { return nil }
            return Rect(minX: rect.minX + half.width - slack.width, minY: rect.minY + half.height - slack.height,
                        maxX: rect.maxX - half.width + slack.width, maxY: rect.maxY - half.height + slack.height)
        }
    }

    struct Domain {
        var hard: [CGRect] { hardRects.map { $0.cgRect(multiplier: projectionScale / factor) } }
        var soft: [CGRect] { softRects.map { $0.cgRect(multiplier: projectionScale / factor) } }
        private let hardRects: [Rect]
        private let softRects: [Rect]
        var restingExtent: CGRect { MapCoverage.union(soft) }
        private let factor: CGFloat
        private let epsilon: CGFloat = 1e-8
        private let projectionScale: CGFloat

        fileprivate init(hard: [Rect], soft: [Rect], factor: CGFloat, projectionScale: CGFloat) {
            hardRects = hard
            softRects = soft
            self.factor = factor
            self.projectionScale = projectionScale
        }

        func containsHard(_ point: CGPoint) -> Bool {
            hardRects.isEmpty || hardRects.contains { contains($0, grid(point)) }
        }

        func nearestHard(_ point: CGPoint) -> CGPoint { world(nearest(grid(point), in: hardRects)) }

        func rest(_ point: CGPoint) -> CGPoint { world(reachableRest(nearest(grid(point), in: hardRects))) }

        func zoom(from: CGPoint, requested: CGPoint) -> CGPoint {
            hardRects.isEmpty ? requested : world(slide(from: nearest(grid(from), in: hardRects), to: grid(requested), in: hardRects))
        }

        func pan(from: CGPoint, requested: CGPoint, elastic: Bool) -> CGPoint {
            guard !hardRects.isEmpty else { return requested }
            let origin = nearest(grid(from), in: hardRects)
            let requested = grid(requested)
            let start = reachableRest(origin)
            let resting = slide(from: start, to: requested, in: softRects.contains { contains($0, start) } ? softRects : hardRects)
            func resist(_ value: CGFloat) -> CGFloat {
                let sign: CGFloat = value < 0 ? -1 : 1
                return sign * 96 / projectionScale * (1 - exp(-abs(value) * projectionScale * 0.65 / 96))
            }
            let target = elastic
                ? CGPoint(x: resting.x + resist(requested.x - resting.x), y: resting.y + resist(requested.y - resting.y))
                : resting
            return world(slide(from: origin, to: target, in: hardRects))
        }

        private func contains(_ rect: Rect, _ point: CGPoint) -> Bool {
            point.x >= rect.minX - epsilon && point.x <= rect.maxX + epsilon
                && point.y >= rect.minY - epsilon && point.y <= rect.maxY + epsilon
        }

        private func nearest(_ point: CGPoint, in rects: [Rect]) -> CGPoint {
            var closest = point
            var distance = CGFloat.infinity
            for rect in rects {
                let candidate = CGPoint(x: max(rect.minX, min(point.x, rect.maxX)),
                                        y: max(rect.minY, min(point.y, rect.maxY)))
                let d = Self.distance(candidate, point)
                if d < distance { closest = candidate; distance = d }
                if d < epsilon { return point }
            }
            return closest
        }

        private func reachableRest(_ point: CGPoint) -> CGPoint {
            if softRects.contains(where: { contains($0, point) }) { return point }
            var closest = point
            var distance = CGFloat.infinity
            for rect in softRects {
                let candidate = nearest(point, in: [rect])
                let d = Self.distance(candidate, point)
                if d < distance && Self.distance(sweep(from: point, to: candidate, in: hardRects), candidate) < epsilon * 10 {
                    closest = candidate
                    distance = d
                }
            }
            return closest
        }

        /// Admit the entire segment so a large input cannot skip a forbidden gap.
        private func sweep(from: CGPoint, to: CGPoint, in rects: [Rect]) -> CGPoint {
            let delta = CGPoint(x: to.x - from.x, y: to.y - from.y)
            var intervals: [(CGFloat, CGFloat)] = []
            for rect in rects {
                var enter: CGFloat = 0
                var exit: CGFloat = 1
                for (origin, step, lower, upper) in [(from.x, delta.x, rect.minX, rect.maxX),
                                                    (from.y, delta.y, rect.minY, rect.maxY)] {
                    if abs(step) < epsilon {
                        if origin < lower - epsilon || origin > upper + epsilon { exit = -1; break }
                    } else {
                        let a = (lower - origin) / step, b = (upper - origin) / step
                        enter = max(enter, min(a, b))
                        exit = min(exit, max(a, b))
                    }
                }
                if enter <= exit + 1e-8 && exit >= 0 { intervals.append((enter, exit)) }
            }
            var end: CGFloat = 0
            for (enter, exit) in intervals.sorted(by: { $0.0 < $1.0 }) {
                if enter > end + 1e-8 { break }
                end = max(end, exit)
                if end >= 1 { return to }
            }
            let fraction = max(0, min(1, end))
            return CGPoint(x: from.x + delta.x * fraction, y: from.y + delta.y * fraction)
        }

        private func slide(from: CGPoint, to: CGPoint, in rects: [Rect]) -> CGPoint {
            let hit = sweep(from: from, to: to, in: rects)
            if Self.distance(hit, to) < epsilon { return hit }
            let horizontal = sweep(from: hit, to: CGPoint(x: to.x, y: hit.y), in: rects)
            let vertical = sweep(from: hit, to: CGPoint(x: hit.x, y: to.y), in: rects)
            return Self.distance(horizontal, to) < Self.distance(vertical, to) ? horizontal : vertical
        }

        private func grid(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * factor / projectionScale, y: point.y * factor / projectionScale)
        }

        private func world(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * projectionScale / factor, y: point.y * projectionScale / factor)
        }

        private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            let dx = a.x - b.x, dy = a.y - b.y
            return sqrt(dx * dx + dy * dy)
        }
    }

    fileprivate struct Rect {
        let minX: CGFloat
        let minY: CGFloat
        let maxX: CGFloat
        let maxY: CGFloat
        var width: CGFloat { maxX - minX }
        var height: CGFloat { maxY - minY }
        func cgRect(multiplier: CGFloat) -> CGRect {
            CGRect(x: minX * multiplier, y: minY * multiplier,
                   width: (maxX - minX) * multiplier, height: (maxY - minY) * multiplier)
        }
    }

    private typealias Span = (left: CGFloat, right: CGFloat)
    private typealias Rows = [Int: [Span]]

    private static func rows(_ coverage: [String: [String: [Int]]], suffixes: [String]) -> Rows {
        var rows: Rows = [:]
        for suffix in suffixes {
            for (key, ranges) in coverage[suffix] ?? [:] {
                guard let y = Int(key) else { continue }
                for i in stride(from: 0, to: ranges.count - ranges.count % 2, by: 2) {
                    let left = CGFloat(ranges[i]), right = CGFloat(ranges[i + 1] + 1)
                    if right > left { rows[y, default: []].append((left, right)) }
                }
            }
        }
        for (y, spans) in rows {
            var merged: [Span] = []
            for span in spans.sorted(by: { $0.left < $1.left }) {
                if let last = merged.last, span.left <= last.right {
                    merged[merged.count - 1].right = max(last.right, span.right)
                } else { merged.append(span) }
            }
            rows[y] = merged
        }
        return rows
    }

    /// Fill holes and bays with the convex envelope, retaining outward tile-strip rounding.
    private static func envelope(_ rows: Rows) -> Rows {
        var points: [CGPoint] = []
        for (y, spans) in rows {
            for span in spans {
                points += [CGPoint(x: span.left, y: CGFloat(y)), CGPoint(x: span.right, y: CGFloat(y)),
                           CGPoint(x: span.left, y: CGFloat(y + 1)), CGPoint(x: span.right, y: CGFloat(y + 1))]
            }
        }
        points.sort { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        var unique: [CGPoint] = []
        for point in points where unique.last != point { unique.append(point) }
        guard unique.count >= 3 else { return [:] }
        func chain(_ points: [CGPoint]) -> [CGPoint] {
            var result: [CGPoint] = []
            for point in points {
                while result.count >= 2 {
                    let a = result[result.count - 2], b = result[result.count - 1]
                    if (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x) > 0 { break }
                    result.removeLast()
                }
                result.append(point)
            }
            return result
        }
        let hull = Array(chain(unique).dropLast()) + Array(chain(Array(unique.reversed())).dropLast())
        guard hull.count >= 3 else { return [:] }
        var result: Rows = [:]
        let top = Int(hull.map(\.y).min()!), bottom = Int(hull.map(\.y).max()!)
        for y in top..<bottom {
            var xs: [CGFloat] = []
            for i in hull.indices {
                var a = hull[i], b = hull[(i + 1) % hull.count]
                if a.y > b.y { swap(&a, &b) }
                if b.y < CGFloat(y) || a.y > CGFloat(y + 1) { continue }
                if a.y == b.y { xs += [a.x, b.x] }
                else {
                    func x(at row: CGFloat) -> CGFloat { a.x + (b.x - a.x) * (row - a.y) / (b.y - a.y) }
                    xs += [x(at: max(CGFloat(y), a.y)), x(at: min(CGFloat(y + 1), b.y))]
                }
            }
            if let left = xs.min(), let right = xs.max() { result[y] = [(floor(left + 1e-8), ceil(right - 1e-8))] }
        }
        return result
    }

    private static func rectangles(_ rows: Rows) -> [Rect] {
        var result: [Rect] = []
        func spans(_ row: Int, _ span: Span) -> Bool {
            rows[row]?.contains { $0.left <= span.left && $0.right >= span.right } ?? false
        }
        for top in rows.keys.sorted() {
            var intervals = rows[top]!
            var bottom = top
            while !intervals.isEmpty {
                for span in intervals where !spans(top - 1, span) && !spans(bottom + 1, span) {
                    result.append(Rect(minX: span.left, minY: CGFloat(top), maxX: span.right, maxY: CGFloat(bottom + 1)))
                }
                guard let next = rows[bottom + 1] else { break }
                var intersected: [Span] = []
                var i = 0, j = 0
                while i < intervals.count && j < next.count {
                    let left = max(intervals[i].left, next[j].left), right = min(intervals[i].right, next[j].right)
                    if right > left { intersected.append((left, right)) }
                    if intervals[i].right < next[j].right { i += 1 } else { j += 1 }
                }
                intervals = intersected
                bottom += 1
            }
        }
        return result
    }

    private static func union(_ rects: [CGRect]) -> CGRect {
        rects.isEmpty ? .zero : rects.dropFirst().reduce(rects[0]) { $0.union($1) }
    }
}

extension MapCoverage {
    private struct Manifest: Decodable { let regions: [String: Levels] }
    @MainActor private static var manifests: [String: Manifest] = [:]
    @MainActor private static var cached: [String: MapCoverage] = [:]

    /// Source is resolved imagery; layer is the native suffix (empty for the main layer).
    @MainActor static func load(region: String, source: String, layer: String) -> MapCoverage {
        let key = region + "/" + source + "/" + layer
        if let coverage = cached[key] { return coverage }
        if manifests[source] == nil {
            let name = source == "satellite" ? "satelliteCoverage" : "tileCoverage"
            guard let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Assets"),
                  let data = try? Data(contentsOf: url), let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
                preconditionFailure("Missing OEM tile coverage; run scripts/sync-oem-resources.mjs")
            }
            manifests[source] = manifest
        }
        guard let coverage = manifests[source]?.regions[region] else { preconditionFailure("Missing coverage for \(region)/\(source)") }
        let suffixes = layer.isEmpty ? [""] : ["", layer]
        let native = coverage.compactMap { key, layers -> Int? in
            guard suffixes.contains(where: { layers[$0]?.values.contains(where: { !$0.isEmpty }) == true }) else { return nil }
            return Int(key)
        }.max() ?? 0
        let result = MapCoverage(coverage: coverage, suffixes: suffixes, maxNativeZoom: native,
                                 zoomAllowance: region == "Valley_4" || region == "Wuling" ? 1.5 : 1)
        cached[key] = result
        return result
    }
}
