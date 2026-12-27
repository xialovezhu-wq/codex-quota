import Foundation

/// Same currency, amount and prior-coverage checks for all publication formats.
public struct PriceReading: Sendable {
    let document: PriceDocument
    let digest: String
    public let publication: PricePublication
    public let adapted: Bool

    public init(_ data: Data, from publication: PricePublication) throws {
        let page = try publication.page(in: data)
        self.publication = publication
        digest = PricingSchedule.digest(page)
        do {
            document = try PriceDocument.parse(page, source: publication.source)
            adapted = false
        } catch {
            // A named canonical sheet with an explicit new boundary must
            // pass its complete grammar. Never rescue contradictory rules
            // using the generic table adapter.
            if publication.source == .api,let text=String(data:page,encoding:.utf8),
               text.contains("### Standard pricing data"),text.contains("### Batch pricing data"),
               text.localizedCaseInsensitiveContains("Short** for up to") || text.localizedCaseInsensitiveContains("Short for up to") {
                throw error
            }
            let normalized = try PriceTableAdapter.normalize(page, source: publication.source)
            document = try PriceDocument.parse(normalized, source: publication.source)
            adapted = true
        }
    }
}

private enum PriceTableAdapter {
    typealias Invalid = PriceDocument.Invalid
    private struct Table {
        let tier: String?
        let headers: [String]
        let rows: [[String]]
    }

    private static func sub(_ text: String, _ pattern: String, _ replacement: String) -> String {
        text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
    }

    private static func clean(_ raw: String) -> String {
        let text = sub(raw, #"\[([^\]\n]+)\]\([^)\n]*\)"#, "$1")
        let plain = sub(text, #"(?i)</?(?:a|strong|em|code|b|span|small)(?:\s[^>]*)?>"#, "")
        return sub(sub(plain, #"[\x60*]"#, ""), #"\s+"#, " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tier(_ line: String) -> String? {
        var name = clean(line).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " #:-"))
        name = sub(name, #"^(?:token |api |text )+"#, "")
        name = sub(name, #"(?: (?:processing|mode|speed|tier|pricing|prices|rates|data|tokens|token|costs|table))+$"#, "")
        switch name {
        case "standard", "default", "regular": return "Standard"
        case "fast", "priority": return "Fast"
        case "ultrafast", "ultra fast", "ultra-fast": return "Ultrafast"
        default: return nil
        }
    }

    private static func header(_ raw: String) -> String {
        var name = clean(raw).lowercased()
        name = sub(name, #"[-():_]"#, " ")
        name = sub(name, #"\s+"#, " ").trimmingCharacters(in: .whitespaces)
        switch name {
        case "model", "model id", "model name", "model identifier": return "model"
        case "service tier", "processing tier", "speed", "tier", "mode": return "tier"
        case "included usage", "included allowance", "included plan usage", "plan allowance",
             "included usage multiplier", "included subscription usage", "included plan multiplier": return "included"
        default: break
        }
        let context: String
        if name.contains("short context") { context = "short context " }
        else if name.contains("long context") { context = "long context " }
        else { context = "" }
        if !context.isEmpty { name = name.replacingOccurrences(of: String(context.dropLast()), with: "") }
        name = sub(name, #"\b(?:token|tokens|price|prices|cost|usd|rate|rates)\b"#, "")
        name = sub(name, #"\s+"#, " ").trimmingCharacters(in: .whitespaces)
        switch name {
        case "input", "uncached input", "input uncached", "non cached input", "regular input": return context + "input"
        case "output", "generated output": return context + "output"
        case "cached input", "input cached", "cache read", "cache reads", "cached", "input cache read",
             "cached input read": return context + "cached input"
        default: break
        }
        name = sub(name, #"\b(?:cache|prompt|input|retention)\b"#, "")
        name = sub(name, #"\b30\s*(?:m|min|mins|minutes?)\b"#, "30m")
        name = sub(name, #"\b12\s*(?:h|hr|hrs|hours?)\b"#, "12h")
        name = sub(name, #"\s+"#, " ").trimmingCharacters(in: .whitespaces)
        switch name {
        case "30m write", "30m writes", "write 30m", "writes 30m": return context + "30m write"
        case "12h write", "12h writes", "write 12h", "writes 12h": return context + "12h write"
        default: return "?"
        }
    }

    private static func markdown(_ text: String) throws -> ([Table], String) {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count < 16_000, lines.allSatisfy({ $0.utf8.count < 32_768 }) else { throw Invalid.structure }
        func cells(_ line: String) -> [String] {
            var row = line[...]
            if row.first == "|" { row = row.dropFirst() }
            if row.last == "|" { row = row.dropLast() }
            return row.split(separator: "|", omittingEmptySubsequences: false).map { clean(String($0)) }
        }
        func separator(_ s: String) -> Bool {
            s.contains("|") && s.range(of: #"^[\s|:-]+$"#, options: .regularExpression) != nil
        }
        var mode: String?
        var tables = [Table](), context = [String]()
        var i = 0, fenced = false
        while i < lines.count {
            let line = lines[i]; i += 1
            if line.hasPrefix("~~~") || line.hasPrefix("\u{60}\u{60}\u{60}") { fenced.toggle(); continue }
            if fenced { continue }
            if line.contains("|"), i < lines.count, separator(lines[i]) {
                let headers = cells(line).map(header)
                i += 1
                var rows = [[String]]()
                while i < lines.count && lines[i].contains("|") {
                    if i + 1 < lines.count && separator(lines[i+1]) { break }
                    rows.append(cells(lines[i])); i += 1
                }
                tables.append(Table(tier: mode, headers: headers, rows: rows))
                continue
            }
            if let value = tier(line) { mode = value }
            else if line.hasPrefix("#") || ["batch","flex","batch/flex","images","audio"].contains(line.lowercased()) {
                mode = nil
            }
            context.append(line)
        }
        return (tables, context.joined(separator: " "))
    }

    /// Parse markup without a web view or Javascript. Only direct rows of each table
    /// are examined, never nested pricing grids, examples or script payloads.
    private static func html(_ text: String) throws -> ([Table], String) {
        guard !text.localizedCaseInsensitiveContains("<!entity"),
              text.range(of: #"(?i)<!doctype\s+[^>]*(?:public|system|\[)"#, options: .regularExpression) == nil
        else { throw Invalid.structure }
        let sanitized = sub(text, #"(?is)<(script|style|pre|template|noscript)\b[^>]*>.*?</\1\s*>"#, " ")
            .replacingOccurrences(of: "×", with: "x").replacingOccurrences(of: "&times;", with: "x")
            .replacingOccurrences(of: "&#215;", with: "x").replacingOccurrences(of: "&#xd7;", with: "x")
            .replacingOccurrences(of: "≤", with: "&lt;=")
            .replacingOccurrences(of: "—", with: "-").replacingOccurrences(of: "–", with: "-")
        let root = try XMLDocument(data: Data(sanitized.utf8), options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
        var tables = [Table]()
        for table in try root.nodes(forXPath: "//table") {
            let rawRows = try table.nodes(forXPath: "./tr | ./thead/tr | ./tbody/tr")
            guard rawRows.count >= 2, rawRows.count < 1_000 else { continue }
            var headers = [String](), values = [[String]]()
            for row in rawRows {
                let fields = try row.nodes(forXPath: "./th | ./td")
                guard fields.count < 60 else { throw Invalid.structure }
                if headers.isEmpty {
                    let keys = fields.map { header($0.stringValue ?? "") }
                    if keys.contains("model") { headers = keys }
                } else {
                    let cells = fields.map { field -> String in
                        let separated = sub(field.xmlString, #"(?i)<br\b[^>]*>"#, "¤")
                        let plain = sub(separated, #"<[^>]*>"#, " ")
                        return clean(plain.replacingOccurrences(of: "¤", with: "<br />")
                            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&amp;", with: "&"))
                    }
                    values.append(cells)
                }
            }
            guard !headers.isEmpty else { continue }
            let selectors = ["./@data-tier", "./@data-speed", "./caption",
                             "ancestor::*[@data-value][1]/@data-value", "preceding::*[self::h2 or self::h3 or self::h4][1]"]
            var mode: String?
            for path in selectors {
                if let heading = try table.nodes(forXPath: path).first?.stringValue, let candidate = tier(heading) {
                    mode = candidate; break
                }
            }
            tables.append(Table(tier: mode, headers: headers, rows: values))
        }
        let context = try root.nodes(forXPath: "//p | //h1 | //h2 | //h3 | //caption").compactMap(\.stringValue).joined(separator: " ")
        return (tables, sub(context, #"\s+"#, " "))
    }

    static func normalize(_ data: Data, source: PriceSource) throws -> Data {
        guard data.count < 1_500_000, let raw = String(data: data, encoding: .utf8), !raw.contains("\0") else {
            throw Invalid.encoding
        }
        let text = raw.replacingOccurrences(of: "\u{2011}", with: "-").replacingOccurrences(of: "\u{2010}", with: "-")
            .replacingOccurrences(of: "\u{00a0}", with: " ").replacingOccurrences(of: "\u{feff}", with: "")
        if source == .review {
            // Wording around the policy may change. Require both the ChatGPT scope and
            // the free/limit language; never infer it just from mentions of "free".
            let plain = sub(text, #"(?is)<(script|style|pre|template|noscript)\b[^>]*>.*?</\1\s*>"#, " ")
            let normalized = sub(plain, #"(?i)auto[ -]review (?:approval|safety) (?:checks|reviews)"#, "auto-review safety checks")
                .replacingOccurrences(of: "&#8217;", with: "'").replacingOccurrences(of: "&rsquo;", with: "'")
            return Data(sub(normalized, #"(?i)(?:for (?:users|people) signed in with a chatgpt account|when signed in with a chatgpt account),"#,
                            "When you are signed in with a ChatGPT account,").utf8)
        }
        let isHTML = text.range(of: #"(?i)^\s*(?:<!doctype\s+html|<html\b|<article\b|<main\b)"#, options: .regularExpression) != nil
        let (tables, context) = try isHTML ? html(text) : markdown(text)
        guard !tables.isEmpty, tables.count <= 150 else { throw Invalid.structure }
        if source == .plan { return try plan(tables) }
        return try api(tables, context: context)
    }

    private static func mode(_ table: Table, _ fields: [String]) throws -> String? {
        guard fields.count == table.headers.count, !fields.contains(where: { $0.contains("|") || $0.contains("\n") })
        else { throw Invalid.incomplete }
        if let column = table.headers.firstIndex(of: "tier") {
            let label = fields[column].lowercased()
            if ["batch","flex"].contains(label) { return nil }
            guard let tier = tier(label) else { throw Invalid.structure }
            return tier
        }
        return table.tier
    }

    private static func plan(_ tables: [Table]) throws -> Data {
        var groups = [String: [String]]()
        for table in tables {
            guard let model = table.headers.firstIndex(of: "model"),
                  let column = table.headers.firstIndex(of: "included") else { continue }
            let known = table.headers.filter { $0 != "?" }
            guard Set(known).count == known.count else { throw Invalid.duplicate }
            for fields in table.rows {
                guard let group = try mode(table, fields), ["Fast", "Ultrafast"].contains(group) else { continue }
                let multiplier = sub(fields[column].lowercased(), #"\s+(?:times|[x×])$"#, "x")
                groups[group, default: []].append("| \(fields[model]) | \(multiplier) |")
            }
        }
        var result = ["# Pricing", "## Speed multipliers"]
        for group in ["Fast","Ultrafast"] {
            result += [group, "| Model | Included usage |", "| --- | --- |"] + (groups[group] ?? [])
        }
        return Data((result + ["## Token rates"]).joined(separator: "\n").utf8)
    }

    private static func api(_ tables: [Table], context: String) throws -> Data {
        let scope = clean(context)
        let unit = #"(?i)\b(?:prices?|rates?|pricing|usd|us dollars?)\s*(?:in USD\s*)?(?:per|/)\s*(?:1\s*m|1,?000,?000|(?:one |1 )?million)\s+(?:text )?tokens\b"#
        guard scope.range(of: unit, options: .regularExpression) != nil,
              scope.range(of: #"(?i)\b(?:per|/)\s*(?:1\s*k|1,?000|thousand|1\s*b|billion)\s+(?:text )?tokens\b"#,
                          options: .regularExpression) == nil else { throw Invalid.unit }
        let thresholdPattern = #"(?i)short context\s*(?::|is)?\s*(?:≤|<=|up to)\s*([0-9,]+[kK]?)\s+input tokens[.,; ]+\s*long context\s*(?::|is)?\s*(?:>|above|over|more than)\s*([0-9,]+[kK]?)\s+input tokens"#
        let re = try NSRegularExpression(pattern: thresholdPattern)
        let matches = re.matches(in: scope, range: NSRange(scope.startIndex..., in: scope))
        guard matches.count == 1, let match = matches.first, let a = Range(match.range(at: 1), in: scope),
              let b = Range(match.range(at: 2), in: scope), scope[a].lowercased() == scope[b].lowercased()
        else { throw Invalid.structure }
        let threshold = scope[a].uppercased()
        let compact = ["input", "output", "cached input"]
        let split = ["short context ", "long context "].flatMap { prefix in
            (compact + ["30m write", "12h write"]).map { prefix + $0 }
        }
        var groups = [String: [String]]()
        let plainUSD = scope.range(of: #"(?i)\b(?:USD|us dollars?)\s*(?:per|/)"#, options: .regularExpression) != nil
        for table in tables {
            let keys = table.headers
            guard let model = keys.firstIndex(of: "model"),
                  table.tier != nil || keys.contains("tier"),
                  keys.contains("input") || keys.contains("short context input") else { continue }
            guard Set(keys).count == keys.count else { throw Invalid.duplicate }
            let fields = Set(keys).subtracting(["model", "tier"])
            let ordered = fields == Set(split) ? split : compact
            guard fields == Set(ordered) else { throw Invalid.structure }
            for row in table.rows {
                guard let group = try mode(table, row) else { continue }
                let list = group + (ordered == split ? "-split" : "-base")
                let amounts = try ordered.map { key -> String in
                    guard let i = keys.firstIndex(of: key) else { throw Invalid.structure }
                    let value = sub(row[i], #"(?i)^(?:USD|\$)\s*"#, #"\$"#)
                    if plainUSD, value.first?.isNumber == true { return "$" + value }
                    return value
                }
                groups[list, default: []].append("| " + ([row[model]] + amounts).joined(separator: " | ") + " |")
            }
        }
        var result = ["# Pricing", "Prices per 1M tokens."]
        for group in ["Standard", "Fast", "Ultrafast"] {
            result.append("### \(group) pricing data")
            for (suffix, names) in [("-split", split), ("-base", compact)] {
                guard let rows = groups[group + suffix], !rows.isEmpty else { continue }
                result.append("| Model | " + names.joined(separator: " | ") + " |")
                result.append("| " + Array(repeating: "---", count: names.count + 1).joined(separator: " | ") + " |")
                result += rows
            }
        }
        result.append("Short context: ≤\(threshold) input tokens. Long context: >\(threshold) input tokens.")
        // Preserve the original text of any scheduled change, never a derived date.
        if let start = scope.range(of: "Promotional Ultrafast pricing", options: .caseInsensitive) {
            let paragraph = String(scope[start.lowerBound...].prefix(550))
            guard let end = paragraph.range(of: "for these models.", options: .caseInsensitive) else { throw Invalid.schedule }
            result.append(String(paragraph[..<end.upperBound]))
        }
        result.append("### Batch pricing data")
        return Data(result.joined(separator: "\n").utf8)
    }
}
