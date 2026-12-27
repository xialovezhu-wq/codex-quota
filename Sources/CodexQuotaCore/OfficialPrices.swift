import Foundation

/// These are public data sources. Neither a logged model name nor a link in a document
/// is used to construct a request.
public enum PriceSource: String, CaseIterable, Sendable, Codable {
    case api, plan, review

    public var url: URL {
        switch self {
        case .api: URL(string: "https://developers.openai.com/api/docs/pricing.md")!
        case .plan: URL(string: "https://learn.chatgpt.com/docs/pricing.md")!
        case .review: URL(string: ModelPriceBook.autoReviewPolicyURL)!
        }
    }

    public var name: String {
        switch self {
        case .api: "API 单价"
        case .plan: "套餐倍率"
        case .review: "自动审核"
        }
    }
}

public enum PriceDocument: Equatable, Sendable {
    case api([String: ModelPriceBook.OpenAIPrice])
    case plan([String: PlanSpeed])
    case review(free: Bool)

    public var source: PriceSource {
        switch self {
        case .api: .api
        case .plan: .plan
        case .review: .review
        }
    }

    public enum Invalid: Error, Sendable {
        case encoding, structure, unit, model, amount, duplicate, incomplete, schedule, policy
    }

    /// Parse only designated pricing sections and named columns. No HTML, script or
    /// instruction from the source is executed, persisted as UI text or followed.
    public static func parse(_ data: Data, source: PriceSource) throws -> PriceDocument {
        guard data.count < 1_500_000, let raw = String(data: data, encoding: .utf8), !raw.contains("\0")
        else { throw Invalid.encoding }
        let text = raw.replacingOccurrences(of: "\u{2011}", with: "-")
            .replacingOccurrences(of: "\u{2010}", with: "-")
            .replacingOccurrences(of: "\u{00a0}", with: " ")
        switch source {
        case .api: return .api(try parseAPI(text))
        case .plan: return .plan(try parsePlan(text))
        case .review:
            // Only visible prose from paragraphs is eligible. A translation, a challenge
            // page or an ambiguous policy edit cannot silently change an exemption.
            let visible = text.replacingOccurrences(of: #"(?is)<(script|style)\b[^>]*>.*?</\1>"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #"<[^>]*>"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "&#x27;", with: "'")
                .replacingOccurrences(of: "&#39;", with: "'")
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).lowercased()
            let account = #"when you(?:'re| are) signed in with a chatgpt account, auto-review safety checks "#
            let yes = visible.range(of: account + #"are free and (?:don't|do not) count (?:toward|against) your plan's usage limits"#,
                                    options: .regularExpression) != nil
            let no = visible.range(of: account + #"(?:are no longer free|are billed|count (?:toward|against) your plan's usage limits)"#,
                                   options: .regularExpression) != nil
            guard yes != no else { throw Invalid.policy }
            return .review(free: yes)
        }
    }

    private static func lines(_ text: String) throws -> [String] {
        let values = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard values.first == "# Pricing", values.count < 16_000, values.allSatisfy({ $0.utf8.count < 32_768 })
        else { throw Invalid.structure }
        return values
    }

    private static func cells(_ line: String) throws -> [String] {
        guard line.hasPrefix("|"), line.hasSuffix("|") else { throw Invalid.structure }
        return line.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func id(_ raw: String) throws -> String {
        let slug = raw.lowercased().trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"\s+"#, with: "-", options: .regularExpression)
        guard slug.utf8.count <= 100,
              slug.range(of: #"^[a-z][a-z0-9]*(?:[.-][a-z0-9]+)*$"#, options: .regularExpression) != nil,
              slug != ModelPriceBook.autoReviewModelID,
              !slug.contains("image-"), !slug.contains("realtime-"), !slug.contains("audio-")
        else { throw Invalid.model }
        return slug
    }

    private static func number(_ raw: String, isPrice: Bool = true) throws -> Double? {
        if isPrice && ["-", "—", "–"].contains(raw) { return nil }
        let pattern = isPrice ? #"^\$[0-9]+(?:\.[0-9]+)?$"# : #"^[0-9]+(?:\.[0-9]+)?[x×]$"#
        guard raw.range(of: pattern, options: .regularExpression) != nil else { throw Invalid.unit }
        let digits = isPrice ? raw.dropFirst() : raw.dropLast()
        guard let value = Double(digits), value.isFinite, value > 0,
              value <= (isPrice ? 100_000 : 100) else { throw Invalid.amount }
        return value
    }

    private static func captures(_ pattern: String, _ text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { idx -> String? in
            guard let range = Range(match.range(at: idx), in: text) else { return nil }
            return String(text[range])
        }
    }

    typealias Rates = ModelPriceBook.OpenAIRates
    typealias Price = ModelPriceBook.OpenAIPrice

    private struct Pair {
        let standard: Rates
        let long: Rates?
        let split: Bool
    }

    private static func parseAPI(_ text: String) throws -> [String: Price] {
        let rows = try lines(text)
        guard let start = rows.firstIndex(of: "### Standard pricing data"),
              let end = rows.firstIndex(of: "### Batch pricing data"), start < end,
              rows[..<start].contains(where: { $0.lowercased() == "prices per 1m tokens." }) else { throw Invalid.unit }
        let scope = rows[start..<end].joined(separator: " ")
        // The public text table now puts its short/long boundary in the
        // introduction. Accept only the complete, explicit input-token rule.
        // Never guess a threshold from a model name or from the cached book.
        let introduction=rows[..<start].joined(separator:"\n")
        let modern = #"(?m)^Use (?:\*\*Short\*\*|Short) for up to ([1-9][0-9]{0,2}(?:,[0-9]{3})+|[1-9][0-9]{3,8}) input tokens\. Above that, use (?:\*\*Long\*\*|Long) where available\.(?:[ \t]|$)"#
        let old = #"Short context:\s*(?:≤|<=)\s*([\d,]+)(K?) input tokens\.\s*Long context:\s*>\s*([\d,]+)(K?) input tokens\."#
        let modernRE=try NSRegularExpression(pattern:modern,options:.caseInsensitive)
        let matches=modernRE.matches(in:introduction,range:NSRange(introduction.startIndex...,in:introduction))
        let threshold:Int64
        if let item=matches.first{
            guard matches.count==1,!scope.localizedCaseInsensitiveContains("Short context:"),
                  let r=Range(item.range(at:1),in:introduction),
                  let value=Int64(introduction[r].replacingOccurrences(of:",",with:"")) else{throw Invalid.structure}
            threshold=value
        }else{
            guard !introduction.localizedCaseInsensitiveContains("short** for up to"),
                  !introduction.localizedCaseInsensitiveContains("short for up to"),
                  let t=captures(old,scope),t.count==4,t[0]==t[2],t[1]==t[3],
                  let units=Int64(t[0].replacingOccurrences(of:",",with:"")),(1...100_000_000).contains(units)
            else{throw Invalid.structure}
            threshold=units*(t[1].isEmpty ? 1:1000)
        }
        guard (1_000...100_000_000).contains(threshold) else { throw Invalid.structure }

        var tables = [String: [String: Pair]]()
        var tier = ""
        var columns = [String]()
        var split = false
        let base = ["input", "output", "cached input"]
        let context = ["short context ", "long context "].flatMap { context in
            (base + ["30m write", "12h write"]).map { context + $0 }
        }
        for row in rows[start..<end] {
            if row.hasPrefix("#") {
                guard let heading = captures(#"^### (Standard|Fast|Priority|Ultrafast) pricing data$"#, row)?.first
                else { throw Invalid.structure }
                tier = heading.lowercased() == "priority" ? "fast" : heading.lowercased()
                guard tables[tier] == nil else { throw Invalid.duplicate }
                tables[tier] = [:]
                columns = []
                continue
            }
            guard row.hasPrefix("|") else { continue }
            let values = try cells(row)
            if values.first?.lowercased() == "model" {
                columns = values.dropFirst().map { $0.lowercased() }
                split = Set(columns) == Set(context)
                guard !tier.isEmpty, Set(columns).count == columns.count, split || Set(columns) == Set(base)
                else { throw Invalid.structure }
                continue
            }
            guard !columns.isEmpty, values.count == columns.count + 1 else { throw Invalid.structure }
            if values[0].hasPrefix("---") || values[0].hasPrefix(":---") { continue }
            let name = values[0].replacingOccurrences(of: #" \(<\d+K context length\)$"#, with: "", options: .regularExpression)
            let model = try id(name)
            var amounts = [String: Double]()
            for (key, cell) in zip(columns, values.dropFirst()) {
                amounts[key] = try number(cell)
            }
            func read(_ prefix: String) throws -> Rates? {
                guard let input = amounts[prefix + "input"], let output = amounts[prefix + "output"] else {
                    if amounts.keys.contains(where: { $0.hasPrefix(prefix) }) { throw Invalid.incomplete }
                    return nil
                }
                let cached = amounts[prefix + "cached input"]
                let shortWrite = amounts[prefix + "30m write"], longWrite = amounts[prefix + "12h write"]
                guard (cached ?? 0) <= input else { throw Invalid.amount }
                return Rates(input: input, cachedInput: cached, cacheWrite: shortWrite,
                             cacheWriteLong: longWrite, output: output)
            }
            guard let standard = try read(split ? "short context " : "") else { throw Invalid.incomplete }
            let long = split ? try read("long context ") : nil
            guard tier != "standard" || !split || long != nil else { throw Invalid.incomplete }
            guard tables[tier]?[model] == nil else { throw Invalid.duplicate }
            tables[tier]?[model] = Pair(standard: standard, long: long, split: split)
        }
        guard let normal = tables["standard"], let fast = tables["fast"], let ultra = tables["ultrafast"],
              normal.count >= 6, fast.count >= 2, !ultra.isEmpty,
              Set(fast.keys).isSubset(of: normal.keys), Set(ultra.keys).isSubset(of: normal.keys)
        else { throw Invalid.incomplete }
        let changes = try scheduledUltrafast(scope, models: Set(ultra.keys))
        var prices = [String: Price]()
        for (name, row) in normal {
            let f = fast[name], u = ultra[name]
            guard (f?.split ?? row.split) == row.split && (u?.split ?? row.split) == row.split
            else { throw Invalid.incomplete }
            prices[name] = Price(standard: row.standard, longContextThreshold: row.split ? threshold : nil, longContext: row.long,
                                 fast: f?.standard, fastLongContext: f?.long,
                                 ultrafast: u?.standard, ultrafastLongContext: u?.long,
                                 ultrafastRateChange: changes[name])
        }
        return prices
    }

    /// Only install a scheduled change when both the date, including the time zone, and
    /// the affected model IDs are unambiguous. Otherwise keep the previous checked source.
    private static func scheduledUltrafast(_ text: String, models: Set<String>) throws -> [String: Price.UltrafastRateChange] {
        guard text.localizedCaseInsensitiveContains("Promotional Ultrafast pricing") else { return [:] }
        let pattern = #"Promotional Ultrafast pricing for (.{1,200}?) ends ([A-Za-z]+ \d{1,2}, \d{4}) \(Pacific time\)\.\s*Starting ([A-Za-z]+ \d{1,2}), Ultrafast costs ([0-9.]+[x×]) the Standard rate for these models\."#
        guard let parts = captures(pattern, text), parts.count == 4,
              let multiplier = try number(parts[3], isPrice: false) else { throw Invalid.schedule }
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        df.dateFormat = "MMMM d, yyyy"
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = df.timeZone
        guard let last = df.date(from: parts[1]), let start = calendar.date(byAdding: .day, value: 1, to: last)
        else { throw Invalid.schedule }
        df.dateFormat = "MMMM d"
        guard df.string(from: start) == parts[2] else { throw Invalid.schedule }
        var result = [String: Price.UltrafastRateChange]()
        let names = parts[0].replacingOccurrences(of: " and ", with: ",").split(separator: ",")
        var family = ""
        for raw in names {
            let name = raw.trimmingCharacters(in: .whitespaces)
            if name.contains(" ") { family = String(name.prefix { !$0.isWhitespace }) }
            let model = try id(name.contains(" ") ? name : "\(family) \(name)")
            guard models.contains(model) else { throw Invalid.schedule }
            result[model] = .init(effectiveAt: start, standardMultiplier: multiplier)
        }
        return result
    }

    private static func parsePlan(_ text: String) throws -> [String: PlanSpeed] {
        let rows = try lines(text)
        guard let start = rows.firstIndex(of: "## Speed multipliers"),
              let end = rows.firstIndex(of: "## Token rates"), start < end else { throw Invalid.structure }
        var result = [String: PlanSpeed]()
        var mode = ""
        var column: Int?
        var count = 0
        for row in rows[start..<end] {
            let label = row.trimmingCharacters(in: CharacterSet(charactersIn: "#* ")).lowercased()
            if ["fast", "ultrafast"].contains(label) {
                mode = label; column = nil
                continue
            }
            guard row.hasPrefix("|") else { continue }
            let values = try cells(row)
            if values.first?.lowercased() == "model" {
                let headers = values.map { $0.lowercased() }
                guard !mode.isEmpty, Set(headers).count == headers.count,
                      let index = headers.firstIndex(of: "included usage") else { throw Invalid.structure }
                column = index
                count = values.count
                continue
            }
            guard let col = column, values.count == count else { throw Invalid.structure }
            if values[0].hasPrefix("---") || values[0].hasPrefix(":---") { continue }
            let multiplier = try number(values[col], isPrice: false)
            let names = values[0].replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
            for label in names.split(separator: "\n") {
                let model = try id(String(label))
                var price = result[model] ?? PlanSpeed()
                if mode == "fast" {
                    guard price.fast == nil else { throw Invalid.duplicate }
                    price.fast = multiplier
                } else {
                    guard price.ultrafast == nil else { throw Invalid.duplicate }
                    price.ultrafast = multiplier
                }
                result[model] = price
            }
        }
        guard result.values.filter({ $0.fast != nil }).count >= 2,
              result.values.contains(where: { $0.ultrafast != nil }) else { throw Invalid.incomplete }
        return result
    }
}
