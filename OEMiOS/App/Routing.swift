import Foundation

struct ContentTarget: Equatable {
    enum Kind: String { case image, comment }
    let kind: Kind
    let id: String
    var snapshotID: String? = nil
}

struct MarkerTarget: Equatable {
    let pointID: String
    let content: ContentTarget?
}

extension MapState {
    @discardableResult
    func openMarker(_ id: String, content: ContentTarget? = nil) -> Bool {
        guard let point = catalog.points.values.joined().first(where: { $0.id == id }) else { return false }
        show(point)
        navigationTarget = MarkerTarget(pointID: id, content: content)
        return true
    }
}

/// Pure local resolution: no redirects, URL fetching, or server-side short-link lookup.
enum AppLink {
    struct Destination: Equatable {
        enum Target: Equatable {
            case point(id: String, region: String, subregion: String?, content: ContentTarget?)
            case region(id: String, subregion: String?)
            case location(region: String, latitude: Double, longitude: Double, zoom: Double)
        }
        let target: Target
        /// Merge these keys into existing filters, matching Atlos applyUrlParams.
        /// nil means the URL supplied neither f nor type; [] is an explicit empty filter.
        let filters: [String]?
        let language: String?
    }
    private static let officialHosts: Set<String> = ["opendfieldmap.org", "opendfieldmap.cn"]
    private static let mapHosts: Set<String> = ["oem.re", "opendfieldmap.org", "opendfieldmap.cn", "satellite.oem.re", "satellite.opendfieldmap.org", "satellite.opendfieldmap.cn"]
    private static let recognized: Set<String> = ["l", "f", "type", "r", "s", "p", "x", "imageId", "commentId", "c", "z"]
    private static let regionCodes = ["VL": "Valley_4", "WL": "Wuling", "DJ": "Dijiang", "ES": "Weekraid_1"]
    private static let languageCodes = ["en": "en-US", "cn": "zh-CN", "hk": "zh-HK", "ja": "ja-JP", "kr": "ko-KR", "ru": "ru-RU", "es": "es-ES", "fr": "fr-FR", "de": "de-DE", "it": "it-IT", "id": "id-ID", "br": "pt-BR", "th": "th-TH", "vn": "vi-VN", "ar": "ar-SA", "my": "ms-MY", "pl": "pl-PL", "se": "sv-SE", "el": "el-GR", "hi": "hi-IN", "uk": "uk-UA", "tr": "tr-TR"]

    static func resolve(_ url: URL, catalog: Catalog, defaultRegion: String) -> Destination? {
        guard trusted(url, hosts: mapHosts, appHost: "map"),
              let query = parameters(url, unique: recognized) else { return nil }
        let pathToken = url.path.split(separator: "/").last.map(String.init).flatMap { isToken($0) ? $0 : nil }
        guard pathToken != nil || !recognized.isDisjoint(with: query.keys) else { return nil }
        let allTypes = catalog.routingTypes ?? catalog.items.map(\.id)
        let validTypes = Set(allTypes)
        var filters: [String]? = nil
        if let raw = query["f"] {
            guard let decoded = decodeFilters(raw, types: allTypes, compressed: catalog.routingTypes != nil) else { return nil }
            filters = decoded
        }
        if let type = query["type"], validTypes.contains(type), !(filters ?? []).contains(type) { filters = (filters ?? []) + [type] }
        let language = query["l"].flatMap(resolveLanguage)
        var requestedRegion: String?
        if let value = query["r"] {
            let region = regionCodes[value] ?? value
            guard catalog.regions[region] != nil else { return nil }
            requestedRegion = region
        }
        var requestedSubregion: String?
        if let subregion = query["s"] {
            guard let owner = catalog.regions.first(where: { $0.value.subregions?.contains(subregion) == true })?.key else { return nil }
            if let requestedRegion, requestedRegion != owner { return nil }
            requestedRegion = owner; requestedSubregion = subregion
        }
        let allPoints = catalog.points.flatMap { region, points in points.map { (region: region, point: $0) } }
        let queryToken = query["x"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let queryToken, !isToken(queryToken) { return nil }
        // Conflicting identity parameters are rejected rather than silently choosing one.
        let tokens = [queryToken, pathToken].compactMap { $0 }
        guard Set(tokens).count <= 1 else { return nil }
        var point: (region: String, point: Catalog.Point)?
        if let token = tokens.first {
            guard let found = allPoints.first(where: { $0.point.token == token }) else { return nil }
            point = found
        }
        if let id = query["p"] {
            guard !id.isEmpty, let found = allPoints.first(where: { $0.point.id == id }) else { return nil }
            if let point, point.point.id != found.point.id { return nil }
            point = found
        }
        if point == nil, let type = query["type"], catalog.items.first(where: { $0.id == type })?.category == "archives" {
            let matches = allPoints.filter { $0.point.type == type }
            if matches.count == 1 { point = matches[0] }
        }
        let image = query["imageId"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let comment = query["commentId"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard image == nil || comment == nil else { return nil }
        let content: ContentTarget?
        if let id = image ?? comment {
            guard id.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil else { return nil }
            content = ContentTarget(kind: image != nil ? .image : .comment, id: id)
        } else { content = nil }
        if let point {
            if !(filters ?? []).contains(point.point.type) { filters = (filters ?? []) + [point.point.type] }
            // A resolved point owns its region/layer; stale r/s hints cannot move it elsewhere.
            return Destination(target: .point(id: point.point.id, region: point.region, subregion: point.point.subregion, content: content), filters: filters, language: language)
        }
        guard content == nil else { return nil }
        let region = requestedRegion ?? defaultRegion
        guard let metadata = catalog.regions[region] else { return nil }
        if let rawCoordinate = query["c"] {
            guard requestedRegion != nil else { return nil }
            let parts = rawCoordinate.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count == 2, let latitude = number(String(parts[0])), let longitude = number(String(parts[1])) else { return nil }
            let zoom: Double
            if let raw = query["z"] { guard let value = number(raw) else { return nil }; zoom = value }
            else { zoom = metadata.initialZoom }
            return Destination(target: .location(region: region, latitude: latitude, longitude: longitude, zoom: zoom), filters: filters, language: language)
        }
        // z without c has no destination; likewise a stand-alone content ID is never guessed.
        if query["z"] != nil { return nil }
        return Destination(target: .region(id: region, subregion: requestedSubregion), filters: filters, language: language)
    }

    static func passwordResetToken(_ raw: String) -> String? {
        guard let url = URL(string: raw), trusted(url, hosts: officialHosts, appHost: "auth"),
              let query = parameters(url, unique: ["token"]), let value = query["token"] else { return nil }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if url.scheme?.lowercased() == "com.terraonline.oemios" {
            guard path == "reset" else { return nil }
        } else {
            guard ["", "map", "reset-password"].contains(path) else { return nil }
        }
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf16.count <= 2048, !token.unicodeScalars.contains(where: { CharacterSet.controlCharacters.union(.whitespacesAndNewlines).contains($0) }) else { return nil }
        return token
    }

    private static func trusted(_ url: URL, hosts: Set<String>, appHost: String) -> Bool {
        guard url.absoluteString.utf16.count <= 16384, url.user == nil, url.password == nil, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return false }
        if scheme == "com.terraonline.oemios" { return host == appHost && url.port == nil }
        guard ["https", "http"].contains(scheme), hosts.contains(host) else { return false }
        return url.port == nil || url.port == (scheme == "https" ? 443 : 80)
    }
    private static func parameters(_ url: URL, unique: Set<String>) -> [String: String]? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        // URLSearchParams uses form decoding: an unescaped '+' is a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        var result: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if unique.contains(item.name), result[item.name] != nil { return nil }
            if unique.contains(item.name), item.value == nil { return nil }
            result[item.name] = item.value ?? ""
        }
        return result
    }
    private static func isToken(_ value: String) -> Bool { value.range(of: "^[0-9a-zA-Z]{7}$", options: .regularExpression) != nil }
    private static func number(_ value: String) -> Double? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: "^[+-]?(?:[0-9]+(?:\\.[0-9]*)?|\\.[0-9]+)(?:[eE][+-]?[0-9]+)?$", options: .regularExpression) != nil,
              let number = Double(value), number.isFinite else { return nil }
        return number
    }
    private static func resolveLanguage(_ code: String) -> String? {
        let key = code.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-").lowercased()
        if let language = languageCodes[key] { return language }
        if key == "zh" || key == "zh-hans" { return "zh-CN" }
        if key == "zh-tw" || key == "zh-hant" { return "zh-HK" }
        if let full = languageCodes.values.first(where: { $0.lowercased() == key }) { return full }
        let bases = ["ko": "ko-KR", "pt": "pt-BR", "ms": "ms-MY", "sv": "sv-SE", "vi": "vi-VN"]
        return bases[key]
    }

    private static func decodeFilters(_ raw: String, types: [String], compressed: Bool) -> [String]? {
        let valid = Set(types)
        if raw.isEmpty { return [] }
        let pieces = raw.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if raw.contains(",") || pieces.first.map(valid.contains) == true {
            var seen: Set<String> = []
            return pieces.filter { valid.contains($0) && seen.insert($0).inserted }
        }
        guard compressed else { return nil }
        let sorted = types.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
        if raw.hasPrefix("~~") {
            guard let bytes = base64(String(raw.dropFirst(2))), !bytes.isEmpty else { return nil }
            var offset = 0
            func integer() -> Int? {
                var value: UInt64 = 0
                for shift in stride(from: 0, through: 28, by: 7) {
                    guard offset < bytes.count else { return nil }
                    let byte = bytes[offset]; offset += 1
                    value |= UInt64(byte & 0x7f) << shift
                    if byte & 0x80 == 0 { return value <= UInt64(Int32.max) ? Int(value) : nil }
                }
                return nil
            }
            guard let count = integer(), count > 1, count <= sorted.count, let first = integer(), sorted.indices.contains(first) else { return nil }
            var indexes = [first]
            for _ in 1..<count {
                guard let delta = integer(), delta < sorted.count, let previous = indexes.last else { return nil }
                let next = previous + delta + 1
                guard sorted.indices.contains(next) else { return nil }
                indexes.append(next)
            }
            guard offset == bytes.count else { return nil }
            return indexes.map { sorted[$0] }
        }
        if raw.hasPrefix("~") {
            let text = String(raw.dropFirst())
            guard !text.isEmpty, text.range(of: "^[0-9a-zA-Z]+$", options: .regularExpression) != nil,
                  let index = Int(text, radix: 36), sorted.indices.contains(index) else { return nil }
            return [sorted[index]]
        }
        guard let bytes = base64(raw), bytes.count >= 2 else { return nil }
        var hashToKey: [Int: String] = [:]
        for key in types {
            var hash: Int32 = 0
            for unit in key.utf16 { hash = hash &* 31 &+ Int32(unit) }
            hashToKey[Int(abs(Int64(hash)) % 65536)] = key
        }
        var bit = 0
        func read(_ count: Int) -> Int? {
            guard bit + count <= bytes.count * 8 else { return nil }
            var value = 0
            for index in 0..<count { value |= Int((bytes[bit / 8] >> (bit % 8)) & 1) << index; bit += 1 }
            return value
        }
        guard let first = read(11) else { return nil }
        var positions = [first]
        while let length = read(4), length > 0 {
            guard let delta = read(length) else { break }
            positions.append((positions.last ?? 0) + delta)
        }
        return positions.compactMap { hashToKey[$0] }
    }
    private static func base64(_ text: String) -> [UInt8]? {
        guard text.utf16.count <= 8192 else { return nil }
        let normalized = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = normalized + String(repeating: "=", count: (4 - normalized.utf16.count % 4) % 4)
        return Data(base64Encoded: padded).map(Array.init)
    }
}
