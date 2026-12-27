import Foundation
import CryptoKit

/// Immutable during each scan. The first verified rate for a previously missing item
/// fills earlier gaps. Later changes take effect when observed unless the price sheet
/// explicitly schedules a transition (such as the Ultrafast promotion).
public struct PricingSchedule: Codable, Sendable, Equatable {
    public struct Revision: Codable, Sendable, Equatable {
        public let observedAt: Date
        public let book: PricingProvenance
    }

    public struct Check: Codable, Sendable, Equatable {
        public let at: Date
        public let ids: [String]
        public let digest: String
        public let changedAt: Date?
        public let changedIDs: [String]
        public let publication: PricePublication.Route?
        public let adapted: Bool?
        public let verifiedURL: String?
        /// Formerly listed IDs still priced from cache. Recheck if one is actually in use.
        public let retainedIDs: [String]?
    }

    public private(set) var revisions: [Revision] = []
    public private(set) var checks: [String: Check] = [:]
    public init() {}

    public var latest: PricingProvenance { revisions.last?.book ?? ModelPriceBook.provenance }
    public func check(_ source: PriceSource) -> Check? { checks[source.rawValue] }
    public var lastCompleteCheck: Date? {
        let dates = PriceSource.allCases.compactMap { check($0)?.at }
        return dates.count == PriceSource.allCases.count ? dates.min() : nil
    }

    func index(at stamp: Date) -> Int {
        guard revisions.count > 1 else { return 0 }
        return revisions.lastIndex { $0.observedAt <= stamp } ?? 0
    }

    func book(at index: Int) -> PricingProvenance {
        revisions.isEmpty ? ModelPriceBook.provenance : revisions[index].book
    }

    func cost(of event: UsageEvent, index: Int, included: Bool) -> Double? {
        // For a charge which was already known, stop at the applicable version. Only
        // unresolved components (a new ID, tier or write category) can look ahead.
        for i in index..<max(1, revisions.count) {
            let price = book(at: i)
            if included {
                if let result = ModelPriceBook.includedValue(of: event, using: price) { return result }
            } else if let result = ModelPriceBook.cost(of: event, using: price) { return result }
        }
        return nil
    }

    public func apiCost(of event: UsageEvent) -> Double? {
        cost(of: event, index: index(at: event.timestamp), included: false)
    }

    public func includedValue(of event: UsageEvent) -> Double? {
        cost(of: event, index: index(at: event.timestamp), included: true)
    }

    /// The public sources are independent: a temporary help-center error must not prevent
    /// the official API and included-speed sheets from being installed.
    @discardableResult
    public mutating func ingest(_ data: Data, source: PriceSource, at now: Date) throws -> [String] {
        try install(PriceReading(data, from: PricePublication(source)), at: now)
    }

    @discardableResult
    public mutating func install(_ reading: PriceReading, at now: Date) throws -> [String] {
        let source = reading.publication.source
        let prior = check(source)
        guard now >= (revisions.last?.observedAt ?? .distantPast), now >= (prior?.at ?? .distantPast)
        else { throw PriceDocument.Invalid.schedule }
        let parsed = reading.document
        let old = latest
        var rates = old.rates
        var plan = old.includedSpeeds ?? [:]
        var free = old.autoReviewFree ?? true
        var changed: [String] = []
        let ids: [String]
        switch parsed {
        case .api(let values):
            ids = values.keys.sorted()
            for (model, price) in values where rates[model] != price {
                // A responsive site can expose a valid but collapsed table. Losing a
                // previously published tier or write category is not evidence of zero cost.
                if prior?.ids.contains(model) == true, let previous = rates[model] {
                    try Self.checkCoverage(old: previous, new: price, now: now)
                }
                changed.append(model)
                rates[model] = price
            }
        case .plan(let values):
            ids = values.keys.sorted()
            for (model, factors) in values where plan[model] != factors {
                if prior?.ids.contains(model) == true, let old = plan[model],
                   (old.fast != nil && factors.fast == nil || old.ultrafast != nil && factors.ultrafast == nil) {
                    throw PriceDocument.Invalid.incomplete
                }
                changed.append(model)
                plan[model] = factors
            }
        case .review(let isFree):
            ids = [ModelPriceBook.autoReviewModelID]
            if isFree != free { changed.append(ModelPriceBook.autoReviewModelID) }
            free = isFree
        }
        // Reject a truncated/replaced document. A single removed or renamed model
        // retains its last known schedule; only a published row can reprice it.
        if let previous = prior?.ids, Set(previous).intersection(ids).count * 3 < previous.count * 2 {
            throw PriceDocument.Invalid.incomplete
        }
        if case .api(let values) = parsed, prior == nil {
            guard Set(values.keys).intersection(ModelPriceBook.provenance.rates.keys).count >= 4
            else { throw PriceDocument.Invalid.incomplete }
        }
        changed.sort()
        let digest = reading.digest
        let retained = Set(prior?.ids ?? []).union(prior?.retainedIDs ?? []).subtracting(ids)
        let record = Check(at: now, ids: ids, digest: digest,
                           changedAt: changed.isEmpty ? prior?.changedAt : now,
                           changedIDs: changed.isEmpty ? (prior?.changedIDs ?? []) : changed,
                           publication: reading.publication.route,
                           adapted: reading.adapted, verifiedURL: reading.publication.url.absoluteString,
                           retainedIDs: retained.isEmpty ? nil : retained.sorted())
        checks[source.rawValue] = record
        guard !changed.isEmpty || revisions.isEmpty || prior == nil else { return [] }
        let date = TokenFormatting.beijingDay(for: now)
        let identity = Self.digest(Data(PriceSource.allCases.map { checks[$0.rawValue]?.digest ?? "bundled" }
            .joined(separator: "|").utf8)).prefix(12)
        let book = PricingProvenance(
            version: "openai-\(date)-\(identity)", checkedOn: date, sourceURL: PriceSource.api.url.absoluteString,
            effectiveScope: "Official per-million USD tables with last-known fallbacks. Included valuation uses Standard rates and the Included usage column from \(PriceSource.plan.url.absoluteString). Exact dates in published schedules take precedence. Otherwise the first verified price fills gaps and later changes start when observed. See pricingChecks for source coverage.",
            rates: rates, chatGPTAutoReviewPolicyURL: ModelPriceBook.autoReviewPolicyURL, includedSpeeds: plan, autoReviewFree: free)
        if revisions.last?.observedAt == now { revisions.removeLast() }
        revisions.append(Revision(observedAt: now, book: book))
        // Only the current Beijing day is shown. Keep every recent change plus the
        // last preceding price book for a day crossing or an offline restart.
        let boundary = now.addingTimeInterval(-3 * 86_400)
        if let index = revisions.lastIndex(where: { $0.observedAt < boundary }), index > 0 {
            revisions.removeFirst(index)
        }
        return changed
    }

    private static func checkCoverage(old: ModelPriceBook.OpenAIPrice, new: ModelPriceBook.OpenAIPrice, now: Date) throws {
        let before = [old.standard, old.longContext, old.fast, old.fastLongContext, old.ultrafast, old.ultrafastLongContext]
        let after = [new.standard, new.longContext, new.fast, new.fastLongContext, new.ultrafast, new.ultrafastLongContext]
        for (a, b) in zip(before, after) {
            guard let a else { continue }
            guard let b, a.cachedInput == nil || b.cachedInput != nil,
                  a.cacheWrite == nil || b.cacheWrite != nil, a.cacheWriteLong == nil || b.cacheWriteLong != nil
            else { throw PriceDocument.Invalid.incomplete }
        }
        if let change = old.ultrafastRateChange, change.effectiveAt > now, new.ultrafastRateChange == nil {
            throw PriceDocument.Invalid.schedule
        }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Persist only validated numeric data, provenance and public model IDs. The app keeps
/// the previous known-good generation and never substitutes an HTTP error page.
public struct PriceCache: Sendable {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    private var file: URL { directory.appendingPathComponent("prices-v1.json") }
    private var backup: URL { directory.appendingPathComponent("prices-v1.previous.json") }

    private struct Envelope: Codable {
        let schema: Int
        let checksum: String
        let payload: Data
    }

    private func decode(_ data: Data) throws -> PricingSchedule {
        guard data.count <= 8 * 1024 * 1024 else { throw PriceDocument.Invalid.incomplete }
        let env = try JSONDecoder().decode(Envelope.self, from: data)
        guard env.schema == 1, env.checksum == PricingSchedule.digest(env.payload) else { throw PriceDocument.Invalid.encoding }
        let result = try JSONDecoder().decode(PricingSchedule.self, from: env.payload)
        guard !result.revisions.isEmpty, !result.checks.isEmpty, !result.latest.rates.isEmpty,
              result.checks.values.allSatisfy({ $0.at <= Date().addingTimeInterval(300) })
        else { throw PriceDocument.Invalid.incomplete }
        return result
    }

    public func load() -> PricingSchedule? {
        for url in [file, backup] {
            if let data = try? Data(contentsOf: url, options: .mappedIfSafe), let value = try? decode(data) { return value }
        }
        return nil
    }

    public func save(_ prices: PricingSchedule) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(prices)
        let data = try encoder.encode(Envelope(schema: 1, checksum: PricingSchedule.digest(payload), payload: payload))
        guard try decode(data) == prices else { throw PriceDocument.Invalid.encoding }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let old = try? Data(contentsOf: file, options: .mappedIfSafe), (try? decode(old)) != nil {
            try old.write(to: backup, options: .atomic)
        }
        try data.write(to: file, options: .atomic)
        guard try decode(Data(contentsOf: file)) == prices else { throw PriceDocument.Invalid.encoding }
    }
}
