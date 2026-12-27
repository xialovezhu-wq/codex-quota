@preconcurrency import Foundation
import CodexQuotaCore

/// Each worker owns a separate scanner. The live worker never waits for archive I/O.
private actor TokenUsageWorker {
    let scanner: TokenUsageScanner

    init(roots: [TokenUsageScanner.Root], rules: [String: String], cache: URL?, billing: LocalBillingEvidence? = nil) {
        scanner = TokenUsageScanner(roots: roots, assumedCodexTiers: rules, cacheDirectory: cache, billingEvidence: billing)
    }

    func live(now: Date, recent: TokenUsageScanner.LiveFiles, history: TokenUsageScanner.HistoryIndex?,
              pricing: PricingSchedule) -> DailyTokenUsage {
        scanner.pricing = pricing
        return autoreleasepool { scanner.scanLive(now: now, recent: recent, history: history) }
    }

    func inventory() -> TokenUsageScanner.LiveFiles { autoreleasepool { scanner.recentFiles() } }

    func audit(rebuild: Bool, pricing: PricingSchedule) -> (DailyTokenUsage, TokenUsageScanner.HistoryIndex)? {
        scanner.pricing = pricing
        return autoreleasepool {
            let now = Date()
            let usage = scanner.scan(now: now, rebuild: rebuild)
            guard !Task.isCancelled else { return nil }
            return (usage, scanner.historyIndex(for: usage, now: now))
        }
    }
}

@MainActor
final class TokenUsageMonitor {
    var onUpdate: ((DailyTokenUsage) -> Void)?
    var onScanStateChange: ((Date?) -> Void)?
    var onHistoryUpdate: ((DailyTokenUsage?) -> Void)?

    private var liveWorker: TokenUsageWorker
    private var inventoryWorker: TokenUsageWorker
    private var roots: [TokenUsageScanner.Root]
    private let interval: Duration
    private let rules: [String: String]
    private let cache: URL?
    private var billing: LocalBillingEvidence?
    private var loopTask: Task<Void, Never>?
    private var catalogTask: Task<Void, Never>?
    private var auditTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var recent = TokenUsageScanner.LiveFiles()
    private var history: TokenUsageScanner.HistoryIndex?
    private var auditedDay: String?
    private var nextAudit = Date.distantPast
    private var pendingRebuild = false
    private var rescan = false
    private var configurationHome = CodexConfiguration.home()
    private var pricing = PricingSchedule()

    init(
        roots: [TokenUsageScanner.Root] = TokenUsageScanner.defaultRoots(),
        interval: Duration = .seconds(3),
        assumedCodexTiers: [String: String]? = nil,
        defaults: UserDefaults = .standard,
        cacheDirectory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.xiazhibin.codexquota/usage-ledger-v2", isDirectory: true)
    ) {
        rules = assumedCodexTiers
            ?? defaults.dictionary(forKey: "billing.missingCodexServiceTiers.v1") as? [String: String] ?? [:]
        self.cache = cacheDirectory
        self.interval = interval
        let roots = roots.filter { $0.source == .codex }
        billing = roots.first(where: { $0.directory.lastPathComponent == "sessions" }).map {
            let home = $0.directory.deletingLastPathComponent()
            return LocalBillingEvidence(home: home, cacheDirectory: cacheDirectory, supplemental: LocalBillingEvidence.supplementalFile(for: home))
        }
        liveWorker = TokenUsageWorker(roots: roots, rules: rules, cache: cacheDirectory, billing: billing)
        inventoryWorker = TokenUsageWorker(roots: roots, rules: rules, cache: nil)
        self.roots = roots
    }

    func start() {
        guard loopTask == nil else { return }
        let worker = inventoryWorker
        catalogTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                let catalog = await worker.inventory()
                guard !Task.isCancelled, self != nil else { return }
                self?.recent = catalog
                self?.scanNow()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        loopTask = Task { [weak self, interval] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.scanTask == nil { self.scanNow() }
                if self.auditedDay != TokenFormatting.beijingDay(for: Date()) || Date() >= self.nextAudit {
                    self.startAudit()
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stop() {
        loopTask?.cancel(); loopTask = nil
        catalogTask?.cancel(); catalogTask = nil
        auditTask?.cancel(); auditTask = nil
        scanTask?.cancel(); scanTask = nil
        pendingRebuild = false
        rescan = false
        onScanStateChange?(nil)
    }

    func setConfigurationHome(_ home: URL) {
        let home = home.standardizedFileURL
        guard home != configurationHome else { return }
        configurationHome = home
        let running = loopTask != nil
        stop()
        let roots = TokenUsageScanner.defaultRoots(codexHome: home)
        billing = LocalBillingEvidence(home: home, cacheDirectory: cache, supplemental: LocalBillingEvidence.supplementalFile(for: home))
        liveWorker = TokenUsageWorker(roots: roots, rules: rules, cache: cache, billing: billing)
        inventoryWorker = TokenUsageWorker(roots: roots, rules: rules, cache: nil)
        self.roots = roots
        recent = .init()
        history = nil
        auditedDay = nil
        nextAudit = .distantPast
        onHistoryUpdate?(nil)
        if running { start() }
    }

    func rebuild() {
        pendingRebuild = true
        startAudit()
        scanNow()
    }

    func setPricing(_ updated: PricingSchedule) {
        guard updated != pricing else { return }
        let changed = pricing.latest.version != updated.latest.version
        pricing = updated
        guard loopTask != nil else { return }
        // Revalue parsed evidence immediately. The event cache contains no baked-in costs.
        scanNow()
        if changed { startAudit() }
    }

    private func startAudit() {
        guard auditTask == nil else { return }
        let full = pendingRebuild
        pendingRebuild = false
        // Keep the compact lookup index between audits. Release the full set of parsed
        // transcripts when this audit ends; verified per-file cursors are already on disk.
        let historyWorker = TokenUsageWorker(roots: roots, rules: rules, cache: cache, billing: billing)
        auditTask = Task(priority: .utility) { [weak self, pricing] in
            let result = await historyWorker.audit(rebuild: full, pricing: pricing)
            guard !Task.isCancelled, let self, let (usage, index) = result else { return }
            self.auditTask = nil
            self.history = index
            self.auditedDay = usage.day
            self.nextAudit = Date().addingTimeInterval(30 * 60)
            let reprice = self.pricing.latest.version != pricing.latest.version
            if !reprice { self.onHistoryUpdate?(usage) }
            // Never publish the historical total over a newer live sample.
            self.scanNow()
            if reprice || self.pendingRebuild { self.startAudit() }
        }
    }

    func scanNow() {
        guard scanTask == nil else { rescan = true; return }
        rescan = false
        onScanStateChange?(Date())
        scanTask = Task { [weak self, liveWorker, recent, history, pricing] in
            let usage = await liveWorker.live(now: Date(), recent: recent, history: history, pricing: pricing)
            guard !Task.isCancelled, let self else { return }
            self.scanTask = nil
            self.onScanStateChange?(nil)
            if usage.day == TokenFormatting.beijingDay(for: Date()), pricing.latest.version == self.pricing.latest.version { self.onUpdate?(usage) }
            else { self.rescan = true }
            if self.rescan { self.scanNow() }
        }
    }
}

/// Keeps a USD → CNY reference rate, refreshed a few times a day from free public sources.
@MainActor
final class ExchangeRateProvider {
    var onUpdate: ((ExchangeRate) -> Void)?

    private let defaults: UserDefaults
    private let refreshInterval: Duration
    private var loopTask: Task<Void, Never>?
    private static let key = "fx.usdToCNY.v1"
    private static let sources: [(name: String, url: URL)] = [
        ("open.er-api.com", URL(string: "https://open.er-api.com/v6/latest/USD")!),
        ("frankfurter.dev", URL(string: "https://api.frankfurter.dev/v1/latest?base=USD&symbols=CNY")!)
    ]

    private(set) var rate: ExchangeRate

    init(defaults: UserDefaults = .standard, refreshInterval: Duration = .seconds(6 * 3600)) {
        self.defaults = defaults
        self.refreshInterval = refreshInterval
        rate = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(ExchangeRate.self, from: $0) }
            ?? .fallback
        if rate.source != "内置" { rate.cacheStatus = "cached" }
    }

    func start() {
        guard loopTask == nil else { return }
        loopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard let interval = self?.refreshInterval else { return }
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    private func refresh() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        for source in Self.sources {
            guard
                let (data, response) = try? await session.data(from: source.url),
                (response as? HTTPURLResponse)?.statusCode == 200,
                let fresh = ExchangeRate.decode(data, source: source.name)
            else { continue }
            rate = fresh
            if let data = try? JSONEncoder().encode(fresh) {
                defaults.set(data, forKey: Self.key)
            }
            onUpdate?(fresh)
            return
        }
    }
}
