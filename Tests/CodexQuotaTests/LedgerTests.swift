import Foundation
import CoreGraphics
import CodexQuotaCore

@MainActor
func runLedgerTests() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let stamp = "2026-10-26T01:00:00Z"
    let now = ISO8601DateFormatter().date(from: stamp)!
    func vector(_ n: Int) -> [String: Any] { ["input_tokens": n, "cached_input_tokens": 0, "output_tokens": 0, "total_tokens": n] }
    func line(_ type: String, _ payload: [String: Any], time: String? = nil) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": time ?? stamp, "payload": payload], options: [.sortedKeys]), as: UTF8.self)
    }
    func meta(_ thread: String = "a", session: String = "execution", parent: String? = nil, time: String? = nil) throws -> String {
        var p: [String: Any] = ["id": thread, "session_id": session, "timestamp": time ?? stamp]
        if let parent { p["parent_thread_id"] = parent }
        return try line("session_meta", p, time: time)
    }
    func turn(_ id: String = "t", thread: String? = nil, tier: String? = "default", time: String? = nil) throws -> String {
        var p: [String: Any] = ["turn_id": id, "model": "gpt-6.1-sol"]
        if let thread { p["thread_id"] = thread }
        if let tier { p["service_tier"] = tier }
        return try line("turn_context", p, time: time)
    }
    func settings(_ tier: String, thread: String? = "a", time: String) throws -> String {
        var payload: [String: Any] = ["type": "thread_settings_applied",
            "thread_settings": ["model": "gpt-6.1-sol", "service_tier": tier]]
        if let thread { payload["thread_id"] = thread }
        return try line("event_msg", payload, time: time)
    }
    func record(_ id: String, n: Int = 100, total: Int? = nil, thread: String = "a", session: String = "execution", t: String = "t", time: String? = nil, tier: String? = nil) throws -> String {
        var p: [String: Any] = ["response_id": id, "thread_id": thread, "session_id": session, "turn_id": t, "usage": vector(n)]
        if let total { p["thread_token_usage"] = vector(total) }
        if let tier { p["service_tier"] = tier }
        return try line("token_usage_record", p, time: time)
    }
    func legacy(_ total: Int?, last: Int?, time: String? = nil) throws -> String {
        var info: [String: Any] = [:]
        if let total { info["total_token_usage"] = vector(total) }
        if let last { info["last_token_usage"] = vector(last) }
        return try line("event_msg", ["type": "token_count", "info": info], time: time)
    }
    func write(_ url: URL, _ lines: [String]) throws { try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8) }
    func append(_ url: URL, _ lines: [String]) throws {
        let file = try FileHandle(forWritingTo: url); defer { try? file.close() }
        try file.seekToEnd(); try file.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }
    func fixture(_ name: String) throws -> (URL, TokenUsageScanner) {
        let dir = root.appendingPathComponent(name); try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir.appendingPathComponent("rollout.jsonl"), TokenUsageScanner(roots: [.init(source: .codex, directory: dir, identityScope: name)], readChunkSize: 71))
    }
    do {
        let (file, scanner) = try fixture("turn-start-tier")
        let start = "2026-10-26T01:00:01.250Z"
        let next = "2026-10-26T01:00:02.250Z"
        try write(file, [meta(), settings("ultrafast", time: stamp), turn(tier: nil, time: start)])
        _ = scanner.scan(now: now) // The turn context is read before its settings line is appended.
        try append(file, [settings("priority", thread: "other", time: start), settings("default", time: start),
                          record("standard", n: 120, time: start)])
        let first = scanner.scan(now: now).codex
        try expect(first.tier(.standard).totalTokens == 120 && first.assumedTierRequests == 0,
                   "same-instant Standard takes precedence over earlier settings even across incremental scans")
        try append(file, [settings("priority", time: start), // Same timestamp, but usage has started.
                          record("still-standard", n: 130, time: start),
                          record("delivered-ultrafast", n: 140, time: start, tier: "ultrafast"),
                          turn("future", tier: nil, time: next), record("future-fast", n: 150, t: "future", time: next),
                          turn("explicit", time: next), settings("ultrafast", time: next),
                          record("explicit-standard", n: 160, t: "explicit", time: next)])
        let tally = scanner.scan(now: now).codex
        try expect(tally.tier(.standard).totalTokens == 410 && tally.tier(.fast).totalTokens == 150
                   && tally.tier(.ultrafast).totalTokens == 140 && tally.totalTokens == 700,
                   "a running turn keeps its settings, explicit tiers win, and subsequent turns get later settings")
    }
    for newFirst in [false, true] {
        let (file, scanner) = try fixture("mirror-\(newFirst)")
        let first = try newFirst ? record("r", total: 100) : legacy(100, last: 100)
        let second = try newFirst ? legacy(100, last: 100) : record("r", total: 100)
        try write(file, [meta(), turn(), first])
        try expect(scanner.scan(now: now).codex.totalTokens == 100, "first mirror contributes once")
        try append(file, [second])
        let result = scanner.scan(now: now)
        try expect(result.codex.totalTokens == 100 && result.codex.requests == 1 && result.health.mirrors == 1, "both mirror orders retract across incremental passes")
        try append(file, [legacy(150, last: 50)])
        try expect(scanner.scan(now: now).codex.totalTokens == 150, "independent legacy-only request in mixed file survives")
        try expect(scanner.scan(now: now, rebuild: true).codex == scanner.scan(now: now).codex, "rebuild and increment agree")
    }
    do {
        let (file, scanner) = try fixture("cross-file")
        try write(file, [meta(), turn(), legacy(100, last: 100)])
        _ = scanner.scan(now: now)
        try write(file.deletingLastPathComponent().appendingPathComponent("archive.jsonl"), [meta(), turn(), record("r", total: 100)])
        let result = scanner.scan(now: now)
        try expect(result.codex.totalTokens == 100 && result.health.mirrors == 1, "legacy/new mirrors reconcile across files")
    }
    do {
        let (file, scanner) = try fixture("cumulative")
        try write(file, [meta(), turn(), legacy(100, last: nil), legacy(100, last: 100), legacy(200, last: nil)])
        let result = scanner.scan(now: now)
        try expect(result.codex.totalTokens == 200 && result.health.duplicates == 1, "fresh same-day cumulative 100 to 200 equals 200, unchanged counter adds nothing")
        try expect(result.codex.unpricedTokens == 200, "cumulative-only aggregates do not invent single-request context/tier prices")
        try append(file, [legacy(100, last: 100)])
        let reset = scanner.scan(now: now)
        try expect(reset.codex.totalTokens == 300 && reset.health.parser.resets == 1, "counter reset does not reuse an earlier total identity")
    }
    do {
        let (file, scanner) = try fixture("midnight")
        let before = "2026-10-25T15:59:00Z"
        try write(file, [meta(time: before), turn(), legacy(100, last: 100, time: before), legacy(200, last: 100)])
        try expect(scanner.scan(now: now).codex.totalTokens == 100, "last usage after midnight retains known baseline")
        try write(file, [meta(time: before), turn(), legacy(100, last: nil, time: before), legacy(200, last: nil)])
        let uncertain = scanner.scan(now: now)
        try expect(uncertain.codex.totalTokens == 0 && uncertain.health.parser.unallocatedTokens == 100, "cumulative-only cross-date growth is unallocated")
        try write(file, [turn(), legacy(200, last: nil)])
        try expect(scanner.scan(now: now).health.parser.unallocatedTokens == 200, "unknown start does not assume zero baseline")
    }
    do {
        let (file, scanner) = try fixture("independent")
        try write(file, [meta(), turn(), record("one"), record("two")])
        try expect(scanner.scan(now: now).codex.totalTokens == 200, "identical time/model/tokens with distinct response IDs both count")
        try append(file, [record("one", n: 110)])
        let conflicting = scanner.scan(now: now)
        try expect(conflicting.codex.totalTokens == 100 && conflicting.health.conflicts > 0, "conflicting same response is isolated, not arbitrarily selected")
        try write(file, [meta(), turn(), legacy(nil, last: 100), legacy(nil, last: 100)])
        try expect(scanner.scan(now: now).health.ambiguousEvents == 2, "identity-free identical legacy rows remain ambiguous")
    }
    do {
        let (file, scanner) = try fixture("child")
        try write(file, [meta("child", parent: "parent"), meta("parent"), turn(), record("parent-r", thread: "parent"), turn("child-t", thread: "child"), record("child-r", thread: "child", t: "child-t")])
        let result = scanner.scan(now: now)
        try expect(result.codex.totalTokens == 100 && result.health.parser.copiedEvents == 1, "copied parent records excluded, owned child response preserved")
        try write(file, [meta("child", parent: "parent"), turn(), legacy(100, last: 0), legacy(200, last: 100)])
        try expect(scanner.scan(now: now).codex.totalTokens == 100, "explicit inherited baseline excluded, true child increment retained")
    }
    do {
        let (file, scanner) = try fixture("fork-settings-owner")
        let prefix = try [meta("child", parent: "parent"), meta("parent"), turn("copied", tier: nil)]
        try write(file, prefix + [settings("default", thread: "child", time: stamp)])
        _ = scanner.scan(now: now)
        let next = "2026-10-26T01:00:02.000Z"
        try append(file, [settings("ultrafast", thread: "parent", time: stamp),
                          settings("priority", thread: "sibling", time: stamp),
                          record("copy", thread: "parent", t: "copied"), legacy(80, last: 80),
                          turn("local", tier: nil, time: next), record("owned", n: 120, thread: "child", t: "local", time: next),
                          record("delivered", n: 50, thread: "child", t: "local", time: next, tier: "priority")])
        let result = scanner.scan(now: now)
        try expect(result.codex.tier(.standard).totalTokens == 120 && result.codex.tier(.fast).totalTokens == 50
                   && result.codex.unknownTierRequests == 0 && result.codex.selectedTierRequests == 1,
                   "a child-scoped setting during parent replay reaches the next turn, while a response tier takes priority")
        try expect(result.codex.totalTokens == 170 && result.health.parser.copiedEvents == 1
                   && result.health.parser.unallocatedEvents == 1,
                   "child settings alone do not claim copied or ownerless prefix usage")

        try write(file, prefix + [settings("priority", thread: "parent", time: stamp),
            settings("priority", thread: nil, time: stamp), turn("fresh", thread: "child", tier: nil, time: next),
            record("no-local-speed", thread: "child", t: "fresh", time: next)])
        let missing = scanner.scan(now: now).codex
        try expect(missing.tier(.unknown).totalTokens == 100 && missing.fastRequests == 0,
                   "a child without speed evidence cannot inherit either a tagged or untagged setting from the copied parent")
    }
    do {
        let (file, scanner) = try fixture("replacement")
        try write(file, [meta(), turn(), record("one", n: 100)])
        _ = scanner.scan(now: now)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        try expect(scanner.scan(now: now).codex.totalTokens == 100, "mtime is not event-date eligibility")
        try write(file, [meta(), turn(), record("two", n: 200)])
        try expect(scanner.scan(now: now).codex.totalTokens == 200, "same-length replacement retracts old request")
        try write(file, [meta(), turn(), record("longer-id", n: 300), record("another", n: 100)])
        try expect(scanner.scan(now: now).codex.totalTokens == 400, "longer replacement rebuilds instead of seeking old offset")
        try write(file, [meta(), turn(), record("r", n: 50)])
        try expect(scanner.scan(now: now).codex.totalTokens == 50, "truncation retracts old contributions")
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd()
        try handle.write(contentsOf: Data(record("partial", n: 25).utf8))
        try expect(scanner.scan(now: now).codex.totalTokens == 50, "unfinished JSON line does not count")
        try handle.write(contentsOf: Data("\n".utf8)); try handle.close()
        try expect(scanner.scan(now: now).codex.totalTokens == 75, "completed appended line counts once")
        try fm.copyItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("archive.jsonl"))
        try expect(scanner.scan(now: now).codex.totalTokens == 75, "active/archive plain copies count once")
        try Data([0x28, 0xB5, 0x2F, 0xFD]).write(to: file.deletingLastPathComponent().appendingPathComponent("other.jsonl.zst"))
        try expect(scanner.scan(now: now).health.compressedUnsupported == 1, "compressed coverage gap is explicit")
    }
    do {
        let home = root.appendingPathComponent("live-poll")
        let sessions = home.appendingPathComponent("sessions")
        let today = sessions.appendingPathComponent("2026/10/26")
        let older = sessions.appendingPathComponent("2026/10/10")
        let archive = home.appendingPathComponent("archive-target")
        let alias = home.appendingPathComponent("archived_sessions")
        for dir in [today, older, archive] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: archive)
        let roots = TokenUsageScanner.defaultRoots(codexHome: home)
        let full = TokenUsageScanner(roots: roots), live = TokenUsageScanner(roots: roots)
        let cataloger = TokenUsageScanner(roots: roots)
        let active = today.appendingPathComponent("active.jsonl")
        let resumed = older.appendingPathComponent("resumed.jsonl")
        let backdated = archive.appendingPathComponent("backdated.jsonl")
        let conflict = archive.appendingPathComponent("cross-day-conflict.jsonl")
        let before = "2026-10-25T15:59:00Z"
        try write(active, [meta(), turn(), record("live", n: 100), record("conflict", n: 40)])
        try write(resumed, [meta("b", time: before), record("old", n: 600, thread: "b", time: before),
                            record("resumed", n: 25, thread: "b")])
        try write(backdated, [meta("c"), record("backdated", n: 30, thread: "c")])
        try write(conflict, [meta(time: before), record("conflict", n: 40, time: before)])
        for file in [backdated, conflict] {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        }
        let early = live.scanLive(now: now)
        try expect(early.codex.totalTokens == 140 && early.health.historyCheckedAt == nil && early.health.status == .partial,
                   "today publishes before the archive has even been enumerated")
        let recent = cataloger.recentFiles(now: now)
        try expect(live.scanLive(now: now, recent: recent).codex.totalTokens == 165,
                   "resumed chats in old date directories contribute before the full audit")
        let audit = full.scan(now: now)
        let index = full.historyIndex(for: audit, now: now)
        let joined = live.scanLive(now: now, recent: recent, history: index)
        try expect(joined.codex == audit.codex && joined.codex.totalTokens == 155 && joined.health.historyCheckedAt == audit.scannedAt,
                   "backdated events and cross-day conflicting responses reconcile across linked archives")
        try append(active, [record("after-audit", n: 55)])
        let updated = live.scanLive(now: now, recent: recent, history: index)
        try expect(updated.codex.totalTokens == 210 && updated.codex == full.scan(now: now).codex,
                   "an older audit cannot roll back a new live append or double-count it")
        try fm.removeItem(at: resumed)
        try expect(live.scanLive(now: now, recent: recent, history: index).codex.totalTokens == 185,
                   "a deleted live file retracts even with a stale inventory")
        let tomorrow = now.addingTimeInterval(86400)
        let rollover = live.scanLive(now: tomorrow, recent: recent, history: index)
        try expect(rollover.day != updated.day && rollover.codex.totalTokens == 0 && rollover.health.historyCheckedAt == nil,
                   "a new Beijing day rejects the previous day's inventory and completed audit")
    }
    do {
        let (file, scanner) = try fixture("live-rollover")
        try write(file, [meta(), turn(), record("one")])
        let first = scanner.scanLive(now: now)
        try write(file, [meta(), turn(), record("two", n: 200)])
        _ = scanner.scan(now: now, rebuild: true)
        let replaced = scanner.scanLive(now: now)
        try expect(first.codex.totalTokens == 100 && replaced.codex.totalTokens == 200,
                   "an intervening rebuild replaces the live evidence at the same path")
        try expect(scanner.scanLive(now: now.addingTimeInterval(86_400)).codex.totalTokens == 0,
                   "unchanged paths and signatures do not carry a live tally into another Beijing day")
        try fm.removeItem(at: file)
        try expect(scanner.scanLive(now: now).codex.totalTokens == 0, "a missing candidate retracts its live contribution")
    }
    do {
        let (a, _) = try fixture("scope-a"), (b, _) = try fixture("scope-b")
        for file in [a, b] {
            try write(file, [meta(), turn(), record("same")])
            try fm.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        func inventory(_ secondScope: String) -> TokenUsageScanner.LiveFiles {
            TokenUsageScanner(roots: [
                .init(source: .codex, directory: a.deletingLastPathComponent(), identityScope: "home"),
                .init(source: .codex, directory: b.deletingLastPathComponent(), identityScope: secondScope)
            ]).recentFiles(now: now)
        }
        let live = TokenUsageScanner(roots: [])
        let same = live.scanLive(now: now, recent: inventory("home"))
        let split = live.scanLive(now: now, recent: inventory("other"))
        try expect(same.codex.requests == 1 && split.codex.requests == 2,
                   "identical files assigned to different identity scopes no longer share a response")
    }
    do {
        let (file, scanner) = try fixture("invalid")
        try write(file, [meta(), turn(), "{\"type\":\"token_usage_record\",", legacy(100, last: 100)])
        let result = scanner.scan(now: now)
        try expect(result.codex.totalTokens == 100 && result.health.parser.parseFailures == 1, "bad new record cannot suppress valid legacy data")
        try write(file, [meta(), turn(), record("conflict", session: "other")])
        try expect(scanner.scan(now: now).health.conflicts == 1, "execution session conflicts are distinct from thread identity")
    }
    do {
        let (file, _) = try fixture("disk-cache")
        let cache = root.appendingPathComponent("cache")
        let roots: [TokenUsageScanner.Root] = [.init(source: .codex, directory: file.deletingLastPathComponent())]
        try write(file, [meta(), turn(), record("one", n: 100)])
        let first = TokenUsageScanner(roots: roots, cacheDirectory: cache).scan(now: now)
        let secondScanner = TokenUsageScanner(roots: roots, cacheDirectory: cache)
        let second = secondScanner.scan(now: now)
        try expect(second.codex == first.codex && second.health.cachedFilesLoaded == 1, "persistent metadata cache reuses an unchanged verified file")
        try append(file, [record("two", n: 200)])
        let appended = secondScanner.scan(now: now)
        try expect(appended.codex.totalTokens == 300, "loaded cache rehydrates hash state before append")
        let rebuilt = secondScanner.scan(now: now, rebuild: true)
        try expect(rebuilt.codex == appended.codex && rebuilt.health.cachedFilesLoaded == 0 && rebuilt.health.fullRebuild, "controlled rebuild bypasses persistent cache")
        let cacheFile = try fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).first!
        var cached = try JSONSerialization.jsonObject(with: Data(contentsOf: cacheFile)) as! [String: Any]
        cached["version"] = "old-parser"
        try JSONSerialization.data(withJSONObject: cached).write(to: cacheFile)
        let migrated = TokenUsageScanner(roots: roots, cacheDirectory: cache).scan(now: now)
        try expect(migrated.codex == appended.codex && migrated.health.cachedFilesLoaded == 0, "parser-version mismatch invalidates the cache")
        let padding = try line("response_item", ["text": String(repeating: "x", count: 10000)])
        try write(file, [meta(), turn(), padding, record("mid", n: 100), padding])
        let before = secondScanner.scan(now: now)
        let attributes = try fm.attributesOfItem(atPath: file.path)
        try write(file, [meta(), turn(), padding, record("mid", n: 200), padding])
        try fm.setAttributes([.modificationDate: attributes[.modificationDate]!], ofItemAtPath: file.path)
        let after = secondScanner.scan(now: now)
        try expect(before.codex.totalTokens == 100 && after.codex.totalTokens == 200, "middle replacement with same size/mtime and unchanged edge anchors is caught by ctime and prefix hash")
    }
    for newFirst in [false, true] {
        let (file, scanner) = try fixture("reset-mirror-\(newFirst)")
        try write(file, [meta(), turn(), legacy(200, last: 200)])
        _ = scanner.scan(now: now)
        let pair = try newFirst ? [record("reset-response", total: 100), legacy(100, last: 100)]
            : [legacy(100, last: 100), record("reset-response", total: 100)]
        try append(file, pair)
        let result = scanner.scan(now: now)
        try expect(result.codex.totalTokens == 300 && result.health.mirrors == 1, "counter-reset mirror matches in both orders")
    }
    do {
        let (file, scanner) = try fixture("child-independent")
        try write(file, [meta("child", parent: "parent"), turn(), legacy(100, last: 100)])
        try expect(scanner.scan(now: now).codex.totalTokens == 100, "parent lineage alone does not suppress independent child counters")
        var usage = vector(1000); usage["cached_input_tokens"] = 500; usage["cache_write_input_tokens"] = 100
        func priced(_ ttl: String?) throws -> UsageEvent {
            var p = CodexRolloutParser()
            _ = p.event(fromLine: Data(try meta().utf8)); _ = p.event(fromLine: Data(try turn().utf8))
            var u = usage
            if let ttl { u["cache_write_ttl"] = ttl }
            return try p.event(fromLine: Data(line("token_usage_record", ["response_id": "priced", "usage": u]).utf8)).unwrap("cache TTL fixture")
        }
        let short = try priced("30m"), long = try priced("12h"), missing = try priced(nil)
        try expect(short.uncachedInput == 400 && short.cacheRead == 500 && short.cacheWrite == 100 && short.totalTokens == 1000, "OpenAI cache split uses mutually exclusive inputs")
        try expect(long.cacheWriteLong == 100 && long.cacheWrite == 0 && long.totalTokens == 1000, "12-hour writes retain token total")
        try expect(abs((ModelPriceBook.cost(of: long) ?? 0) - (ModelPriceBook.cost(of: short) ?? 0) - 0.00025) < 0.0000001, "12h and 30m write rates priced separately")
        try expect(missing.cacheWriteTTLUnknown && ModelPriceBook.cost(of: missing) == ModelPriceBook.cost(of: short),
                   "unknown write lifetime uses the published 30m estimate and retains the uncertainty flag")
        try expect(ModelPriceBook.openAIPrice(for: "gpt-5")?.standard.cacheWrite == nil, "unpublished cache-write prices are not invented")
    }
    do {
        let (file, scanner) = try fixture("partial-identity")
        try write(file, [meta(), turn(), record("same", total: 100)])
        let other = file.deletingLastPathComponent().appendingPathComponent("partial.jsonl")
        try write(other, [turn(), line("token_usage_record", ["response_id": "same", "usage": vector(100)])])
        let value = scanner.scan(now: now)
        try expect(value.codex.totalTokens == 100 && value.health.parser.ownershipUnverified > 0, "partial copy can join the unique proven response owner without requiring optional IDs")
    }
    do {
        let (file, scanner) = try fixture("cumulative-pages")
        try write(file, [meta(), turn(), legacy(100, last: nil)])
        try write(file.deletingLastPathComponent().appendingPathComponent("page-2.jsonl"), [meta(), turn(), legacy(200, last: nil)])
        let value = scanner.scan(now: now)
        try expect(value.codex.totalTokens == 0 && value.health.ambiguousEvents == 2, "overlapping cumulative-only pages are unallocated instead of double counted")
        try write(file, [meta(), turn(), record("compaction"), line("compacted", ["compaction_response_id": "compaction"]), record("compaction")])
        try fm.removeItem(at: file.deletingLastPathComponent().appendingPathComponent("page-2.jsonl"))
        try expect(scanner.scan(now: now).codex.totalTokens == 100, "compaction plus repeated real response contributes once")
        try write(file, [line("compacted", [:])])
        try expect(scanner.scan(now: now).codex.totalTokens == 0, "compaction marker alone cannot invent usage")
    }
    try expect(CodexConfiguration.home(environment: ["CODEX_HOME": "/tmp/custom-home"], userHome: URL(fileURLWithPath: "/tmp/user")).path == "/tmp/custom-home", "shared CODEX_HOME resolution")
    let missing = try AccountTokenUsage.decodeResponse(Data(#"{"result":{}}"#.utf8))
    let null = try AccountTokenUsage.decodeResponse(Data(#"{"result":{"summary":null,"dailyUsageBuckets":null}}"#.utf8))
    let empty = try AccountTokenUsage.decodeResponse(Data(#"{"result":{"dailyUsageBuckets":[]}}"#.utf8))
    let zero = try AccountTokenUsage.decodeResponse(Data(#"{"result":{"dailyUsageBuckets":[{"startDate":"2026-10-26","tokens":0}]}}"#.utf8))
    try expect(missing.bucketsPresence == .missing && null.bucketsPresence == .null && empty.bucketsPresence == .value && empty.dailyUsageBuckets?.count == 0, "missing/null/empty remain distinct")
    try expect(zero.tokens(on: "2026-10-26") == 0 && zero.tokens(on: "2026-10-25") == nil, "measured zero distinct from missing day")
    try expect(UsageFetchState.failure(code: -32601, message: nil) == .methodUnsupported
        && UsageFetchState.failure(code: -32600, message: "chatgpt authentication required") == .authenticationUnsupported
        && UsageFetchState.failure(code: nil, message: "403 forbidden") == .permissionDenied
        && UsageFetchState.failure(code: nil, message: "fetch timed out") == .timedOut, "typed official failures")
    let a = try OfficialAccountRead.decodeResponse(Data(#"{"result":{"account":{"type":"chatgpt","email":"fixture@example.invalid","planType":"pro"},"workspaceRouting":null}}"#.utf8))
    try expect(a.routingFingerprint == nil, "email alone never verifies identity")
}
