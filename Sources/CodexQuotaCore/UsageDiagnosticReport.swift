import Foundation

/// Exportable usage metadata only. Does not contain credentials, email, conversation text, or request IDs.
public struct UsageDiagnosticReport: Codable, Sendable {
    public let generatedAt: Date
    public let officialQuota: QuotaSnapshot?
    public let officialUsage: AccountTokenUsage?
    public let usageFetchState: UsageFetchState
    public let identity: OfficialIdentityContext?
    public let local: DailyTokenUsage?
    public let fullAudit: DailyTokenUsage?
    public let exchangeRate: ExchangeRate
    public let comparison: String
    public let scopes: [String: String]

    public init(quota: QuotaSnapshot?, usage: AccountTokenUsage?, usageState: UsageFetchState,
                identity: OfficialIdentityContext?, local: DailyTokenUsage?, exchangeRate: ExchangeRate,
                fullAudit: DailyTokenUsage? = nil, now: Date = Date(), userHome: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        func redacted(_ value: OfficialIdentityContext?) -> OfficialIdentityContext? {
            guard var value else { return nil }
            if value.configurationHome.hasPrefix(userHome + "/") {
                value.configurationHome = "~" + value.configurationHome.dropFirst(userHome.count)
            }
            if value.executablePath.hasPrefix(userHome + "/") {
                value.executablePath = "~" + value.executablePath.dropFirst(userHome.count)
            }
            return value
        }
        generatedAt = now
        officialQuota = quota
        var official = usage
        official?.identity = redacted(usage?.identity)
        officialUsage = official
        usageFetchState = usageState
        self.identity = redacted(identity)
        func redactUsage(_ usage: DailyTokenUsage?) -> DailyTokenUsage? {
            guard var usage else { return nil }
            usage.unreadablePaths = usage.unreadablePaths.indices.map { "unreadable-path-\($0 + 1)" }
            usage.health.roots = Dictionary(uniqueKeysWithValues: usage.health.roots.sorted(by: { $0.key < $1.key }).enumerated().map {
                ("configured-root-\($0.offset + 1)", $0.element.value)
            })
            return usage
        }
        self.local = redactUsage(local)
        self.fullAudit = redactUsage(fullAudit)
        self.exchangeRate = exchangeRate
        comparison = "notComparable: server day boundary/timezone and token definition not confirmed; local home coverage is not verified to match official account scope. No error rate or inferred missing requests."
        scopes = ["officialQuota": "account/rateLimits/read; server windows and reset times",
                  "officialTokens": "account/usage/read; original server date labels; missing != zero",
                  "localTokens": "observed local Codex home logs, all local account history; Asia/Shanghai",
                  "freeAutoReviews": "ChatGPT-signed codex-auto-review safety checks are included once in local token counts and excluded from charges and plan limits. freeAutoReviews is a subset of each subtotal. No zero API rate is inferred. \(ModelPriceBook.autoReviewPolicyURL)",
                  "price": "local.codex retains the API list-price comparison for rollouts. local.billing reports included Codex reference value and local API estimates separately, in USD. Day boundary: Asia/Shanghai. Unknown API write lifetimes use 30m with a separate 12h contingency.",
                  "scanHealth": "local covers the live sample; fullAudit covers the last full history sweep at its own time"]
    }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}
