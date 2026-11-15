import Foundation

// The bundled catalogs use named arguments, select and integer cardinal plurals.
// Resolve them recursively so nested gender/plural clauses retain the web wording.
enum MessageFormat {
    static func render(_ template: String, locale: String, values: [String: String], number: Int? = nil) -> String {
        let text = Array(template)
        var output = ""
        var index = 0
        while index < text.count {
            if text[index] == "#", let number {
                output += number.formatted(.number.locale(Locale(identifier: locale)))
                index += 1
                continue
            }
            guard text[index] == "{", let end = closingBrace(text, from: index) else {
                output.append(text[index]); index += 1; continue
            }
            let expression = String(text[(index + 1)..<end])
            let parts = expression.split(separator: ",", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count == 1 {
                output += values[parts[0]] ?? "{" + expression + "}"
            } else if parts.count == 3 {
                let options = choices(parts[2])
                let value = values[parts[0]] ?? ""
                let count = Int(value) ?? 0
                let selected = parts[1] == "plural" ? options["=\(count)"] ?? options[plural(count, locale: locale)] : options[value]
                output += render(selected ?? options["other"] ?? "", locale: locale, values: values, number: parts[1] == "plural" ? count : number)
            } else { output += "{" + expression + "}" }
            index = end + 1
        }
        return output
    }
    private static func closingBrace(_ text: [Character], from start: Int) -> Int? {
        var depth = 0
        for index in start..<text.count {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" { depth -= 1; if depth == 0 { return index } }
        }
        return nil
    }
    private static func choices(_ value: String) -> [String: String] {
        let text = Array(value)
        var index = 0
        var result: [String: String] = [:]
        while index < text.count {
            while index < text.count && text[index].isWhitespace { index += 1 }
            let start = index
            while index < text.count && text[index] != "{" { index += 1 }
            guard index < text.count, let end = closingBrace(text, from: index) else { break }
            let key = String(text[start..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
            result[key] = String(text[(index + 1)..<end])
            index = end + 1
        }
        return result
    }
    private static func plural(_ value: Int, locale: String) -> String {
        let n = abs(value)
        let language = locale.split(separator: "-").first ?? "en"
        switch language {
        case "zh", "ja", "ko", "id", "th", "vi", "ms": return "other"
        case "ar":
            if n == 0 { return "zero" }
            if n == 1 { return "one" }
            if n == 2 { return "two" }
            if (3...10).contains(n % 100) { return "few" }
            if (11...99).contains(n % 100) { return "many" }
            return "other"
        case "ru", "uk":
            if n % 10 == 1 && n % 100 != 11 { return "one" }
            if (2...4).contains(n % 10) && !(12...14).contains(n % 100) { return "few" }
            return "many"
        case "pl":
            if n == 1 { return "one" }
            if (2...4).contains(n % 10) && !(12...14).contains(n % 100) { return "few" }
            return "many"
        case "fr", "pt":
            if n < 2 { return "one" }
            return n % 1_000_000 == 0 ? "many" : "other"
        case "hi": return n < 2 ? "one" : "other"
        case "es", "it":
            if n == 1 { return "one" }
            return n != 0 && n % 1_000_000 == 0 ? "many" : "other"
        default: return n == 1 ? "one" : "other"
        }
    }
}
