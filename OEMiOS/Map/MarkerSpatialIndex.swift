import CoreGraphics
import Foundation

func markerCellKey(_ x: Int, _ y: Int) -> Int64 {
    Int64(Int32(truncatingIfNeeded: x)) << 32 | Int64(UInt32(truncatingIfNeeded: y))
}

/// Nearby queries merge ordered cell runs. Wide queries can scan cell coordinates
/// in scene order, avoiding the heap when many runs contribute to the frame.
final class MarkerSpatialIndex: Sendable {
    private static let cellSize: CGFloat = 128
    private let cells: [Int64: Range<Int>]
    private let ordinals: [Int]
    private let coordinates: [SIMD2<Int>]
    private let xRange: ClosedRange<Int>?
    private let yRange: ClosedRange<Int>?
    @MainActor private var heap: [Range<Int>] = []

    init(points: [CGPoint]) {
        var buckets: [Int64: [Int]] = [:]
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        var coordinates: [SIMD2<Int>] = []
        coordinates.reserveCapacity(points.count)
        for (ordinal, point) in points.enumerated() {
            let x = Self.cell(point.x), y = Self.cell(point.y)
            buckets[markerCellKey(x, y), default: []].append(ordinal)
            coordinates.append(SIMD2(x, y))
            minX = min(minX, x); minY = min(minY, y)
            maxX = max(maxX, x); maxY = max(maxY, y)
        }
        var cells: [Int64: Range<Int>] = [:]
        var ordinals: [Int] = []
        ordinals.reserveCapacity(points.count)
        for (key, bucket) in buckets {
            let first = ordinals.count
            ordinals.append(contentsOf: bucket)
            cells[key] = first..<ordinals.count
        }
        self.cells = cells
        self.ordinals = ordinals
        self.coordinates = coordinates
        xRange = points.isEmpty ? nil : minX...maxX
        yRange = points.isEmpty ? nil : minY...maxY
    }

    private static func cell(_ coordinate: CGFloat) -> Int { Int(floor(coordinate / cellSize)) }

    private typealias Area = (x: ClosedRange<Int>, y: ClosedRange<Int>)

    private func area(in rect: CGRect) -> Area? {
        guard let xRange, let yRange else { return nil }
        let left = max(xRange.lowerBound, Self.cell(rect.minX))
        let right = min(xRange.upperBound, Self.cell(rect.maxX))
        let top = max(yRange.lowerBound, Self.cell(rect.minY))
        let bottom = min(yRange.upperBound, Self.cell(rect.maxY))
        guard left <= right, top <= bottom else { return nil }
        return (left...right, top...bottom)
    }

    private func runs(in area: Area, _ visit: (Range<Int>) -> Void) {
        if Double(area.x.count) * Double(area.y.count) > Double(cells.count) * 4 {
            for (key, run) in cells {
                let x = Int(key >> 32), y = Int(Int32(truncatingIfNeeded: key))
                if area.x.contains(x), area.y.contains(y) { visit(run) }
            }
        } else {
            for y in area.y {
                for x in area.x {
                    if let run = cells[markerCellKey(x, y)] { visit(run) }
                }
            }
        }
    }

    @MainActor func visit(in rect: CGRect, _ visit: (Int) -> Void) {
        guard let area = area(in: rect), let xRange, let yRange else { return }
        if area.x == xRange, area.y == yRange {
            coordinates.indices.forEach(visit)
            return
        }

        let areaCellCount = Double(area.x.count) * Double(area.y.count)
        let gridCellCount = Double(xRange.count) * Double(yRange.count)
        if areaCellCount >= 64, areaCellCount >= gridCellCount * 0.2 {
            for (i, cell) in coordinates.enumerated() where area.x.contains(cell.x) && area.y.contains(cell.y) {
                visit(i)
            }
            return
        }

        heap.removeAll(keepingCapacity: true)
        runs(in: area) { run in
            var index = heap.count
            heap.append(run)
            while index > 0 {
                let parent = (index - 1) / 2
                guard ordinals[heap[parent].lowerBound] > ordinals[run.lowerBound] else { break }
                heap.swapAt(parent, index)
                index = parent
            }
        }
        while let first = heap.first {
            visit(ordinals[first.lowerBound])
            let next = first.lowerBound + 1
            if next < first.upperBound { heap[0] = next..<first.upperBound }
            else {
                let last = heap.removeLast()
                if heap.isEmpty { return }
                heap[0] = last
            }
            var index = 0
            while index * 2 + 1 < heap.count {
                var child = index * 2 + 1
                if child + 1 < heap.count,
                   ordinals[heap[child + 1].lowerBound] < ordinals[heap[child].lowerBound] { child += 1 }
                guard ordinals[heap[child].lowerBound] < ordinals[heap[index].lowerBound] else { break }
                heap.swapAt(child, index)
                index = child
            }
        }
    }

    @MainActor func last(in rect: CGRect, matching: (Int) -> Bool) -> Int? {
        guard let area = area(in: rect) else { return nil }
        var best = -1
        runs(in: area) { run in
            for offset in run.reversed() {
                let ordinal = ordinals[offset]
                guard ordinal > best else { break }
                if matching(ordinal) { best = ordinal; break }
            }
        }
        return best < 0 ? nil : best
    }
}
