import CodexQuotaCore
import Foundation

enum TestFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self { case let .failed(message): return message }
    }
}

var checks = 0

@MainActor
func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    checks += 1
    if !condition() { throw TestFailure.failed(message) }
}

func method(in data: Data) throws -> String {
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard let method = object?["method"] as? String else {
        throw TestFailure.failed("RPC missing method")
    }
    return method
}

@MainActor
func runTests() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let multi = Data(#"{"result":{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":61.2,"windowDurationMins":300,"resetsAt":1800003600},"secondary":{"usedPercent":44,"windowDurationMins":10080,"resetsAt":1800604800}},"spark":{"limitId":"spark","primary":{"usedPercent":99,"windowDurationMins":60,"resetsAt":1800000100}}}}}"#.utf8)
    let snapshot = try RateLimitDecoder.decodeResponse(multi, now: now, sourceVersion: "test")
    try expect(snapshot.bucketID == "codex", "must prioritize codex bucket")
    try expect(snapshot.windows.map(\.remainingPercent) == [39, 56], "must decode both windows")
    try expect(snapshot.limitingWindow?.id == "primary", "must select minimum remaining window")
    try expect(snapshot.sourceVersion == "test", "source version metadata")
    try expect(QuotaFormatting.durationLabel(minutes: 300) == "5 小时", "hour window formatting")
    try expect(QuotaFormatting.durationLabel(minutes: 10_080) == "7 天", "week window formatting")
    let utc = TimeZone(secondsFromGMT: 0)!
    let resetLabel = QuotaFormatting.resetLabel(
        for: Date(timeIntervalSince1970: 0),
        now: Date(timeIntervalSince1970: 60),
        timeZone: utc
    )
    try expect(resetLabel == "00:00 重置", "timezone reset formatting")

    let legacy = Data(#"{"result":{"rateLimits":{"primary":{"usedPercent":20,"windowDurationMins":10080,"resetsAt":1800604800}}}}"#.utf8)
    let legacySnapshot = try RateLimitDecoder.decodeResponse(legacy, now: now)
    try expect(legacySnapshot.limitingWindow?.remainingPercent == 80, "legacy fallback")

    for (used, expected) in [(-20.0, 100), (0.0, 100), (25.4, 75), (100.0, 0), (140.0, 0)] {
        let data = Data("{\"result\":{\"rateLimits\":{\"primary\":{\"usedPercent\":\(used),\"windowDurationMins\":300,\"resetsAt\":1800003600}}}}".utf8)
        let clampedSnapshot = try RateLimitDecoder.decodeResponse(data, now: now)
        try expect(clampedSnapshot.limitingWindow?.remainingPercent == expected, "clamp and round \(used)")
    }

    let unknown = Data(#"{"jsonrpc":"2.0","id":2,"result":{"unknown":{"private":"discard"},"rateLimits":{"limitId":"codex","primary":{"usedPercent":1,"windowDurationMins":300,"resetsAt":1800003600,"extra":true}}}}"#.utf8)
    let unknownSnapshot = try RateLimitDecoder.decodeResponse(unknown, now: now)
    try expect(unknownSnapshot.limitingWindow?.remainingPercent == 99, "unknown fields")

    do {
        _ = try RateLimitDecoder.decodeResponse(Data(#"{"result":{"rateLimitsByLimitId":{"spark":{}}}}"#.utf8), now: now)
        throw TestFailure.failed("missing Codex bucket must fail")
    } catch RateLimitDecodeError.missingCodexBucket {
        checks += 1
    }

    let expired = Data(#"{"result":{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1700000000}}}}"#.utf8)
    let expiredSnapshot = try RateLimitDecoder.decodeResponse(expired, now: now)
    try expect(expiredSnapshot.limitingWindow?.isExpired(at: now) == true, "expired reset")

    var lines = JSONLineBuffer()
    try expect(lines.append(Data("{\"id\":1".utf8)).isEmpty, "fragment must buffer")
    let split = lines.append(Data("}\n{\"method\":\"updated\"}\npartial".utf8))
    try expect(split.count == 2, "coalesced JSONL must split")
    try expect(String(data: lines.append(Data("-line\n".utf8))[0], encoding: .utf8) == "partial-line", "fragment must reassemble")

    let outbound = try [RPCRequestFactory.initialize(id: 1), RPCRequestFactory.initialized(), RPCRequestFactory.readRateLimits(id: 2), RPCRequestFactory.readAccountUsage(id: 3), RPCRequestFactory.readAccount(id: 4)].map(method)
    try expect(outbound == ["initialize", "initialized", "account/rateLimits/read", "account/usage/read", "account/read"], "outbound audit")
    try expect(RPCRequestFactory.allowedOutboundMethods.count == 5, "allowlist contains only initialization and three read-only account methods")

    var backoff = BackoffSchedule()
    try expect((0 ... 7).map { _ in backoff.next() } == [5, 15, 30, 60, 60, 60, 60, 60], "backoff sequence")

    let defaults = EyeRestSettings()
    try expect(defaults.focusDuration == 1_200, "default focus duration")
    try expect(defaults.restDuration == 20, "default rest duration")
    try expect(defaults.warningDuration == 60, "default warning duration")
    try expect(EyeRestFormatting.countdown(seconds: 1_200) == "20:00", "focus countdown starts at twenty minutes")
    try expect(EyeRestFormatting.countdown(seconds: 1_199) == "19:59", "focus countdown includes seconds")
    try expect(EyeRestFormatting.countdown(seconds: 60) == "1:00", "focus countdown formats one minute")
    try expect(EyeRestFormatting.countdown(seconds: -1) == "0:00", "focus countdown never displays a negative value")
    let externalSettings = try JSONDecoder().decode(
        EyeRestSettings.self,
        from: Data(#"{"focusDuration":5400,"restDuration":600,"warningDuration":900}"#.utf8)
    )
    try expect(externalSettings == EyeRestSettings(), "external preferences cannot create macro breaks")

    var eyeRest = EyeRestSchedule()
    try expect(eyeRest.start(at: 100) == .focusStarted, "eye rest starts a fresh focus period")
    try expect(eyeRest.remaining(at: 100) == 1_200, "focus starts from full duration")
    try expect(eyeRest.start(at: 200) == .none, "repeated start is idempotent")
    try expect(!eyeRest.isWarning(at: 1_239), "warning stays hidden before final minute")
    try expect(eyeRest.isWarning(at: 1_240), "warning appears in final minute")
    try expect(eyeRest.advance(at: 1_300) == .restPromptShown, "focus deadline shows one rest prompt")
    try expect(eyeRest.session.phase == .awaiting && eyeRest.session.promptCount == 1, "prompt waits for a tap")
    try expect(eyeRest.session.deadline == nil && eyeRest.remaining(at: 1_344) == 20, "no seconds are consumed waiting")
    try expect(eyeRest.advance(at: 1_344) == .none, "late tap cannot miss reminder")
    try expect(eyeRest.toggle(at: 1_345) == .restPromptShown && eyeRest.session.promptCount == 1, "exactly one prompt")
    try expect(eyeRest.startImmediateRest(at: 1_350) == .none, "second start never resets the rest")
    try expect(eyeRest.advance(at: 1_364.999) == .none, "no early finish")
    try expect(eyeRest.advance(at: 1_365) == .restFinished, "rest finishes after twenty real seconds")
    try expect(eyeRest.session.phase == .focusing && eyeRest.remaining(at: 1_365) == 1_200, "next focus cycle is fresh")

    try expect(eyeRest.pause(at: 1_465) == .paused, "active focus pauses")
    let pausedRemaining = eyeRest.remaining(at: 9_999)
    try expect(pausedRemaining == 1_100, "pause preserves remaining focus time")
    try expect(eyeRest.advance(at: 99_999) == .none, "paused schedule does not advance")
    try expect(eyeRest.resume(at: 2_000) == .resumed, "paused focus resumes")
    try expect(eyeRest.remaining(at: 2_000) == pausedRemaining, "resume excludes paused time")
    try expect(eyeRest.stop() == .stopped && eyeRest.session.phase == .idle, "stop clears the session")
    try expect(eyeRest.stop() == .none, "repeated stop is idempotent")

    var immediate = EyeRestSchedule()
    try expect(immediate.startImmediateRest(at: 10) == .restPromptShown, "immediate rest shows prompt")
    try expect(immediate.session.promptCount == 1, "immediate rest records prompt shown")
    try expect(immediate.pause(at: 15) == .paused, "rest prompt can pause")
    try expect(immediate.resume(at: 100) == .resumed && immediate.session.phase == .resting, "paused rest resumes as rest")
    try expect(immediate.remaining(at: 100) == 15, "paused rest preserves remaining seconds")
    try expect(immediate.restartFocus(at: 200) == .focusStarted, "inferred time away begins a fresh focus period")
    try expect(immediate.remaining(at: 200) == 1_200, "fresh focus follows inferred time away")

    var jumped = EyeRestSchedule()
    _ = jumped.start(at: 0)
    try expect(jumped.advance(at: 20_000) == .restPromptShown, "large time jump advances only one boundary")
    try expect(jumped.session.promptCount == 1 && jumped.session.phase == .awaiting, "large jump does not backfill prompts")
    try expect(jumped.remaining(at: 20_000) == 20, "large jump starts a current rest deadline")

    var ninetyMinutes = EyeRestSchedule()
    _ = ninetyMinutes.start(at: 0)
    var simulatedTime: TimeInterval = 0
    while simulatedTime <= 5_400 {
        if ninetyMinutes.advance(at: simulatedTime) == .restPromptShown {
            _ = ninetyMinutes.startImmediateRest(at: simulatedTime)
        }
        simulatedTime += 1
    }
    try expect(ninetyMinutes.session.promptCount == 4, "ninety minutes produces only recurring micro-rest prompts")
}

@MainActor
func runClaudeUsageTests() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let payload = Data(#"{"five_hour":{"utilization":6.4,"resets_at":"2027-01-15T12:59:59.943648+00:00"},"seven_day":{"utilization":29,"resets_at":"2027-01-20T08:00:00Z"},"seven_day_oauth_apps":null,"seven_day_opus":{"utilization":0.0,"resets_at":null},"seven_day_sonnet":{"utilization":12,"resets_at":"2027-01-20T08:00:00Z"},"extra_usage":{"is_enabled":false}}"#.utf8)
    let snapshot = try ClaudeUsageDecoder.decode(payload, now: now)
    try expect(snapshot.windows.map(\.kind) == [.fiveHour, .sevenDay, .sevenDaySonnet], "claude windows decoded in order, empty opus cap skipped")
    try expect(snapshot.windows.map(\.remainingPercent) == [94, 71, 88], "claude utilization becomes remaining")
    try expect(snapshot.limitingWindow?.kind == .sevenDay, "claude limiting window")
    try expect(snapshot.windows[0].resetsAt.map { abs($0.timeIntervalSince1970 - 1_800_017_999.943648) < 0.01 } == true, "fractional ISO date parses")
    try expect(snapshot.windows[1].resetsAt == Date(timeIntervalSince1970: 1_800_432_000), "plain ISO date parses")

    let idle = Data(#"{"five_hour":{"utilization":0,"resets_at":null},"seven_day":{"utilization":140,"resets_at":null}}"#.utf8)
    let idleSnapshot = try ClaudeUsageDecoder.decode(idle, now: now)
    try expect(idleSnapshot.windows.map(\.remainingPercent) == [100, 0], "claude clamps and keeps unset reset")

    let elapsed = ClaudeUsageSnapshot(
        windows: [ClaudeUsageWindow(kind: .fiveHour, remainingPercent: 3, resetsAt: now.addingTimeInterval(-1))],
        fetchedAt: now.addingTimeInterval(-60)
    ).refreshedForElapsedResets(at: now)
    try expect(elapsed.windows.first?.remainingPercent == 100, "elapsed claude window resets to full")

    do {
        _ = try ClaudeUsageDecoder.decode(Data(#"{"error":{"type":"authentication_error"}}"#.utf8), now: now)
        throw TestFailure.failed("claude error payload must not decode")
    } catch ClaudeUsageDecodeError.missingWindows {
        checks += 1
    }

    let utc = TimeZone(secondsFromGMT: 0)!
    try expect(QuotaFormatting.compactResetLabel(for: now.addingTimeInterval(30), now: now, timeZone: utc) == "即将重置", "reset imminent")
    try expect(QuotaFormatting.compactResetLabel(for: now.addingTimeInterval(25 * 60), now: now, timeZone: utc) == "25分钟后", "reset minutes")
    try expect(QuotaFormatting.compactResetLabel(for: now.addingTimeInterval(2 * 3600 + 5 * 60), now: now, timeZone: utc) == "2小时5分后", "reset hours")
    try expect(QuotaFormatting.compactResetLabel(for: Date(timeIntervalSince1970: 0), now: Date(timeIntervalSince1970: -3 * 86_400), timeZone: utc) == "周四 00:00", "reset weekday")
}

func approx(_ lhs: Double, _ rhs: Double) -> Bool { abs(lhs - rhs) < 1e-9 }

/// USD for (tokens, $/MTok) pairs.
func usd(_ parts: (Double, Double)...) -> Double {
    parts.reduce(0) { $0 + $1.0 * $1.1 } / 1_000_000
}

@MainActor
func runTokenUsageTests() throws {
    // Claude: Opus 5.5 with 1-hour cache writes, cache reads at 0.05x.
    let claudeLine = Data(#"{"type":"assistant","requestId":"req_1","timestamp":"2026-09-24T01:52:55.752Z","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":2,"cache_creation_input_tokens":18754,"cache_read_input_tokens":36208,"output_tokens":170,"cache_creation":{"ephemeral_1h_input_tokens":18754,"ephemeral_5m_input_tokens":0}}}}"#.utf8)
    let claude = try ClaudeTranscriptParser.event(fromLine: claudeLine).unwrap("claude usage line parses")
    try expect(claude.key == "msg_1|req_1", "claude dedupe key is message id + request id")
    try expect(claude.cacheWriteLong == 18_754 && claude.cacheWrite == 0, "1-hour writes kept separate")
    try expect(claude.totalTokens == 2 + 18_754 + 36_208 + 170, "claude total tokens")
    let claudeUSD = try ModelPriceBook.cost(of: claude).unwrap("opus 5.5 priced")
    try expect(approx(claudeUSD, usd((2, 4), (18_754, 8), (36_208, 0.2), (170, 20))), "opus 5.5 cost")

    var fable = claude
    fable.model = "claude-fable-5-1"
    let cost1 = try ModelPriceBook.cost(of: fable).unwrap("fable priced")
    try expect(approx(cost1, usd((2, 10), (18_754, 20), (36_208, 0.25), (170, 50))), "fable 5.1 cache reads at 0.025x")
    var fast = claude
    fast.isFastMode = true
    let cost2 = try ModelPriceBook.cost(of: fast).unwrap("fast priced")
    try expect(approx(cost2, usd((2, 8), (18_754, 16), (36_208, 0.4), (170, 40))), "opus 5.5 fast mode scales cache rates")
    var dated = claude
    dated.model = "claude-sonnet-4-5-20250929"
    try expect(ModelPriceBook.claudePrice(for: dated.model)?.input == 3, "date-suffixed model id")
    dated.model = "claude-opus-9"
    try expect(ModelPriceBook.cost(of: dated) == nil, "unknown model stays unpriced")

    let unsplit = Data(#"{"type":"assistant","timestamp":"2026-09-24T02:00:00Z","uuid":"u1","message":{"model":"claude-haiku-4-5","usage":{"input_tokens":10,"cache_creation_input_tokens":100,"output_tokens":5}}}"#.utf8)
    let haiku = try ClaudeTranscriptParser.event(fromLine: unsplit).unwrap("claude line without ids")
    try expect(haiku.cacheWrite == 100 && haiku.key == "u1", "unsplit cache writes count as 5-minute; uuid fallback key")
    let userLine = Data(#"{"type":"user","timestamp":"2026-09-24T02:00:00Z","message":{"content":"assistant","model":"claude-haiku-4-5","usage":{"input_tokens":10,"output_tokens":5}}}"#.utf8)
    try expect(ClaudeTranscriptParser.event(fromLine: userLine) == nil, "a quoted assistant value cannot turn a user message into billable usage")
    try expect(ClaudeTranscriptParser.event(fromLine: Data(#"{"type":"assistant","timestamp":"2026-09-24T02:00:00Z","message":{"model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}"#.utf8)) == nil, "zero-usage entries ignored")

    // Codex: model from turn_context; long-context tier above 272K prompt tokens.
    var codex = CodexRolloutParser()
    _ = codex.event(fromLine: Data(#"{"timestamp":"2026-09-24T03:04:05Z","type":"session_meta","payload":{"id":"s1"}}"#.utf8))
    _ = codex.event(fromLine: Data(#"{"timestamp":"2026-09-24T03:04:06Z","type":"turn_context","payload":{"model":"gpt-6-sol"}}"#.utf8))
    let record = Data(#"{"timestamp":"2026-09-24T03:04:16.423Z","type":"token_usage_record","payload":{"response_id":"resp_1","usage":{"input_tokens":300000,"cached_input_tokens":250000,"cache_write_input_tokens":0,"output_tokens":1000,"reasoning_output_tokens":600,"total_tokens":301000}}}"#.utf8)
    let codexEvent = try codex.event(fromLine: record).unwrap("codex record parses")
    try expect(codexEvent.model == "gpt-6-sol" && codexEvent.key == "resp|resp_1", "codex model and key")
    try expect(codexEvent.uncachedInput == 50_000 && codexEvent.cacheRead == 250_000 && codexEvent.totalTokens == 301_000, "codex split matches total_tokens")
    let cost3 = try ModelPriceBook.cost(of: codexEvent).unwrap("sol priced")
    try expect(approx(cost3, usd((50_000, 4), (250_000, 0.4), (1_000, 15))), "long-context rates for >272K prompts")
    var shortPrompt = codexEvent
    shortPrompt.uncachedInput = 1_000
    shortPrompt.cacheRead = 9_000
    shortPrompt.promptTokens = 10_000
    let cost4 = try ModelPriceBook.cost(of: shortPrompt).unwrap("sol short")
    try expect(approx(cost4, usd((1_000, 2), (9_000, 0.2), (1_000, 10))), "standard rates below threshold")
    let tokenCount = Data(#"{"timestamp":"2026-09-24T03:04:16.440Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":301000},"last_token_usage":{"input_tokens":300000,"cached_input_tokens":250000,"output_tokens":1000}}}}"#.utf8)
    try expect(codex.event(fromLine: tokenCount) != nil, "legacy observation retained for ledger reconciliation; parser never suppresses a whole format")

    var legacy = CodexRolloutParser()
    _ = legacy.event(fromLine: Data(#"{"timestamp":"2026-09-24T01:00:00Z","type":"session_meta","payload":{"id":"old"}}"#.utf8))
    _ = legacy.event(fromLine: Data(#"{"timestamp":"2026-09-24T01:00:01Z","type":"turn_context","payload":{"model":"gpt-5-codex"}}"#.utf8))
    let legacyEvent = try legacy.event(fromLine: tokenCount).unwrap("legacy token_count fallback")
    try expect(legacyEvent.key.hasPrefix("legacy|old|") && legacyEvent.model == "gpt-5-codex", "legacy key from running total")
    try expect(ModelPriceBook.openAIPrice(for: "gpt-5-codex")?.standard.input == 1.25, "codex variant priced")

    // Speed changes affect every billed token category, independently of long context.
    var astra = shortPrompt
    astra.model = "gpt-6-astra"
    astra.cacheWrite = 100
    astra.promptTokens = 10_100
    astra.serviceTier = "default"
    let astraStandard = try ModelPriceBook.cost(of: astra).unwrap("astra standard")
    try expect(approx(astraStandard, usd((1_000, 10), (9_000, 1), (100, 12.5), (1_000, 50))), "astra standard covers input, cache read/write and output")
    for (tier, multiplier) in [("priority", 2.0), ("fast", 2.0), ("ultrafast", 6.0)] {
        astra.serviceTier = tier
        let amount = try ModelPriceBook.cost(of: astra).unwrap("astra speed \(tier)")
        try expect(approx(amount, astraStandard * multiplier), "astra \(tier) scales all token categories")
    }
    astra.serviceTier = "ultrafast"
    astra.uncachedInput = 50_000
    astra.cacheRead = 249_900
    astra.promptTokens = 300_000
    let astraLong = try ModelPriceBook.cost(of: astra).unwrap("astra ultrafast long")
    try expect(approx(astraLong, usd((50_000, 120), (249_900, 12), (100, 150), (1_000, 450))), "ultrafast long context combines published input/cache and output rates")
    astra.promptTokens = 272_000
    astra.cacheRead = 221_900
    let boundary = try ModelPriceBook.cost(of: astra).unwrap("astra ultrafast boundary")
    try expect(approx(boundary, usd((50_000, 60), (221_900, 6), (100, 75), (1_000, 300))), "exactly 272K is the short-context tier")
    astra.model = "gpt-6.1-sol"
    astra.serviceTier = "priority"
    let sol61 = try ModelPriceBook.cost(of: astra).unwrap("6.1 sol fast")
    try expect(approx(sol61, usd((50_000, 4), (221_900, 0.2), (100, 5), (1_000, 20))), "6.1 sol has its own cached-input price and fast rate")
    astra.serviceTier = "ultrafast"
    let sol61Ultra = try ModelPriceBook.cost(of: astra).unwrap("6.1 sol ultrafast")
    try expect(approx(sol61Ultra, usd((50_000, 12), (221_900, 0.6), (100, 15), (1_000, 60))), "6.1 sol Ultrafast prices every token category, including the 272K boundary")
    astra.serviceTier = "default"
    let sol61Standard = try ModelPriceBook.cost(of: astra).unwrap("6.1 sol standard")
    try expect(approx(sol61Standard * 2, sol61) && approx(sol61Standard * 6, sol61Ultra), "Sol 6.1 Standard/Fast/Ultrafast use 1x/2x/6x API rates, not subscription quota rates")
    astra.serviceTier = "ultrafast"
    astra.promptTokens += 1
    astra.uncachedInput += 1
    let sol61Long = try ModelPriceBook.cost(of: astra).unwrap("6.1 sol ultrafast long")
    try expect(approx(sol61Long, usd((50_001, 24), (221_900, 1.2), (100, 30), (1_000, 90))), "272001 input tokens switches the whole Sol 6.1 Ultrafast request to long-context rates")
    astra.model = "gpt-6-sol"
    try expect(ModelPriceBook.cost(of: astra) == nil, "Sol 6.1 Ultrafast does not invent an Ultrafast price for older Sol")
    astra.model = "gpt-6-astra"
    astra.serviceTier = "future-tier"
    try expect(ModelPriceBook.cost(of: astra) == nil, "explicit unknown tier stays unpriced")
    astra.serviceTier = nil
    try expect(ModelPriceBook.cost(of: astra) != nil, "missing tier has a marked standard-price estimate")
    var missingTier = TokenTally()
    missingTier.add(astra)
    try expect(missingTier.unknownTierRequests == 1 && missingTier.standardRequests == 0 && missingTier.isPriceEstimate, "missing speed is not classified as standard")
    var oldFast = shortPrompt
    oldFast.model = "gpt-5.5"
    oldFast.serviceTier = "fast"
    let oldFastPrice = try ModelPriceBook.cost(of: oldFast).unwrap("5.5 fast")
    try expect(approx(oldFastPrice, usd((1_000, 12.5), (9_000, 1.25), (1_000, 75))), "legacy fast multiplier is model-specific, not always 2x")

    // Preserve the turn's selected tier through mid-turn settings changes and late responses.
    var speedParser = CodexRolloutParser()
    func context(_ turn: String, _ model: String = "gpt-6-astra") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "turn_context", "payload": ["turn_id": turn, "model": model]])
    }
    func settings(_ tier: String?, _ model: String = "gpt-6-astra") throws -> Data {
        var config: [String: Any] = ["model": model]
        if let tier { config["service_tier"] = tier }
        return try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["type": "thread_settings_applied", "thread_settings": config]])
    }
    func response(_ turn: String, actualTier: String? = nil, model: String? = nil) throws -> Data {
        var payload: [String: Any] = ["response_id": UUID().uuidString, "turn_id": turn, "usage": ["input_tokens": 10_000, "cached_input_tokens": 9_000, "output_tokens": 1_000]]
        if let actualTier { payload["service_tier"] = actualTier }
        if let model { payload["model"] = model }
        return try JSONSerialization.data(withJSONObject: ["timestamp": "2026-09-24T03:04:16Z", "type": "token_usage_record", "payload": payload])
    }
    _ = speedParser.event(fromLine: try context("initial"))
    _ = speedParser.event(fromLine: try settings("ultrafast"))
    let initial = try speedParser.event(fromLine: try response("initial")).unwrap("initial request")
    try expect(initial.serviceTier == nil, "later settings must not retroactively label the initial request")
    _ = speedParser.event(fromLine: try context("ultra"))
    _ = speedParser.event(fromLine: try settings("priority"))
    let ultra = try speedParser.event(fromLine: try response("ultra")).unwrap("ultrafast request")
    try expect(ultra.serviceTier == "ultrafast" && ultra.serviceTierFromSettings, "in-flight turn keeps its selected ultrafast tier")
    _ = speedParser.event(fromLine: try context("fast"))
    let newFast = try speedParser.event(fromLine: try response("fast")).unwrap("fast request")
    try expect(newFast.serviceTier == "priority", "next turn gets the changed fast tier")
    let delivered = try speedParser.event(fromLine: try response("fast", actualTier: "default")).unwrap("downgraded response")
    try expect(delivered.serviceTier == "default" && !delivered.serviceTierFromSettings, "delivered standard tier overrides selected fast")
    let late = try speedParser.event(fromLine: try response("ultra")).unwrap("late response")
    try expect(late.serviceTier == "ultrafast", "late response uses its own turn, not the newest tier")
    let unknownTurn = try speedParser.event(fromLine: try response("unrecorded-turn")).unwrap("response without its turn context")
    try expect(unknownTurn.serviceTier == nil && !unknownTurn.serviceTierFromSettings, "an unrecorded turn cannot inherit another turn's Fast mode")
    let responseModelChanged = try speedParser.event(fromLine: try response("fast", model: "gpt-6.1-sol")).unwrap("response with a different model")
    try expect(responseModelChanged.model == "gpt-6.1-sol" && responseModelChanged.serviceTier == nil, "response model changes cannot inherit a different model's selected speed")
    _ = speedParser.event(fromLine: try context("changed-model", "gpt-6.1-sol"))
    let changedModel = try speedParser.event(fromLine: try response("changed-model")).unwrap("changed model")
    try expect(changedModel.serviceTier == nil, "old model's settings must not leak into a different model")
    _ = speedParser.event(fromLine: try settings(nil))
    _ = speedParser.event(fromLine: try context("missing-again"))
    let cleared = try speedParser.event(fromLine: try response("missing-again")).unwrap("cleared speed")
    try expect(cleared.serviceTier == nil, "snapshot without a speed clears the previous setting")
    for tier in ["default", "priority", "ultrafast"] {
        _ = speedParser.event(fromLine: try settings(tier, "gpt-6.1-sol"))
        _ = speedParser.event(fromLine: try context("sol-\(tier)", "gpt-6.1-sol"))
        let event = try speedParser.event(fromLine: try response("sol-\(tier)")).unwrap("Sol 6.1 recorded tier")
        try expect(event.serviceTier == tier && ModelPriceBook.cost(of: event) != nil, "Sol 6.1 \(tier) survives client-log parsing and is priced")
    }
    var effortParser = CodexRolloutParser()
    _ = effortParser.event(fromLine: Data(#"{"type":"turn_context","payload":{"turn_id":"effort","model":"gpt-6.1-sol","effort":"ultra"}}"#.utf8))
    let effortOnly = try effortParser.event(fromLine: try response("effort")).unwrap("reasoning effort only")
    try expect(effortOnly.serviceTier == nil, "Ultra reasoning effort is not evidence of Ultra Fast service")
    var tierTally = TokenTally()
    for event in [initial, ultra, newFast, delivered] { tierTally.add(event) }
    try expect(tierTally.standardRequests == 1 && tierTally.fastRequests == 1 && tierTally.ultrafastRequests == 1 && tierTally.unknownTierRequests == 1, "mode request counts stay separate")
    let merged = tierTally + missingTier
    try expect(merged.unknownTierRequests == 2 && merged.selectedTierRequests == 2, "merged daily totals retain speed uncertainty")

    // Cache hit / miss split.
    var split = TokenTally()
    split.add(claude)
    try expect(split.cacheMissTokens == 2 + 18_754, "misses are uncached input plus cache writes")
    let hitRate = try split.cacheHitRate.unwrap("hit rate")
    try expect(approx(hitRate, 36_208.0 / 54_964.0), "hit rate over all input")
    try expect(TokenTally().cacheHitRate == nil, "no input, no hit rate")
    var codexSplit = TokenTally()
    codexSplit.add(codexEvent)
    try expect(codexSplit.cacheMissTokens == 50_000 && codexSplit.cacheReadTokens == 250_000, "codex misses exclude cached input")
    try expect(TokenFormatting.percent(0.99176) == "99.2%", "percent one decimal")
    try expect(TokenFormatting.percent(0.99996) == ">99.9%", "near-100% not rounded up")
    try expect(TokenFormatting.percent(1) == "100.0%", "exact 100%")

    // Formatting.
    try expect(TokenFormatting.compactTokens(8_532) == "8,532", "small token counts grouped")
    try expect(TokenFormatting.compactTokens(1_234_567) == "123.5万", "wan with one decimal")
    try expect(TokenFormatting.compactTokens(120_000) == "12万", "trailing .0 trimmed")
    try expect(TokenFormatting.compactTokens(17_113_504) == "1711万", "whole wan above 1000万")
    try expect(TokenFormatting.compactTokens(170_089_787) == "1.70亿", "yi with two decimals")
    try expect(TokenFormatting.yuan(364.4378) == "¥364.44", "yuan rounding")
    try expect(TokenFormatting.yuan(12_345.6) == "¥12,345.60", "large yuan keeps cents and grouping")
    try expect(TokenFormatting.yuan(999.999) == "¥1,000.00", "carry into the next group retains cents")
    try expect(TokenFormatting.yuan(1_234_567.89) == "¥1,234,567.89", "million-yuan totals stay complete")
    try expect(TokenFormatting.yuan(0.004) == "<¥0.01", "tiny yuan")
    try expect(TokenFormatting.yuan(0) == "¥0", "zero yuan")

    // Exchange rate sources.
    let er = try ExchangeRate.decode(Data(#"{"result":"success","time_last_update_unix":1790208152,"rates":{"USD":1,"CNY":6.722655}}"#.utf8), source: "er").unwrap("open.er-api decodes")
    try expect(approx(er.usdToCNY, 6.722655) && er.asOf == "2026-09-24", "open.er-api rate and Beijing date")
    let frankfurter = try ExchangeRate.decode(Data(#"{"amount":1.0,"base":"USD","date":"2026-09-23","rates":{"CNY":6.7074}}"#.utf8), source: "ff").unwrap("frankfurter decodes")
    try expect(frankfurter.asOf == "2026-09-23", "frankfurter date")
    try expect(ExchangeRate.decode(Data(#"{"result":"error","rates":{"CNY":6.7}}"#.utf8), source: "x") == nil, "error payload rejected")
    try expect(ExchangeRate.decode(Data(#"{"rates":{"CNY":670}}"#.utf8), source: "x") == nil, "implausible rate rejected")

    try runGPT62PricingTests()
    try runGPT63PricingTests()
    try runModelBreakdownTests()
    try runScannerTests()
}

@MainActor
func runGPT62PricingTests() throws {
    let change = ISO8601DateFormatter().date(from: "2027-03-01T08:00:00Z")!
    for (model, factor) in [("gpt-6.2-sol", 1.0), ("gpt-6.2-astra-2026-11-17", 4.0)] {
        var event = UsageEvent(source: .codex, key: "pricing", timestamp: change.addingTimeInterval(-1), model: model)
        event.cacheRead = 170_000
        event.cacheWrite = 500
        event.cacheWriteLong = 1_500
        event.output = 1_000
        for prompt in [Int64(272_000), 272_001] {
            event.promptTokens = prompt
            event.uncachedInput = prompt - event.cacheRead - event.cacheWrite - event.cacheWriteLong
            // Independent Sol totals include the two cache-write durations. All five Astra rates are 4× Sol.
            let solUSD = prompt == 272_000
                ? usd((100_000, 2), (170_000, 0.1), (500, 2.5), (1_500, 5), (1_000, 10))
                : usd((100_001, 4), (170_000, 0.2), (500, 5), (1_500, 10), (1_000, 15))
            event.timestamp = change.addingTimeInterval(-1)
            for (tier, multiple) in [("default", 1.0), ("priority", 2.0), ("ultrafast", 3.0)] {
                event.serviceTier = tier
                let amount = try ModelPriceBook.cost(of: event).unwrap("\(model) \(tier)")
                try expect(approx(amount, solUSD * factor * multiple), "\(model) \(tier) at \(prompt) prompt tokens")
            }
            event.timestamp = change
            let full = try ModelPriceBook.cost(of: event).unwrap("\(model) Ultrafast after promotion")
            try expect(approx(full, solUSD * factor * 6), "\(model) Ultrafast changes at Pacific midnight")
        }
    }
}

@MainActor
func runGPT63PricingTests() throws {
    let model = "gpt-6.3-astra"
    let snapshot = "personal-openai/GPT-6.3-Astra-2026-12-11"
    var e = UsageEvent(source: .codex, key: "astra63", timestamp: Date(), model: snapshot)
    try expect(ModelPriceBook.openAIModelID(for: snapshot) == model && ModelPriceBook.provenance.rates[model] != nil,
               "Astra 6.3 router and version aliases use a distinct published price")
    e.cacheRead = 170_000; e.cacheWrite = 500; e.cacheWriteLong = 1_500; e.output = 1_000
    for prompt: Int64 in [272_000, 272_001] {
        e.promptTokens = prompt
        e.uncachedInput = prompt - 172_000
        let api = prompt == 272_000
            ? usd((100_000, 8), (170_000, 0.4), (500, 10), (1_500, 20), (1_000, 40))
            : usd((100_001, 16), (170_000, 0.8), (500, 20), (1_500, 40), (1_000, 60))
        let plan = usd((Double(prompt - e.cacheRead), 8), (170_000, 0.4), (1_000, 40))
        for (tier, factor) in [("default", 1.0), ("standard", 1.0), ("fast", 2.0), ("priority", 2.0)] {
            e.serviceTier = tier
            try expect(approx(ModelPriceBook.cost(of: e) ?? -1, api * factor)
                       && approx(ModelPriceBook.includedValue(of: e) ?? -1, plan * factor),
                       "Astra 6.3 \(tier) at \(prompt) separates API cache pricing from included usage")
        }
    }
    for tier in ["ultrafast", "unpublished-tier", "conflicting-tier"] {
        e.serviceTier = tier
        try expect(ModelPriceBook.cost(of: e) == nil && ModelPriceBook.includedValue(of: e) == nil,
                   "Astra 6.3 does not invent a published rate for \(tier)")
    }
}

@MainActor
func runModelBreakdownTests() throws {
    let now = ISO8601DateFormatter().date(from: "2026-11-18T03:00:00+08:00")!
    func request(_ model: String, _ tier: String) -> UsageEvent {
        var event = UsageEvent(source: .codex, key: UUID().uuidString, timestamp: now, model: model)
        event.uncachedInput = 1_000
        event.promptTokens = 1_000
        event.output = 10
        event.serviceTier = tier
        return event
    }

    var first = TokenTally(), second = TokenTally()
    first.add(request("gpt-6.2-sol", "default"))
    first.add(request("gpt-6.2-astra", "ultrafast"))
    second.add(request("gpt-6.2-sol-2026-11-17", "priority"))
    second.add(request("gpt-6.2-sol", "unpublished-tier"))
    second.add(request("new-model", "default"))
    second.add(request("", "default"))
    let all = first + second
    let groups = all.modelBreakdown
    let sol = try groups["gpt-6.2-sol"].unwrap("Sol subtotal")
    let astra = try groups["gpt-6.2-astra"].unwrap("Astra subtotal")
    try expect(sol.requests == 3 && sol.totalTokens == 3_030 && sol.unpricedTokens == 1_010
               && approx(sol.usd, 0.0063), "Sol combines snapshots and speed tiers while retaining its unpriced portion")
    try expect(astra.requests == 1 && astra.totalTokens == 1_010 && approx(astra.usd, 0.0252),
               "Astra retains its own Ultrafast price")
    try expect(groups.count == 4 && groups["new-model"]?.unpricedTokens == 1_010
               && groups[TokenTally.unattributedModelID]?.unpricedTokens == 1_010, "named unpriced models and missing model IDs remain distinct")
    for breakdown in [groups, all.serviceTiers] {
        let sum = breakdown.values.reduce(UsageSubtotal(), +)
        try expect(sum.requests == all.requests && sum.totalTokens == all.totalTokens
                   && sum.unpricedTokens == all.unpricedTokens && approx(sum.usd, all.usd),
                   "each independent breakdown reconciles to the same request and price totals")
    }
    let encoded = try JSONEncoder().encode(first)
    let decoded = try JSONDecoder().decode(TokenTally.self, from: encoded)
    try expect(decoded == first, "diagnostic snapshots retain model subtotals")
    var legacyJSON = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    legacyJSON.removeValue(forKey: "models")
    var legacy = try JSONDecoder().decode(TokenTally.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
    let unassigned = try legacy.modelBreakdown[TokenTally.unattributedModelID].unwrap("legacy subtotal")
    try expect(legacy.modelBreakdown.count == 1 && unassigned.totalTokens == first.totalTokens && approx(unassigned.usd, first.usd),
               "legacy totals without model details remain unattributed")
    let merged = legacy + first
    legacy.add(request("gpt-6.2-sol", "default"))
    try expect(merged.modelBreakdown[TokenTally.unattributedModelID] == unassigned
               && legacy.modelBreakdown[TokenTally.unattributedModelID] == unassigned
               && legacy.modelBreakdown["gpt-6.2-sol"]?.requests == 1,
               "merging or appending preserves both legacy and newly attributed requests")
}

@MainActor
func runScannerTests() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("codexquota-scan-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let claudeDir = root.appendingPathComponent("claude/project")
    let codexDir = root.appendingPathComponent("codex/2026/09/24")
    try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)

    let now = ISO8601DateFormatter().date(from: "2026-11-18T02:33:24+08:00")!
    let day = TokenFormatting.beijingDayInterval(containing: now)
    let stamp = ISO8601DateFormatter()
    stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let today = stamp.string(from: day.start.addingTimeInterval(5))
    let yesterday = stamp.string(from: day.start.addingTimeInterval(-5))

    func claudeLine(_ id: String, _ time: String, output: Int = 100) -> String {
        #"{"type":"assistant","requestId":"r\#(id)","timestamp":"\#(time)","message":{"id":"m\#(id)","model":"claude-sonnet-5","usage":{"input_tokens":1000,"cache_read_input_tokens":0,"output_tokens":\#(output)}}}"#
    }
    // Same reply twice (one line per content block), one from yesterday, and a forked copy in a second file.
    let claudeFile = claudeDir.appendingPathComponent("a.jsonl")
    try ([claudeLine("1", today), claudeLine("1", today), claudeLine("0", yesterday)].joined(separator: "\n") + "\n")
        .write(to: claudeFile, atomically: true, encoding: .utf8)
    try (claudeLine("1", today) + "\n").write(to: claudeDir.appendingPathComponent("fork.jsonl"), atomically: true, encoding: .utf8)
    try (claudeLine("9", today) + "\n").write(to: claudeDir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

    let codexFile = codexDir.appendingPathComponent("rollout.jsonl")
    let codexLines = [
        #"{"timestamp":"\#(yesterday)","type":"turn_context","payload":{"model":"gpt-6-luna"}}"#,
        #"{"timestamp":"\#(today)","type":"token_usage_record","payload":{"response_id":"a","usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":10,"total_tokens":1010}}}"#
    ]
    try (codexLines.joined(separator: "\n") + "\n").write(to: codexFile, atomically: true, encoding: .utf8)

    try expect(TokenUsageScanner.defaultRoots().count == 2 && TokenUsageScanner.defaultRoots().allSatisfy { $0.source == .codex }, "default scanner only reads Codex logs")
    let scanner = TokenUsageScanner(roots: [
        .init(source: .claude, directory: root.appendingPathComponent("claude")),
        .init(source: .codex, directory: root.appendingPathComponent("codex"))
    ], readChunkSize: 64)

    var usage = scanner.scan(now: now)
    try expect(usage.claude.requests == 1 && usage.claude.totalTokens == 1_100, "claude duplicates, forks and yesterday excluded")
    try expect(approx(usage.claude.usd, usd((1_000, 2), (100, 10))), "claude tally priced")
    try expect(usage.codex.requests == 1 && usage.codex.totalTokens == 1_010, "codex record counted with model from earlier line")
    try expect(approx(usage.codex.usd, usd((1_000, 0.1), (10, 0.5))), "codex luna priced")

    // Appends are picked up; an unfinished last line waits for its newline.
    let appender = try FileHandle(forWritingTo: claudeFile)
    try appender.seekToEnd()
    try appender.write(contentsOf: Data((claudeLine("2", today, output: 50) + "\n" + claudeLine("3", today)).utf8))
    usage = scanner.scan(now: now)
    try expect(usage.claude.requests == 2 && usage.claude.totalTokens == 1_100 + 1_050, "appended line counted, partial line deferred")
    try appender.write(contentsOf: Data("\n".utf8))
    try appender.close()
    usage = scanner.scan(now: now)
    try expect(usage.claude.requests == 3, "partial line counted once complete")
    usage = scanner.scan(now: now)
    try expect(usage.claude.requests == 3 && usage.codex.requests == 1, "rescans do not double count")

    // Next day: files last modified today are no longer today's usage.
    usage = scanner.scan(now: day.end.addingTimeInterval(60))
    try expect(usage.claude.requests == 0 && usage.codex.requests == 0 && usage.day != TokenFormatting.beijingDay(for: now), "new Beijing day starts from zero")

    // User rules fill unidentifiable tiers; they never rewrite an identified mode.
    let speedDir = root.appendingPathComponent("codex-speed")
    try fm.createDirectory(at: speedDir, withIntermediateDirectories: true)
    let speedLines = [
        #"{"type":"turn_context","payload":{"turn_id":"first","model":"gpt-6-astra"}}"#,
        #"{"timestamp":"\#(today)","type":"token_usage_record","payload":{"response_id":"speed-first","turn_id":"first","usage":{"input_tokens":1000,"output_tokens":10}}}"#,
        #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-6-astra","service_tier":"priority"}}}"#,
        #"{"type":"turn_context","payload":{"turn_id":"known","model":"gpt-6-astra"}}"#,
        #"{"timestamp":"\#(today)","type":"token_usage_record","payload":{"response_id":"speed-known","turn_id":"known","usage":{"input_tokens":1000,"output_tokens":10}}}"#,
        #"{"type":"turn_context","payload":{"turn_id":"astra62","model":"gpt-6.2-astra"}}"#,
        #"{"timestamp":"\#(today)","type":"token_usage_record","payload":{"response_id":"speed-astra62","turn_id":"astra62","usage":{"input_tokens":1000,"output_tokens":10}}}"#,
        #"{"type":"turn_context","payload":{"turn_id":"sol62","model":"gpt-6.2-sol"}}"#,
        #"{"timestamp":"\#(today)","type":"token_usage_record","payload":{"response_id":"speed-sol62","turn_id":"sol62","usage":{"input_tokens":1000,"output_tokens":10}}}"#,
        #"{"type":"turn_context","payload":{"turn_id":"sol","model":"gpt-6.1-sol"}}"#,
        #"{"timestamp":"\#(today)","type":"token_usage_record","payload":{"response_id":"speed-sol","turn_id":"sol","usage":{"input_tokens":1000,"output_tokens":10}}}"#,
        #"{"type":"turn_context","payload":{"turn_id":"older-sol","model":"gpt-6-sol"}}"#,
        #"{"timestamp":"\#(today)","type":"token_usage_record","payload":{"response_id":"speed-older-sol","turn_id":"older-sol","usage":{"input_tokens":1000,"output_tokens":10}}}"#
    ]
    try (speedLines.joined(separator: "\n") + "\n").write(to: speedDir.appendingPathComponent("speed.jsonl"), atomically: true, encoding: .utf8)
    let assumed = TokenUsageScanner(roots: [.init(source: .codex, directory: speedDir)], assumedCodexTiers: ["astra": "ultrafast", "sol": "priority"])
    let valued = assumed.scan(now: now).codex
    try expect(approx(valued.usd, 0.063 + 0.021 + 0.0252 + 0.0042 + 0.0126 + 0.0042), "missing 6.2 tiers use the saved family rules and each model's own rates")
    try expect(valued.unknownTierRequests == 5 && valued.assumedTierRequests == 5 && valued.fastRequests == 1, "assumed tiers remain separate from recorded tiers")
    try expect(valued.isPriceEstimate && !valued.hasIncompletePrice, "user-rule valuation remains an estimate, without missing pricing")
    try expect(valued.modelBreakdown["gpt-6.2-sol"]?.assumedRequests == 1
               && approx(valued.modelBreakdown["gpt-6.2-astra"]?.usd ?? -1, 0.0252),
               "model rows reuse the scanner's priced requests including missing-tier estimates")
    try expect(assumed.scan(now: now).codex == valued, "incremental scans don't reprice or duplicate assumptions")

    let solDir = root.appendingPathComponent("sol61-modes")
    try fm.createDirectory(at: solDir, withIntermediateDirectories: true)
    let solCases: [(String, String, String?)] = [
        ("standard", "gpt-6.1-sol", "default"), ("fast", "gpt-6.1-sol", "priority"),
        ("ultra", "gpt-6.1-sol", "ultrafast"), ("missing", "gpt-6.1-sol", nil),
        ("auto", "gpt-6.1-sol", "auto"), ("empty", "gpt-6.1-sol", ""),
        ("unknown", "gpt-6.1-sol", "future-tier"), ("snapshot", "gpt-6.1-sol-2026-10-08", nil)
    ]
    var solLines: [String] = []
    for (id, model, tier) in solCases {
        var payload: [String: Any] = ["turn_id": id, "model": model]
        if let tier { payload["service_tier"] = tier }
        let context = try JSONSerialization.data(withJSONObject: ["type": "turn_context", "payload": payload])
        solLines.append(String(decoding: context, as: UTF8.self))
        solLines.append(#"{"timestamp":"\#(today)","type":"token_usage_record","payload":{"response_id":"sol61-\#(id)","turn_id":"\#(id)","usage":{"input_tokens":1000,"output_tokens":10}}}"#)
    }
    try (solLines.joined(separator: "\n") + "\n").write(to: solDir.appendingPathComponent("modes.jsonl"), atomically: true, encoding: .utf8)
    let solScanner = TokenUsageScanner(roots: [.init(source: .codex, directory: solDir)], assumedCodexTiers: ["sol": "priority"])
    let solTally = solScanner.scan(now: now).codex
    try expect(approx(solTally.usd, 0.0021 + 0.0042 + 6 * 0.0126), "each recognized Sol 6.1 mode is priced as recorded; missing, auto, empty, unknown and dated-model tiers use Ultra Fast")
    try expect(solTally.standardRequests == 1 && solTally.fastRequests == 1 && solTally.ultrafastRequests == 1, "fallback never overwrites recognized Standard, Fast or Ultra Fast")
    try expect(solTally.unknownTierRequests == 5 && solTally.assumedTierRequests == 5 && solTally.selectedTierRequests == 3, "fallback requests stay distinguishable from known client-selected speeds")
    try expect(solTally.totalTokens == 8_080 && solTally.unpricedTokens == 0 && !solTally.hasIncompletePrice, "Sol 6.1 tokens are fully valued without changing usage totals")
    try expect(solScanner.scan(now: now).codex == solTally, "repeated Sol 6.1 scans do not double-count or reprice")
    let cleanInstall = TokenUsageScanner(roots: [.init(source: .codex, directory: solDir)])
    try expect(cleanInstall.scan(now: now).codex == solTally, "Ultra Fast fallback also applies without saved preferences")
    let customRule = TokenUsageScanner(roots: [.init(source: .codex, directory: solDir)], assumedCodexTiers: ["gpt-6.1-sol": "priority"])
    try expect(approx(customRule.scan(now: now).codex.usd, 0.0021 + 0.0042 + 0.0126 + 5 * 0.0042), "a future explicit model-specific preference may change fallback without overriding recorded modes")
    try expect(solTally.tier(.standard).totalTokens == 1010 && solTally.tier(.fast).totalTokens == 1010
               && solTally.tier(.ultrafast).totalTokens == 1010 && solTally.tier(.unknown).totalTokens == 5050,
               "estimated speeds do not add tokens to the recorded service-tier rows")
    try expect(solTally.tier(.unknown).assumedRequests == 5 && solTally.tier(.ultrafast).assumedRequests == 0,
               "price estimates for assumed modes belong to the unknown tier")
    try expect(solTally.serviceTiers.values.reduce(0) { $0 + $1.totalTokens } == solTally.totalTokens && approx(solTally.serviceTiers.values.reduce(0) { $0 + $1.usd }, solTally.usd), "speed rows reconcile exactly to tokens and API valuation")
    let twice = solTally + solTally
    try expect(twice.tier(.unknown).totalTokens == 10_100 && twice.tier(.unknown).assumedRequests == 10, "merged tallies retain unknown-tier estimates")

    let linkedRoot = root.appendingPathComponent("linked-sessions")
    let target = root.appendingPathComponent("T9-session-target")
    try fm.createDirectory(at: linkedRoot, withIntermediateDirectories: true)
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    try fm.copyItem(at: solDir.appendingPathComponent("modes.jsonl"), to: target.appendingPathComponent("rollout.jsonl"))
    try fm.createSymbolicLink(at: linkedRoot.appendingPathComponent("month"), withDestinationURL: target)
    try fm.createSymbolicLink(at: target.appendingPathComponent("cycle"), withDestinationURL: linkedRoot)
    let archiveLink = root.appendingPathComponent("archived-link")
    try fm.createSymbolicLink(at: archiveLink, withDestinationURL: target)
    let linkedScanner = TokenUsageScanner(roots: [.init(source: .codex, directory: linkedRoot), .init(source: .codex, directory: archiveLink)])
    let linked = linkedScanner.scan(now: now)
    try expect(linked.codex == solTally && linked.unreadablePaths.isEmpty, "migrated months and archive roots are followed once, with symlink cycles and duplicate paths protected")
    try expect(linkedScanner.scan(now: now).codex == solTally, "incremental linked-log scans do not double-count")
    let disconnected = root.appendingPathComponent("disconnected-disk")
    let unavailable = TokenUsageScanner(roots: [.init(source: .codex, directory: disconnected)]).scan(now: now)
    try expect(unavailable.unreadablePaths.count == 1 && !fm.fileExists(atPath: disconnected.path), "an unavailable external root is reported without creating a replacement")
}

@MainActor
func runAccountUsageTests() throws {
    let now = ISO8601DateFormatter().date(from: "2026-10-26T05:00:00Z")!
    let counts: [Int64] = [100_000_001, 200_000_002, 300_000_003, 400_000_004, 500_000_005, 600_000_006, 2_800_000_007]
    let buckets: [[String: Any]] = counts.enumerated().map { ["startDate": "2026-10-\(19 + $0.offset)", "tokens": $0.element] }
    let data = try JSONSerialization.data(withJSONObject: ["result": ["summary": ["lifetimeTokens": Int64(12_345_678_901)], "dailyUsageBuckets": buckets]])
    let official = try AccountTokenUsage.decodeResponse(data, now: now)
    let week = official.previousCalendarWeek(relativeTo: now)
    try expect(official.summary?.lifetimeTokens == 12_345_678_901 && official.latestDay == "2026-10-25", "official lifetime and publication coverage retain Int64 precision")
    try expect(week.startDay == "2026-10-19" && week.endDay == "2026-10-25" && week.tokens == 4_900_000_028 && week.complete, "previous calendar week matches the synthetic daily buckets, independently of the quota reset window")
    try expect(official.tokens(on: "2026-10-26") == nil, "unpublished official today is not shown as zero or derived from lifetime minus daily sums")
    let monday = ISO8601DateFormatter().date(from: "2026-10-25T17:00:00Z")!
    try expect(official.previousCalendarWeek(relativeTo: monday).startDay == "2026-10-19", "week boundaries use the user's Beijing calendar")
    let nullable = try AccountTokenUsage.decodeResponse(Data(#"{"result":{"summary":{"lifetimeTokens":null},"dailyUsageBuckets":null}}"#.utf8), now: now)
    try expect(nullable.summary?.lifetimeTokens == nil && nullable.previousCalendarWeek(relativeTo: now).tokens == nil, "missing official values stay unavailable")
    let partial = try AccountTokenUsage.decodeResponse(Data(#"{"result":{"dailyUsageBuckets":[{"startDate":"2026-10-19","tokens":100}]}}"#.utf8), now: now)
    try expect(partial.previousCalendarWeek(relativeTo: now).tokens == nil && !partial.previousCalendarWeek(relativeTo: now).complete, "partially published weeks are explicitly incomplete")
    for invalid in [
        #"{"result":{"dailyUsageBuckets":[{"startDate":"2026-10-19","tokens":-1}]}}"#,
        #"{"result":{"dailyUsageBuckets":[{"startDate":"2026-02-30","tokens":1}]}}"#,
        #"{"result":{"dailyUsageBuckets":[{"startDate":"2026-10-19","tokens":1},{"startDate":"2026-10-19","tokens":2}]}}"#,
        #"{"result":{"dailyUsageBuckets":[{"startDate":"2026-10-19","tokens":9223372036854775807},{"startDate":"2026-10-20","tokens":1}]}}"#
    ] {
        do {
            _ = try AccountTokenUsage.decodeResponse(Data(invalid.utf8))
            throw TestFailure.failed("invalid official buckets must be rejected")
        } catch RateLimitDecodeError.invalidEnvelope { checks += 1 }
    }
}

extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let value = self else { throw TestFailure.failed(message) }
        return value
    }
}

do {
    try runTests()
    try runClaudeUsageTests()
    try runTokenUsageTests()
    try runAccountUsageTests()
    try runLedgerTests()
    try runLocalBillingTests()
    try runAutoReviewBillingTests()
    try runOfficialPriceTests()
    try await runFanTests()
    print("PASS: \(checks) checks")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
