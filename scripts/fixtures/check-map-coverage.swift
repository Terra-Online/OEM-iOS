import Foundation

struct Case: Decodable {
    let name: String
    let coverage: MapCoverage.Levels
    let suffixes: [String]
    let maxNativeZoom: Int
    let zoomAllowance: Double
    let viewport: [Double]
    let factor: Double
    let queries: [Query]
    struct Query: Decodable { let from: [Double]; let requested: [Double] }
}

@main struct Check {
    static func main() throws {
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        checkOutline(cases)
        func point(_ values: [Double]) -> CGPoint { CGPoint(x: values[0], y: values[1]) }
        func coordinates(_ point: CGPoint) -> [Double] { [Double(point.x), Double(point.y)] }
        func rectangle(_ rect: CGRect) -> [Double] { [Double(rect.minX), Double(rect.minY), Double(rect.maxX), Double(rect.maxY)] }
        let result: [[String: Any]] = cases.map { item in
            let coverage = MapCoverage(coverage: item.coverage, suffixes: item.suffixes,
                                       maxNativeZoom: item.maxNativeZoom, zoomAllowance: CGFloat(item.zoomAllowance))
            let domain = coverage.domain(viewport: CGSize(width: item.viewport[0], height: item.viewport[1]), factor: CGFloat(item.factor))
            let queries: [[String: Any]] = item.queries.map {
                let requested = point($0.requested)
                let resting = domain.rest(requested)
                precondition(domain.containsHard(resting), "The camera must return into its legal domain")
                precondition(hypot(domain.rest(resting).x - resting.x, domain.rest(resting).y - resting.y) < 1e-6, "Resting projection must be idempotent")
                return ["contains": domain.containsHard(requested), "nearest": coordinates(domain.nearestHard(requested)),
                        "rest": coordinates(domain.rest(requested))]
            }
            return ["name": item.name, "maximumScale": Double(coverage.maximumScale), "extent": rectangle(coverage.extent),
                    "rects": coverage.rects.map(rectangle), "hard": domain.hard.map(rectangle), "soft": domain.soft.map(rectangle),
                    "restingExtent": rectangle(domain.restingExtent), "queries": queries]
        }
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]))
    }

    private static func checkOutline(_ cases: [Case]) {
        func make(_ rows: [String: [Int]], floor: [String: [Int]] = [:], suffixes: [String] = [""]) -> MapCoverage {
            MapCoverage(coverage: ["0": ["": rows, "_l1": floor]], suffixes: suffixes,
                        maxNativeZoom: 0, zoomAllowance: 1, preserveBays: true)
        }
        func contains(_ coverage: MapCoverage, x: Int, y: Int) -> Bool {
            let point = CGPoint(x: (Double(x) + 0.5) * 200, y: (Double(y) + 0.5) * 200)
            return coverage.rects.contains { $0.contains(point) }
        }
        let bay: [String: [Int]] = ["0": [0, 6], "1": [0, 0, 6, 6], "2": [0, 0, 6, 6], "3": [0, 0, 6, 6]]
        let open = make(bay)
        precondition(contains(open, x: 3, y: 2), "Shallow inlets below the smoothing scale must be filled")
        precondition(contains(open, x: 0, y: 3) && contains(open, x: 6, y: 3), "Both narrow tips must remain covered")
        let closed = make(bay, floor: ["4": [0, 6]], suffixes: ["", "_l1"])
        for y in 0...4 { for x in 0...6 {
            precondition(contains(closed, x: x, y: y), "Enclosed holes must be filled after combining displayed layers")
        } }
        var largeBay: [String: [Int]] = ["-25": [-40, -10]]
        for y in -24 ... -2 { largeBay[String(y)] = [-40, -40, -10, -10] }
        let negative = make(largeBay)
        precondition(!contains(negative, x: -25, y: -10), "Broad inlets must survive smoothing at negative coordinates")
        let islands = make(["0": [-8, -7, 2, 3], "1": [-8, -7, 2, 3]])
        precondition(!contains(islands, x: 0, y: 0), "Broad exterior gaps between disconnected tile strips may remain open")
        precondition(make([:]).extent == .zero, "Empty coverage must remain finite")

        for item in cases where item.name.hasPrefix("clips/Wuling/") {
            let outline = MapCoverage(coverage: item.coverage, suffixes: item.suffixes,
                                      maxNativeZoom: item.maxNativeZoom, zoomAllowance: CGFloat(item.zoomAllowance), preserveBays: true)
            let unit = 200 / pow(2, Double(item.maxNativeZoom))
            for (x, y) in [(18, 28), (9, 47), (4, 62), (29, 71), (35, 35)] {
                let point = CGPoint(x: (Double(x) + 0.5) * unit, y: (Double(y) + 0.5) * unit)
                precondition(outline.rects.contains { $0.contains(point) }, "WL's approved small inlets must remain inside the relaxed outline")
            }
            for suffix in item.suffixes {
                for (row, ranges) in item.coverage[String(item.maxNativeZoom)]?[suffix] ?? [:] {
                    for i in stride(from: 0, to: ranges.count - ranges.count % 2, by: 2) {
                        for x in ranges[i]...ranges[i + 1] {
                            let center = CGPoint(x: (Double(x) + 0.5) * unit, y: (Double(row)! + 0.5) * unit)
                            precondition(outline.rects.contains { $0.contains(center) }, "Every original WL tile must remain within the outline")

                        }
                    }
                }
            }
            // This lower-right bay was legal under the convex hull even with
            // a fully empty viewport. At native scale it has no covered tiles.
            let emptyBay = CGPoint(x: 55.5 * unit, y: 48.5 * unit)
            let domain = outline.domain(viewport: CGSize(width: 402, height: 874), factor: 4)
            let viewport = CGRect(x: emptyBay.x - 402 / 8, y: emptyBay.y - 874 / 8, width: 402 / 4, height: 874 / 4)
            precondition(!outline.rects.contains { $0.intersects(viewport) }, "WL regression fixture must be an empty exterior bay")
            precondition(!domain.containsHard(emptyBay), "An empty WL bay must not be a legal camera destination")
            let resting = domain.rest(emptyBay)
            precondition(hypot(resting.x - emptyBay.x, resting.y - emptyBay.y) > unit, "WL bay must return toward covered tiles")
            precondition(domain.containsHard(resting) && domain.rest(resting) == resting, "Return destinations must be legal and stable")
        }
    }
}
