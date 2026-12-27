import Foundation

public enum UsageSource: String, Codable, Sendable {
    case claude
    case codex
}

public enum OpenAIServiceTier: String, Codable, Sendable {
    case standard, fast, ultrafast, unknown

    public init(recorded value: String?) {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "default", "standard": self = .standard
        case "priority", "fast": self = .fast
        case "ultrafast": self = .ultrafast
        default: self = .unknown
        }
    }
}

/// One billed model request read from a local Claude Code transcript or Codex rollout.
public struct UsageEvent: Codable, Equatable, Sendable {
    public var source: UsageSource
    /// Identifies the request across files (transcripts repeat entries; forked sessions copy history).
    public var key: String
    public var timestamp: Date
    public var model: String
    /// Input billed at the full rate: neither read from nor written to the prompt cache.
    public var uncachedInput: Int64 = 0
    public var cacheRead: Int64 = 0
    /// Claude: 5-minute writes. Codex: 30-minute writes when TTL is recorded.
    public var cacheWrite: Int64 = 0
    /// Claude: 1-hour writes. Codex: 12-hour writes when TTL is recorded.
    public var cacheWriteLong: Int64 = 0
    public var output: Int64 = 0
    public var webSearchRequests = 0
    public var isFastMode = false
    public var isUSInference = false
    /// Response tier when available; otherwise settings recorded before this turn.
    public var serviceTier: String?
    public var serviceTierFromSettings = false
    /// Explicit user preference used when the log has no identifiable tier.
    public var serviceTierFromUserRule = false
    /// Whole prompt size, which decides OpenAI's long-context tier.
    public var promptTokens: Int64 = 0
    /// Cache writes without TTL retain tokens but cannot be priced as a known write duration.
    public var cacheWriteTTLUnknown = false
    public var aggregatePricingUnknown = false

    public var totalTokens: Int64 {
        uncachedInput + cacheRead + cacheWrite + cacheWriteLong + output
    }

    public init(source: UsageSource, key: String, timestamp: Date, model: String) {
        self.source = source
        self.key = key
        self.timestamp = timestamp
        self.model = model
    }
}

/// Already counted in the containing subtotal. Retain the distinction between a verified
/// free safety check, a row with no requests, and an amount whose price is missing.
public struct FreeReviewUsage: Codable, Equatable, Sendable {
    public var requests: Int
    public var totalTokens: Int64
}

public struct UsageSubtotal: Codable, Equatable, Sendable {
    public var requests: Int
    public var totalTokens: Int64
    public var usd: Double
    public var unpricedTokens: Int64
    public var assumedRequests: Int
    public var freeAutoReviews: FreeReviewUsage?

    public init(requests: Int = 0, totalTokens: Int64 = 0, usd: Double = 0,
                unpricedTokens: Int64 = 0, assumedRequests: Int = 0) {
        self.requests = requests
        self.totalTokens = totalTokens
        self.usd = usd
        self.unpricedTokens = unpricedTokens
        self.assumedRequests = assumedRequests
    }

    public static func + (lhs: Self, rhs: Self) -> Self {
        var sum = lhs
        sum.requests += rhs.requests
        sum.totalTokens += rhs.totalTokens
        sum.usd += rhs.usd
        sum.unpricedTokens += rhs.unpricedTokens
        sum.assumedRequests += rhs.assumedRequests
        if let review = rhs.freeAutoReviews {
            sum.freeAutoReviews = FreeReviewUsage(requests: (lhs.freeAutoReviews?.requests ?? 0) + review.requests,
                                                  totalTokens: (lhs.freeAutoReviews?.totalTokens ?? 0) + review.totalTokens)
        }
        return sum
    }
}

public typealias ServiceTierTally = UsageSubtotal

public struct TokenTally: Codable, Equatable, Sendable {
    public var requests = 0
    public var uncachedInputTokens: Int64 = 0
    public var cacheReadTokens: Int64 = 0
    public var cacheWriteTokens: Int64 = 0
    public var outputTokens: Int64 = 0
    /// Value at API list price, excluding `unpricedTokens`.
    public var usd: Double = 0
    /// Tokens from models without a known price.
    public var unpricedTokens: Int64 = 0
    public var standardRequests = 0
    public var fastRequests = 0
    public var ultrafastRequests = 0
    public var unknownTierRequests = 0
    /// Requests valued at the selected tier; delivery/fallback wasn't recorded.
    public var selectedTierRequests = 0
    public var assumedTierRequests = 0
    /// Token counts and API estimates by recorded tier. Missing tiers stay in the unknown row.
    public var serviceTiers: [String: ServiceTierTally] = [:]
    public static let unattributedModelID = "unattributed"
    // Older snapshots have only a grand total. Keep that contribution visible if they are merged or updated.
    private var models: [String: UsageSubtotal]?

    public var modelBreakdown: [String: UsageSubtotal] {
        if let models { return models }
        guard requests > 0 || totalTokens > 0 else { return [:] }
        return [Self.unattributedModelID: UsageSubtotal(requests: requests, totalTokens: totalTokens, usd: usd,
            unpricedTokens: unpricedTokens, assumedRequests: assumedTierRequests)]
    }

    public func tier(_ tier: OpenAIServiceTier) -> ServiceTierTally {
        serviceTiers[tier.rawValue] ?? ServiceTierTally()
    }

    public var freeAutoReviews: FreeReviewUsage? {
        models?[ModelPriceBook.autoReviewModelID]?.freeAutoReviews
    }

    public var hasIncompletePrice: Bool {
        unpricedTokens > 0 || unknownTierRequests > assumedTierRequests + (tier(.unknown).freeAutoReviews?.requests ?? 0)
    }
    public var isPriceEstimate: Bool { unknownTierRequests > 0 || selectedTierRequests > 0 }
    public var priceCoverage: Double? { totalTokens > 0 ? Double(totalTokens - unpricedTokens) / Double(totalTokens) : nil }

    public init() {}

    public var totalTokens: Int64 {
        uncachedInputTokens + cacheReadTokens + cacheWriteTokens + outputTokens
    }

    /// Input not served from the prompt cache: full-price input plus input written to the cache.
    public var cacheMissTokens: Int64 {
        uncachedInputTokens + cacheWriteTokens
    }

    /// Share of input tokens served from the cache; nil when there was no input.
    public var cacheHitRate: Double? {
        let input = cacheReadTokens + cacheMissTokens
        return input > 0 ? Double(cacheReadTokens) / Double(input) : nil
    }

    public mutating func add(_ event: UsageEvent) {
        add(event, valuedAt: ModelPriceBook.cost(of: event))
    }

    mutating func add(_ event: UsageEvent, valuedAt price: Double?, freeReview: Bool = false) {
        if models == nil { models = modelBreakdown }
        requests += 1
        let mode: OpenAIServiceTier
        if event.source == .codex {
            mode = event.serviceTierFromUserRule ? .unknown : OpenAIServiceTier(recorded: event.serviceTier)
            if event.serviceTierFromUserRule { assumedTierRequests += 1 }
            if event.serviceTierFromSettings { selectedTierRequests += 1 }
        } else {
            mode = event.isFastMode ? .fast : .standard
        }
        switch mode {
        case .standard: standardRequests += 1
        case .fast: fastRequests += 1
        case .ultrafast: ultrafastRequests += 1
        case .unknown: unknownTierRequests += 1
        }
        var subtotal = UsageSubtotal(requests: 1, totalTokens: event.totalTokens, usd: price ?? 0,
            unpricedTokens: price == nil ? event.totalTokens : 0, assumedRequests: event.serviceTierFromUserRule ? 1 : 0)
        if freeReview && price == 0 {
            subtotal.freeAutoReviews = FreeReviewUsage(requests: 1, totalTokens: event.totalTokens)
        }
        serviceTiers[mode.rawValue] = (serviceTiers[mode.rawValue] ?? ServiceTierTally()) + subtotal
        let model = event.source == .codex ? ModelPriceBook.openAIModelID(for: event.model) : event.model
        let id = model.isEmpty ? Self.unattributedModelID : model
        let modelSubtotal = (models?[id] ?? UsageSubtotal()) + subtotal
        models?[id] = modelSubtotal
        uncachedInputTokens += event.uncachedInput
        cacheReadTokens += event.cacheRead
        cacheWriteTokens += event.cacheWrite + event.cacheWriteLong
        outputTokens += event.output
        if let usd = price {
            self.usd += usd
        } else {
            unpricedTokens += event.totalTokens
        }
    }

    public static func + (lhs: TokenTally, rhs: TokenTally) -> TokenTally {
        var sum = lhs
        sum.requests += rhs.requests
        sum.uncachedInputTokens += rhs.uncachedInputTokens
        sum.cacheReadTokens += rhs.cacheReadTokens
        sum.cacheWriteTokens += rhs.cacheWriteTokens
        sum.outputTokens += rhs.outputTokens
        sum.usd += rhs.usd
        sum.unpricedTokens += rhs.unpricedTokens
        sum.standardRequests += rhs.standardRequests
        sum.fastRequests += rhs.fastRequests
        sum.ultrafastRequests += rhs.ultrafastRequests
        sum.unknownTierRequests += rhs.unknownTierRequests
        sum.selectedTierRequests += rhs.selectedTierRequests
        sum.assumedTierRequests += rhs.assumedTierRequests
        for (tier, tally) in rhs.serviceTiers {
            sum.serviceTiers[tier] = (sum.serviceTiers[tier] ?? ServiceTierTally()) + tally
        }
        if lhs.models != nil || rhs.models != nil {
            sum.models = lhs.modelBreakdown.merging(rhs.modelBreakdown, uniquingKeysWith: +)
        }
        return sum
    }
}

/// Today's (Beijing time) usage per tool.
public struct DailyTokenUsage: Codable, Equatable, Sendable {
    public var day: String
    public var claude: TokenTally
    public var codex: TokenTally
    public var scannedAt: Date
    public var unreadablePaths: [String]
    public var health: ScanHealth
    public var pricing: PricingProvenance
    /// Public source checks and the price snapshots relevant to this Beijing day.
    public var pricingChecks: [String: PricingSchedule.Check]?
    public var pricingRevisions: [PricingSchedule.Revision]?
    public var billing: DailyBilling?

    public init(day: String, claude: TokenTally = TokenTally(), codex: TokenTally = TokenTally(), scannedAt: Date,
                unreadablePaths: [String] = [], health: ScanHealth = ScanHealth()) {
        self.day = day
        self.claude = claude
        self.codex = codex
        self.scannedAt = scannedAt
        self.unreadablePaths = unreadablePaths
        self.health = health
        self.pricing = ModelPriceBook.provenance
    }

    public var combined: TokenTally { claude + codex }
}

enum UsageTimestamp {
    static func parse(_ string: String) -> Date? {
        if let date = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
            return date
        }
        return try? Date(string, strategy: Date.ISO8601FormatStyle())
    }
}

/// Byte patterns checked before a line is JSON-decoded; most lines match none.
enum Needle {
    static let usage = Data(#""usage""#.utf8)
    static let assistant = Data(#""assistant""#.utf8)
    static let tokenUsageRecord = Data(#""token_usage_record""#.utf8)
    static let turnContext = Data(#""turn_context""#.utf8)
    static let sessionMeta = Data(#""session_meta""#.utf8)
    static let tokenCount = Data(#""token_count""#.utf8)
    static let threadSettingsApplied = Data(#""thread_settings_applied""#.utf8)
}

extension Data {
    func contains(_ needle: Data) -> Bool {
        range(of: needle) != nil
    }
}

private extension Dictionary where Key == String, Value == Any {
    func tokens(_ key: String) -> Int64 {
        (self[key] as? NSNumber)?.int64Value ?? 0
    }
}

/// Claude Code transcript lines (`~/.claude/projects/**/*.jsonl`). Each API reply is written once per content
/// block with identical usage, so the reply's message id + request id is the de-duplication key.
public enum ClaudeTranscriptParser {
    public static func event(fromLine line: Data) -> UsageEvent? {
        guard line.contains(Needle.usage), line.contains(Needle.assistant) else { return nil }
        guard
            let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            object["type"] as? String == "assistant",
            let message = object["message"] as? [String: Any],
            let usage = message["usage"] as? [String: Any],
            let stamp = object["timestamp"] as? String,
            let timestamp = UsageTimestamp.parse(stamp)
        else { return nil }

        let input = usage.tokens("input_tokens")
        let read = usage.tokens("cache_read_input_tokens")
        let writes = usage.tokens("cache_creation_input_tokens")
        var write5m: Int64 = 0
        var write1h: Int64 = 0
        if let creation = usage["cache_creation"] as? [String: Any] {
            write5m = creation.tokens("ephemeral_5m_input_tokens")
            write1h = creation.tokens("ephemeral_1h_input_tokens")
        }
        // Writes without a TTL split are the default 5-minute kind.
        write5m += max(0, writes - write5m - write1h)
        let output = usage.tokens("output_tokens")

        let ids = [message["id"] as? String, object["requestId"] as? String].compactMap { $0 }
        let key = ids.isEmpty ? (object["uuid"] as? String ?? stamp) : ids.joined(separator: "|")
        var event = UsageEvent(source: .claude, key: key, timestamp: timestamp, model: message["model"] as? String ?? "")
        event.uncachedInput = input
        event.cacheRead = read
        event.cacheWrite = write5m
        event.cacheWriteLong = write1h
        event.output = output
        event.promptTokens = input + read + write5m + write1h
        event.webSearchRequests = Int((usage["server_tool_use"] as? [String: Any])?.tokens("web_search_requests") ?? 0)
        event.isFastMode = usage["speed"] as? String == "fast"
        event.isUSInference = usage["inference_geo"] as? String == "us"
        return event.totalTokens > 0 || event.webSearchRequests > 0 ? event : nil
    }
}
