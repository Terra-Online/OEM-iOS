import Foundation
import CoreGraphics
import CryptoKit

/// Tile envelope and camera visibility constraints in map coordinates (x right, y down).
struct MapCoverage: Sendable {
    typealias Levels = [String: [String: [String: [Int]]]]

    let rects: [CGRect]
    let extent: CGRect
    /// The app's scale is one quarter of the screen-points-per-map-unit factor.
    let maximumScale: CGFloat
    private let visible: [CGRect]
    private let visibility: [CGRect]
    let imagery: [CGRect]
    private let unit: CGFloat
    private let alpha: Visibility?
    private let seedRows: [AlphaSeeds.Row]

    init(coverage: Levels, suffixes: [String], maxNativeZoom: Int, zoomAllowance: CGFloat, preserveBays: Bool = false, alpha: Visibility? = nil) {
        self.alpha = alpha
        seedRows = alpha?.seedRows ?? []
        let unit = 200 / CGFloat(pow(2, Double(maxNativeZoom)))
        self.unit = unit
        maximumScale = CGFloat(pow(2, Double(maxNativeZoom) + Double(zoomAllowance))) / 4
        let rows = Self.rows(coverage[String(maxNativeZoom)] ?? [:], suffixes: suffixes)
        imagery = rows.flatMap { y, spans in spans.map { CGRect(x: $0.left * unit, y: CGFloat(y) * unit, width: ($0.right - $0.left) * unit, height: unit) } }
        // Alpha-backed domains read visibility directly from their integral tables.
        if alpha == nil {
            let filled = Self.fillingHoles(rows)
            visibility = filled.flatMap { y, spans in spans.map { CGRect(x: $0.left * unit, y: CGFloat(y) * unit, width: ($0.right - $0.left) * unit, height: unit) } }
            visible = Self.rectangles(filled).map { $0.cgRect(multiplier: unit) }
        } else {
            visible = []
            visibility = []
        }
        let grid = Self.rectangles(preserveBays ? Self.relaxedEnvelope(rows) : Self.envelope(rows))
        rects = grid.map { $0.cgRect(multiplier: unit) }
        extent = Self.union(rects)
    }

    func domain(viewport: CGSize, factor: CGFloat) -> Domain {
        guard viewport.width > 0, viewport.height > 0, factor.isFinite, factor > 0 else {
            return Domain(rectangleSeeds: [], fallback: [], imagery: [], visibility: [], outline: [], size: .zero, targetFraction: 0)
        }
        let size = CGSize(width: viewport.width / factor, height: viewport.height / factor)
        if let alpha {
            let seeds = AlphaSeeds(alpha: alpha, size: size, rows: seedRows)
            return Domain(rectangleSeeds: [], fallback: [], imagery: imagery, visibility: visibility,
                          outline: rects, size: size, targetFraction: seeds.targetFraction, alphaSeeds: seeds)
        }
        let desired = CGSize(width: size.width / 2, height: size.height / 2)
        let fit = visible.reduce(CGFloat.zero) { max($0, min(1, $1.width / desired.width, $1.height / desired.height)) }
        let patch = CGSize(width: desired.width * fit, height: desired.height * fit)
        let padding = min(32 / factor, min(size.width, size.height) * 0.08)
        var allowed: [CGRect] = []
        for rect in visible where rect.width + 1e-8 >= patch.width && rect.height + 1e-8 >= patch.height {
            let x = min(padding, rect.width / 4), y = min(padding, rect.height / 4)
            let candidate = rect.insetBy(dx: patch.width - size.width / 2 + x, dy: patch.height - size.height / 2 + y)
            if rect.contains(candidate) { allowed.append(candidate) }
            else {
                for outline in rects {
                    let clipped = candidate.intersection(outline)
                    if !clipped.isNull && clipped.width >= 0 && clipped.height >= 0 { allowed.append(clipped) }
                }
            }
        }
        let area = size.width * size.height
        func fraction(_ point: CGPoint) -> CGFloat {
            let view = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
            return visibility.reduce(CGFloat.zero) { sum, strip in
                let part = strip.intersection(view)
                return sum + (part.isNull ? 0 : part.width * part.height)
            } / area
        }
        var maximum: CGFloat = 0, best = CGPoint.zero
        for rect in visible {
            let point = CGPoint(x: rect.midX, y: rect.midY), amount = fraction(point)
            if amount > maximum { maximum = amount; best = point }
            if maximum >= 0.25 { break }
        }
        let target = maximum >= 0.25 ? 0.25 : maximum * 0.95
        if fit < 1 {
            // A small largest rectangle does not imply that the whole visible
            // map cannot fill a quarter-view. Use actual covered area to choose
            // legal seeds when the viewport is larger than individual patches.
            allowed = allowed.compactMap { rect in
                let center = CGPoint(x: rect.midX, y: rect.midY)
                return fraction(center) + 1e-7 >= target ? CGRect(origin: center, size: .zero) : nil
            }
            if allowed.isEmpty && maximum > 0 { allowed = [CGRect(origin: best, size: .zero)] }
        }
        // A quarter-view patch must not make an isolated tip unreachable. Add
        // fallback centers only for tiles no preferred resting viewport can see.
        var fallbackRows: Rows = [:]
        for strip in imagery {
            let row = Int(round(strip.minY / unit))
            for column in Int(round(strip.minX / unit))..<Int(round(strip.maxX / unit)) {
                let point = CGPoint(x: (CGFloat(column) + 0.5) * unit, y: strip.midY)
                var nearest = point, distance = CGFloat.infinity
                for rect in allowed {
                    let candidate = CGPoint(x: max(rect.minX, min(point.x, rect.maxX)), y: max(rect.minY, min(point.y, rect.maxY)))
                    let squared = pow(candidate.x - point.x, 2) + pow(candidate.y - point.y, 2)
                    if squared < distance { nearest = candidate; distance = squared }
                }
                if allowed.isEmpty || abs(nearest.x - point.x) > size.width / 2 - 1e-7 || abs(nearest.y - point.y) > size.height / 2 - 1e-7 {
                    fallbackRows[row, default: []].append((CGFloat(column), CGFloat(column + 1)))
                }
            }
        }
        let fallback = Self.rectangles(fallbackRows).map { $0.cgRect(multiplier: unit) }
        return Domain(rectangleSeeds: allowed, fallback: fallback, imagery: imagery, visibility: visibility, outline: rects, size: size,
                      targetFraction: target)
    }

    fileprivate final class AlphaSeeds {
        let alpha: Visibility
        let size: CGSize
        let targetFraction: CGFloat

        struct Row {
            let start: Int
            let end: Int
            let minY: CGFloat
            let maxY: CGFloat
        }

        let rows: [Row]

        static func rows(_ seeds: [CGPoint], origin: CGPoint) -> [Row] {
            var rows: [Row] = []
            var start = 0
            while start < seeds.count {
                let minY = origin.y + floor((seeds[start].y - origin.y) / 8) * 8
                let maxY = minY + 8
                var end = start + 1
                while end < seeds.count && seeds[end].y < maxY { end += 1 }
                rows.append(Row(start: start, end: end, minY: minY, maxY: maxY))
                start = end
            }
            return rows
        }

        init(alpha: Visibility, size: CGSize, rows: [Row]) {
            self.rows = rows
            self.alpha = alpha
            self.size = size
            // One quarter-filled viewport establishes the target. Interior seeds
            // usually reach it immediately, even during fractional zoom.
            let seeds = alpha.seeds
            var maximum = seeds.isEmpty ? 0 : alpha.fraction(at: seeds[seeds.count / 2], size: size, filled: true)
            if maximum < 0.25 {
                for point in seeds {
                    maximum = max(maximum, alpha.fraction(at: point, size: size, filled: true))
                    if maximum >= 0.25 { break }
                }
            }
            targetFraction = maximum >= 0.25 ? 0.25 : maximum * 0.95
        }

        enum Search {
            case firstVisible
            case nearestVisible
            case nearest
        }

        // Each 8-unit mask row stores centroids in increasing x order.
        // Keep the original visit order for equal-distance projections.
        func search(from point: CGPoint, _ search: Search) -> CGPoint? {
            let halfWidth = size.width / 2, halfHeight = size.height / 2
            let keepingPointVisible = search != .nearest
            let width = keepingPointVisible ? halfWidth + 1e-7 : .infinity
            let height = keepingPointVisible ? halfHeight + 1e-7 : .infinity
            var distance = CGFloat.infinity
            var best: CGPoint?
            for row in rows {
                // Allow one mask pixel around the coarse range. The exact tests
                // below handle seeds on fractional viewport edges.
                let yRange = min(height, distance) + 1
                if row.maxY < point.y - yRange || row.minY > point.y + yRange { continue }
                let left = point.x - min(width, distance) - 1
                var low = row.start, high = row.end
                while low < high {
                    let mid = low + (high - low) / 2
                    if alpha.seeds[mid].x < left { low = mid + 1 } else { high = mid }
                }
                var index = low
                while index < row.end {
                    let seed = alpha.seeds[index]
                    index += 1
                    if seed.x > point.x + min(width, distance) + 1 { break }
                    if abs(seed.y - point.y) > yRange { continue }
                    if search == .firstVisible {
                        guard seed.x + halfWidth >= point.x - 1e-7, seed.x - halfWidth <= point.x + 1e-7,
                              seed.y + halfHeight >= point.y - 1e-7, seed.y - halfHeight <= point.y + 1e-7 else { continue }
                        if alpha.fraction(at: seed, size: size, filled: true) + 1e-7 >= targetFraction { return seed }
                        continue
                    }
                    let candidate: CGPoint
                    if keepingPointVisible {
                        let minX = max(seed.x, point.x - halfWidth), minY = max(seed.y, point.y - halfHeight)
                        let maxX = min(seed.x, point.x + halfWidth), maxY = min(seed.y, point.y + halfHeight)
                        if minX > maxX + 1e-7 || minY > maxY + 1e-7 { continue }
                        candidate = CGPoint(x: max(minX, min(point.x, maxX)), y: max(minY, min(point.y, maxY)))
                    } else {
                        candidate = seed
                    }
                    let d = hypot(candidate.x - point.x, candidate.y - point.y)
                    if d < distance - 1e-8 && alpha.fraction(at: seed, size: size, filled: true) + 1e-7 >= targetFraction {
                        if d < 1e-8 { return candidate }
                        best = candidate
                        distance = d
                    }
                }
            }
            return best
        }

        // Explicit domain enumeration can request all legal seed rectangles.
        lazy var allowed: [CGRect] = alpha.seeds.compactMap { point in
            alpha.fraction(at: point, size: size, filled: true) + 1e-7 >= targetFraction
                ? CGRect(origin: point, size: .zero) : nil
        }
    }

    struct Domain {
        struct Result {
            let center: CGPoint
            let outerDistance: CGFloat
            let rest: CGPoint
            let distance: CGFloat
            let visibleFraction: CGFloat
            let coverageFraction: CGFloat
            let fallback: Bool
        }
        fileprivate let rectangleSeeds: [CGRect]
        let fallback: [CGRect]
        let imagery: [CGRect]
        let visibility: [CGRect]
        let outline: [CGRect]
        let size: CGSize
        let targetFraction: CGFloat
        fileprivate var alphaSeeds: AlphaSeeds? = nil
        private var alpha: Visibility? { alphaSeeds?.alpha }
        private var allowed: [CGRect] { alphaSeeds?.allowed ?? rectangleSeeds }
        var hard: [CGRect] { allowed + fallback }
        var soft: [CGRect] { hard }
        var restingExtent: CGRect { MapCoverage.union(hard) }

        func resolve(_ point: CGPoint, previousOuterDistance: CGFloat = 0, factor: CGFloat = 1, limit: CGFloat = 0) -> Result {
            var outer = point, distance = CGFloat.infinity
            for rect in outline {
                let candidate = CGPoint(x: max(rect.minX, min(point.x, rect.maxX)), y: max(rect.minY, min(point.y, rect.maxY)))
                let d = hypot(point.x - candidate.x, point.y - candidate.y)
                if d < distance { outer = candidate; distance = d }
                if d < 1e-8 { break }
            }
            if !distance.isFinite { distance = 0 }
            var center = point
            let after = distance * factor
            if limit > 0 && after > previousOuterDistance && after > 0 {
                let previous = min(previousOuterDistance, limit)
                let admitted = limit - (limit - previous) * exp(-(after - previousOuterDistance) / limit)
                center = CGPoint(x: outer.x + (point.x - outer.x) * admitted / after,
                                 y: outer.y + (point.y - outer.y) * admitted / after)
                distance = admitted / factor
            }
            // Movement follows the six-tile envelope. Visibility is evaluated
            // once at the displayed position and governs inertia/end-of-input.
            let coverage = effectiveFraction(at: center)
            // The envelope projection already established membership for interior positions.
            // Reuse the integral result for the common legal pan/zoom path.
            let target = distance == 0 && !outline.isEmpty && coverage + 1e-7 >= targetFraction
                ? (center, false) : nearest(center)
            return Result(center: center, outerDistance: distance, rest: target.0,
                          distance: hypot(center.x - target.0.x, center.y - target.0.y),
                          visibleFraction: visibleFraction(at: center), coverageFraction: coverage, fallback: target.1)
        }
        func rest(_ point: CGPoint) -> CGPoint { nearest(point).0 }
        func nearestHard(_ point: CGPoint) -> CGPoint { rest(point) }
        func containsHard(_ point: CGPoint) -> Bool {
            if let alpha { return alpha.seeds.isEmpty || legal(point) }
            return hard.isEmpty || legal(point)
        }
        private func hasPreferredView(of point: CGPoint) -> Bool {
            if let alphaSeeds { return alphaSeeds.search(from: point, .firstVisible) != nil }
            return allowed.contains { rect in
                rect.maxX + size.width / 2 >= point.x - 1e-7 && rect.minX - size.width / 2 <= point.x + 1e-7
                    && rect.maxY + size.height / 2 >= point.y - 1e-7 && rect.minY - size.height / 2 <= point.y + 1e-7
            }
        }
        private func legal(_ point: CGPoint, allowFallback: Bool = true) -> Bool {
            guard outline.contains(where: { Self.contains($0, point) }) else { return false }
            if effectiveFraction(at: point) + 1e-7 >= targetFraction { return true }
            if let alpha {
                // A thin tip is reachable only where actual pixels exist and
                // no quarter-view camera can still show that point. External
                // transparent tile padding is never a fallback resting area.
                return allowFallback && alpha.contains(point) && !hasPreferredView(of: point)
            }
            return allowFallback && fallback.contains(where: { Self.contains($0, point) }) && !hasPreferredView(of: point)
        }
        static func contains(_ rect: CGRect, _ point: CGPoint) -> Bool {
            point.x >= rect.minX - 1e-7 && point.x <= rect.maxX + 1e-7 && point.y >= rect.minY - 1e-7 && point.y <= rect.maxY + 1e-7
        }
        func effectiveFraction(at point: CGPoint) -> CGFloat { alpha?.fraction(at: point, size: size, filled: true) ?? fraction(at: point, rectangles: visibility) }
        func visibleFraction(at point: CGPoint) -> CGFloat { alpha?.fraction(at: point, size: size, filled: false) ?? fraction(at: point, rectangles: imagery) }
        private func fraction(at point: CGPoint, rectangles: [CGRect]) -> CGFloat {
            guard size.width > 0, size.height > 0 else { return 0 }
            let viewport = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
            let area = rectangles.reduce(CGFloat.zero) { total, rect in
                let part = rect.intersection(viewport)
                return total + (part.isNull ? 0 : part.width * part.height)
            }
            return min(1, area / (size.width * size.height))
        }
        private func nearest(_ point: CGPoint) -> (CGPoint, Bool) {
            if legal(point) { return (point, effectiveFraction(at: point) + 1e-7 < targetFraction) }
            var best = point, distance = CGFloat.infinity, usesFallback = false
            let needsTileInView = alpha?.contains(point) ?? imagery.contains { Self.contains($0, point) }
            if let alphaSeeds {
                if let seed = alphaSeeds.search(from: point, needsTileInView ? .nearestVisible : .nearest) {
                    best = seed
                    distance = hypot(point.x - seed.x, point.y - seed.y)
                    if distance < 1e-8 { return (point, false) }
                }
            }
            for (rectangles, isFallback) in [(rectangleSeeds, false), (fallback, true)] {
                if isFallback && distance.isFinite { break }
                for rect in rectangles {
                    var minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
                    if !isFallback && needsTileInView {
                        minX = max(minX, point.x - size.width / 2)
                        maxX = min(maxX, point.x + size.width / 2)
                        minY = max(minY, point.y - size.height / 2)
                        maxY = min(maxY, point.y + size.height / 2)
                        if minX > maxX + 1e-7 || minY > maxY + 1e-7 { continue }
                    }
                    let candidate = CGPoint(x: max(minX, min(point.x, maxX)), y: max(minY, min(point.y, maxY)))
                    let d = hypot(point.x - candidate.x, point.y - candidate.y)
                    if d < distance - 1e-8 { best = candidate; distance = d; usesFallback = isFallback }
                    if d < 1e-8 { return (point, isFallback) }
                }
            }
            if distance.isFinite && distance > 1e-7 {
                // The rectangular seeds guarantee visibility, but unions of tile
                // strips can provide enough area closer to the requested point.
                var inside = best, outside = point
                for _ in 0..<12 {
                    let middle = CGPoint(x: (inside.x + outside.x) / 2, y: (inside.y + outside.y) / 2)
                    if legal(middle, allowFallback: usesFallback) { inside = middle } else { outside = middle }
                }
                best = inside
                usesFallback = effectiveFraction(at: best) + 1e-7 < targetFraction
            }
            return (best, usesFallback)
        }
    }

    func containsImage(_ point: CGPoint) -> Bool {
        alpha?.contains(point) ?? imagery.contains { $0.contains(point) }
    }

    /// One map-unit alpha samples, generated from the renderer's native images.
    /// Raw alpha measures real pixels; a second table fills enclosed holes only.
    final class Visibility: Sendable {
        private struct Key: Hashable {
            let size: Int
            let digest: SHA256.Digest
        }

        private final class Entry: @unchecked Sendable {
            let lock = NSLock()
            weak var value: Visibility?
            var users = 0 // Protected by Pool.lock.
        }

        private final class Pool: @unchecked Sendable {
            let lock = NSLock()
            var entries: [Key: Entry] = [:]
            var identities: [URL: Key] = [:]
        }
        private static let pool = Pool()

        static func shared(data: Data) -> Visibility? {
            shared(data: data, key: Key(size: data.count, digest: SHA256.hash(data: data)))
        }

        fileprivate static func shared(url: URL) -> Visibility? {
            if let key = pool.lock.withLock({ pool.identities[url] }),
               let entry = pool.lock.withLock({ pool.entries[key] }),
               let ready = entry.lock.withLock({ entry.value }) { return ready }
            guard !Task.isCancelled, let data = try? Data(contentsOf: url) else { return nil }
            let key = pool.lock.withLock { pool.identities[url] } ?? Key(size: data.count, digest: SHA256.hash(data: data))
            pool.lock.withLock { pool.identities[url] = key }
            return shared(data: data, key: key)
        }

        private static func shared(data: Data, key: Key) -> Visibility? {
            let entry = pool.lock.withLock {
                let entry = pool.entries[key] ?? Entry()
                entry.users += 1
                pool.entries[key] = entry
                return entry
            }
            defer { pool.lock.withLock { entry.users -= 1 } }
            // Distinct masks build in parallel; identical contents share one build.
            return entry.lock.withLock {
                if let value = entry.value { return value }
                guard !Task.isCancelled, let value = Visibility(data: data) else { return nil }
                entry.value = value
                return value
            }
        }

        fileprivate static func pruneCache() {
            pool.lock.withLock {
                pool.entries = pool.entries.filter { _, entry in
                    guard entry.users == 0, entry.lock.try() else { return true }
                    defer { entry.lock.unlock() }
                    return entry.value != nil
                }
            }
        }

        let origin: CGPoint
        let width: Int
        let height: Int
        let seeds: [CGPoint]
        fileprivate let seedRows: [AlphaSeeds.Row]
        fileprivate var byteCost: Int {
            let integralCount = sharedIntegral ? raw.count : raw.count + filled.count
            return integralCount * MemoryLayout<UInt32>.stride + seeds.count * MemoryLayout<CGPoint>.stride
                + seedRows.count * MemoryLayout<AlphaSeeds.Row>.stride
        }
        // The raw integral covers the domain. Above or left of the first differing sample,
        // both prefix sums are identical. The filled table stores just the remaining rectangle.
        private let sharedIntegral: Bool
        private let filledLeft: Int
        private let filledTop: Int
        private let raw: [UInt32]
        private let filled: [UInt32]

        init?(data: Data) {
            guard data.count >= 24, data.starts(with: "VIS1".utf8) else { return nil }
            func word(_ offset: Int) -> UInt32 {
                data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
            }
            let width = Int(word(12)), height = Int(word(16))
            guard width > 0, height > 0, width <= 16_000_000 / height, word(20) == Float(1).bitPattern else { return nil }
            let origin = CGPoint(x: Int(Int32(bitPattern: word(4))), y: Int(Int32(bitPattern: word(8))))
            let count = width * height
            let tables = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> (raw: [UInt32], filled: [UInt32], left: Int, top: Int, shared: Bool)? in
                let runs = bytes.bindMemory(to: UInt8.self).baseAddress!
                var offset = 24
                // Validate both planes before allocating from the dimensions in the header.
                func plane() -> Range<Int>? {
                    let start = offset
                    var remaining = count
                    while remaining > 0 {
                        guard offset <= bytes.count - 3 else { return nil }
                        let length = Int(runs[offset]) | Int(runs[offset + 1]) << 8
                        guard length > 0, length <= remaining else { return nil }
                        remaining -= length
                        offset += 3
                    }
                    return start..<offset
                }
                guard let first = plane(), let second = plane(), offset == bytes.count else { return nil }
                let raw = Self.integral(runs + first.lowerBound, width: width, height: height)
                guard !Task.isCancelled else { return nil }
                let (x, y) = Self.differenceOrigin(runs, first: first, second: second, width: width, height: height)
                if y == height { return (raw, raw, 0, 0, true) }
                // A seed block can now read all four edges from one table.
                let left = x - x % 8, top = y - y % 8
                let filled = Self.integral(runs + second.lowerBound, width: width, height: height,
                                           left: left, top: top, common: raw)
                return (raw, filled, left, top, false)
            }
            guard let tables, !Task.isCancelled else { return nil }
            self.width = width
            self.height = height
            self.origin = origin
            self.sharedIntegral = tables.shared
            self.filledLeft = tables.left
            self.filledTop = tables.top
            self.raw = tables.raw
            self.filled = tables.filled
            self.seeds = Self.centroids(raw: tables.raw, filled: tables.filled, left: tables.left, top: tables.top,
                                        width: width, height: height, origin: origin)
            guard !Task.isCancelled else { return nil }
            self.seedRows = AlphaSeeds.rows(seeds, origin: origin)
        }

        /// A prefix can differ only if it includes a differing sample. Find the leftmost
        /// and topmost such sample, including planes encoded with different run boundaries.
        private static func differenceOrigin(_ runs: UnsafePointer<UInt8>, first: Range<Int>, second: Range<Int>,
                                            width: Int, height: Int) -> (Int, Int) {
            if first.count == second.count && memcmp(runs + first.lowerBound, runs + second.lowerBound, first.count) == 0 {
                return (width, height)
            }
            var left = width, top = height
            var rawRun = first.lowerBound, filledRun = second.lowerBound
            var rawEnd = 0, filledEnd = 0, position = 0
            while position < width * height {
                if position == rawEnd {
                    rawEnd += Int(runs[rawRun]) | Int(runs[rawRun + 1]) << 8
                    rawRun += 3
                }
                if position == filledEnd {
                    filledEnd += Int(runs[filledRun]) | Int(runs[filledRun + 1]) << 8
                    filledRun += 3
                }
                let end = min(rawEnd, filledEnd)
                if runs[rawRun - 1] != runs[filledRun - 1] {
                    let y = position / width
                    top = min(top, y)
                    left = min(left, end > (y + 1) * width ? 0 : position % width)
                    if left == 0 { break } // later runs cannot lower either bound
                }
                position = end
            }
            return (left, top)
        }

        /// Store absolute integral values in the crop. Its top and left edges coincide
        /// with the complete table and supply the initial column and row sums.
        private static func integral(_ plane: UnsafePointer<UInt8>, width: Int, height: Int,
                                     left: Int = 0, top: Int = 0, common: [UInt32] = []) -> [UInt32] {
            let stride = width - left + 1
            var table = [UInt32](repeating: 0, count: stride * (height - top + 1))
            table.withUnsafeMutableBufferPointer { buffer in
                common.withUnsafeBufferPointer { boundary in
                    var run = plane
                    var end = Int(run[0]) | Int(run[1]) << 8
                    var above = buffer.baseAddress!
                    if top > 0 {
                        memcpy(above, boundary.baseAddress! + (top * (width + 1) + left), stride * MemoryLayout<UInt32>.stride)
                    }
                    var y = top
                    while y < height {
                        if y.isMultiple(of: 32), Task.isCancelled { return }
                        let row = above + stride
                        if left > 0 { row[0] = boundary[(y + 1) * (width + 1) + left] }
                        var sum = row[0] - above[0]
                        let start = y * width + left
                        var x = 1
                        while x < stride {
                            let position = start + x - 1
                            while position >= end {
                                run += 3
                                end += Int(run[0]) | Int(run[1]) << 8
                            }
                            let stop = min(stride, end - start + 1)
                            let alpha = UInt32(run[2])
                            if alpha == 0 && sum == 0 {
                                memcpy(row + x, above + x, (stop - x) * MemoryLayout<UInt32>.stride)
                                x = stop
                            } else {
                                while x < stop {
                                    // The validated sample count bounds every prefix to 16M × 255.
                                    sum &+= alpha
                                    row[x] = above[x] &+ sum
                                    x += 1
                                }
                            }
                        }
                        above = row
                        y += 1
                    }
                }
            }
            return table
        }

        private static func centroids(raw: [UInt32], filled: [UInt32], left: Int, top: Int,
                                      width: Int, height: Int, origin: CGPoint) -> [CGPoint] {
            let fullStride = width + 1, cropStride = width - left + 1
            var seeds: [CGPoint] = []
            raw.withUnsafeBufferPointer { raw in
                filled.withUnsafeBufferPointer { filled in
                    var y = 0
                    while y < height {
                        if y.isMultiple(of: 32), Task.isCancelled { return }
                        let bottom = min(height, y + 8)
                        var x = 0
                        while x < width {
                            let right = min(width, x + 8)
                            let cropped = y >= top && x >= left
                            let stride = cropped ? cropStride : fullStride
                            let topRow = cropped ? filled.baseAddress! + ((y - top) * stride + x - left)
                                : raw.baseAddress! + (y * stride + x)
                            let bottomRow = topRow + (bottom - y) * stride
                            let mass = Int(bottomRow[right - x] - topRow[right - x]) - Int(bottomRow[0] - topRow[0])
                            if mass == (right - x) * (bottom - y) * 255 {
                                seeds.append(CGPoint(x: origin.x + Double(x + right) * 0.5,
                                                     y: origin.y + Double(y + bottom) * 0.5))
                            } else if mass > 32 {
                                // Start with all mass at the last pixel center. Each interior
                                // edge shifts the mass on its near side one pixel back.
                                var sx = (2 * right - 1) * mass
                                let left = Int(bottomRow[0] - topRow[0])
                                var edge = x + 1
                                while edge < right {
                                    sx -= 2 * (Int(bottomRow[edge - x] - topRow[edge - x]) - left)
                                    edge += 1
                                }
                                var sy = (2 * bottom - 1) * mass
                                let top = Int(topRow[right - x] - topRow[0])
                                var row = topRow + stride
                                for _ in (y + 1)..<bottom {
                                    sy -= 2 * (Int(row[right - x] - row[0]) - top)
                                    row += stride
                                }
                                seeds.append(CGPoint(x: origin.x + Double(sx) / Double(2 * mass),
                                                     y: origin.y + Double(sy) / Double(2 * mass)))
                            }
                            x = right
                        }
                        y = bottom
                    }
                }
            }
            return seeds
        }
        func contains(_ point: CGPoint) -> Bool {
            let dx = point.x - origin.x, dy = point.y - origin.y
            guard dx >= 0, dy >= 0, dx < CGFloat(width), dy < CGFloat(height) else { return false }
            let stride = width + 1
            let top = Int(dy) * stride + Int(dx), bottom = top + stride
            let table = raw
            let value = (table[bottom + 1] &- table[top + 1]) &- (table[bottom] &- table[top])
            return value >= 32
        }
        func fraction(at point: CGPoint, size: CGSize, filled: Bool) -> CGFloat {
            guard size.width > 0, size.height > 0 else { return 0 }
            // Clamp each axis once. Interpolating the absolute prefixes preserves fractional-cell areas.
            let x0 = max(0, min(CGFloat(width), (point.x - size.width / 2) - origin.x))
            let x1 = max(0, min(CGFloat(width), (point.x + size.width / 2) - origin.x))
            let y0 = max(0, min(CGFloat(height), (point.y - size.height / 2) - origin.y))
            let y1 = max(0, min(CGFloat(height), (point.y + size.height / 2) - origin.y))
            let left = min(width - 1, Int(x0)), right = min(width - 1, Int(x1))
            let top = min(height - 1, Int(y0)), bottom = min(height - 1, Int(y1))
            let stride = width + 1
            let cropStride = stride - filledLeft
            let cropOffset = filledTop * cropStride + filledLeft
            func integral(_ x: Int, _ y: Int, _ fx: Double, _ fy: Double) -> Double {
                let cropped = filled && x >= filledLeft && y >= filledTop
                let lo = cropped ? y * cropStride + x - cropOffset : y * stride + x
                let hi = lo + (cropped ? cropStride : stride)
                let table = cropped ? self.filled : raw
                let a = Double(table[lo]), b = Double(table[lo + 1])
                let c = Double(table[hi]), d = Double(table[hi + 1])
                return (a + (b - a) * fx) * (1 - fy) + (c + (d - c) * fx) * fy
            }
            let fx0 = Double(x0) - Double(left), fx1 = Double(x1) - Double(right)
            let fy0 = Double(y0) - Double(top), fy1 = Double(y1) - Double(bottom)
            let area = integral(right, bottom, fx1, fy1) - integral(left, bottom, fx0, fy1)
                - integral(right, top, fx1, fy0) + integral(left, top, fx0, fy0)
            return max(0, min(1, CGFloat(area / 255) / (size.width * size.height)))
        }
    }

    fileprivate struct Rect {
        let minX: CGFloat
        let minY: CGFloat
        let maxX: CGFloat
        let maxY: CGFloat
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

    private static func fillingHoles(_ rows: Rows) -> Rows {
        guard let top = rows.keys.min(), let bottom = rows.keys.max(),
              let left = rows.values.flatMap({ $0 }).map({ Int($0.left) }).min(),
              let right = rows.values.flatMap({ $0 }).map({ Int($0.right) }).max() else { return [:] }
        let width = right - left + 2, height = bottom - top + 3
        var covered = [Bool](repeating: false, count: width * height)
        for (y, spans) in rows {
            for span in spans {
                for x in Int(span.left)..<Int(span.right) {
                    covered[(y - top + 1) * width + x - left + 1] = true
                }
            }
        }
        var outside = [Bool](repeating: false, count: covered.count)
        var queue = [0]
        outside[0] = true
        var head = 0
        while head < queue.count {
            let cell = queue[head], x = cell % width, y = cell / width
            head += 1
            for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                let nx = x + dx, ny = y + dy
                guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                let next = ny * width + nx
                if !covered[next], !outside[next] { outside[next] = true; queue.append(next) }
            }
        }
        var result: Rows = [:]
        for y in top...bottom {
            var start: Int?
            for x in left...right {
                let filled = x < right && !outside[(y - top + 1) * width + x - left + 1]
                if filled, start == nil { start = x }
                if !filled, let first = start {
                    result[y, default: []].append((CGFloat(first), CGFloat(x)))
                    start = nil
                }
            }
        }
        return result
    }

    /// WL keeps its broad eastern inlet, with six-native-tile smoothing. Smaller
    /// coastal notches and enclosed holes belong to the convex envelope so they
    /// do not create extra camera walls. All covered tiles remain inside it.
    private static func relaxedEnvelope(_ rows: Rows) -> Rows {
        let hullRows = envelope(rows)
        guard let top = hullRows.keys.min(), let bottom = hullRows.keys.max(),
              let left = hullRows.values.flatMap({ $0 }).map({ Int($0.left) }).min(),
              let right = hullRows.values.flatMap({ $0 }).map({ Int($0.right) }).max() else { return [:] }
        let radius = 6, padding = radius + 1
        let width = right - left + padding * 2, height = bottom - top + 1 + padding * 2
        var covered = [Bool](repeating: false, count: width * height)
        var hull = covered
        func paint(_ rows: Rows, into mask: inout [Bool]) {
            for (y, spans) in rows {
                for span in spans {
                    for x in Int(span.left)..<Int(span.right) {
                        mask[(y - top + padding) * width + x - left + padding] = true
                    }
                }
            }
        }
        paint(rows, into: &covered)
        paint(hullRows, into: &hull)
        var seen = [Bool](repeating: false, count: hull.count)
        var bay: [Int] = []
        for start in hull.indices where hull[start] && !covered[start] && !seen[start] {
            var queue = [start], head = 0
            var exterior = false
            seen[start] = true
            while head < queue.count {
                let cell = queue[head]
                head += 1
                // Hull cells are padded, so all four neighbors are in storage.
                for next in [cell - 1, cell + 1, cell - width, cell + width] {
                    if !hull[next] { exterior = true }
                    else if !covered[next], !seen[next] { seen[next] = true; queue.append(next) }
                }
            }
            if exterior, queue.count > bay.count { bay = queue }
        }
        guard !bay.isEmpty else { return hullRows }

        let reaches = (-radius...radius).map { dy in
            Int(sqrt(Double(radius * radius - dy * dy)))
        }
        // Open the empty area with a disk, including the exterior beyond the
        // hull. Cropping first would seal the inlet's mouth into an interior hole.
        var eroded = [UInt8](repeating: 1, count: covered.count)
        eroded.withUnsafeMutableBufferPointer { buffer in
            guard let cells = buffer.baseAddress else { return }
            for dy in -radius...radius {
                let reach = reaches[dy + radius]
                for (y, spans) in rows {
                    let rowStart = (y - top + padding + dy) * width
                    for span in spans {
                        let start = rowStart + Int(span.left) - left + padding - reach
                        let count = Int(span.right - span.left) + 2 * reach
                        (cells + start).update(repeating: 0, count: count)
                    }
                }
            }
        }

        var excluded = [Bool](repeating: false, count: hull.count)
        eroded.withUnsafeBufferPointer { buffer in
            guard let cells = buffer.baseAddress else { return }
            for cell in bay {
                // The disk has one contiguous interval in each padded row.
                for dy in -radius...radius {
                    let reach = reaches[dy + radius]
                    if memchr(cells + cell + dy * width - reach, 1, 2 * reach + 1) != nil {
                        excluded[cell] = true
                        break
                    }
                }
            }
        }

        var result: Rows = [:]
        for y in top...bottom {
            var start: Int?
            for x in left...right {
                let cell = (y - top + padding) * width + x - left + padding
                let filled = x < right && hull[cell] && !excluded[cell]
                if filled, start == nil { start = x }
                if !filled, let first = start {
                    result[y, default: []].append((CGFloat(first), CGFloat(x)))
                    start = nil
                }
            }
        }
        return result
    }

    /// The compact regions use their convex envelope.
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
    private static let clips = manifest(named: "tileCoverage")
    private static let satellite = manifest(named: "satelliteCoverage")
    @MainActor private static var cached: [(key: String, coverage: MapCoverage)] = []
    @MainActor private static var cacheEpoch = 0
    static let cacheBudget = (ProcessInfo.processInfo.physicalMemory <= 4 * 1024 * 1024 * 1024 ? 32 : 64) * 1024 * 1024
    @MainActor static var cachedBytes: Int {
        var masks = Set<ObjectIdentifier>()
        return cached.reduce(0) { size, entry in
            guard let alpha = entry.coverage.alpha, masks.insert(ObjectIdentifier(alpha)).inserted else { return size }
            return size + alpha.byteCost
        }
    }

    private static func manifest(named name: String) -> Manifest {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Assets"),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
            preconditionFailure("Missing OEM tile coverage; run scripts/sync-oem-resources.mjs")
        }
        return manifest
    }

    @MainActor static func releaseCache() {
        cancelWarmup()
        cacheEpoch += 1
        cached.removeAll()
        Visibility.pruneCache()
    }

    @MainActor static func trimCache(keepingRegion region: String, source: String, layer: String) {
        let key = region + "/" + source + "/" + layer
        cancelWarmup()
        cacheEpoch += 1
        cached.removeAll { $0.key != key }
        Visibility.pruneCache()
    }

    @MainActor static func cachedCoverage(for key: String) -> MapCoverage? {
        guard let index = cached.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = cached.remove(at: index)
        cached.append(entry)
        return entry.coverage
    }

    @MainActor private static func remember(_ coverage: MapCoverage, key: String) {
        cached.removeAll { $0.key == key }
        cached.append((key, coverage))
        while cachedBytes > cacheBudget, cached.count > 1 {
            // Prefer retaining all four main map scenes during normal use.
            let index = cached.firstIndex { !$0.key.hasSuffix("/clips/") } ?? cached.startIndex
            cached.remove(at: index)
        }
    }

    @MainActor private static var warming: (key: String, task: Task<MapCoverage?, Never>)?

    @MainActor private static func cancelWarmup() {
        warming?.task.cancel()
        warming = nil
    }

    @MainActor static func warm(region: String, source: String, layer: String = "") {
        let key = region + "/" + source + "/" + layer
        guard !cached.contains(where: { $0.key == key }), warming?.key != key else { return }
        cancelWarmup()
        let task = Task.detached(priority: .utility) { build(region: region, source: source, layer: layer) }
        warming = (key, task)
        let epoch = cacheEpoch
        Task {
            let coverage = await task.value
            guard !task.isCancelled, epoch == cacheEpoch, warming?.key == key else { return }
            warming = nil
            if let coverage { remember(coverage, key: key) }
        }
    }

    @MainActor static func prepare(region: String, source: String, layer: String,
                                   completion: @escaping @MainActor @Sendable (MapCoverage) -> Void) -> Task<Void, Never> {
        let key = region + "/" + source + "/" + layer
        let epoch = cacheEpoch
        let cached = cachedCoverage(for: key)
        let prefetch = warming?.key == key ? warming?.task : nil
        if prefetch == nil { cancelWarmup() }
        return Task {
            let result: MapCoverage?
            if let cached { result = cached }
            else if let prefetched = await prefetch?.value { result = prefetched }
            else {
                guard !Task.isCancelled else { return }
                let worker = Task.detached(priority: .userInitiated) { build(region: region, source: source, layer: layer) }
                result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            }
            guard let result, !Task.isCancelled else { return }
            if epoch == cacheEpoch { remember(result, key: key) }
            completion(result)
        }
    }

    @MainActor static func load(region: String, source: String, layer: String) -> MapCoverage {
        let key = region + "/" + source + "/" + layer
        if let ready = cachedCoverage(for: key) { return ready }
        guard let result = build(region: region, source: source, layer: layer) else {
            preconditionFailure("Could not load coverage for \(key)")
        }
        remember(result, key: key)
        return result
    }

    static func zoomAllowance(for region: String) -> CGFloat {
        region == "Valley_4" || region == "Wuling" ? 1.5 : 1
    }

    static func levels(region: String, source: String) -> Levels {
        let manifest = source == "satellite" ? satellite : clips
        return manifest.regions[region] ?? [:]
    }

    private static func maximumZoom(in levels: Levels, suffixes: [String]) -> Int {
        levels.compactMap { key, layers -> Int? in
            guard suffixes.contains(where: { layers[$0]?.values.contains(where: { !$0.isEmpty }) == true }) else { return nil }
            return Int(key)
        }.max() ?? 0
    }

    static func maximumScale(region: String, source: String, layer: String) -> CGFloat {
        let maximum = maximumZoom(in: levels(region: region, source: source), suffixes: layer.isEmpty ? [""] : ["", layer])
        return pow(2, CGFloat(maximum) + zoomAllowance(for: region)) / 4
    }

    private static func build(region: String, source: String, layer: String) -> MapCoverage? {
        guard !Task.isCancelled else { return nil }
        let coverage = levels(region: region, source: source)
        let suffixes = layer.isEmpty ? [""] : ["", layer]
        let maxZoom = maximumZoom(in: coverage, suffixes: suffixes)
        guard let url = Bundle.main.url(forResource: layer.isEmpty ? "base" : layer, withExtension: "bin", subdirectory: "Assets/visibility/\(source)/\(region)"),
              let alpha = Visibility.shared(url: url) else {
            if Task.isCancelled { return nil }
            preconditionFailure("Missing OEM image visibility; run scripts/sync-map-visibility.mjs")
        }
        guard !Task.isCancelled else { return nil }
        return MapCoverage(coverage: coverage, suffixes: suffixes, maxNativeZoom: maxZoom,
                           zoomAllowance: zoomAllowance(for: region), preserveBays: region == "Wuling", alpha: alpha)
    }
}
