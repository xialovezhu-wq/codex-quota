import Foundation

/// Small replaceable observation ledger, inspired by the pinned CodexBar request-identity design.
/// No time/size-nearness heuristic establishes request identity.
struct UsageVector: Codable, Equatable, Hashable, Sendable {
    var input: Int64 = 0
    var cached: Int64 = 0
    var writes: Int64 = 0
    var longWrites: Int64 = 0
    var output: Int64 = 0
    var total: Int64 { input + output }
    var key: String { "\(input),\(cached),\(writes),\(longWrites),\(output)" }

    init?(_ object: [String: Any]?) {
        guard var object, object["input_tokens"] != nil, object["output_tokens"] != nil else { return nil }
        if let details = object["input_tokens_details"] as? [String: Any] {
            for (flat, nested) in [("cached_input_tokens", "cached_tokens"), ("cache_write_input_tokens", "cache_write_tokens")] {
                if object[flat] == nil { object[flat] = details[nested] }
            }
            if let split = details["cache_write_tokens_details"] as? [String: Any], split["ttl_12h_tokens"] != nil {
                object["cache_write_12h_input_tokens"] = split["ttl_12h_tokens"]
                object["cache_write_30m_input_tokens"] = split["ttl_30m_tokens"]
            }
        }
        func value(_ name: String) -> Int64? {
            guard let raw = object[name] else { return 0 }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let integer = Int64(number.stringValue), integer >= 0 else { return nil }
            return integer
        }
        guard let input = value("input_tokens"), let output = value("output_tokens"),
              let cached = value("cached_input_tokens"), let writes = value("cache_write_input_tokens"),
              let long = value("cache_write_12h_input_tokens"),
              !input.addingReportingOverflow(output).overflow,
              !cached.addingReportingOverflow(writes).overflow, cached + writes <= input,
              long <= writes else { return nil }
        if object["cache_write_30m_input_tokens"] != nil, value("cache_write_30m_input_tokens") != writes - long { return nil }
        if object["total_tokens"] != nil {
            guard value("total_tokens") == input + output else { return nil }
        }
        if let reasoning = value("reasoning_output_tokens"), reasoning > output { return nil }
        self.input = input; self.output = output; self.cached = cached
        self.writes = writes - long; self.longWrites = long
    }

    private init(input: Int64, cached: Int64, writes: Int64, longWrites: Int64, output: Int64) {
        self.input = input; self.cached = cached; self.writes = writes; self.longWrites = longWrites; self.output = output
    }

    func difference(from old: Self) -> Self? {
        guard input >= old.input, cached >= old.cached, writes >= old.writes,
              longWrites >= old.longWrites, output >= old.output else { return nil }
        let d = Self(input: input - old.input, cached: cached - old.cached, writes: writes - old.writes,
                     longWrites: longWrites - old.longWrites, output: output - old.output)
        guard d.cached + d.writes + d.longWrites <= d.input else { return nil }
        return d
    }
}

import CoreFoundation

struct CodexUsageObservation: Codable, Sendable {
    var event: UsageEvent
    var thread: String?
    var session: String?
    var turn: String?
    var response: String?
    var counter: String?
    var turnCounter: String?
    var epoch: Int
    var ambiguousIdentity: Bool = false
    var billingRoute: BillingRoute?
    var routerRequestID: String?
}

public struct ParserHealth: Codable, Equatable, Sendable {
    public var parseFailures = 0
    public var unknownSchemas = 0
    public var ownershipUnverified = 0
    public var copiedEvents = 0
    public var repeatedCounters = 0
    public var resets = 0
    public var unallocatedEvents = 0
    public var unallocatedTokens: Int64 = 0
    public var conflicts = 0
    mutating func merge(_ other: Self) {
        parseFailures += other.parseFailures; unknownSchemas += other.unknownSchemas
        ownershipUnverified += other.ownershipUnverified; copiedEvents += other.copiedEvents
        repeatedCounters += other.repeatedCounters; resets += other.resets
        unallocatedEvents += other.unallocatedEvents
        let sum = unallocatedTokens.addingReportingOverflow(other.unallocatedTokens)
        unallocatedTokens = sum.overflow ? Int64.max : sum.partialValue
        conflicts += other.conflicts
    }
}

/// Streaming syntax/context parser. Consumers aggregate `observations` through CodexRequestLedger,
/// not the convenience return value: a late response may replace an earlier legacy observation.
public struct CodexRolloutParser: Codable, Sendable {
    public private(set) var model: String?
    public private(set) var health = ParserHealth()
    public private(set) var recognizedRecords = 0
    var observations: [CodexUsageObservation] = []
    private struct TurnPricing: Codable, Sendable { var model: String?; var tier: String? }
    private var settings = TurnPricing()
    private var current = TurnPricing()
    private var prices: [String: TurnPricing] = [:]
    private var turn: String?
    private var pendingTurnSettingsTimestamp: String?
    private var leafThread: String?
    private var execution: String?
    private var contextThread: String?
    private var createdAt: Date?
    private(set) var inherited = false
    private var hasParent = false
    private var ownedSuffix = false
    private var previous: UsageVector?
    private var previousScalar: Int64?
    private var previousTime: Date?
    private var epoch = 0
    private var ordinal = 0

    public init() {}

    public mutating func event(fromLine line: Data) -> UsageEvent? {
        guard line.contains(Needle.tokenUsageRecord) || line.contains(Needle.tokenCount)
            || line.contains(Needle.sessionMeta) || line.contains(Needle.turnContext)
            || line.contains(Needle.threadSettingsApplied) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["type"] as? String, let payload = object["payload"] as? [String: Any] else {
            health.parseFailures += 1; return nil
        }
        if ["session_meta", "turn_context", "token_usage_record", "event_msg"].contains(type) { recognizedRecords += 1 }
        if type == "session_meta" {
            pendingTurnSettingsTimestamp = nil
            let id = nonempty(payload["id"])
            if leafThread == nil {
                leafThread = id
                execution = nonempty(payload["session_id"]) // execution/root session is NOT the leaf thread ID
                createdAt = nonempty(payload["timestamp"]).flatMap(UsageTimestamp.parse)
                let source = payload["source"] as? [String: Any]
                let subagent = source?["subagent"] as? [String: Any]
                let spawn = subagent?["thread_spawn"] as? [String: Any]
                hasParent = payload["parent_thread_id"] != nil || spawn?["parent_thread_id"] != nil
                // Lineage alone does not imply copied counters. Fork/prefix metadata does.
                inherited = payload["forked_from_id"] != nil || payload["history_base"] != nil
            } else if id != leafThread { inherited = true; ownedSuffix = false }
            contextThread = id
            return nil
        }
        if type == "turn_context" {
            turn = nonempty(payload["turn_id"])
            let owner = nonempty(payload["thread_id"])
            if let owner, owner == leafThread {
                contextThread = owner; ownedSuffix = true
            }
            model = nonempty(payload["model"])
            let hasTurnTier = payload.keys.contains("service_tier")
            let selected = hasTurnTier ? payload["service_tier"] as? String
                : settings.model == nil || settings.model == model ? settings.tier : nil
            current = TurnPricing(model: model, tier: selected)
            if let turn { prices[turn] = current }
            pendingTurnSettingsTimestamp = nil
            if !hasTurnTier, owner == nil || owner == contextThread {
                pendingTurnSettingsTimestamp = nonempty(object["timestamp"])
            }
            return nil
        }
        if type == "event_msg", payload["type"] as? String == "thread_settings_applied" {
            guard let values = payload["thread_settings"] as? [String: Any] else { return nil }
            let owner = nonempty(payload["thread_id"])
            // A fork can emit its own settings after replaying the parent's session_meta and
            // before its first local turn. Only the file's own thread may set its speed.
            // Keep the replay cursor in place: settings alone do not establish ownership of usage.
            let settingsThread = owner ?? contextThread
            if let settingsThread, let leafThread, settingsThread != leafThread { return nil }
            let settingsTurn = nonempty(payload["turn_id"])
            if values.keys.contains("model") { settings.model = nonempty(values["model"]) }
            settings.tier = values["service_tier"] as? String
            // Codex can write the turn-start snapshot after turn_context at the same timestamp.
            // A later settings change applies to future turns only.
            if let timestamp = pendingTurnSettingsTimestamp, timestamp == nonempty(object["timestamp"]),
               let owner, owner == contextThread, let turn, settingsTurn == nil || settingsTurn == turn,
               let turnModel = current.model, turnModel == nonempty(values["model"]) {
                current.tier = settings.tier
                prices[turn] = current
            }
            pendingTurnSettingsTimestamp = nil
            return nil
        }
        guard type == "token_usage_record" || (type == "event_msg" && payload["type"] as? String == "token_count") else { return nil }
        pendingTurnSettingsTimestamp = nil
        ordinal += 1
        guard let time = nonempty(object["timestamp"]).flatMap(UsageTimestamp.parse) else {
            health.unallocatedEvents += 1; return nil
        }
        if type == "token_usage_record" {
            guard let id = nonempty(payload["response_id"]), let vector = UsageVector(payload["usage"] as? [String: Any]) else {
                health.unknownSchemas += 1; return nil
            }
            let owner = nonempty(payload["thread_id"])
            let session = nonempty(payload["session_id"])
            if let owner, let leafThread, owner != leafThread {
                if inherited { health.copiedEvents += 1 } else { health.conflicts += 1 }
                return nil
            }
            if let execution, let session, execution != session { health.conflicts += 1; return nil }
            if owner == nil || leafThread == nil || execution == nil || session == nil { health.ownershipUnverified += 1 }
            if inherited && owner == nil && !ownedSuffix { health.unallocatedEvents += 1; return nil }
            if owner == leafThread && owner != nil { ownedSuffix = true; contextThread = leafThread }
            let responseTurn = nonempty(payload["turn_id"]) ?? turn
            let pricing = nonempty(payload["turn_id"]).map { prices[$0] ?? TurnPricing() } ?? current
            let usage = payload["usage"] as? [String: Any] ?? [:]
            let tier = payload["service_tier"] as? String ?? usage["service_tier"] as? String
            var event = makeEvent(vector, key: "resp|\(id)", at: time, pricing: pricing,
                                  responseModel: nonempty(payload["model"]), tier: tier, raw: usage)
            // A response with an unknown explicit turn cannot use an unrelated active model.
            if payload["turn_id"] != nil && pricing.model == nil && payload["model"] == nil { event.model = "" }
            let responseTotal = UsageVector(payload["thread_token_usage"] as? [String: Any])
            let precedesLegacyReset = responseTotal.flatMap { total in previous.map { total.difference(from: $0) == nil } } ?? false
            observations.append(CodexUsageObservation(event: event, thread: owner ?? leafThread, session: session ?? execution,
                turn: responseTurn, response: id, counter: counter(payload["thread_token_usage"]),
                turnCounter: counter(payload["turn_token_usage"]), epoch: epoch + (precedesLegacyReset ? 1 : 0),
                billingRoute: BillingRoute(auth: payload["auth_mode"] as? String),
                routerRequestID: nonempty(payload["router_request_id"])))
            return event.totalTokens > 0 ? event : nil
        }
        guard let info = payload["info"] as? [String: Any] else {
            // A null token_count.info is the documented rate-only notification.
            if payload["info"] != nil && !(payload["info"] is NSNull) { health.unknownSchemas += 1 }
            return nil
        }
        let totalObject = info["total_token_usage"] as? [String: Any]
        let lastObject = info["last_token_usage"] as? [String: Any]
        let total = UsageVector(totalObject)
        let last = UsageVector(lastObject)
        let scalar = scalarTotal(totalObject)
        if totalObject != nil && total == nil && scalar == nil { health.unknownSchemas += 1; return nil }
        if lastObject != nil && last == nil { health.unknownSchemas += 1 }
        if total != nil && total == previous || total == nil && scalar != nil && scalar == previousScalar {
            health.repeatedCounters += 1; return nil
        }
        let old = previous
        let oldTime = previousTime
        defer {
            if let total { previous = total }
            if let scalar { previousScalar = scalar }
            previousTime = time
        }
        let delta = total.flatMap { total in old.flatMap { total.difference(from: $0) } }
        let reset = old != nil && total != nil && delta == nil || scalar != nil && previousScalar != nil && scalar! < previousScalar!
        if reset { epoch += 1; health.resets += 1 }
        if inherited && !ownedSuffix {
            if last?.total == 0 && (total?.total ?? scalar ?? 0) > 0 {
                ownedSuffix = true; contextThread = leafThread // explicit inherited opening baseline
            } else {
                health.unallocatedEvents += 1
            }
            return nil
        }
        var value: UsageVector?
        if let last {
            value = last
            if let delta, delta != last {
                if delta.total < last.total { health.conflicts += 1; return nil }
                health.unallocatedEvents += 1
                addUnallocated(delta.total - last.total)
            }
        } else if let delta, !reset {
            // Cumulative-only growth spanning dates or model/turn changes cannot be allocated precisely.
            if let oldTime, TokenFormatting.beijingDay(for: oldTime) == TokenFormatting.beijingDay(for: time) {
                value = delta
            } else { health.unallocatedEvents += 1; addUnallocated(delta.total) }
        } else if let total, !reset, !inherited, !hasParent, let createdAt,
                  TokenFormatting.beijingDay(for: createdAt) == TokenFormatting.beijingDay(for: time) {
            value = total
        } else if let total, total.total > 0 {
            health.unallocatedEvents += 1; addUnallocated(total.total)
        } else if total == nil && last == nil { health.unknownSchemas += 1 }
        guard let value, value.total > 0 else { return nil }
        if leafThread == nil { health.ownershipUnverified += 1 }
        let key = "legacy|\(contextThread ?? leafThread ?? "")|\(turn ?? "")|\(epoch)|\(counter(totalObject) ?? "line:\(ordinal)")"
        var event = makeEvent(value, key: key, at: time, pricing: current,
                              responseModel: nonempty(payload["model"]) ?? nonempty(info["model"]),
                              tier: info["service_tier"] as? String ?? lastObject?["service_tier"] as? String,
                              raw: lastObject ?? totalObject ?? [:])
        event.aggregatePricingUnknown = last == nil
        let limits = payload["rate_limits"] as? [String: Any]
        let planEvidence = limits?["limit_id"] as? String == "codex" && nonempty(limits?["plan_type"]) != nil
        observations.append(CodexUsageObservation(event: event, thread: contextThread ?? leafThread, session: execution,
            turn: turn, response: nil, counter: counter(totalObject), turnCounter: nil, epoch: epoch,
            ambiguousIdentity: totalObject == nil, billingRoute: planEvidence ? .subscription : nil))
        return event
    }

    private mutating func addUnallocated(_ value: Int64) {
        let sum = health.unallocatedTokens.addingReportingOverflow(value)
        health.unallocatedTokens = sum.overflow ? Int64.max : sum.partialValue
    }
    private func nonempty(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty else { return nil }; return value
    }
    private func scalarTotal(_ value: [String: Any]?) -> Int64? {
        guard let n = value?["total_tokens"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let result = Int64(n.stringValue), result >= 0 else { return nil }; return result
    }
    private func counter(_ value: Any?) -> String? {
        guard let object = value as? [String: Any] else { return nil }
        if let vector = UsageVector(object) { return "v:\(vector.key)" }
        return scalarTotal(object).map { "t:\($0)" }
    }
    private func makeEvent(_ value: UsageVector, key: String, at timestamp: Date, pricing: TurnPricing,
                           responseModel: String?, tier: String?, raw: [String: Any]) -> UsageEvent {
        var event = UsageEvent(source: .codex, key: key, timestamp: timestamp, model: responseModel ?? pricing.model ?? "")
        var selected = pricing.tier
        if let responseModel, let selectedModel = pricing.model,
           ModelPriceBook.openAIModelID(for: responseModel) != ModelPriceBook.openAIModelID(for: selectedModel) { selected = nil }
        event.serviceTier = tier ?? selected
        event.serviceTierFromSettings = tier == nil && selected != nil
        event.uncachedInput = value.input - value.cached - value.writes - value.longWrites
        event.cacheRead = value.cached; event.cacheWrite = value.writes; event.cacheWriteLong = value.longWrites
        event.output = value.output; event.promptTokens = value.input
        if value.writes > 0 {
            let ttl = raw["cache_write_ttl"] as? String
            if ttl == "12h" || ttl == "43200" {
                event.cacheWriteLong += event.cacheWrite; event.cacheWrite = 0
            } else if ttl != "30m" && ttl != "1800" && raw["cache_write_12h_input_tokens"] == nil
                && ((raw["input_tokens_details"] as? [String: Any])?["cache_write_tokens_details"] as? [String:Any])?["ttl_12h_tokens"] == nil {
                event.cacheWriteTTLUnknown = true
            }
        }
        return event
    }
}

struct CodexRequestLedger {
    struct Entry { var observation: CodexUsageObservation; var scope: String; var file: String }
    var entries: [Entry] = []
    var duplicates = 0
    var mirrors = 0
    var conflicts = 0
    var ambiguous = 0

    mutating func reconciled() -> [CodexUsageObservation] {
        var groups: [String: [Entry]] = [:]
        var responseOwners: [String: Set<String>] = [:]
        for entry in entries {
            if let id = entry.observation.response, let owner = entry.observation.thread {
                responseOwners[entry.scope + "|" + id, default: []].insert(owner)
            }
        }
        for var entry in entries {
            if entry.observation.thread == nil, let id = entry.observation.response {
                let owners = responseOwners[entry.scope + "|" + id] ?? []
                if owners.count == 1 { entry.observation.thread = owners.first }
                else if owners.count > 1 { ambiguous += 1; continue }
            }
            let o = entry.observation
            let owner = o.thread ?? (o.response == nil ? entry.file : "unverified")
            let identity = o.response.map { "response|\($0)" }
                ?? "legacy|\(o.session ?? "")|\(o.turn ?? "")|\(o.epoch)|\(o.counter ?? "line|\(entry.file)|\(o.event.key)")"
            groups[entry.scope + "|" + owner + "|" + identity, default: []].append(entry)
        }
        var canonical: [String: Entry] = [:]
        for (key, group) in groups {
            var first = group[0]
            if group.dropFirst().contains(where: { !sameUsage(first.observation.event, $0.observation.event)
                || TokenFormatting.beijingDay(for: first.observation.event.timestamp) != TokenFormatting.beijingDay(for: $0.observation.event.timestamp)
                || (first.observation.session != nil && $0.observation.session != nil && first.observation.session != $0.observation.session) }) {
                conflicts += 1; continue
            }
            duplicates += group.count - 1
            let models = Set(group.map { $0.observation.event.model }.filter { !$0.isEmpty })
            first.observation.billingRoute = group.compactMap(\.observation.billingRoute).reduce(nil, BillingRoute.merge)
            if models.count == 1 { first.observation.event.model = models.first! }
            if models.count > 1 { first.observation.event.model = ""; conflicts += 1 }
            let delivered = Set(group.filter { !$0.observation.event.serviceTierFromSettings }.compactMap { $0.observation.event.serviceTier })
            let selected = Set(group.compactMap { $0.observation.event.serviceTier })
            let tiers = delivered.isEmpty ? selected : delivered
            if tiers.count == 1 {
                first.observation.event.serviceTier = tiers.first
                first.observation.event.serviceTierFromSettings = delivered.isEmpty
            } else if tiers.count > 1 { first.observation.event.serviceTier = "conflicting-tier"; conflicts += 1 }
            canonical[key] = first
        }
        // Full cumulative counters + ownership + turn prove mirrors, independently of file/read order.
        var aliases: [String: [String]] = [:]
        func mirrorKeys(_ entry: Entry) -> [String] {
            let o = entry.observation
            guard let thread = o.thread, let turn = o.turn else { return [] }
            return [o.counter, o.turnCounter].compactMap { $0 }.map {
                [entry.scope, thread, turn, String(o.epoch), $0].joined(separator: "|")
            }
        }
        for (key, entry) in canonical where entry.observation.response != nil {
            // Every nonconflicting observation of an identified response can supply its mirror anchor.
            for member in groups[key] ?? [entry] {
                for alias in mirrorKeys(member) { aliases[alias, default: []].append(key) }
            }
        }
        var removed = Set<String>()
        for (key, entry) in canonical where entry.observation.response == nil {
            let matches = Set(mirrorKeys(entry).flatMap { aliases[$0] ?? [] })
            if matches.count == 1, let responseKey = matches.first, let response = canonical[responseKey] {
                if sameUsage(entry.observation.event, response.observation.event)
                    && (entry.observation.session == nil || response.observation.session == nil || entry.observation.session == response.observation.session) {
                    removed.insert(key); mirrors += 1
                    // Fill missing pricing only when the request's identity is proven.
                    canonical[responseKey]?.observation.billingRoute = BillingRoute.merge(response.observation.billingRoute, entry.observation.billingRoute)
                    if response.observation.event.model.isEmpty { canonical[responseKey]?.observation.event.model = entry.observation.event.model }
                    if response.observation.event.serviceTier == nil {
                        canonical[responseKey]?.observation.event.serviceTier = entry.observation.event.serviceTier
                        canonical[responseKey]?.observation.event.serviceTierFromSettings = entry.observation.event.serviceTierFromSettings
                    }
                } else { removed.formUnion([key, responseKey]); conflicts += 1 }
            } else if matches.count > 1 { removed.insert(key); ambiguous += 1 }
        }
        // Cumulative-only fragments may overlap across pages. Without a proven starting counter,
        // don't sum overlapping intervals as independent requests. Preserve the ambiguity explicitly.
        var cumulative: [String: [CumulativeSpan]] = [:]
        for (key, entry) in canonical where entry.observation.event.aggregatePricingUnknown && !removed.contains(key) {
            let o = entry.observation
            guard let thread = o.thread, let counter = o.counter, counter.hasPrefix("v:") else { continue }
            let parts = counter.dropFirst(2).split(separator: ",").compactMap { Int64($0) }
            guard parts.count == 5, !parts[0].addingReportingOverflow(parts[4]).overflow else { continue }
            let end = parts[0] + parts[4], start = end - o.event.totalTokens
            guard start < end else { continue }
            cumulative[[entry.scope, thread, o.session ?? "", String(o.epoch)].joined(separator: "|"), default: []]
                .append((key, entry.file, start, end))
        }
        for group in cumulative.values { excludePageOverlaps(group, removed: &removed) }
        // Last-only repeated rows have no cumulative or response identity. Surface ambiguity instead of guessing.
        var uncertain: [String: [String]] = [:]
        for (key, entry) in canonical where entry.observation.ambiguousIdentity {
            let e = entry.observation.event
            let signature = [entry.scope, entry.observation.thread ?? entry.file, entry.observation.turn ?? "",
                             String(e.timestamp.timeIntervalSince1970), tokenKey(e)].joined(separator: "|")
            uncertain[signature, default: []].append(key)
        }
        for group in uncertain.values where group.count > 1 { removed.formUnion(group); ambiguous += group.count }
        return canonical.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) })
            .filter { !removed.contains($0) }.map { canonical[$0]!.observation }
    }

    private typealias CumulativeSpan = (key: String, file: String, start: Int64, end: Int64)

    private mutating func excludePageOverlaps(_ group: [CumulativeSpan], removed: inout Set<String>) {
        guard let first = group.first, group.contains(where: { $0.file != first.file }) else { return }
        let spans = group.sorted { $0.start < $1.start }
        // In start order a nonempty span overlaps another page iff an earlier end
        // reaches past its start or the next different page starts before its end.
        var furthestFile: String?
        var furthestEnd = Int64.min, otherEnd = Int64.min
        var nextPage = 0
        for (index, span) in spans.enumerated() {
            if index == nextPage {
                repeat { nextPage += 1 } while nextPage < spans.count && spans[nextPage].file == span.file
            }
            let priorEnd = span.file == furthestFile ? otherEnd : furthestEnd
            if priorEnd > span.start || (nextPage < spans.count && spans[nextPage].start < span.end) {
                if removed.insert(span.key).inserted { ambiguous += 1 }
            }
            // Keep the two largest ends from distinct files, including excluded spans.
            if span.end > furthestEnd {
                if span.file != furthestFile { otherEnd = furthestEnd }
                furthestFile = span.file
                furthestEnd = span.end
            } else if span.file != furthestFile {
                otherEnd = max(otherEnd, span.end)
            }
        }
    }

    private func tokenKey(_ e: UsageEvent) -> String {
        "\(e.uncachedInput),\(e.cacheRead),\(e.cacheWrite),\(e.cacheWriteLong),\(e.output)"
    }
    private func sameUsage(_ a: UsageEvent, _ b: UsageEvent) -> Bool { tokenKey(a) == tokenKey(b) }
}
