import Foundation
import CryptoKit
import Darwin

public struct ScanHealth: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case complete, partial, unknown, unavailable }
    public var parserVersion = "request-ledger-v5-billing"
    public var status: Status = .unknown
    public var roots: [String: String] = [:]
    public var discoveredFiles = 0
    public var readFiles = 0
    public var failedFiles = 0
    public var compressedUnsupported = 0
    public var compressedZstdMagicVerified = 0
    public var unknownFormatFiles = 0
    public var incompleteLines = 0
    public var unknownModels = 0
    public var observedModels: [String: Int] = [:]
    public var unknownCacheTTLRequests = 0
    public var cumulativeOnlyRequests = 0
    public var canonicalResponseRequests = 0
    public var canonicalResponseTokens: Int64 = 0
    public var legacyOnlyRequests = 0
    public var legacyOnlyTokens: Int64 = 0
    public var unknownTiers = 0
    public var duplicates = 0
    public var mirrors = 0
    public var conflicts = 0
    public var ambiguousEvents = 0
    public var parser = ParserHealth()
    public var inProgress = false
    public var fullRebuild = false
    public var cachedFilesLoaded = 0
    public var cacheWriteFailures = 0
    /// Present for the live card. The full-tree audit runs independently of this sample.
    public var liveSample: Bool?
    public var historyCheckedAt: Date?
    public var coverage: String {
        if liveSample == true && historyCheckedAt == nil { return "今日日志 · 历史核对中" }
        return inProgress ? "正在扫描 \(readFiles)/\(discoveredFiles)" : status == .complete ? "已发现日志完整" : status == .unavailable ? "日志不可用" : status == .unknown ? "尚无可判定记录" : "部分记录"
    }
    public init() {}
}

/// Background-owned scanner. File contributions are replaceable; removal/replacement can lower totals.
/// No mtime/date correctness filter. Full rebuild drops all cursors, not the source evidence.
public final class TokenUsageScanner {
    /// Each worker replaces this immutable snapshot between scans, never mid-ledger.
    public var pricing = PricingSchedule()
    public static let defaultAssumedCodexTiers = ["gpt-6.1-sol": "ultrafast"]
    public struct Root: Sendable {
        public let source: UsageSource
        public let directory: URL
        public let requiredPathComponent: String?
        public let identityScope: String
        public init(source: UsageSource, directory: URL, requiredPathComponent: String? = nil, identityScope: String? = nil) {
            self.source = source; self.directory = directory; self.requiredPathComponent = requiredPathComponent
            self.identityScope = identityScope ?? directory.deletingLastPathComponent().standardizedFileURL.path
        }
    }
    public static func defaultRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser, codexHome: URL? = nil) -> [Root] {
        let root = CodexConfiguration.home(explicit: codexHome, userHome: home)
        return ["sessions", "archived_sessions"].map {
            Root(source: .codex, directory: root.appendingPathComponent($0), identityScope: root.path)
        }
    }
    public struct LiveFiles: Sendable {
        fileprivate var files: [String: Root] = [:]
        fileprivate var roots: [String: String] = [:]
        fileprivate var failures: Set<String> = []
        fileprivate var day: String?
        public init() {}
    }

    /// Only paths and request identities cross from the history worker to the live worker.
    /// A live total is always reconciled once from file evidence, never added to an audit total.
    public struct HistoryIndex: Sendable {
        fileprivate var dated: [String: Root] = [:]
        fileprivate var byThread: [String: Set<String>] = [:]
        fileprivate var byResponse: [String: Set<String>] = [:]
        fileprivate var rootsByPath: [String: Root]
        fileprivate var usage: DailyTokenUsage
    }

    private struct Signature: Codable, Equatable {
        let inode: UInt64
        let device: Int32
        let size: UInt64
        let modifiedSec: Int64
        let modifiedNsec: Int64
        let changedSec: Int64
        let changedNsec: Int64
        init(_ file: FileHandle) throws {
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, info.st_size >= 0 else { throw ScanError.stat }
            self.init(info)
        }
        init(path: String) throws {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_size >= 0 else { throw ScanError.stat }
            self.init(info)
        }
        private init(_ info: stat) {
            inode = info.st_ino; device = info.st_dev; size = UInt64(info.st_size)
            modifiedSec = Int64(info.st_mtimespec.tv_sec); modifiedNsec = Int64(info.st_mtimespec.tv_nsec)
            changedSec = Int64(info.st_ctimespec.tv_sec); changedNsec = Int64(info.st_ctimespec.tv_nsec)
        }
    }
    private struct Cursor {
        var offset: UInt64 = 0
        var signature: Signature?
        var hasher = SHA256()
        var savedDigest: Data?
        var digest: Data { savedDigest ?? Data(hasher.finalize()) }
        var head = Data()
        var tail = Data()
        var parser = CodexRolloutParser()
        var claude: [UsageEvent] = []
        var incomplete = false
        var scope = ""
        var source: UsageSource = .codex
    }
    private struct CachedCursor: Codable {
        let version: String
        let offset: UInt64
        let signature: Signature?
        let digest: Data
        let head: Data
        let tail: Data
        let parser: CodexRolloutParser
        let claude: [UsageEvent]
        let incomplete: Bool
        let scope: String
        let source: UsageSource
        init(_ c: Cursor) {
            version = ScanHealth().parserVersion; offset = c.offset; signature = c.signature
            digest = c.digest; head = c.head; tail = c.tail; parser = c.parser; claude = c.claude
            incomplete = c.incomplete; scope = c.scope; source = c.source
        }
        var cursor: Cursor {
            var c = Cursor()
            c.offset = offset; c.signature = signature; c.savedDigest = digest
            c.head = head; c.tail = tail; c.parser = parser; c.claude = claude
            c.incomplete = incomplete; c.scope = scope; c.source = source
            return c
        }
    }
    private enum ScanError: Error { case stat, changedWhileReading }
    public var onProgress: (@Sendable (DailyTokenUsage) -> Void)?
    private var modificationHints: [String: Date] = [:]
    private let roots: [Root]
    private let readChunkSize: Int
    private let assumedCodexTiers: [String: String]
    private var cursors: [String: Cursor] = [:]
    private let cacheDirectory: URL?
    private let billingEvidence: LocalBillingEvidence?
    private var cacheLoads = 0
    private var cacheFailures = 0
    private var bypassCache = false
    private var rootsByPath: [String: Root] = [:]
    public init(roots: [Root] = TokenUsageScanner.defaultRoots(), readChunkSize: Int = 4 << 20,
                assumedCodexTiers: [String: String] = [:], cacheDirectory: URL? = nil,
                billingEvidence: LocalBillingEvidence? = nil) {
        self.billingEvidence = billingEvidence
        self.cacheDirectory = cacheDirectory
        self.roots = roots; self.readChunkSize = max(1, readChunkSize)
        self.assumedCodexTiers = Self.defaultAssumedCodexTiers.merging(assumedCodexTiers) { _, new in new }
    }

    public func scan(now: Date = Date(), rebuild: Bool = false) -> DailyTokenUsage {
        let cold = cursors.isEmpty || rebuild
        bypassCache = rebuild
        cacheLoads = 0; cacheFailures = 0
        if rebuild { cursors.removeAll() }
        var health = ScanHealth(); health.fullRebuild = cold
        var failures = Set<String>()
        modificationHints.removeAll(keepingCapacity: true)
        var discovered: [String: Root] = [:]
        for root in roots { discover(root, files: &discovered, health: &health, failures: &failures) }
        rootsByPath = discovered
        health.discoveredFiles = discovered.count
        // Missing/unreadable roots do not present stale file values as a current scan.
        cursors = cursors.filter { discovered[$0.key] != nil }
        var lastProgress = Date()
        // Scheduling hint only: every discovered file is still eligible, regardless of mtime.
        // Materialize scheduling keys once. Comparing Foundation-backed Unicode paths in every
        // sort comparison spent seconds normalizing the same long archive prefix on each poll.
        // Ordering is only a scheduling hint; byte ordering never changes file eligibility.
        let ordered = discovered.keys.map { path in
            (path: path, modified: modificationHints[path] ?? .distantPast, bytes: Array(path.utf8))
        }.sorted {
            $0.modified == $1.modified ? $0.bytes.lexicographicallyPrecedes($1.bytes) : $0.modified > $1.modified
        }.map(\.path)
        for path in ordered {
            if Task<Never, Never>.isCancelled { health.inProgress = true; break }
            let root = discovered[path]!
            do {
                try autoreleasepool { try read(path, root: root) }
                health.readFiles += 1
            }
            catch { failures.insert(path); health.failedFiles += 1; cursors.removeValue(forKey: path) }
            if let onProgress, Date().timeIntervalSince(lastProgress) >= 5 {
                var progress = health; progress.inProgress = true
                onProgress(snapshot(now: now, health: progress, failures: failures))
                lastProgress = Date()
            }
        }
        health.cachedFilesLoaded = cacheLoads; health.cacheWriteFailures = cacheFailures
        health.fullRebuild = cold && cacheLoads == 0
        return snapshot(now: now, health: health, failures: failures)
    }

    /// Called on the full scanner immediately after an audit. An observation from a different
    /// day can still conflict with today's response or establish a legacy mirror.
    public func historyIndex(for audit: DailyTokenUsage, now: Date) -> HistoryIndex {
        let interval = TokenFormatting.beijingDayInterval(containing: now)
        var index = HistoryIndex(rootsByPath: rootsByPath, usage: audit)
        for (path, cursor) in cursors {
            for row in cursor.parser.observations {
                if row.event.timestamp >= interval.start && row.event.timestamp < interval.end {
                    index.dated[path] = rootsByPath[path]
                }
                if let thread = row.thread { index.byThread[thread, default: []].insert(path) }
                if let response = row.response { index.byResponse[response, default: []].insert(path) }
            }
        }
        return index
    }

    /// Metadata-only discovery also finds a resumed session filed under an older date or a
    /// linked archive. It runs off the live lane and never opens a transcript or compressed file.
    public func recentFiles(now: Date = Date()) -> LiveFiles {
        let since = TokenFormatting.beijingDayInterval(containing: now).start
        var result = LiveFiles(), health = ScanHealth()
        for root in roots {
            discover(root, files: &result.files, health: &health, failures: &result.failures, modifiedSince: since)
        }
        result.day = TokenFormatting.beijingDay(for: now)
        result.roots = health.roots
        return result
    }

    public func scanLive(now: Date = Date(), recent: LiveFiles = LiveFiles(), history: HistoryIndex? = nil) -> DailyTokenUsage {
        let day = TokenFormatting.beijingDay(for: now)
        let catalog = recent.day == day ? recent : LiveFiles()
        let audit = history?.usage.day == day ? history : nil
        var candidates = catalog.files
        if let audit { candidates.merge(audit.dated) { current, _ in current } }
        var health = ScanHealth()
        health.liveSample = true
        health.historyCheckedAt = audit?.usage.scannedAt
        health.roots = catalog.roots
        var failures = catalog.failures
        bypassCache = false
        cacheLoads = 0
        cacheFailures = 0
        // New sessions are immediately visible, including while an external volume is busy.
        for root in roots {
            if root.directory.lastPathComponent == "archived_sessions" { continue }
            if root.directory.lastPathComponent == "sessions" {
                let directory = root.directory.appendingPathComponent(day.replacingOccurrences(of: "-", with: "/"))
                discover(root, files: &candidates, health: &health, failures: &failures,
                         onlyDirectory: directory)
            } else {
                discover(root, files: &candidates, health: &health, failures: &failures,
                         onlyDirectory: root.directory)
            }
        }

        var pending = Array(candidates.keys)
        var threads = Set<String>(), responses = Set<String>()
        while let path = pending.popLast() {
            guard !Task<Never, Never>.isCancelled else { break }
            guard let root = candidates[path] else { continue }
            do {
                try read(path, root: root, persist: false)
                health.readFiles += 1
            } catch {
                failures.insert(path)
                health.failedFiles += 1
                cursors.removeValue(forKey: path)
                continue
            }
            guard let audit, let cursor = cursors[path] else { continue }
            func includePeers(_ paths: Set<String>?) {
                guard let paths else { return }
                for peer in paths where candidates[peer] == nil {
                    guard let peerRoot = audit.rootsByPath[peer] else { continue }
                    candidates[peer] = peerRoot
                    pending.append(peer)
                }
            }
            for row in cursor.parser.observations {
                if let thread = row.thread, threads.insert(thread).inserted { includePeers(audit.byThread[thread]) }
                if let response = row.response, responses.insert(response).inserted { includePeers(audit.byResponse[response]) }
            }
        }
        cursors = cursors.filter { candidates[$0.key] != nil }
        health.discoveredFiles = candidates.count
        health.cachedFilesLoaded = cacheLoads
        health.cacheWriteFailures = cacheFailures
        var usage = snapshot(now: now, health: health, failures: failures)
        if usage.health.status == .complete && (audit?.usage.health.status != .complete || recent.day != day) {
            usage.health.status = .partial
        }
        return usage
    }

    private func snapshot(now: Date, health inputHealth: ScanHealth, failures: Set<String>) -> DailyTokenUsage {
        var health = inputHealth
        var ledger = CodexRequestLedger()
        var claudeEvents: [String: UsageEvent] = [:]
        for path in cursors.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            let cursor = cursors[path]!
            health.parser.merge(cursor.parser.health)
            if cursor.source == .codex && cursor.parser.recognizedRecords == 0 && cursor.offset > 0 { health.unknownFormatFiles += 1 }
            if cursor.incomplete { health.incompleteLines += 1 }
            for observation in cursor.parser.observations {
                ledger.entries.append(.init(observation: observation, scope: cursor.scope, file: path))
            }
            for event in cursor.claude {
                let key = cursor.scope + "|" + event.key
                if claudeEvents.updateValue(event, forKey: key) != nil { health.duplicates += 1 }
            }
        }
        let codexEvents = ledger.reconciled()
        health.duplicates += ledger.duplicates + health.parser.repeatedCounters
        health.mirrors = ledger.mirrors
        health.conflicts = ledger.conflicts + health.parser.conflicts
        health.ambiguousEvents = ledger.ambiguous
        let interval = TokenFormatting.beijingDayInterval(containing: now)
        var codex = TokenTally(), claude = TokenTally()
        let evidence = billingEvidence?.snapshot(now: now) ?? BillingEvidenceSnapshot()
        var bill = DailyBilling()
        bill.routerReadable = evidence.routerReadable
        bill.authLogReadable = evidence.authReadable
        bill.unmeteredAPIRuns = evidence.unmeteredAPIRuns
        var linkedRouterIDs = Set<String>()
        let byRequest = Dictionary(uniqueKeysWithValues: evidence.router.map { ($0.id, $0) })
        let byResponse = Dictionary(grouping: evidence.router.filter { $0.response != nil }, by: { $0.response! })
        let byModel = Dictionary(grouping: evidence.router, by: { $0.event.model })
        var models = Set<String>()
        for row in codexEvents where row.event.timestamp >= interval.start && row.event.timestamp < interval.end {
            var event = row.event
            let model = ModelPriceBook.openAIModelID(for: event.model)
            health.observedModels[model.isEmpty ? "unattributed" : model, default: 0] += 1
            if event.cacheWriteTTLUnknown { health.unknownCacheTTLRequests += 1 }
            if event.aggregatePricingUnknown { health.cumulativeOnlyRequests += 1 }
            // Resolve both routes before considering a plan exemption. A matched router
            // receipt, conflicting evidence or a missing sign-in must never become free.
            let sameResponse = row.response.flatMap { byResponse[$0]?.first }
            let exact = sameResponse ?? row.routerRequestID.flatMap { byRequest[$0] }
            let observed = BillingRoute.merge(evidence.route(for: row), exact == nil ? nil : .api)
            let index = pricing.index(at: event.timestamp)
            let book = pricing.book(at: index)
            let price = book.rates[model] ?? pricing.latest.rates[model]
            let freeReview = model == ModelPriceBook.autoReviewModelID && observed == .subscription
                && ModelPriceBook.isIncludedAutoReview(event, using: book)
            if price == nil && !freeReview { models.insert(model.isEmpty ? "unattributed" : model) }
            if OpenAIServiceTier(recorded: event.serviceTier) == .unknown { health.unknownTiers += 1 }
            let family = model.split(separator: "-").last ?? ""
            let familyTier = model.hasPrefix("gpt-") && (family == "astra" || family == "sol")
                ? assumedCodexTiers[String(family)] : nil
            let needsFallback = event.serviceTier == nil
                || model == "gpt-6.1-sol" && OpenAIServiceTier(recorded: event.serviceTier) == .unknown && event.serviceTier != "conflicting-tier"
            if needsFallback, let tier = assumedCodexTiers[model] ?? familyTier, price != nil {
                // A family preference can outlive a speed tier (e.g. Astra Ultrafast on 6.3).
                // Keep missing metadata unknown and use the Standard scenario in that case.
                var candidate = event
                candidate.serviceTier = tier
                if pricing.cost(of: candidate, index: index, included: observed == .subscription) != nil {
                    candidate.serviceTierFromSettings = false
                    candidate.serviceTierFromUserRule = true
                    event = candidate
                }
            }
            // Checked aggregate prevents malicious/invalid large records from wrapping Int64.
            if codex.totalTokens.addingReportingOverflow(event.totalTokens).overflow { health.conflicts += 1; continue }
            if event.key.hasPrefix("resp|") {
                health.canonicalResponseRequests += 1; health.canonicalResponseTokens += event.totalTokens
            } else {
                health.legacyOnlyRequests += 1; health.legacyOnlyTokens += event.totalTokens
            }
            // Keep the local token total intact. Non-billable ChatGPT reviews contribute
            // no charge to the rollout comparison, independently of API pricing.
            codex.add(event, valuedAt: freeReview ? 0 : pricing.cost(of: event, index: index, included: false),
                      freeReview: freeReview)
            if billingEvidence != nil {
                var apiEvent = row.event
                if let exact {
                    guard exact.event.model == model, exact.event.promptTokens == apiEvent.promptTokens,
                          exact.event.output == apiEvent.output else {
                        bill.possibleRouterOverlap += 1
                        bill.pendingRouterTokens += apiEvent.totalTokens
                        continue
                    }
                    linkedRouterIDs.formUnion(row.response.flatMap { byResponse[$0] }?.map(\.id) ?? [])
                    linkedRouterIDs.insert(exact.id)
                    if apiEvent.serviceTier == nil || (apiEvent.serviceTierFromSettings && !exact.event.serviceTierFromSettings),
                       let tier = exact.event.serviceTier {
                        apiEvent.serviceTier = tier; apiEvent.serviceTierFromSettings = exact.event.serviceTierFromSettings
                    }
                } else if row.event.model.lowercased().hasPrefix("personal-openai/"),
                          byModel[model]?.contains(where: {
                              $0.event.promptTokens == event.promptTokens && $0.event.cacheRead == event.cacheRead
                                && $0.event.output == event.output
                          }) == true {
                    // Without a shared ID, matching counters only flag a possible mirror. Keep
                    // the rollout in the diagnostic ledger and book the actual router receipts.
                    bill.possibleRouterOverlap += 1
                    bill.pendingRouterTokens += event.totalTokens
                    continue
                }
                bill.add(observed == .api ? apiEvent : event, to: observed ?? .unresolved, pricing: pricing)
            }
        }
        var accountedTokens = bill.all.totalTokens
        for meter in evidence.router where !linkedRouterIDs.contains(meter.id) {
            let (total, overflow) = accountedTokens.addingReportingOverflow(meter.event.totalTokens)
            if overflow { health.conflicts += 1; continue }
            accountedTokens = total
            bill.add(meter.event, to: .api, pricing: pricing, missingWriteSplit: meter.missingWriteSplit)
            bill.routerRequests += 1
        }
        health.unknownModels = models.count
        for event in claudeEvents.values.sorted(by: { $0.key < $1.key }) where event.timestamp >= interval.start && event.timestamp < interval.end {
            if claude.totalTokens.addingReportingOverflow(event.totalTokens).overflow { health.conflicts += 1; continue }
            claude.add(event)
        }
        let h = health.parser
        if health.inProgress { health.status = .partial }
        else if health.roots.values.allSatisfy({ $0 != "readable" }) { health.status = .unavailable }
        else if health.readFiles > 0 && health.unknownFormatFiles == health.readFiles { health.status = .unknown }
        else if !failures.isEmpty || health.compressedUnsupported > 0 || health.incompleteLines > 0 || h.parseFailures > 0
                    || h.unknownSchemas > 0 || h.ownershipUnverified > 0 || h.resets > 0 || h.unallocatedEvents > 0
                    || health.conflicts > 0 || health.ambiguousEvents > 0 || health.unknownFormatFiles > 0 { health.status = .partial }
        else { health.status = .complete }
        var result = DailyTokenUsage(day: TokenFormatting.beijingDay(for: now), claude: claude, codex: codex,
                                     scannedAt: Date(), unreadablePaths: failures.sorted(), health: health)
        if billingEvidence != nil { result.billing = bill }
        result.pricing = pricing.latest
        if !pricing.checks.isEmpty { result.pricingChecks = pricing.checks }
        if pricing.revisions.count > 1 {
            result.pricingRevisions = Array(pricing.revisions.dropFirst(pricing.index(at: interval.start)))
        }
        return result
    }

    private func discover(_ root: Root, files: inout [String: Root], health: inout ScanHealth, failures: inout Set<String>,
                          modifiedSince: Date? = nil, onlyDirectory: URL? = nil) {
        let start = onlyDirectory ?? root.directory
        if let onlyDirectory, onlyDirectory != root.directory && !FileManager.default.fileExists(atPath: onlyDirectory.path) {
            // A day directory need not exist before its first session.
            if health.roots[root.directory.path] == nil {
                health.roots[root.directory.path] = FileManager.default.isReadableFile(atPath: root.directory.path) ? "readable" : "missing"
            }
            return
        }
        var pending = [start.resolvingSymlinksInPath()]; var visited = Set<String>()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        health.roots[root.directory.path] = "readable"
        while let directory = pending.popLast() {
            guard !Task<Never, Never>.isCancelled else { return }
            guard visited.insert(directory.path).inserted else { continue }
            do {
                for child in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
                    do {
                        var url = child
                        var values = try child.resourceValues(forKeys: keys)
                        if values.isSymbolicLink == true {
                            url = child.resolvingSymlinksInPath()
                            values = try url.resourceValues(forKeys: keys)
                        }
                        if values.isDirectory == true {
                            if onlyDirectory == nil { pending.append(url) }
                            continue
                        }
                        guard values.isRegularFile == true else { continue }
                        if let required = root.requiredPathComponent, !child.path.contains(required) { continue }
                        if url.lastPathComponent.hasSuffix(".jsonl.zst") {
                            health.compressedUnsupported += 1
                            if modifiedSince == nil && onlyDirectory == nil, let handle = try? FileHandle(forReadingFrom: url) {
                                let magic = try? handle.read(upToCount: 4)
                                try? handle.close()
                                if magic == Data([0x28, 0xb5, 0x2f, 0xfd]) { health.compressedZstdMagicVerified += 1 }
                            }
                            continue
                        }
                        if url.pathExtension == "jsonl", files[url.path] == nil {
                            if let modifiedSince, let modified = values.contentModificationDate, modified < modifiedSince { continue }
                            files[url.path] = root
                            if modifiedSince == nil && onlyDirectory == nil { modificationHints[url.path] = values.contentModificationDate }
                        }
                    } catch { failures.insert(child.path) }
                }
            } catch {
                failures.insert(directory.path)
                health.roots[root.directory.path] = FileManager.default.fileExists(atPath: directory.path) ? "unreadable" : "missing"
            }
        }
    }

    private func read(_ path: String, root: Root, persist: Bool = true) throws {
        let pathSignature = try Signature(path: path)
        var cursor = cursors[path] ?? loadCache(path, root: root) ?? Cursor()
        if cursor.signature == pathSignature {
            // Nanosecond ctime + inode/device + size/mtime prove no intervening filesystem mutation.
            // Replacement/append below verifies the complete consumed prefix, including middle bytes.
            cursors[path] = cursor
            return
        }
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }
        let signature = try Signature(file)
        var appendSafe = cursor.signature != nil && cursor.signature?.inode == signature.inode
            && cursor.signature?.device == signature.device && signature.size >= cursor.offset
        if appendSafe && cursor.offset > 0 {
            // Anchors are checked even when size/mtime match; ctime catches in-place middle edits.
            try file.seek(toOffset: 0)
            let head = try file.read(upToCount: cursor.head.count) ?? Data()
            try file.seek(toOffset: cursor.offset - UInt64(cursor.tail.count))
            let tail = try file.read(upToCount: cursor.tail.count) ?? Data()
            appendSafe = head == cursor.head && tail == cursor.tail
            if appendSafe && cursor.signature != signature {
                // On any mutation, validate the complete consumed prefix before accepting an append.
                var hash = SHA256(); var left = cursor.offset
                try file.seek(toOffset: 0)
                while left > 0 {
                    try Task.checkCancellation()
                    let chunk = try file.read(upToCount: Int(min(UInt64(readChunkSize), left))) ?? Data()
                    if chunk.isEmpty { appendSafe = false; break }
                    hash.update(data: chunk); left -= UInt64(chunk.count)
                }
                appendSafe = appendSafe && Data(hash.finalize()) == cursor.digest
                if appendSafe { cursor.hasher = hash; cursor.savedDigest = nil }
            }
        }
        if !appendSafe { cursor = Cursor() }
        cursor.scope = root.identityScope; cursor.source = root.source
        if cursor.signature == signature && !cursor.incomplete {
            cursors[path] = cursor; return
        }
        try file.seek(toOffset: cursor.offset)
        var buffer = Data()
        var remaining = signature.size - cursor.offset
        var deferredBytes: UInt64?
        while remaining > 0 {
            try autoreleasepool {
                try Task.checkCancellation()
                let chunk = try file.read(upToCount: Int(min(UInt64(readChunkSize), remaining))) ?? Data()
                guard !chunk.isEmpty else { throw ScanError.changedWhileReading }
                remaining -= UInt64(chunk.count)
                buffer.append(chunk)
                var start = buffer.startIndex
                while let newline = nextNewline(in: buffer, from: start) {
                    let line = Data(buffer[start..<newline])
                    if root.source == .codex { _ = cursor.parser.event(fromLine: line) }
                    else if let event = ClaudeTranscriptParser.event(fromLine: line) { cursor.claude.append(event) }
                    start = buffer.index(after: newline)
                }
                if start > buffer.startIndex {
                    let complete = Data(buffer[..<start])
                    cursor.hasher.update(data: complete); cursor.offset += UInt64(complete.count)
                    if cursor.head.count < 4096 { cursor.head.append(complete.prefix(4096 - cursor.head.count)) }
                    if complete.count >= 4096 { cursor.tail = Data(complete.suffix(4096)) }
                    else { cursor.tail.append(complete); cursor.tail = Data(cursor.tail.suffix(4096)) }
                    buffer = Data(buffer[start...])
                }
                if deferredBytes == nil, buffer.count >= 4 << 20, remaining >= 4 << 20 {
                    let count = try unfinishedSuffix(file, from: signature.size - remaining, to: signature.size)
                    deferredBytes = count
                    remaining -= count
                }
            }
        }
        cursor.incomplete = !buffer.isEmpty || (deferredBytes ?? 0) > 0
        // A concurrent append is allowed only after validating the consumed snapshot. A replacement
        // or rewrite cannot publish a mixture of two file generations.
        let after = try Signature(file)
        guard after.inode == signature.inode, after.device == signature.device, after.size >= signature.size,
              try Signature(path: path).inode == signature.inode else { throw ScanError.changedWhileReading }
        if after != signature && cursor.offset > 0 {
            var check = SHA256(); var left = cursor.offset
            try file.seek(toOffset: 0)
            while left > 0 {
                try Task.checkCancellation()
                let chunk = try file.read(upToCount: Int(min(UInt64(readChunkSize), left))) ?? Data()
                guard !chunk.isEmpty else { throw ScanError.changedWhileReading }
                check.update(data: chunk); left -= UInt64(chunk.count)
            }
            guard Data(check.finalize()) == cursor.digest else { throw ScanError.changedWhileReading }
        }
        cursor.signature = signature // any concurrent append is read on the next pass
        cursors[path] = cursor
        if persist { saveCache(path, cursor: cursor) }
    }

    // Skip only blocks proven to contain no LF. The normal reader still consumes the
    // block with the last LF and resumes from the complete prefix after an append.
    private func unfinishedSuffix(_ file: FileHandle, from start: UInt64, to end: UInt64) throws -> UInt64 {
        let fd = file.fileDescriptor
        var last: UInt8 = 0
        guard pread(fd, &last, 1, off_t(end - 1)) == 1, last != 10 else { return 0 }
        var scratch = Data(count: 256 << 10)
        return try scratch.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let base = bytes.baseAddress else { return 0 }
            var upper = end
            while upper > start {
                try Task.checkCancellation()
                let count = Int(min(upper - start, UInt64(bytes.count)))
                let lower = upper - UInt64(count)
                // pread leaves the sequential offset intact, including on short reads.
                guard pread(fd, base, count, off_t(lower)) == count else { return 0 }
                if memchr(base, 10, count) != nil { break }
                upper = lower
            }
            return end - upper
        }
    }

    private func nextNewline(in data: Data, from start: Int) -> Int? {
        guard start < data.endIndex else { return nil }
        return data.withUnsafeBytes { bytes -> Int? in
            guard let base = bytes.baseAddress,
                  let found = memchr(base.advanced(by: start - data.startIndex), 10, data.endIndex - start) else { return nil }
            return data.startIndex + base.distance(to: UnsafeRawPointer(found))
        }
    }

    private func cacheURL(_ path: String, scope: String) -> URL? {
        let key = SHA256.hash(data: Data((scope + "|" + path).utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory?.appendingPathComponent(key + ".json")
    }
    private func loadCache(_ path: String, root: Root) -> Cursor? {
        guard !bypassCache, let url = cacheURL(path, scope: root.identityScope),
              let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(CachedCursor.self, from: data),
              saved.scope == root.identityScope, saved.source == root.source else { return nil }
        guard saved.version == ScanHealth().parserVersion else { return nil }
        cacheLoads += 1
        return saved.cursor
    }
    private func saveCache(_ path: String, cursor: Cursor) {
        guard let cacheDirectory, let url = cacheURL(path, scope: cursor.scope) else { return }
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(CachedCursor(cursor))
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { cacheFailures += 1 }
    }
}
