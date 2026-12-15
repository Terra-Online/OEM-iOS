import Foundation

/// Native search consumes the same versioned document tuples as the Web client.
/// Index work is actor-isolated so decoding and matching never block the UI.
actor SearchIndex {
    static let shared = SearchIndex()
    struct Result: Identifiable, Sendable {
        let id: String
        let title: String
        let binder: String
        let binderMatched: Bool
        let snippet: String
        let pointID: String?
        let pointRegion: String?
        let regions: [String]
        let subregions: [String]
        let world: Int
        let main: Int
        let sub: Int
    }
    private struct Point {
        let index: Int
        let id: String, region: String, subregion: String
    }
    private struct Document {
        let type: String, kind: String, title: String, binder: String, snippetBody: String
        let titleMatch: String, aliasesMatch: String, binderMatch: String, bodyMatch: String
        let binderDisplayMatch: String, haystack: String
        let tokens: Set<String>
        var points: [Point] = []

        init(_ row: [String]) {
            type = row[2]; kind = row[3]; title = row[4]; binder = row[7]
            snippetBody = Self.snippetText(row[10])
            titleMatch = SearchIndex.normalize(row[4]); aliasesMatch = SearchIndex.normalize(row[5])
            binderMatch = SearchIndex.normalize(row[6]); bodyMatch = SearchIndex.normalize(row[10])
            binderDisplayMatch = SearchIndex.normalize(binder)
            haystack = SearchIndex.normalize([row[2], row[4], row[5], row[6], row[10]].joined(separator: " "))
            tokens = Set(haystack.split(separator: " ").map(String.init))
        }

        // Clean only the display copy, once per distinct document. Some Korean titles use literal angle brackets.
        private static func snippetText(_ body: String) -> String {
            guard body.contains("<") else { return body }
            return body
                .replacingOccurrences(of: #"<span class="actor">([^<]*)</span>"#, with: "$1 ", options: .regularExpression)
                .replacingOccurrences(of: #"</?(?:span|img|del|i|p|@nar\.\w+)\b[^<>]*>"#, with: "", options: .regularExpression)
        }

        func match(_ query: String, terms: [String]) -> (tier: Int, score: Int)? {
            func matchesToken(_ term: String) -> Bool {
                let allowTypo = term.count >= 3
                return tokens.contains { $0.hasPrefix(term) || (allowTypo && SearchIndex.oneEdit(term, $0)) }
            }
            guard haystack.contains(query) || (!terms.isEmpty && terms.allSatisfy(matchesToken)) else { return nil }
            let title = titleMatch.contains(query)
            let body = bodyMatch.contains(query)
            let binder = binderMatch.contains(query)
            let alias = aliasesMatch.contains(query)
            let tier: Int
            if title { tier = body ? 6 : 5 }
            else if binder { tier = 4 }
            else if body { tier = 3 }
            else { tier = alias ? 2 : 1 }
            let score = binder || alias ? (kind == "files" ? 1_000_000 : 500_000) : 0
            return (tier, score)
        }
    }
    private struct Hit {
        let document: Int
        let point: Point
        let tier: Int
        let score: Int
    }
    private struct IndexManifest: Decodable {
        struct LocaleEntry: Decodable {
            let locale: String
            let file: String
        }
        let locales: [LocaleEntry]
    }
    private struct ColumnarPayload: Decodable {
        enum Column: Decodable {
            case raw([String])
            case dictionary(d: [String], i: [Int])
            private enum CodingKeys: String, CodingKey { case d, i }
            init(from decoder: Decoder) throws {
                if let single = try? decoder.singleValueContainer(),
                   let values = try? single.decode([String].self) {
                    self = .raw(values)
                    return
                }
                let container = try decoder.container(keyedBy: CodingKeys.self)
                self = .dictionary(
                    d: try container.decode([String].self, forKey: .d),
                    i: try container.decode([Int].self, forKey: .i)
                )
            }
            func value(at row: Int) -> String? {
                switch self {
                case .raw(let values):
                    return row >= 0 && row < values.count ? values[row] : nil
                case .dictionary(let dict, let indices):
                    guard row >= 0 && row < indices.count else { return nil }
                    let idx = indices[row]
                    return idx >= 0 && idx < dict.count ? dict[idx] : nil
                }
            }
        }
        let v: Int
        let n: Int
        let c: [Column]
    }
    private struct Statistics: Decodable {
        let world: [String: Int]
        let region: [String: [String: Int]]
        let subregion: [String: [String: Int]]
    }
    private var statistics: Statistics?
    private let directory: URL
    private var cachedLocale: String?
    private var documents: [Document] = []
    init(directory: URL? = nil) {
        self.directory = directory ?? Bundle.main.resourceURL!.appendingPathComponent("Assets/search/docs")
    }
    nonisolated static func normalize(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        return value.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "[‘’`'\"“”]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[^\\p{L}\\p{N}]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func load(_ locale: String) throws {
        guard cachedLocale != locale else { return }
        if statistics == nil {
            statistics = try JSONDecoder().decode(Statistics.self, from: Data(contentsOf: directory.deletingLastPathComponent().appendingPathComponent("stats.json")))
        }
        let url = resolveShardURL(for: locale)
        let data = try Data(contentsOf: url)
        // Many points share all search fields. A type alone does not guarantee
        // identical content, especially in older exports.
        var grouped: [[String]: Document] = [:]
        func append(_ row: [String], at index: Int) throws {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            guard row.count >= 12 else { return }
            let text = [row[2], row[3], row[4], row[5], row[6], row[7], row[10]]
            let point = Point(index: index, id: row[1], region: row[8], subregion: row[9])
            grouped[text, default: Document(row)].points.append(point)
        }
        if let columnar = try? JSONDecoder().decode(ColumnarPayload.self, from: data),
           columnar.v == 2, columnar.n > 0, columnar.c.count >= 12 {
            for rowIndex in 0..<columnar.n {
                try append(columnar.c.prefix(12).compactMap { $0.value(at: rowIndex) }, at: rowIndex)
            }
        } else {
            let tuples = try JSONDecoder().decode([[String]].self, from: data)
            for (index, tuple) in tuples.enumerated() { try append(tuple, at: index) }
        }
        documents = Array(grouped.values)
        cachedLocale = locale
    }
    private func resolveShardURL(for locale: String) -> URL {
        let indexURL = directory.appendingPathComponent("index.json")
        if let indexData = try? Data(contentsOf: indexURL),
           let manifest = try? JSONDecoder().decode(IndexManifest.self, from: indexData) {
            let candidate = manifest.locales.first { $0.locale == locale }
                ?? manifest.locales.first { $0.locale == "en-US" }
            if let relative = candidate?.file,
               !relative.isEmpty,
               !relative.hasPrefix("/"),
               !relative.contains("..") {
                let url = directory.appendingPathComponent(relative)
                if FileManager.default.fileExists(atPath: url.path) {
                    return url
                }
            }
        }
        let requested = directory.appendingPathComponent(locale + ".json")
        return FileManager.default.fileExists(atPath: requested.path)
            ? requested
            : directory.appendingPathComponent("en-US.json")
    }
    func search(_ query: String, locale: String, region: String, subregion: String?) throws -> [Result] {
        try Task.checkCancellation()
        let q = Self.normalize(query)
        guard !q.isEmpty else { return [] }
        try load(locale)
        let cjk = q.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
        let terms = cjk ? [] : q.split(separator: " ").map(String.init)
        var hits: [Hit] = []
        for (index, doc) in documents.enumerated() {
            try Task.checkCancellation()
            let match = doc.match(q, terms: terms)
            for point in doc.points {
                if point.id == q {
                    hits.append(Hit(document: index, point: point, tier: 7, score: 2_000_000))
                } else if let match {
                    hits.append(Hit(document: index, point: point, tier: match.tier, score: match.score))
                }
            }
        }
        // Restore source order within each priority before applying the per-point cap.
        hits.sort { $0.score == $1.score ? $0.point.index < $1.point.index : $0.score > $1.score }
        let grouped = Dictionary(grouping: hits.prefix(1200).enumerated()) { documents[$0.element.document].type }
        let ranked = grouped.map { type, ordered -> (Result, Int, Int) in
            let matches = ordered.map(\.element)
            let docs = Self.orderedUnique(matches.map(\.document)).map { documents[$0] }
            let first = docs[0]
            let binderMatched = docs.contains { $0.binderMatch.contains(q) || $0.binderDisplayMatch.contains(q) }
            let snippet = docs.lazy.compactMap { Self.snippet($0.snippetBody, title: $0.title, query: q, cjk: cjk) }.first ?? ""
            let point = matches.count == 1 ? matches[0].point : nil
            let regions = Self.orderedUnique(matches.map(\.point.region)).filter { $0 != "Weekraid_1" }
            let result = Result(id: type, title: first.title, binder: first.binder, binderMatched: binderMatched,
                                snippet: snippet, pointID: point?.id, pointRegion: point?.region,
                                regions: regions, subregions: Self.orderedUnique(matches.map(\.point.subregion)),
                                world: statistics?.world[type] ?? 0, main: statistics?.region[region]?[type] ?? 0,
                                sub: subregion.flatMap { statistics?.subregion[$0]?[type] } ?? 0)
            let bonuses = (matches.count == 1 ? 1000 : 0) + (binderMatched ? 220 : 0)
            let rank = matches[0].score + (matches.lazy.map(\.tier).max() ?? 0) * 100 + bonuses
            return (result, rank, ordered[0].offset)
        }
        return ranked.sorted { $0.1 == $1.1 ? $0.2 < $1.2 : $0.1 > $1.1 }.map(\.0)
    }
    private static func orderedUnique<Value: Hashable>(_ values: [Value]) -> [Value] {
        var seen = Set<Value>()
        return values.filter { seen.insert($0).inserted }
    }
    private static func snippet(_ body: String, title: String, query: String, cjk: Bool) -> String? {
        var text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix(title.lowercased()) { text = String(text.dropFirst(title.count)) }
        guard let paragraph = text.components(separatedBy: .newlines).first(where: { $0.lowercased().contains(query) }),
              let range = paragraph.range(of: query, options: [.caseInsensitive, .widthInsensitive]) else { return nil }
        let radius = cjk ? 6 : 24
        let start = paragraph.index(range.lowerBound, offsetBy: -radius, limitedBy: paragraph.startIndex) ?? paragraph.startIndex
        let end = paragraph.index(range.upperBound, offsetBy: radius, limitedBy: paragraph.endIndex) ?? paragraph.endIndex
        return (start > paragraph.startIndex ? "..." : "") + paragraph[start..<end] + (end < paragraph.endIndex ? "..." : "")
    }
    private static func oneEdit(_ lhs: String, _ rhs: String) -> Bool {
        var left = lhs[...], right = rhs[...]
        while let first = left.first, first == right.first {
            left.removeFirst()
            right.removeFirst()
        }
        switch left.count - right.count {
        case -1: return left == right.dropFirst()
        case 0: return left.dropFirst() == right.dropFirst()
        case 1: return left.dropFirst() == right
        default: return false
        }
    }
}
