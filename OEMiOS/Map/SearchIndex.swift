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
        let regions: [String]
        let subregions: [String]
        let world: Int
        let main: Int
        let sub: Int
    }
    private struct Document {
        let point: String, type: String, kind: String, title: String, binder: String, region: String, subregion: String, body: String
        let titleMatch: String, aliasesMatch: String, binderMatch: String, bodyMatch: String, haystack: String
        let tokens: Set<String>
        init(_ row: [String]) {
            point = row[1]; type = row[2]; kind = row[3]; title = row[4]; binder = row[7]
            region = row[8]; subregion = row[9]; body = row[10]
            titleMatch = SearchIndex.normalize(row[4]); aliasesMatch = SearchIndex.normalize(row[5])
            binderMatch = SearchIndex.normalize(row[6]); bodyMatch = SearchIndex.normalize(row[10])
            haystack = SearchIndex.normalize([row[2], row[4], row[5], row[6], row[10]].joined(separator: " "))
            tokens = Set(haystack.split(separator: " ").map(String.init))
        }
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
        value.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "[‘’`'\"“”]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[^\\p{L}\\p{N}]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func load(_ locale: String) throws {
        guard cachedLocale != locale else { return }
        if statistics == nil {
            statistics = try JSONDecoder().decode(Statistics.self, from: Data(contentsOf: directory.deletingLastPathComponent().appendingPathComponent("stats.json")))
        }
        let requested = directory.appendingPathComponent(locale + ".json")
        let url = FileManager.default.fileExists(atPath: requested.path) ? requested : directory.appendingPathComponent("en-US.json")
        let tuples = try JSONDecoder().decode([[String]].self, from: Data(contentsOf: url))
        documents = tuples.filter { $0.count >= 12 }.map(Document.init)
        cachedLocale = locale
    }
    func search(_ query: String, locale: String, region: String, subregion: String?) throws -> [Result] {
        try Task.checkCancellation()
        let q = Self.normalize(query)
        guard !q.isEmpty else { return [] }
        try load(locale)
        let cjk = q.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
        let terms = q.split(separator: " ").map(String.init)
        var hits: [(index: Int, tier: Int, score: Int)] = []
        for (index, doc) in documents.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            let exactID = doc.point == q
            let substring = doc.haystack.contains(q)
            let tokenMatch = !cjk && terms.allSatisfy { term in
                doc.tokens.contains { token in token.hasPrefix(term) || (term.count >= 3 && Self.oneEdit(term, token)) }
            }
            guard exactID || substring || tokenMatch else { continue }
            let title = doc.titleMatch.contains(q), body = doc.bodyMatch.contains(q)
            let binder = doc.binderMatch.contains(q)
            let tier = exactID ? 7 : title && body ? 6 : title ? 5 : binder ? 4 : body ? 3 : doc.aliasesMatch.contains(q) ? 2 : 1
            let supplement = binder || doc.aliasesMatch.contains(q)
            hits.append((index, tier, exactID ? 2_000_000 : supplement ? (doc.kind == "files" ? 1_000_000 : 500_000) : 0))
        }
        // Stable supplement priority and the same 1200-document merged ceiling.
        hits.sort { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }
        var orderedTypes: [String] = [], grouped: [String: [(index: Int, tier: Int, score: Int)]] = [:]
        for hit in hits.prefix(1200) {
            let key = documents[hit.index].type
            if grouped[key] == nil { orderedTypes.append(key) }
            grouped[key, default: []].append(hit)
        }
        let ranked = orderedTypes.enumerated().map { order, type -> (Result, Int, Int) in
            let matches = grouped[type]!, docs = matches.map { documents[$0.index] }, first = docs[0]
            let binderMatched = docs.contains { $0.binderMatch.contains(q) || Self.normalize($0.binder).contains(q) }
            let snippet = docs.lazy.compactMap { Self.snippet($0.body, title: $0.title, query: q, cjk: cjk) }.first ?? ""
            let regions = Self.orderedUnique(docs.map(\.region)).filter { $0 != "Weekraid_1" }
            let result = Result(id: type, title: first.title, binder: first.binder, binderMatched: binderMatched,
                                snippet: snippet, pointID: docs.count == 1 ? first.point : nil,
                                regions: regions, subregions: Self.orderedUnique(docs.map(\.subregion)),
                                world: statistics?.world[type] ?? 0, main: statistics?.region[region]?[type] ?? 0,
                                sub: subregion.flatMap { statistics?.subregion[$0]?[type] } ?? 0)
            let rank = (docs.count == 1 ? 1000 : 0) + (binderMatched ? 220 : 0) + (matches.map(\.tier).max() ?? 0) * 100 + (matches.map(\.score).max() ?? 0)
            return (result, rank, order)
        }
        return ranked.sorted { $0.1 == $1.1 ? $0.2 < $1.2 : $0.1 > $1.1 }.map(\.0)
    }
    private static func orderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>(); return values.filter { seen.insert($0).inserted }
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
        let a = Array(lhs), b = Array(rhs)
        guard abs(a.count - b.count) <= 1 else { return false }
        var i = 0, j = 0, edits = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] { i += 1; j += 1; continue }
            edits += 1; if edits > 1 { return false }
            if a.count >= b.count { i += 1 }; if b.count >= a.count { j += 1 }
        }
        return edits + (i < a.count || j < b.count ? 1 : 0) <= 1
    }
}
