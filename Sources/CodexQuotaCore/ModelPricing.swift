import Foundation

/// API list prices (USD per million tokens), used to value local token usage as if it were billed by the API.
/// Claude source checked 2026-09-24: platform.claude.com/docs/en/about-claude/pricing.
/// GPT-6.2 source checked 2026-11-18: developers.openai.com/api/docs/pricing.
/// GPT-6.3 Astra checked 2026-12-12: developers.openai.com/api/docs/models/gpt-6.3-astra
/// and learn.chatgpt.com/docs/pricing (individual included usage).
/// Unknown models and unpublished processing tiers are left unpriced rather than guessed.
public enum ModelPriceBook {
    public static let autoReviewModelID = "codex-auto-review"
    public static let autoReviewPolicyURL = "https://help.openai.com/en/articles/11369540-using-codex-with-your-chatgpt-plan"

    /// Only for requests already attributed to ChatGPT. The approval reviewer is exempt,
    /// including on Fast. There is no corresponding zero-price entry in the API rate table.
    static func isIncludedAutoReview(_ event: UsageEvent, using book: PricingProvenance = provenance) -> Bool {
        guard book.autoReviewFree == true, event.source == .codex, !event.aggregatePricingUnknown,
              event.model.lowercased().hasPrefix(autoReviewModelID) else { return false }
        return openAIModelID(for: event.model) == autoReviewModelID
    }

    public struct ClaudePrice: Equatable, Sendable {
        public let input: Double
        public let output: Double
        /// Cache hits as a fraction of the input rate (0.1 on most models).
        public let cacheReadMultiplier: Double
        /// Fast mode (`usage.speed == "fast"`) replaces the base rates; cache multipliers apply on top.
        public let fastInput: Double?
        public let fastOutput: Double?

        init(_ input: Double, _ output: Double, read: Double = 0.1, fast: (Double, Double)? = nil) {
            self.input = input
            self.output = output
            cacheReadMultiplier = read
            fastInput = fast?.0
            fastOutput = fast?.1
        }
    }

    public struct OpenAIRates: Codable, Equatable, Sendable {
        public let input: Double
        public let cachedInput: Double?
        public let cacheWrite: Double?
        public let cacheWriteLong: Double?
        public let output: Double

        init(_ input: Double, cached: Double?, write: Double? = nil, output: Double) {
            self.init(input: input, cachedInput: cached, cacheWrite: write,
                      cacheWriteLong: write.map { $0 * 2 }, output: output)
        }

        // Live tables publish 30-minute and 12-hour writes as independent columns.
        init(input: Double, cachedInput: Double?, cacheWrite: Double?, cacheWriteLong: Double?, output: Double) {
            self.input = input
            self.cachedInput = cachedInput
            self.cacheWrite = cacheWrite
            self.cacheWriteLong = cacheWriteLong
            self.output = output
        }

        func scaled(by multiplier: Double) -> OpenAIRates {
            OpenAIRates(input: input * multiplier, cachedInput: cachedInput.map { $0 * multiplier },
                        cacheWrite: cacheWrite.map { $0 * multiplier }, cacheWriteLong: cacheWriteLong.map { $0 * multiplier },
                        output: output * multiplier)
        }
    }

    public struct OpenAIPrice: Codable, Equatable, Sendable {
        public struct UltrafastRateChange: Codable, Equatable, Sendable {
            public let effectiveAt: Date
            public let standardMultiplier: Double
        }

        public let standard: OpenAIRates
        public let longContextThreshold: Int64?
        /// Applies to the whole request once the prompt exceeds `openAILongContextThreshold`.
        public let longContext: OpenAIRates?
        public let fast: OpenAIRates?
        public let fastLongContext: OpenAIRates?
        public let ultrafast: OpenAIRates?
        public let ultrafastLongContext: OpenAIRates?
        public let ultrafastRateChange: UltrafastRateChange?

        func rates(for event: UsageEvent) -> OpenAIRates? {
            let long = longContextThreshold.map { event.promptTokens > $0 } ?? false
            switch OpenAIServiceTier(recorded: event.serviceTier) {
            case .standard:
                return long ? longContext ?? standard : standard
            case .fast:
                return long && longContext != nil ? fastLongContext : fast
            case .ultrafast:
                if let change = ultrafastRateChange, event.timestamp >= change.effectiveAt {
                    let base = long ? longContext ?? standard : standard
                    return base.scaled(by: change.standardMultiplier)
                }
                return long && longContext != nil ? ultrafastLongContext : ultrafast
            case .unknown:
                // Missing historic metadata is a standard-price estimate, marked
                // separately in the tally. Never guess an explicit unknown tier.
                guard event.serviceTier == nil else { return nil }
                return long ? longContext ?? standard : standard
            }
        }
    }

    public static let provenance: PricingProvenance = {
        PricingProvenance(version: "openai-2026-12-12-chatgpt-review", checkedOn: "2026-12-12",
            sourceURL: "https://developers.openai.com/api/docs/pricing",
            effectiveScope: "API list-price estimate. GPT-6.3 Astra Standard and Fast verified Dec 12 at https://developers.openai.com/api/docs/models/gpt-6.3-astra. GPT-6.2, GPT-6 Astra, GPT-6.1 Terra and GPT-6 Luna verified Nov 18. Unknown write TTL uses the published 30m default. Individual plan speed multipliers: https://learn.chatgpt.com/docs/pricing.",
            rates: openAI, chatGPTAutoReviewPolicyURL: autoReviewPolicyURL,
            includedSpeeds: [
                "gpt-6.3-astra": PlanSpeed(fast: 2), "gpt-6.2-astra": PlanSpeed(fast: 2, ultrafast: 6),
                "gpt-6.2-sol": PlanSpeed(fast: 2, ultrafast: 6), "gpt-6-astra": PlanSpeed(fast: 2.5, ultrafast: 8),
                "gpt-6.1-sol": PlanSpeed(fast: 2.5, ultrafast: 8), "gpt-6-sol": PlanSpeed(fast: 2.5),
                "gpt-6-luna": PlanSpeed(fast: 2.5), "gpt-6.1-terra": PlanSpeed(fast: 2.5)
            ], autoReviewFree: true)
    }()

    public static let claudeCacheWrite5mMultiplier = 1.25
    public static let claudeCacheWrite1hMultiplier = 2.0
    public static let claudeWebSearchUSD = 0.01
    public static let claudeUSInferenceMultiplier = 1.1
    public static let openAILongContextThreshold: Int64 = 272_000

    static let claude: [String: ClaudePrice] = [
        "claude-fable-5-1": ClaudePrice(10, 50, read: 0.025),
        "claude-mythos-5-1": ClaudePrice(10, 50, read: 0.025),
        "claude-fable-5": ClaudePrice(10, 50),
        "claude-mythos-5": ClaudePrice(10, 50),
        "claude-opus-5-5": ClaudePrice(4, 20, read: 0.05, fast: (8, 40)),
        "claude-opus-5": ClaudePrice(5, 25, fast: (10, 50)),
        "claude-opus-4-8": ClaudePrice(5, 25, fast: (10, 50)),
        "claude-opus-4-7": ClaudePrice(5, 25),
        "claude-opus-4-6": ClaudePrice(5, 25),
        "claude-opus-4-5": ClaudePrice(5, 25),
        "claude-opus-4-1": ClaudePrice(15, 75),
        "claude-opus-4": ClaudePrice(15, 75),
        "claude-sonnet-5": ClaudePrice(2, 10),
        "claude-sonnet-4-6": ClaudePrice(3, 15),
        "claude-sonnet-4-5": ClaudePrice(3, 15),
        "claude-sonnet-4": ClaudePrice(3, 15),
        "claude-3-7-sonnet": ClaudePrice(3, 15),
        "claude-haiku-4-5": ClaudePrice(1, 5),
        "claude-3-5-haiku": ClaudePrice(0.8, 4)
    ]

    static let openAI: [String: OpenAIPrice] = {
        func price(_ standard: OpenAIRates, long: OpenAIRates? = nil,
                   fast: Double? = nil, fastLong: Bool = true, ultrafast: Double? = nil,
                   ultrafastChange: OpenAIPrice.UltrafastRateChange? = nil) -> OpenAIPrice {
            OpenAIPrice(
                standard: standard, longContextThreshold: long == nil ? nil : openAILongContextThreshold, longContext: long,
                fast: fast.map { standard.scaled(by: $0) },
                fastLongContext: fastLong ? fast.flatMap { factor in long.map { $0.scaled(by: factor) } } : nil,
                ultrafast: ultrafast.map { standard.scaled(by: $0) },
                ultrafastLongContext: ultrafast.flatMap { factor in long.map { $0.scaled(by: factor) } },
                ultrafastRateChange: ultrafastChange
            )
        }
        let gpt51 = price(OpenAIRates(1.25, cached: 0.125, output: 10), fast: 2)
        let gpt52 = price(OpenAIRates(1.75, cached: 0.175, output: 14), fast: 2)
        let codex51 = price(OpenAIRates(1.25, cached: 0.125, output: 10))
        let codex52 = price(OpenAIRates(1.75, cached: 0.175, output: 14))
        let gpt5Mini = price(OpenAIRates(0.25, cached: 0.025, output: 2))
        let gpt62UltrafastChange = OpenAIPrice.UltrafastRateChange(
            effectiveAt: ISO8601DateFormatter().date(from: "2027-03-01T00:00:00-08:00")!,
            standardMultiplier: 6
        )
        return [
            "gpt-6.3-astra": price(
                OpenAIRates(8, cached: 0.4, write: 10, output: 40),
                long: OpenAIRates(16, cached: 0.8, write: 20, output: 60),
                fast: 2
            ),
            "gpt-6.2-astra": price(
                OpenAIRates(8, cached: 0.4, write: 10, output: 40),
                long: OpenAIRates(16, cached: 0.8, write: 20, output: 60),
                fast: 2, ultrafast: 3, ultrafastChange: gpt62UltrafastChange
            ),
            "gpt-6.2-sol": price(
                OpenAIRates(2, cached: 0.1, write: 2.5, output: 10),
                long: OpenAIRates(4, cached: 0.2, write: 5, output: 15),
                fast: 2, ultrafast: 3, ultrafastChange: gpt62UltrafastChange
            ),
            "gpt-6-astra": price(
                OpenAIRates(10, cached: 1, write: 12.5, output: 50),
                long: OpenAIRates(20, cached: 2, write: 25, output: 75), fast: 2, ultrafast: 6
            ),
            "gpt-6.1-sol": price(
                OpenAIRates(2, cached: 0.1, write: 2.5, output: 10),
                long: OpenAIRates(4, cached: 0.2, write: 5, output: 15), fast: 2, ultrafast: 6
            ),
            "gpt-6.1-terra": price(
                OpenAIRates(1, cached: 0.05, write: 1.25, output: 5),
                long: OpenAIRates(2, cached: 0.1, write: 2.5, output: 7.5), fast: 2
            ),
            "gpt-6-sol": price(
                OpenAIRates(2, cached: 0.2, write: 2.5, output: 10),
                long: OpenAIRates(4, cached: 0.4, write: 5, output: 15), fast: 2
            ),
            "gpt-6-luna": price(
                OpenAIRates(0.1, cached: 0.01, write: 0.125, output: 0.5),
                long: OpenAIRates(0.2, cached: 0.02, write: 0.25, output: 0.75), fast: 2
            ),
            "gpt-5.6-sol": price(
                OpenAIRates(5, cached: 0.5, write: 6.25, output: 30),
                long: OpenAIRates(10, cached: 1, write: 12.5, output: 45), fast: 2
            ),
            "gpt-5.6-terra": price(
                OpenAIRates(2, cached: 0.2, write: 2.5, output: 12),
                long: OpenAIRates(4, cached: 0.4, write: 5, output: 18), fast: 2
            ),
            "gpt-5.6-luna": price(
                OpenAIRates(0.2, cached: 0.02, write: 0.25, output: 1.2),
                long: OpenAIRates(0.4, cached: 0.04, write: 0.5, output: 1.8), fast: 2
            ),
            "gpt-5.5": price(OpenAIRates(5, cached: 0.5, output: 30), long: OpenAIRates(10, cached: 1, output: 45), fast: 2.5, fastLong: false),
            "gpt-5.4": price(OpenAIRates(2.5, cached: 0.25, output: 15), long: OpenAIRates(5, cached: 0.5, output: 22.5), fast: 2, fastLong: false),
            "gpt-5.4-mini": price(OpenAIRates(0.75, cached: 0.075, output: 4.5), fast: 2),
            "gpt-5.4-nano": price(OpenAIRates(0.2, cached: 0.02, output: 1.25)),
            "gpt-5.3-codex": codex52,
            "gpt-5.2": gpt52,
            "gpt-5.2-codex": codex52,
            "gpt-5.1": gpt51,
            "gpt-5.1-codex": codex51,
            "gpt-5.1-codex-max": codex51,
            "gpt-5.1-codex-mini": gpt5Mini,
            "gpt-5": gpt51,
            "gpt-5-codex": codex51,
            "gpt-5-mini": price(OpenAIRates(0.25, cached: 0.025, output: 2), fast: 1.8),
            "gpt-5-nano": price(OpenAIRates(0.05, cached: 0.005, output: 0.4))
        ]
    }()

    public static func claudePrice(for model: String) -> ClaudePrice? {
        // "claude-sonnet-4-5-20250929", "claude-opus-4-5@20251101", "claude-opus-5-5[1m]" → the family ID.
        var id = model.lowercased()
        if let cut = id.firstIndex(where: { $0 == "[" || $0 == "@" }) { id = String(id[..<cut]) }
        if let date = id.range(of: #"-\d{8}$"#, options: .regularExpression) { id.removeSubrange(date) }
        return claude[id]
    }

    public static func openAIPrice(for model: String) -> OpenAIPrice? {
        openAI[openAIModelID(for: model)]
    }

    public static func openAIModelID(for model: String) -> String {
        var id = model.lowercased()
        if id.hasPrefix("personal-openai/") { id.removeFirst("personal-openai/".count) }
        if let date = id.range(of: #"-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) { id.removeSubrange(date) }
        return id
    }

    /// USD value of one request at API list price, or nil when the model has no known price.
    public static func cost(of event: UsageEvent, using book: PricingProvenance = provenance) -> Double? {
        switch event.source {
        case .claude:
            guard let price = claudePrice(for: event.model) else { return nil }
            let fast = event.isFastMode && price.fastInput != nil
            let input = fast ? price.fastInput! : price.input
            let output = fast ? price.fastOutput! : price.output
            var usd = (
                Double(event.uncachedInput) * input
                    + Double(event.cacheWrite) * input * claudeCacheWrite5mMultiplier
                    + Double(event.cacheWriteLong) * input * claudeCacheWrite1hMultiplier
                    + Double(event.cacheRead) * input * price.cacheReadMultiplier
                    + Double(event.output) * output
            ) / 1_000_000
            if event.isUSInference { usd *= claudeUSInferenceMultiplier }
            return usd + Double(event.webSearchRequests) * claudeWebSearchUSD
        case .codex:
            // If the log omits write lifetime, value those writes at the published 30-minute default.
            // DailyBilling separately reserves the difference to the 12-hour rate.
            guard !event.aggregatePricingUnknown,
                  let price = book.rates[openAIModelID(for: event.model)], let rates = price.rates(for: event) else { return nil }
            guard event.cacheRead == 0 || rates.cachedInput != nil,
                  event.cacheWrite == 0 || rates.cacheWrite != nil,
                  event.cacheWriteLong == 0 || rates.cacheWriteLong != nil else { return nil }
            return (
                Double(event.uncachedInput) * rates.input
                    + Double(event.cacheRead) * (rates.cachedInput ?? 0)
                    + Double(event.cacheWrite) * (rates.cacheWrite ?? 0)
                    + Double(event.cacheWriteLong) * (rates.cacheWriteLong ?? 0)
                    + Double(event.output) * rates.output
            ) / 1_000_000
        }
    }

    /// A reference value for included Work/Codex usage, in USD at Standard token prices
    /// and the included-plan speed multiplier. The official allowance percentage comes from the server.
    public static func includedValue(of event: UsageEvent, using book: PricingProvenance = provenance) -> Double? {
        if isIncludedAutoReview(event, using: book) { return 0 }
        let model = openAIModelID(for: event.model)
        guard let price = book.rates[model], !event.aggregatePricingUnknown,
              event.cacheRead == 0 || price.standard.cachedInput != nil else { return nil }
        let speed: Double
        switch OpenAIServiceTier(recorded: event.serviceTier) {
        case .standard: speed = 1
        case .unknown:
            guard event.serviceTier == nil else { return nil }
            speed = 1
        case .fast:
            guard let multiplier = book.includedSpeeds?[model]?.fast else { return nil }
            speed = multiplier
        case .ultrafast:
            guard let multiplier = book.includedSpeeds?[model]?.ultrafast else { return nil }
            speed = multiplier
        }
        let fresh = event.uncachedInput + event.cacheWrite + event.cacheWriteLong
        return (Double(fresh) * price.standard.input + Double(event.cacheRead) * (price.standard.cachedInput ?? 0)
                + Double(event.output) * price.standard.output) * speed / 1_000_000
    }
}

public struct PlanSpeed: Codable, Equatable, Sendable {
    public var fast: Double?
    public var ultrafast: Double?
    public init(fast: Double? = nil, ultrafast: Double? = nil) {
        self.fast = fast; self.ultrafast = ultrafast
    }
}

public struct PricingProvenance: Codable, Equatable, Sendable {
    public let version: String
    public let checkedOn: String
    public let sourceURL: String
    public let effectiveScope: String
    public let rates: [String: ModelPriceBook.OpenAIPrice]
    public let chatGPTAutoReviewPolicyURL: String?
    public let includedSpeeds: [String: PlanSpeed]?
    public let autoReviewFree: Bool?
}

public struct ExchangeRate: Codable, Equatable, Sendable {
    public let usdToCNY: Double
    /// The day the source published the rate ("2026-09-24").
    public let asOf: String
    public let source: String
    public var cacheStatus: String?
    public var fetchedAt: Date?

    public init(usdToCNY: Double, asOf: String, source: String) {
        self.usdToCNY = usdToCNY
        self.asOf = asOf
        self.source = source
        cacheStatus = source == "内置" ? "fallback" : "live"
        fetchedAt = Date()
    }

    /// Used only until the first successful download (open.er-api.com, 2026-09-24).
    public static let fallback = ExchangeRate(usdToCNY: 6.7227, asOf: "2026-09-24", source: "内置")

    /// Decodes open.er-api.com (`rates.CNY`, `time_last_update_unix`) or Frankfurter (`rates.CNY`, `date`).
    public static func decode(_ data: Data, source: String) -> ExchangeRate? {
        guard
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rates = object["rates"] as? [String: Any],
            let cny = (rates["CNY"] as? NSNumber)?.doubleValue,
            cny.isFinite, cny > 1, cny < 20
        else { return nil }
        if let result = object["result"] as? String, result != "success" { return nil }

        let asOf: String
        if let date = object["date"] as? String {
            asOf = date
        } else if let unix = (object["time_last_update_unix"] as? NSNumber)?.doubleValue {
            asOf = TokenFormatting.beijingDay(for: Date(timeIntervalSince1970: unix))
        } else {
            asOf = "未提供"
        }
        return ExchangeRate(usdToCNY: cny, asOf: asOf, source: source)
    }
}

public enum TokenFormatting {
    public static let beijing = TimeZone(identifier: "Asia/Shanghai")!

    /// Beijing-time calendar day bounds containing `date`.
    public static func beijingDayInterval(containing date: Date) -> DateInterval {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = beijing
        return calendar.dateInterval(of: .day, for: date)!
    }

    public static func beijingDay(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = beijing
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Chinese-style magnitudes: 8,532 · 123.4万 · 1711万 · 1.70亿.
    public static func compactTokens(_ count: Int64) -> String {
        let value = Double(max(0, count))
        if value < 10_000 {
            return grouped(value, fractionDigits: 0)
        }
        if value < 100_000_000 {
            let wan = value / 10_000
            return wan < 1_000 ? "\(trimmed(wan, fractionDigits: 1))万" : "\(Int(wan.rounded()))万"
        }
        let yi = value / 100_000_000
        return "\(String(format: yi < 100 ? "%.2f" : "%.1f", yi))亿"
    }

    public static func yuan(_ amount: Double) -> String {
        guard amount.isFinite, amount > 0 else { return "¥0" }
        if amount < 0.01 { return "<¥0.01" }
        // Keep the same precision when a running total crosses 1,000 yuan.
        return "¥" + amount.formatted(.number.locale(Locale(identifier: "en_US"))
            .grouping(.automatic).precision(.fractionLength(2)))
    }

    /// "99.2%"; values that round to 100% but aren't are shown as ">99.9%".
    public static func percent(_ fraction: Double) -> String {
        let value = min(1, max(0, fraction)) * 100
        if value >= 99.95, value < 100 { return ">99.9%" }
        return String(format: "%.1f%%", value)
    }

    public static func dollars(_ amount: Double) -> String {
        guard amount.isFinite, amount > 0 else { return "$0" }
        if amount < 0.01 { return "<$0.01" }
        return "$" + String(format: "%.2f", amount)
    }

    private static func grouped(_ value: Double, fractionDigits: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.maximumFractionDigits = fractionDigits
        formatter.minimumFractionDigits = fractionDigits
        return formatter.string(from: NSNumber(value: value)) ?? "\(Int(value))"
    }

    private static func trimmed(_ value: Double, fractionDigits: Int) -> String {
        let text = String(format: "%.\(fractionDigits)f", value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }
}
