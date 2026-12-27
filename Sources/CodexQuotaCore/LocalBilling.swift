import CryptoKit
import Foundation
import SQLite3

enum BillingRoute: String, Codable, Sendable {
    case subscription, api, unresolved

    init?(auth: String?) {
        switch auth?.lowercased() {
        case "apikey", "api_key": self = .api
        case "chatgpt", "chatgptauthtokens": self = .subscription
        default: return nil
        }
    }

    static func merge(_ a: Self?, _ b: Self?) -> Self? {
        guard let a else { return b }
        guard let b else { return a }
        return a == b ? a : .unresolved
    }
}

public struct DailyBilling: Codable, Equatable, Sendable {
    public var subscription = TokenTally()
    public var api = TokenTally()
    public var unresolved = TokenTally()
    public var apiDefaultLifetimeRequests = 0
    public var routerRequests = 0
    public var routerMissingWriteSplit = 0
    public var unmeteredAPIRuns = 0
    public var possibleRouterOverlap = 0
    public var pendingRouterTokens: Int64 = 0
    public var cacheReserveUSD = 0.0
    public var routerReadable = false
    public var authLogReadable = false
    public var all: TokenTally { subscription + api + unresolved }
    public init() {}

    mutating func add(_ event: UsageEvent, to route: BillingRoute, pricing: PricingSchedule, missingWriteSplit: Bool = false) {
        let index = pricing.index(at: event.timestamp)
        switch route {
        case .subscription:
            let included = pricing.cost(of: event, index: index, included: true)
            subscription.add(event, valuedAt: included,
                             freeReview: included == 0 && ModelPriceBook.isIncludedAutoReview(event, using: pricing.book(at: index)))
        case .unresolved:
            unresolved.add(event, valuedAt: pricing.cost(of: event, index: index, included: false))
        case .api:
            let cost = pricing.cost(of: event, index: index, included: false)
            api.add(event, valuedAt: cost)
            if event.cacheWriteTTLUnknown { apiDefaultLifetimeRequests += 1 }
            if missingWriteSplit { routerMissingWriteSplit += 1 }
            // Reserve the 12h write rate only for tokens whose write category is uncertain.
            // This is a cache contingency within the local estimate, not an account spending cap.
            guard let cost, event.cacheWriteTTLUnknown || missingWriteSplit else { return }
            var high = event
            if event.cacheWriteTTLUnknown { high.cacheWriteLong += high.cacheWrite; high.cacheWrite = 0 }
            if missingWriteSplit { high.cacheWriteLong += high.uncachedInput; high.uncachedInput = 0 }
            if let maximum = pricing.cost(of: high, index: index, included: false) { cacheReserveUSD += max(0, maximum - cost) }
        }
    }
}

struct RouterMeter: Equatable {
    let id: String
    let response: String?
    let event: UsageEvent
    let missingWriteSplit: Bool
}

struct BillingEvidenceSnapshot {
    var turns: [String: BillingRoute] = [:]
    var router: [RouterMeter] = []
    var authReadable = false
    var routerReadable = false
    var unmeteredAPIRuns = 0

    func route(for row: CodexUsageObservation) -> BillingRoute? {
        let routed: BillingRoute? = row.event.model.lowercased().hasPrefix("personal-openai/") ? .api : nil
        let recorded = BillingRoute.merge(row.billingRoute, routed)
        guard let thread = row.thread, let turn = row.turn else { return recorded }
        return BillingRoute.merge(recorded, turns[thread + "/" + turn])
    }
}

/// The local app-server logs the authentication mode with an exact thread and turn. A resumed
/// chat can switch authentication. Keep only these typed markers, never the log body or an API key.
public final class LocalBillingEvidence: @unchecked Sendable {
    private let lock = NSLock()
    private let home: URL
    private let cache: URL?
    private let supplemental: URL?
    private var day = ""
    private var turns: [String: BillingRoute] = [:]
    private var unsavedTurns = false
    private var lastLogID: Int64 = 0
    private var databaseID: NSNumber?
    private var routerStamps: [RouterStamp?] = []
    private var routerPrefixes: [Int: RouterPrefix] = [:]
    private var routerRows: [RouterMeter] = []
    private var pendingRuns = 0
    private struct RouterStamp: Equatable {
        let inode: NSNumber?
        let size: NSNumber?
        let modified: Date?
    }

    /// Sparse locations in a closed prefix, never receipt contents or merged billing results.
    private struct RouterPrefix {
        static let byteLimit = 8 << 20
        static let candidateLimit = 1_024
        let inode: NSNumber
        let end: Int
        let digest: SHA256.Digest
        let count: Int
        let candidates: [(ordinal: Int, range: Range<Int>)]

        /// Visit in file order. A true result keeps this day's candidate even if it conflicts in this merge.
        static func read(_ data: Data, inode: NSNumber?, previous: Self?,
                         visit: (Int, Data) -> Bool) -> Self? {
            var hash = SHA256()
            var start = data.startIndex, end = data.endIndex, count = 0
            var candidates: [(ordinal: Int, range: Range<Int>)] = []
            if let previous, previous.inode == inode, previous.end <= end {
                hash.update(data: data[..<previous.end])
                if hash.finalize() == previous.digest {
                    start = previous.end
                    count = previous.count
                    candidates = previous.candidates
                    for entry in candidates { _ = visit(entry.ordinal, data[entry.range]) }
                } else {
                    hash = SHA256()
                }
            }
            for line in data[start...].split(separator: 10) {
                let relevant = visit(count, line)
                // A valid unterminated record counts now but may change on the next append.
                if line.endIndex == data.endIndex { end = line.startIndex; break }
                // One extra entry marks overflow. Discard the index, never a receipt.
                if relevant, inode != nil, candidates.count <= candidateLimit { candidates.append((count, line.indices)) }
                count += 1
            }
            guard let inode, data.count <= byteLimit, count >= 64,
                  candidates.count <= candidateLimit, candidates.count * 2 < count else { return nil }
            hash.update(data: data[start..<end])
            return Self(inode: inode, end: end, digest: hash.finalize(), count: count, candidates: candidates)
        }
    }

    public static func supplementalFile(for home: URL) -> URL {
        let scope = SHA256.hash(data: Data(home.standardizedFileURL.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexQuota/api-receipts/\(scope).jsonl")
    }

    public init(home: URL, cacheDirectory: URL? = nil, supplemental: URL? = nil) {
        self.home = home
        self.supplemental = supplemental
        let fingerprint = SHA256.hash(data: Data(home.standardizedFileURL.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        cache = cacheDirectory?.appendingPathComponent("billing-auth-" + fingerprint, isDirectory: true)
    }

    func snapshot(now: Date) -> BillingEvidenceSnapshot {
        lock.lock(); defer { lock.unlock() }
        let interval = TokenFormatting.beijingDayInterval(containing: now)
        let date = TokenFormatting.beijingDay(for: now)
        let file = cache?.appendingPathComponent(date + ".json")
        if day != date {
            day = date
            routerPrefixes.removeAll()
            lastLogID = 0; routerStamps = []; routerRows = []; pendingRuns = 0; unsavedTurns = false
            turns = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: BillingRoute].self, from: $0) } ?? [:]
        }
        let read = readAuth(interval: interval, saveTo: file)
        let routerOK = readRouter(interval: interval)
        return BillingEvidenceSnapshot(turns: turns, router: routerRows, authReadable: read, routerReadable: routerOK,
                                       unmeteredAPIRuns: pendingRuns)
    }

    private func readAuth(interval: DateInterval, saveTo file: URL?) -> Bool {
        let path = home.appendingPathComponent("logs_2.sqlite").path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
        let inode = attrs[.systemFileNumber] as? NSNumber
        if inode != databaseID { databaseID = inode; lastLogID = 0 }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db); return false
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 150)
        var probe: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT max(id) FROM logs", -1, &probe, nil) == SQLITE_OK else { return false }
        let latest = sqlite3_step(probe) == SQLITE_ROW ? sqlite3_column_int64(probe, 0) : -1
        sqlite3_finalize(probe)
        guard latest >= 0 else { return false }
        if latest < lastLogID { lastLogID = 0 }
        guard latest != lastLogID else { return true }
        let sql = """
          SELECT thread_id, substr(feedback_log_body, instr(feedback_log_body,'turn.id="')+9,36),
                 instr(feedback_log_body,'auth_mode=Some(ApiKey)')>0,
                 instr(feedback_log_body,'auth_mode=Some(Chatgpt)')>0
          FROM logs WHERE id>? AND id<=? AND ts>=? AND ts<? AND target='feedback_tags'
              AND instr(feedback_log_body,'turn.id="')>0 AND instr(feedback_log_body,'auth_mode=Some(')>0
          """
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(q) }
        sqlite3_bind_int64(q, 1, lastLogID); sqlite3_bind_int64(q, 2, latest)
        sqlite3_bind_int64(q, 3, Int64(interval.start.timeIntervalSince1970) - 86_400)
        sqlite3_bind_int64(q, 4, Int64(interval.end.timeIntervalSince1970))
        var status = sqlite3_step(q)
        while status == SQLITE_ROW {
            if let t = sqlite3_column_text(q, 0), let v = sqlite3_column_text(q, 1) {
                let thread = String(cString: t), turn = String(cString: v)
                let api = sqlite3_column_int(q, 2) != 0, chat = sqlite3_column_int(q, 3) != 0
                if UUID(uuidString: thread) != nil, UUID(uuidString: turn) != nil, api || chat {
                    let key = thread + "/" + turn
                    let value = BillingRoute.merge(turns[key], api && chat ? .unresolved : (api ? .api : .subscription))
                    if turns[key] != value { turns[key] = value; unsavedTurns = true }
                }
            }
            status = sqlite3_step(q)
        }
        guard status == SQLITE_DONE else { return false }
        if unsavedTurns, let file {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(turns).write(to: file, options: [.atomic])
                unsavedTurns = false
            } catch { return false }
        }
        lastLogID = latest
        return true
    }

    private func readRouter(interval: DateInterval) -> Bool {
        let urls = [home.appendingPathComponent("openai-api-router/usage-events.jsonl")] + [supplemental].compactMap { $0 }
        let inputs = urls.map { url -> (stamp: RouterStamp, regular: Bool)? in
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            let stamp = RouterStamp(inode: attrs[.systemFileNumber] as? NSNumber, size: attrs[.size] as? NSNumber,
                                    modified: attrs[.modificationDate] as? Date)
            return (stamp, attrs[.type] as? FileAttributeType == .typeRegular)
        }
        let stamps = inputs.map { $0?.stamp }
        if stamps == routerStamps { return stamps[0] != nil }
        var rows: [String: RouterMeter] = [:], conflicts = Set<String>()
        var pending = Set<String>(), completeRead = true
        var nextPrefixes: [Int: RouterPrefix] = [:]
        for (index, url) in urls.enumerated() {
            guard let input = inputs[index] else { continue }
            // A symlink's recorded length describes the link, while Data reads its target.
            let fits = (input.stamp.size?.uint64Value ?? .max) <= UInt64(RouterPrefix.byteLimit)
            let inode = input.regular && fits ? input.stamp.inode : nil
            guard let data = try? Data(contentsOf: url, options: inode == nil ? .mappedIfSafe : []) else {
                completeRead = false; continue
            }
            nextPrefixes[index] = RouterPrefix.read(data, inode: inode, previous: routerPrefixes[index]) { ordinal, line in
                guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      record["provider"] as? String == "personal-openai", record["meteringVersion"] as? Int == 1,
                      let stamp = record["at"] as? String, let time = UsageTimestamp.parse(stamp),
                      time >= interval.start && time < interval.end,
                      let model = record["model"] as? String, !model.isEmpty else { return false }
                let id = record["requestId"] as? String ?? "legacy-\(index)-\(ordinal)"
                if index > 0, record["kind"] as? String == "completed_run_without_token_usage" {
                    pending.insert(id); return true
                }
                var raw: [String: Any] = [:]
                for (outer, inner) in [("inputTokens","input_tokens"), ("cachedInputTokens","cached_input_tokens"),
                    ("cacheWriteTokens","cache_write_input_tokens"), ("cacheWrite12hTokens","cache_write_12h_input_tokens"),
                    ("outputTokens","output_tokens"), ("totalTokens","total_tokens")] { raw[inner] = record[outer] }
                guard let usage = UsageVector(raw), usage.total > 0 else { return true }
                var e = UsageEvent(source: .codex, key: "router|" + id, timestamp: time, model: ModelPriceBook.openAIModelID(for: model))
                e.uncachedInput = usage.input - usage.cached - usage.writes - usage.longWrites
                e.promptTokens = usage.input; e.cacheRead = usage.cached; e.output = usage.output
                e.cacheWrite = usage.writes; e.cacheWriteLong = usage.longWrites
                e.cacheWriteTTLUnknown = usage.writes > 0 && raw["cache_write_12h_input_tokens"] == nil
                e.serviceTier = record["serviceTier"] as? String ?? record["requestedServiceTier"] as? String
                e.serviceTierFromSettings = record["serviceTier"] == nil && e.serviceTier != nil
                let row = RouterMeter(id: id, response: record["responseId"] as? String, event: e,
                                      missingWriteSplit: raw["cache_write_input_tokens"] == nil && e.uncachedInput > 0)
                if let previous = rows[id], previous != row { conflicts.insert(id) }
                else { rows[id] = row }
                return true
            }
        }
        var responses = Set<String>()
        routerRows = rows.values.filter { !conflicts.contains($0.id) }.sorted { $0.id < $1.id }.filter { row in
            guard let response = row.response else { return true }
            return responses.insert(response).inserted
        }
        pendingRuns = pending.count
        routerPrefixes = completeRead ? nextPrefixes : [:]
        if completeRead { routerStamps = stamps }
        return completeRead && stamps[0] != nil
    }
}
