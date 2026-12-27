import CodexQuotaCore
import CryptoKit
import Foundation

/// Persist only the kind of issue, attempt dates and a digest for each affected model.
/// A problem must survive several complete checks, including every available fallback.
struct PriceIncident: Codable, Equatable, Sendable {
    struct Failure: Codable, Equatable, Sendable {
        var first: Date
        var last: Date
        var count: Int

        var persistent: Bool { count >= 3 && last.timeIntervalSince(first) >= 15 * 60 }
    }
    enum Action: Equatable { case quiet, notify, clear }
    private var issues: [String: Failure] = [:]
    private var announced = false
    private static let pending = "missing."
    static let storageKey = "pricing.sync.ongoing.v1"

    var warning: String? {
        let affected = issues.filter { $0.value.persistent }.keys
        guard !affected.isEmpty else { return nil }
        var parts = PriceSource.allCases.filter { affected.contains($0.rawValue) }.map { QuotaUI.label($0.name) }
        if affected.contains("cache") { parts.append("Local price cache") }
        let unknown = affected.filter { $0.hasPrefix(Self.pending) }.count
        if unknown > 0 { parts.append(unknown == 1 ? "One model price" : "Prices for \(unknown) models") }
        return parts.joined(separator: ", ") + " could not be updated. Previous rates are in use. Retrying automatically. Right-click for Official Prices."
    }

    /// nil means the corresponding check has not finished (e.g. still repricing).
    /// It must neither consume a retry nor end an existing incident.
    mutating func record(sources: Set<String>? = nil, missing: [String]? = nil, at date: Date) -> Action {
        if let sources { update(sources, isMissing: false, at: date) }
        if let missing {
            let keys = Set(missing.map { id in
                Self.pending + SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
            })
            update(keys, isMissing: true, at: date)
        }
        if warning != nil {
            guard !announced else { return .quiet }
            announced = true
            return .notify
        }
        if announced {
            announced = false
            return .clear
        }
        return .quiet
    }

    private mutating func update(_ keys: Set<String>, isMissing: Bool, at date: Date) {
        issues = issues.filter { $0.key.hasPrefix(Self.pending) != isMissing || keys.contains($0.key) }
        for key in keys {
            if var previous = issues[key], date >= previous.first {
                // Reopening the menu, restarting or repeatedly clicking refresh cannot
                // create three independent failures within the same minute.
                guard date.timeIntervalSince(previous.last) >= 60 else { continue }
                previous.count += 1
                previous.last = date
                issues[key] = previous
            } else { issues[key] = Failure(first: date, last: date, count: 1) }
        }
    }

    static func restore(from defaults: UserDefaults?) -> PriceIncident {
        guard let data = defaults?.data(forKey: storageKey),
              let existing = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return existing
    }

    func save(to defaults: UserDefaults?) {
        guard let defaults else { return }
        if issues.isEmpty { defaults.removeObject(forKey: Self.storageKey) }
        else if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.storageKey) }
    }
}
