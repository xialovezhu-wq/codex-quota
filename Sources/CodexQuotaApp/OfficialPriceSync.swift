import CodexQuotaCore
import Foundation

/// Anonymous GETs only to bounded official publications and their verified indexes.
/// Do not follow redirects to login, third-party mirrors or arbitrary document links.
private final class PriceTransport: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = PriceTransport()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    enum Failure: Error { case status(Int), content }

    static func read(_ source: PricePublication) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: shared, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: source.url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("CodexQuota/1.21 (macOS; public pricing)", forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == source.url else { throw Failure.content }
        guard http.statusCode == 200 else { throw Failure.status(http.statusCode) }
        let expected = ["text/markdown", "text/plain", "text/html"]
        guard expected.contains(http.mimeType ?? ""), http.expectedContentLength <= source.maxBytes else { throw Failure.content }
        var data = Data()
        for try await byte in bytes {
            guard data.count < source.maxBytes else { throw Failure.content }
            data.append(byte)
        }
        return data
    }
}

struct PriceSyncReport: Equatable, Sendable {
    var schedule = PricingSchedule()
    var checking = false
    var lastAttempt: Date?
    var nextAttempt: Date?
    var failures: [String: String] = [:]
    var missing: [String] = []
    var cacheFailed = false
    var warning: String?

    var label: String {
        if warning != nil { return "Sync issue" }
        if checking { return "Updating" }
        if cacheFailed { return "Could not save" }
        if !failures.isEmpty { return schedule.checks.isEmpty ? "Built-in rates" : "Retry pending" }
        if !missing.isEmpty { return missing.count == 1 ? "1 model pending" : "\(missing.count) models pending" }
        if lastAttempt == nil { return schedule.checks.isEmpty ? "Built-in rates" : "Cached" }
        return "Updated"
    }

    var help: String {
        let count = schedule.check(.api)?.ids.count ?? 0
        let summary = count > 0 ? "Official prices · \(label). API prices cover \(count) models." : "Official prices · \(label)."
        return warning ?? (summary + (missing.isEmpty ? "" : " Missing data for \(missing.prefix(5).joined(separator: ", "))."))
    }
}

/// Network, parsing and atomic cache writes stay off the window's main actor.
private actor PriceWorker {
    typealias Fetch = @Sendable (PricePublication) async throws -> Data
    private let fetch: Fetch
    private let cache: PriceCache?
    private var lastCatalogPath: URL?
    private var lastCatalogDate: Date?
    private var catalogKeys = Set<String>()

    /// Watch only model/tier identifiers in the existing local Codex cache. The transport
    /// accepts only an official PricePublication, so these strings cannot enter a URL.
    func catalogChanged(home: URL) -> Bool {
        struct Catalog: Decodable {
            struct Model: Decodable {
                struct Tier: Decodable { let id: String }
                let slug: String
                let service_tiers: [Tier]?
            }
            let models: [Model]
        }
        let url = home.appendingPathComponent("models_cache.json")
        guard let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = attrs.contentModificationDate, let size = attrs.fileSize, size <= 8 * 1024 * 1024,
              url != lastCatalogPath || modified != lastCatalogDate,
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data), !catalog.models.isEmpty else { return false }
        let keys = Set(catalog.models.flatMap { model in
            [model.slug] + (model.service_tiers ?? []).map { model.slug + "/" + $0.id }
        })
        let added = lastCatalogPath != nil && !keys.isSubset(of: catalogKeys)
        lastCatalogPath = url; lastCatalogDate = modified; catalogKeys = keys
        return added
    }

    struct Outcome: Sendable {
        var schedule: PricingSchedule
        var failures: [String: String] = [:]
        var cacheFailed = false
    }

    init(cache: PriceCache?, fetch: @escaping Fetch) { self.cache = cache; self.fetch = fetch }

    private struct Selection: Sendable {
        let source: PriceSource
        var reading: PriceReading?
        var problem: String = "Could not validate prices"
    }

    /// Try another publication only if the main route has failed or omitted a price
    /// currently needed. Never prefer a conflicting mirror over a valid primary sheet.
    private static func resolve(_ source: PriceSource, current: PricingSchedule, missing: Set<String>,
                                now: Date, fetch: Fetch) async -> Selection {
        let primary = PricePublication(source)
        var routes = [primary] + primary.fallbacks
        var best = Selection(source: source)
        var previous: PricingSchedule?
        while !routes.isEmpty && !Task.isCancelled {
            let route = routes.removeFirst()
            do {
                let data = try await fetch(route)
                if route.route == .index {
                    if let destination = route.relocated(in: data) { routes.insert(destination, at: 0) }
                    continue
                }
                let reading = try PriceReading(data, from: route)
                var trial = current
                try trial.install(reading, at: now)
                let ids = Set(trial.check(source)?.ids ?? [])
                if let previous {
                    let known = Set(previous.check(source)?.ids ?? [])
                    guard known.isSubset(of: ids), !ids.subtracting(known).isDisjoint(with: missing),
                          known.allSatisfy({ id in
                              source == .api ? trial.latest.rates[id] == previous.latest.rates[id]
                                             : trial.latest.includedSpeeds?[id] == previous.latest.includedSpeeds?[id]
                          }) else { continue }
                }
                best.reading = reading
                previous = trial
                if source == .review || missing.isSubset(of: ids) { break }
            } catch PriceTransport.Failure.status(let status) {
                best.problem = "HTTP \(status)"
                if status == 429 { break }
            } catch PriceTransport.Failure.content { best.problem = "Unexpected format" }
            catch is PriceDocument.Invalid { best.problem = "Could not validate prices" }
            catch let error as URLError {
                best.problem = "Connection unavailable"
                if error.code == .notConnectedToInternet || error.code == .cancelled { break }
            } catch { best.problem = "Cannot read official prices" }
        }
        return best
    }

    func update(_ current: PricingSchedule, missing: [String]) async -> Outcome {
        var result = Outcome(schedule: current)
        let now = Date()
        let needed = Set(missing).subtracting([ModelPriceBook.autoReviewModelID])
        await withTaskGroup(of: Selection.self) { group in
            for source in PriceSource.allCases {
                group.addTask { [fetch] in
                    await Self.resolve(source, current: current, missing: needed, now: now, fetch: fetch)
                }
            }
            for await selection in group {
                guard !Task.isCancelled else { return }
                let source = selection.source
                if let reading = selection.reading {
                    do { try result.schedule.install(reading, at: now) }
                    catch { result.failures[source.rawValue] = "Could not validate prices" }
                } else {
                    result.failures[source.rawValue] = selection.problem
                }
            }
        }
        if !Task.isCancelled && result.schedule != current, let cache {
            do { try cache.save(result.schedule) } catch { result.cacheFailed = true }
        }
        return result
    }
}

@MainActor
final class OfficialPriceSync {
    typealias Fetch = @Sendable (PricePublication) async throws -> Data
    static var appCache: PriceCache {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexQuota/OfficialPricing", isDirectory: true)
        return PriceCache(directory: folder)
    }

    private let worker: PriceWorker
    private var polling: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var failures = 0
    private let interval: TimeInterval
    private let retry: TimeInterval
    private let throttle: TimeInterval
    private let pollInterval: TimeInterval
    private var catalogHome: URL?
    private let incidentDefaults: UserDefaults?
    private var incident: PriceIncident
    private var awaitingReprice = false
    private var observedUsage = false
    private let clock: @MainActor () -> Date
    private(set) var report: PriceSyncReport
    var onChange: ((PriceSyncReport) -> Void)?
    var onNotice: ((String?) -> Void)?

    init(cache: PriceCache? = OfficialPriceSync.appCache, catalogHome: URL? = nil, interval: TimeInterval = 6 * 3600,
         retry: TimeInterval = 300, throttle: TimeInterval = 60, pollInterval: TimeInterval = 30,
         incidentDefaults: UserDefaults? = nil, clock: @escaping @MainActor () -> Date = Date.init,
         fetch: @escaping Fetch = PriceTransport.read) {
        worker = PriceWorker(cache: cache, fetch: fetch)
        self.incidentDefaults = incidentDefaults
        self.clock = clock
        let incident = PriceIncident.restore(from: incidentDefaults)
        self.incident = incident
        report = PriceSyncReport(schedule: cache?.load() ?? PricingSchedule(), warning: incident.warning)
        self.catalogHome = catalogHome
        self.interval = interval
        self.retry = retry
        self.throttle = throttle
        self.pollInterval = pollInterval
    }

    func start() {
        guard polling == nil else { return }
        polling = Task { [weak self, worker] in
            while !Task.isCancelled {
                guard let pause = self?.poll() else { return }
                if let home = self?.catalogHome, await worker.catalogChanged(home: home), !Task.isCancelled {
                    self?.expedite()
                    if let report = self?.report { self?.onChange?(report) }
                }
                try? await Task.sleep(for: .seconds(pause))
            }
        }
        syncNow()
    }

    func setCatalogHome(_ home: URL) { catalogHome = home }

    private func record(sources: Set<String>? = nil, missing: [String]? = nil) {
        let old = incident
        let action = incident.record(sources: sources, missing: missing, at: clock())
        if old != incident { incident.save(to: incidentDefaults) }
        report.warning = incident.warning
        switch action {
        case .notify: onNotice?(report.warning)
        case .clear: onNotice?(nil)
        case .quiet: break
        }
    }

    func stop() {
        polling?.cancel(); polling = nil
        request?.cancel(); request = nil
        report.checking = false
    }

    private func poll() -> TimeInterval {
        if report.nextAttempt.map({ $0 <= Date() }) == true { syncNow() }
        return max(0.05, min(pollInterval, interval))
    }

    func networkAvailable() {
        guard polling != nil, request == nil else { return }
        if !report.failures.isEmpty || report.cacheFailed { expedite() }
        else { _ = poll() }
    }

    private func expedite() {
        guard request == nil else { return }
        let earliest = (report.lastAttempt ?? .distantPast).addingTimeInterval(throttle)
        if earliest <= Date() { syncNow() }
        else { report.nextAttempt = min(report.nextAttempt ?? .distantFuture, earliest) }
    }

    func observe(_ usage: DailyTokenUsage) {
        guard polling != nil else { return }
        let tally = usage.billing?.all ?? usage.codex
        // A new launch initially has no live evidence. Do not reset a persisted
        // missing-model incident until the first real sample or finished empty audit.
        guard tally.requests > 0 || usage.health.historyCheckedAt != nil else { return }
        observedUsage = true
        let unconfirmedAPI = Set(report.schedule.check(.api)?.retainedIDs ?? [])
        let unconfirmedPlan = Set(report.schedule.check(.plan)?.retainedIDs ?? [])
        let plan = usage.billing?.subscription.modelBreakdown ?? [:]
        let missing = tally.modelBreakdown.filter { id, item in
            guard id != TokenTally.unattributedModelID else { return false }
            return item.unpricedTokens > 0 || unconfirmedAPI.contains(id)
                || (plan[id] != nil && unconfirmedPlan.contains(id))
        }.keys.sorted()
        let repriced = awaitingReprice && usage.pricing.version == report.schedule.latest.version
        guard missing != report.missing || repriced else { return }
        let appeared = !Set(missing).subtracting(report.missing).isEmpty
        report.missing = missing
        if repriced {
            awaitingReprice = false
            record(missing: missing)
        } else if missing.isEmpty && usage.pricing.version == report.schedule.latest.version {
            record(missing: [])
        }
        if appeared { expedite() }
        onChange?(report)
    }

    func syncNow() {
        guard request == nil, polling != nil else { return }
        let previous = report.schedule
        report.checking = true
        report.lastAttempt = Date()
        report.nextAttempt = nil
        request = Task { [weak self, worker, missing = report.missing] in
            let result = await worker.update(previous, missing: missing)
            guard !Task.isCancelled, let self else { return }
            self.request = nil
            self.report.checking = false
            self.report.failures = result.failures
            self.report.cacheFailed = result.cacheFailed
            self.report.schedule = result.schedule
            var failed = Set(result.failures.keys)
            if result.cacheFailed { failed.insert("cache") }
            // A new price sheet may have just filled a missing price. Only consider
            // the missing-model issue after a scan with the new version finishes.
            self.awaitingReprice = !self.observedUsage || previous.latest.version != result.schedule.latest.version
            self.record(sources: failed, missing: self.awaitingReprice ? nil : self.report.missing)
            let delay: TimeInterval
            if !result.failures.isEmpty || result.cacheFailed {
                self.failures = min(5, self.failures + 1)
                delay = min(3600, self.retry * Double(1 << (self.failures - 1)))
            } else {
                self.failures = 0
                delay = self.report.missing.isEmpty ? self.interval : min(1800, self.interval)
            }
            self.report.nextAttempt = Date().addingTimeInterval(delay)
            self.onChange?(self.report)
        }
        onChange?(report)
    }
}
