import CodexQuotaCore
import Foundation
import SQLite3

@MainActor
func runLocalBillingTests() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let sessions = home.appendingPathComponent("sessions")
    let router = home.appendingPathComponent("openai-api-router")
    for dir in [sessions, router] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    let time = "2026-11-18T02:30:00Z", thread = UUID().uuidString
    let chatTurn = UUID().uuidString, keyTurn = UUID().uuidString, unknownTurn = UUID().uuidString
    let instant = ISO8601DateFormatter().date(from: time)!
    let model = "gpt-6.2-astra"
    func line(_ type: String, _ payload: [String: Any]) -> [String: Any] { ["timestamp":time, "type":type, "payload":payload] }
    func turn(_ id: String) -> [String: Any] { line("turn_context", ["turn_id": id, "model": model, "service_tier": "ultrafast"]) }
    let usage: [String: Any] = ["input_tokens":1_000, "cached_input_tokens":400, "cache_write_input_tokens":100,
                                "output_tokens":10, "total_tokens":1_010]
    func response(_ id: String, _ t: String) -> [String: Any] {
        line("token_usage_record", ["turn_id":t, "thread_id":thread, "session_id":thread, "response_id":id, "usage":usage])
    }
    func write(_ rows: [[String: Any]], to url: URL) throws {
        let data = try rows.map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
        try data.write(to: url)
    }
    let rows = [line("session_meta", ["id":thread, "session_id":thread, "originator":"codex_native_api_launcher"]),
                turn(chatTurn), response("chat", chatTurn), turn(keyTurn), response("api",keyTurn),
                turn(unknownTurn), response("unknown",unknownTurn)]
    try write(rows, to: sessions.appendingPathComponent("test.jsonl"))
    var db: OpaquePointer?
    guard sqlite3_open(home.appendingPathComponent("logs_2.sqlite").path, &db) == SQLITE_OK else { throw TestFailure.failed("billing db") }
    let epoch = Int(instant.timeIntervalSince1970)
    let sql = """
    CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT);
    INSERT INTO logs VALUES(1,\(epoch),'\(thread)','feedback_tags','turn.id="\(chatTurn)" auth_mode=Some(Chatgpt)');
    INSERT INTO logs VALUES(2,\(epoch),'\(thread)','feedback_tags','turn.id="\(keyTurn)" auth_mode=Some(ApiKey)');
    """
    let rc = sqlite3_exec(db, sql, nil, nil, nil)
    sqlite3_close(db)
    try expect(rc == SQLITE_OK, "billing test telemetry initialized")
    let receipt: [String: Any] = ["meteringVersion":1,"at":time,"provider":"personal-openai","model":"personal-openai/gpt-6.2-sol",
        "requestId":"router-A","inputTokens":100,"cachedInputTokens":10,"outputTokens":2,"totalTokens":102]
    var mirror = receipt
    mirror["requestId"] = "router-B"; mirror["responseId"] = "api"; mirror["model"] = model
    mirror["inputTokens"] = 1_000; mirror["cachedInputTokens"] = 400; mirror["outputTokens"] = 10; mirror["totalTokens"] = 1_010
    var native = receipt; native["provider"] = "openai"; native["requestId"] = "subscription-route"
    let routerFile = router.appendingPathComponent("usage-events.jsonl")
    try write([receipt, receipt, mirror, native], to: routerFile)
    let supplement = home.appendingPathComponent("supplement.jsonl")
    var pending = receipt; pending["kind"] = "completed_run_without_token_usage"; pending["requestId"] = "pending"
    try write([receipt, pending], to: supplement)
    let cache = home.appendingPathComponent("cache")
    func scan(_ time: Date = instant) -> DailyTokenUsage {
        let reader = LocalBillingEvidence(home: home, cacheDirectory: cache, supplemental: supplement)
        return TokenUsageScanner(roots: [.init(source:.codex, directory:sessions)], assumedCodexTiers: ["astra":"ultrafast"],
                                 cacheDirectory: cache, billingEvidence: reader).scan(now: time)
    }
    let result = scan()
    let bill = try result.billing.unwrap("separate ledgers")
    try expect(bill.subscription.requests == 1 && bill.api.requests == 2 && bill.unresolved.requests == 1,
               "mixed auth in one thread separates each turn; missing evidence stays unassigned")
    try expect(bill.routerRequests == 1 && bill.unmeteredAPIRuns == 1 && bill.all.totalTokens == 3_132
               && result.codex.totalTokens == 3_030, "duplicate router receipts, rollout mirrors and pending runs are not charged twice")
    try expect(approx(bill.subscription.usd, (600 * 8 + 400 * 0.4 + 10 * 40) * 6 / 1e6),
               "Astra 6.2 included usage uses 6x with no separate cache-write charge")
    let apiAstra = (500.0 * 8 + 400 * 0.4 + 100 * 10 + 10 * 40) * 3 / 1e6
    try expect(approx(bill.api.modelBreakdown[model]?.usd ?? -1, apiAstra)
               && bill.apiDefaultLifetimeRequests == 1 && bill.api.unpricedTokens == 0,
               "the same model on an API key uses promotional 3x and prices the missing TTL at 30m")
    try expect(approx(bill.cacheReserveUSD, (100.0 * 10 * 3 + 90 * (5 - 2)) / 1e6),
               "12h contingency covers only uncertain writes, including unsplit router input")
    try fm.removeItem(at: home.appendingPathComponent("logs_2.sqlite"))
    try expect(scan().billing?.api == bill.api, "typed provenance survives native log rotation and app restart")
    let tomorrow = try scan(instant.addingTimeInterval(86_400)).billing.unwrap("new day")
    try expect(tomorrow.all.requests == 0 && tomorrow.cacheReserveUSD == 0 && tomorrow.unmeteredAPIRuns == 0,
               "Beijing day changes clear both spend and pending receipts")

    let routed = "personal-openai/gpt-6.2-sol"
    let samples = [
        ("anonymous", "PERSONAL-OPENAI/GPT-6.2-SOL-2026-11-01", 100, 10, 2),
        ("plain", "gpt-6.2-sol", 100, 10, 2),
        ("model", "personal-openai/unlisted-model", 100, 10, 2),
        ("input", routed, 101, 10, 2),
        ("cached", routed, 100, 9, 2),
        ("output", routed, 100, 10, 3),
        ("exact", routed, 100, 10, 2)
    ]
    let rollouts = samples.map { id, modelID, input, cached, output in
        var payload: [String: Any] = [
            "response_id": id, "thread_id": thread, "session_id": thread, "model": modelID,
            "usage": ["input_tokens": input, "cached_input_tokens": cached, "output_tokens": output]
        ]
        if id == "exact" { payload["router_request_id"] = "router-A" }
        return line("token_usage_record", payload)
    }
    var second = receipt
    second["requestId"] = "router-C"
    try write([receipt, second], to: routerFile)
    try write([rows[0]] + rollouts, to: sessions.appendingPathComponent("test.jsonl"))
    let overlap = try scan().billing.unwrap("router counter matching")
    try expect(overlap.possibleRouterOverlap == 1 && overlap.pendingRouterTokens == 102,
               "only a routed model with matching normalized ID, input, cached and output counters is ambiguous")
    try expect(overlap.routerRequests == 1 && overlap.api.requests == 6 && overlap.api.unpricedTokens == 102
               && overlap.unresolved.requests == 1 && overlap.all.totalTokens == 716,
               "an exact request links only its own receipt, leaving the other equal-counter receipt billable")

    var parser = CodexRolloutParser()
    _ = parser.event(fromLine: try JSONSerialization.data(withJSONObject: turn(keyTurn)))
    var nested = usage
    nested.removeValue(forKey: "cached_input_tokens"); nested.removeValue(forKey: "cache_write_input_tokens")
    nested["input_tokens_details"] = ["cached_tokens":400, "cache_write_tokens":100,
        "cache_write_tokens_details":["ttl_30m_tokens":40, "ttl_12h_tokens":60]] as [String:Any]
    let dto = line("token_usage_record", ["turn_id":keyTurn, "response_id":"split", "usage":nested])
    let event = try parser.event(fromLine: JSONSerialization.data(withJSONObject: dto)).unwrap("explicit write durations")
    try expect(event.cacheWrite == 40 && event.cacheWriteLong == 60 && !event.cacheWriteTTLUnknown && event.totalTokens == 1_010,
               "published Responses split counts 30m and 12h exactly once")
}

@MainActor
func runAutoReviewBillingTests() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let root = home.appendingPathComponent("sessions")
    let router = home.appendingPathComponent("openai-api-router")
    for dir in [root, router] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    let stamp = "2026-12-12T01:13:30Z", thread = UUID().uuidString, lateTurn = UUID().uuidString
    let now = ISO8601DateFormatter().date(from: stamp)!
    let model = "codex-auto-review"
    func line(_ type: String, _ payload: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["timestamp": stamp, "type": type, "payload": payload]) + Data([10])
    }
    func response(_ id: String, auth: String?, modelID: String = "codex-auto-review",
                  tier: String? = "priority", turn: String = UUID().uuidString) throws -> Data {
        var payload: [String: Any] = [
            "response_id": id, "thread_id": thread, "session_id": thread, "turn_id": turn, "model": modelID,
            "usage": ["input_tokens": 1_000, "cached_input_tokens": 400, "output_tokens": 10, "total_tokens": 1_010]
        ]
        payload["auth_mode"] = auth
        payload["service_tier"] = tier
        return try line("token_usage_record", payload)
    }
    let file = root.appendingPathComponent("checks.jsonl")
    let metadata = try line("session_meta", ["id": thread, "session_id": thread, "source": ["subagent":["other":"guardian"]]])
    let first = try response("review-fast", auth: "chatgpt")
    try (metadata + first + first + response("review-unknown", auth: "chatgpt", tier: nil)
         + response("review-late", auth: nil, tier: "default", turn: lateTurn)).write(to: file)
    let cache = home.appendingPathComponent("cache")
    func scanner() -> TokenUsageScanner {
        TokenUsageScanner(roots: [.init(source: .codex, directory: root)], cacheDirectory: cache,
                          billingEvidence: LocalBillingEvidence(home: home, cacheDirectory: cache))
    }
    let reader = scanner()
    let initial = reader.scan(now: now)
    let bill = try initial.billing.unwrap("auto-review initial")
    try expect(bill.subscription.requests == 2 && bill.subscription.freeAutoReviews?.requests == 2
               && bill.subscription.usd == 0 && bill.subscription.unpricedTokens == 0 && !bill.subscription.hasIncompletePrice,
               "a duplicate, Fast, and missing speed never change the zero subscription charge")
    try expect(bill.unresolved.unpricedTokens == 1_010 && bill.unresolved.freeAutoReviews == nil
               && initial.codex.unpricedTokens == 1_010, "unconfirmed payment source remains pending")
    var db: OpaquePointer?
    guard sqlite3_open(home.appendingPathComponent("logs_2.sqlite").path, &db) == SQLITE_OK else { throw TestFailure.failed("review db") }
    let rc = sqlite3_exec(db, """
    CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT);
    INSERT INTO logs VALUES (1,\(Int(now.timeIntervalSince1970)),'\(thread)','feedback_tags','turn.id="\(lateTurn)" auth_mode=Some(Chatgpt)');
    """, nil, nil, nil)
    sqlite3_close(db)
    try expect(rc == SQLITE_OK, "review late evidence inserted")
    let resolved = reader.scan(now: now)
    let confirmed = try resolved.billing.unwrap("late auth applied")
    try expect(confirmed.subscription.freeAutoReviews?.totalTokens == 3_030
               && confirmed.subscription.modelBreakdown[model]?.freeAutoReviews?.requests == 3
               && confirmed.subscription.tier(.fast).freeAutoReviews?.requests == 1
               && confirmed.subscription.tier(.unknown).freeAutoReviews?.requests == 1
               && confirmed.subscription.tier(.standard).freeAutoReviews?.requests == 1,
               "late evidence reprices the existing request; model and speed subtotals reconcile")
    try expect(confirmed.all.totalTokens == 3_030 && confirmed.all.priceCoverage == 1 && confirmed.api.requests == 0
               && resolved.codex.unpricedTokens == 0 && resolved.health.unknownModels == 0,
               "free usage stays in local totals with full coverage and no API debit")
    let cached = scanner().scan(now: now)
    try expect(cached.health.cachedFilesLoaded == 1 && cached.billing == confirmed, "reopening the cached log counts each review once")
    let encoded = try JSONEncoder().encode(resolved)
    let decoded = try JSONDecoder().decode(DailyTokenUsage.self, from: encoded)
    try expect(decoded.billing == confirmed && decoded.pricing.chatGPTAutoReviewPolicyURL != nil, "diagnostics preserve review scope and policy")
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: response("key", auth: "api_key") + response("conflict", auth: "chatgpt")
        + response("router", auth: nil, modelID: "personal-openai/codex-auto-review")
        + response("code-review", auth: "chatgpt", modelID: "gpt-6.3-astra")
        + response("similar", auth: "chatgpt", modelID: "codex-auto-review-other"))
    try handle.close()
    let receipt: [String: Any] = ["meteringVersion": 1, "at": stamp, "provider": "personal-openai",
        "model": model, "requestId": "router-receipt", "responseId": "conflict", "inputTokens": 1_000,
        "cachedInputTokens": 0, "outputTokens": 10, "totalTokens": 1_010]
    try (JSONSerialization.data(withJSONObject: receipt) + Data([10])).write(to: router.appendingPathComponent("usage-events.jsonl"))
    let mixed = reader.scan(now: now)
    let splits = try mixed.billing.unwrap("mixed auto-review routes")
    try expect(splits.api.requests == 2 && splits.api.unpricedTokens == 2_020 && splits.api.freeAutoReviews == nil
               && splits.unresolved.requests == 1 && splits.unresolved.freeAutoReviews == nil,
               "API key, personal router and conflicting evidence never inherit the subscription exemption")
    try expect(splits.subscription.freeAutoReviews?.requests == 3 && splits.subscription.unpricedTokens == 1_010
               && approx(splits.subscription.usd, (600 * 8 + 400 * 0.4 + 10 * 40) * 2 / 1e6),
               "ordinary code work retains its own price; similar model names remain unpriced")
    try expect(mixed.codex.unpricedTokens == 4_040 && splits.all.totalTokens == 8_080
               && splits.all.freeAutoReviews?.totalTokens == 3_030, "the free subset is never added twice or applied to other sources")
    let next = reader.scan(now: now.addingTimeInterval(86_400))
    try expect(next.billing?.all.requests == 0 && next.billing?.subscription.freeAutoReviews == nil,
               "free review totals reset with the Beijing usage day")
}
