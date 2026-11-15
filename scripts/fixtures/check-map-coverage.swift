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
        func point(_ values: [Double]) -> CGPoint { CGPoint(x: values[0], y: values[1]) }
        func coordinates(_ point: CGPoint) -> [Double] { [Double(point.x), Double(point.y)] }
        func rectangle(_ rect: CGRect) -> [Double] { [Double(rect.minX), Double(rect.minY), Double(rect.maxX), Double(rect.maxY)] }
        let result: [[String: Any]] = cases.map { item in
            let coverage = MapCoverage(coverage: item.coverage, suffixes: item.suffixes,
                                       maxNativeZoom: item.maxNativeZoom, zoomAllowance: CGFloat(item.zoomAllowance))
            let domain = coverage.domain(viewport: CGSize(width: item.viewport[0], height: item.viewport[1]), factor: CGFloat(item.factor))
            let queries: [[String: Any]] = item.queries.map {
                let from = point($0.from), requested = point($0.requested)
                return ["contains": domain.containsHard(requested), "nearest": coordinates(domain.nearestHard(requested)),
                        "rest": coordinates(domain.rest(requested)), "zoom": coordinates(domain.zoom(from: from, requested: requested)),
                        "pan": coordinates(domain.pan(from: from, requested: requested, elastic: true)),
                        "rigidPan": coordinates(domain.pan(from: from, requested: requested, elastic: false))]
            }
            return ["name": item.name, "maximumScale": Double(coverage.maximumScale), "extent": rectangle(coverage.extent),
                    "rects": coverage.rects.map(rectangle), "hard": domain.hard.map(rectangle), "soft": domain.soft.map(rectangle),
                    "restingExtent": rectangle(domain.restingExtent), "queries": queries]
        }
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]))
    }
}
