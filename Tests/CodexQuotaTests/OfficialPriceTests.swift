import CodexQuotaCore
import Foundation

// Synthetic fixtures intentionally permute the two numeric columns and use different
// plan, API, 30-minute, 12-hour, long-context and promotional rates.
@MainActor
func runOfficialPriceTests() throws {
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let t1 = t0.addingTimeInterval(3600), t2 = t1.addingTimeInterval(3600)
    let newID = "gpt-99.8-nova"
    let compact = "| Model | Output | Input | Cached input |\n| --- | --- | --- | --- |\n"
    let split = "| Model | Short context input | Short context output | Short context cached input | Short context 30m write | Short context 12h write | Long context input | Long context output | Long context cached input | Long context 30m write | Long context 12h write |\n| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n"
    func api(new: Bool, base: Int = 3) -> String {
        let nova = new ? "| \(newID) | $\(base) | $20 | $0.2 | $5 | $13 | $9 | $41 | $0.6 | $11 | $27 |\n" : ""
        let fast = new ? "| \(newID) | $7 | $42 | $0.5 | $9 | $23 | $18 | $79 | $1.2 | $21 | $51 |\n" : ""
        let common = ["gpt-5.2", "gpt-5.1", "gpt-5.4-mini", "gpt-5.4-nano", "gpt-4o-mini", "gpt-4o"]
            .map { "| \($0) | $15 | $2 | $0.1 |" }.joined(separator: "\n")
        return """
        # Pricing
        Prices per 1M tokens.
        ### Standard pricing data
        \(split)\(nova)\(compact)\(common)
        ### Fast pricing data
        \(split)\(fast)\(compact)| gpt-5.2 | $21 | $4 | $0.3 |
        | gpt-5.1 | $21 | $4 | $0.3 |
        ### Ultrafast pricing data
        \(compact)| gpt-5.2 | $30 | $5 | $0.5 |
        Short context: ≤280K input tokens. Long context: >280K input tokens.
        Promotional Ultrafast pricing for GPT-5.2 ends February 28, 2027 (Pacific time). Starting March 1, Ultrafast costs 6× the Standard rate for these models.
        ### Batch pricing data
        \(compact)| gpt-5.2 | $7 | $1 | $0.05 |
        """
    }
    func plan(_ multiplier: String = "3.5") -> String {
        """
        # Pricing
        ## Speed multipliers
        Fast
        | Model | Credits / PAYG | Included usage |
        | --- | --- | --- |
        | GPT-99.8 Nova<br />GPT-5.1 | 2x | \(multiplier)x |
        Ultrafast
        | Model | Included usage | Credits / PAYG |
        | --- | --- | --- |
        | GPT-5.2 | 7× | 1x / 6x |
        ## Token rates
        """
    }
    func event(_ model: String, _ tier: String = "default", _ at: Date = t0) -> UsageEvent {
        var e = UsageEvent(source: .codex, key: "fixture", timestamp: at, model: model)
        e.uncachedInput = 1000; e.promptTokens = 1000; e.serviceTier = tier
        return e
    }
    // The text-model boundary is independent of the names and order of
    // rows. The compact table below intentionally has no long-context tier.
    let legacyLimit="Short context: ≤280K input tokens. Long context: >280K input tokens."
    let introduction="Use **Short** for up to 280,000 input tokens. Above that, use **Long** where available."
    let latestFormat=api(new:true).replacingOccurrences(of:legacyLimit,with:"")
        .replacingOccurrences(of:"# Pricing",with:"# Pricing\n"+introduction)
    let firstSheet=try PriceDocument.parse(Data(api(new:true).utf8),source:.api)
    let updatedSheet=try PriceDocument.parse(Data(latestFormat.utf8),source:.api)
    try expect(firstSheet==updatedSheet,"explicit introductory context rule preserves every rate and tier")
    for damaged in [
        latestFormat.replacingOccurrences(of:"280,000",with:"28,00"),
        latestFormat.replacingOccurrences(of:"280,000",with:"0"),
        latestFormat.replacingOccurrences(of:"280,000",with:"999999999"),
        latestFormat.replacingOccurrences(of:"280,000 input",with:"280,000 output"),
        latestFormat.replacingOccurrences(of:"Above that",with:"At or above that"),
        latestFormat.replacingOccurrences(of:"Prices per 1M",with:"Prices per 1K"),
        latestFormat.replacingOccurrences(of:"### Standard pricing data",with:introduction+"\n### Standard pricing data"),
        latestFormat.replacingOccurrences(of:"### Batch pricing data",with:legacyLimit+"\n### Batch pricing data")
    ] {
        do{
            _=try PriceDocument.parse(Data(damaged.utf8),source:.api)
            try expect(false,"malformed or ambiguous context rules must be rejected")
        }catch is PriceDocument.Invalid{}
        do{
            _=try PriceReading(Data(damaged.utf8),from:PricePublication(.api))
            try expect(false,"fallback must not override an explicit invalid primary rule")
        }catch is PriceDocument.Invalid{}
    }
    var history = PricingSchedule()
    try history.ingest(Data(api(new: false).utf8), source: .api, at: t0)
    try expect(history.apiCost(of: event(newID)) == nil, "unpublished model is not assigned a family rate")
    try expect(approx(history.apiCost(of: event("gpt-5.2")) ?? -1, 0.002), "column names select input; Batch cannot overwrite Standard")
    try history.ingest(Data(api(new: true).utf8), source: .api, at: t1)
    try expect(approx(history.apiCost(of: event("personal-openai/GPT-99.8-NOVA-2026-12-12")) ?? -1, 0.003),
               "a newly published rate backfills earlier unknown records and provider/date aliases")
    let quick = event(newID, "priority")
    try expect(approx(history.apiCost(of: quick) ?? -1, 0.007) && history.includedValue(of: quick) == nil,
               "no plan multiplier is inferred from an API premium")
    try history.ingest(Data(plan().utf8), source: .plan, at: t1)
    try expect(approx(history.includedValue(of: quick) ?? -1, 0.0105), "included column, not credits, fills missing subscription rule")
    try expect(history.apiCost(of: event(newID,"ultrafast")) == nil, "unsupported tier remains unpriced")
    var prompt = quick
    prompt.uncachedInput = 1_000; prompt.cacheRead = 278_500; prompt.cacheWrite = 200; prompt.cacheWriteLong = 300
    prompt.promptTokens = 280_000; prompt.output = 150
    try expect(approx(history.apiCost(of: prompt) ?? -1, usd((1000,7),(278500,0.5),(200,9),(300,23),(150,42))),
               "independent TTL prices and newly published short threshold")
    prompt.promptTokens += 1; prompt.uncachedInput += 1
    try expect(approx(history.apiCost(of: prompt) ?? -1, usd((1001,18),(278500,1.2),(200,21),(300,51),(150,79))),
               "long context applies to the whole API request")
    try expect(approx(history.includedValue(of: prompt) ?? -1, usd((1501,3),(278500,0.2),(150,20))*3.5),
               "Codex uses base input for writes and avoids an API long-context surcharge")
    try history.ingest(Data(api(new: true, base: 6).utf8), source: .api, at: t2)
    try history.ingest(Data(plan("2.5").utf8), source: .plan, at: t2)
    try expect(approx(history.apiCost(of: event(newID)) ?? -1, 0.003)
               && approx(history.apiCost(of: event(newID,"standard",t1)) ?? -1, 0.003)
               && approx(history.apiCost(of: event(newID,"standard",t2)) ?? -1, 0.006),
               "a later change never alters an earlier known price, even after a backfill")
    try expect(approx(history.includedValue(of: quick) ?? -1, 0.0105)
               && approx(history.includedValue(of: event(newID,"fast",t2)) ?? -1, 0.015), "included speeds have an independent history")
    let end = ISO8601DateFormatter().date(from: "2027-03-01T08:00:00Z")!
    try expect(approx(history.apiCost(of: event("gpt-5.2","ultrafast",end.addingTimeInterval(-1))) ?? -1, 0.005)
               && approx(history.apiCost(of: event("gpt-5.2","ultrafast",end)) ?? -1, 0.012)
               && approx(history.includedValue(of: event("gpt-5.2","ultrafast",end)) ?? -1, 0.014),
               "scheduled Pacific promotion change is applied automatically and only to the API")
    let free = "When you're signed in with a ChatGPT account, auto-review safety checks are free and don't count toward your plan's usage limits."
    try history.ingest(Data("<p>\(free)</p>".utf8), source: .review, at: t2)
    try expect(history.includedValue(of: event("codex-auto-review","fast")) == 0
               && history.apiCost(of: event("codex-auto-review","fast")) == nil, "review policy never creates an API rate")
    let live = TokenUsageScanner(roots: [])
    live.pricing = history
    let beforeCheck = live.scanLive(now: t2)
    let unchanged = history.revisions
    try history.ingest(Data(plan("2.5").utf8), source: .plan, at: t2.addingTimeInterval(1))
    try expect(history.revisions == unchanged && history.check(.plan)?.at == t2.addingTimeInterval(1),
               "an unchanged check advances freshness without price history growth")
    live.pricing = history
    let rechecked = live.scanLive(now: t2.addingTimeInterval(1))
    try expect(rechecked.pricing == beforeCheck.pricing && rechecked.pricingChecks == history.checks
               && rechecked.pricingChecks != beforeCheck.pricingChecks,
               "the live snapshot publishes a later check even if prices and files did not change")
    let previous = history
    let broken: [(PriceSource,String)] = [
        (.api,"<html>Access denied</html>"), (.api,api(new:true).replacingOccurrences(of: "1M tokens", with: "1K tokens")),
        (.api,api(new:true).replacingOccurrences(of:"$0.2 |",with:"-1 |")),
        (.api,api(new:true).replacingOccurrences(of: "gpt-5.4-mini", with: "gpt-5.4-nano")),
        (.api,api(new:true).replacingOccurrences(of:"$13 |",with:"$0 |")),
        (.api,api(new:true).replacingOccurrences(of:">280K",with:">272K")),
        (.api,api(new:true).replacingOccurrences(of:"$27 |",with:"$27 | $9 |")),
        (.plan,plan().replacingOccurrences(of:"Included usage",with:"Purchased credits")),
        (.plan,plan("NaN")), (.review,"<script>\(free)</script>"),
        (.review,"<p>We have updated the policy.</p>")
    ]
    for (source, data) in broken {
        do {
            try history.ingest(Data(data.utf8), source: source, at: t2.addingTimeInterval(10))
            throw TestFailure.failed("invalid \(source) sheet was accepted")
        } catch is PriceDocument.Invalid {
            try expect(history == previous, "reject corrupt page without changing valid data")
        }
    }
    let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cacheDir) }
    let cache = PriceCache(directory: cacheDir)
    try cache.save(history)
    try expect(cache.load() == history, "offline launch restores verified schedule including price history")
    let paid = free.replacingOccurrences(of: "are free and don't", with: "")
    try history.ingest(Data(paid.utf8), source: .review, at: t2.addingTimeInterval(60))
    try expect(history.includedValue(of: event("codex-auto-review","fast",t2)) == 0
               && history.includedValue(of: event("codex-auto-review","fast",t2.addingTimeInterval(61))) == nil,
               "withdrawn free policy cannot be replaced by a guessed price")
    try cache.save(history)
    try Data("invalid".utf8).write(to: cacheDir.appendingPathComponent("prices-v1.json"))
    try expect(cache.load() == previous, "corrupt latest generation falls back to prior verified cache")

    // The request URLs come only from the fixed publisher or an unambiguous entry
    // in its own documentation directory.
    let listing = try PricePublication(.api).fallbacks.first(where: { $0.route == .index }).unwrap("API index")
    let relocated = try listing.relocated(in: Data("- [Pricing](/api/docs/usage/token-prices.md)".utf8)).unwrap("relocated URL")
    try expect(relocated.url.absoluteString == "https://developers.openai.com/api/docs/usage/token-prices.md",
               "the official pricing guide may move within its own HTTPS scope")
    for link in ["https://example.org/api/pricing.md","https://developers.openai.com.evil.test/api/pricing.md",
                 "https://developers.openai.com/api/docs/../settings/pricing.md", "/api/docs/pricing.md?token=X",
                 "/api/docs/account.md","//other.test/billing/pricing.md","/api/%2F%2Fexample.org/pricing.md",
                 "/api/docs/pricing.md","/api/docs/custom-pricing.md)\n- [Pricing](/api/docs/new-pricing.md"] {
        try expect(listing.relocated(in: Data("- [Pricing](\(link))".utf8)) == nil, "do not follow unsafe or ambiguous locations")
    }
    var adapted = previous
    let changed = api(new: true, base: 6)
        .replacingOccurrences(of: "# Pricing", with: "# Model rates")
        .replacingOccurrences(of: "Prices per 1M tokens.", with: "USD per million text tokens")
        .replacingOccurrences(of: "### Fast pricing data", with: "## Priority processing")
        .replacingOccurrences(of: "### Ultrafast pricing data", with: "## Ultra Fast mode")
        .replacingOccurrences(of: "### Batch pricing data", with: "## Batch")
        .replacingOccurrences(of: "| Model |", with: "| **Model ID** |")
        .replacingOccurrences(of: "context cached input", with: "context cache read")
        .replacingOccurrences(of: "30m write", with: "cache write (30 minutes)")
        .replacingOccurrences(of: "12h write", with: "12-hour cache writes")
        .replacingOccurrences(of: "≤280K", with: "up to 280,000")
        .replacingOccurrences(of: ">280K", with: "above 280,000")
    try adapted.install(PriceReading(Data(changed.utf8), from: relocated), at: t2.addingTimeInterval(80))
    try expect(adapted.latest == previous.latest && adapted.check(.api)?.adapted == true
               && adapted.check(.api)?.publication == .relocated, "a redesigned table is recognized without changing the rates")
    let full = try PricePublication(.api).fallbacks.first(where: { $0.route == .manual }).unwrap("API export")
    let book = "# Guide\nUnrelated numbers\n" + changed + "\n# Tools\n| Model | Input | Output |"
    let read = try PriceReading(Data(book.utf8), from: full)
    try adapted.install(read, at: t2.addingTimeInterval(82))
    try expect(adapted.check(.api)?.publication == .manual && adapted.latest == previous.latest, "full manual bound to a single pricing chapter")
    var partial = adapted
    try partial.ingest(Data(api(new: false).utf8), source: .api, at: t2.addingTimeInterval(85))
    try expect(partial.check(.api)?.retainedIDs == [newID] && partial.latest.rates[newID] == previous.latest.rates[newID],
               "a missing row is remembered as cached rather than incorrectly marked verified")
    try partial.ingest(Data(changed.utf8), source: .api, at: t2.addingTimeInterval(89))
    try expect(partial.check(.api)?.retainedIDs == nil, "restoring the model clears the stale marker")
    for malformed in [
        changed.replacingOccurrences(of: "million text tokens", with: "thousand text tokens"),
        changed.replacingOccurrences(of: "12-hour cache writes", with: "5-minute cache writes"),
        changed.replacingOccurrences(of: "| $13 |", with: "| - |"),
        changed.replacingOccurrences(of: "Priority processing", with: "Batch processing"),
        changed.replacingOccurrences(of: "USD per million", with: "EUR per million")
    ] {
        let backup = adapted
        do {
            try adapted.ingest(Data(malformed.utf8), source: .api, at: t2.addingTimeInterval(100))
            throw TestFailure.failed("unsafe adaptation accepted")
        } catch is PriceDocument.Invalid {
            try expect(adapted == backup, "a format change cannot lose coverage or change units")
        }
    }
}
