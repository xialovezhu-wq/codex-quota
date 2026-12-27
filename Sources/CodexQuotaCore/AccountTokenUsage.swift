import Foundation

/// Account-wide activity returned by `account/usage/read`, independent of local rollout coverage.
/// Bucket dates are preserved exactly as the service returns them. A missing day is not zero.
public struct AccountTokenUsage: Codable, Equatable, Sendable {
    public struct Summary: Codable, Equatable, Sendable {
        public let lifetimeTokens: Int64?
        public let peakDailyTokens: Int64?
        public let longestRunningTurnSec: Double?
        public let currentStreakDays: Int64?
        public let longestStreakDays: Int64?
    }

    public struct Bucket: Codable, Equatable, Sendable {
        public let startDate: String
        public let tokens: Int64
    }

    public struct Week: Equatable, Sendable {
        public let startDay: String
        public let endDay: String
        public let tokens: Int64?
        public let complete: Bool
    }

    public let summary: Summary?
    public let dailyUsageBuckets: [Bucket]?
    public enum FieldPresence: String, Codable, Sendable { case missing, null, value }
    public let fetchedAt: Date
    public let source: String
    public let summaryPresence: FieldPresence
    public let bucketsPresence: FieldPresence
    public var identity: OfficialIdentityContext?
    public let dayBoundary: String


    public var latestDay: String? { dailyUsageBuckets?.map(\.startDate).max() }

    public func tokens(on day: String) -> Int64? {
        dailyUsageBuckets?.first { $0.startDate == day }?.tokens
    }

    public func previousCalendarWeek(relativeTo now: Date = Date()) -> Week {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TokenFormatting.beijing
        let thisMonday = calendar.dateInterval(of: .weekOfYear, for: now)!.start
        let start = calendar.date(byAdding: .day, value: -7, to: thisMonday)!
        let end = calendar.date(byAdding: .day, value: -1, to: thisMonday)!
        let startDay = TokenFormatting.beijingDay(for: start)
        let endDay = TokenFormatting.beijingDay(for: end)
        let buckets = dailyUsageBuckets?.filter { $0.startDate >= startDay && $0.startDate <= endDay }
        // Empty or not-yet-published ranges remain unavailable; don't present them as measured zero.
        let covered = buckets?.count == 7
        let tokens = buckets.flatMap { values -> Int64? in
            if !covered { return nil }
            return values.reduce(0) { $0 + $1.tokens }
        }
        return Week(startDay: startDay, endDay: endDay, tokens: tokens, complete: covered)
    }

    public static func decodeResponse(_ data: Data, now: Date = Date()) throws -> AccountTokenUsage {
        struct Payload: Decodable { let summary: Summary?; let dailyUsageBuckets: [Bucket]? }
        struct RemoteError: Decodable { let message: String }
        struct Envelope: Decodable { let result: Payload?; let error: RemoteError? }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            throw RateLimitDecodeError.invalidEnvelope
        }
        if let error = envelope.error { throw RateLimitDecodeError.remoteError(error.message) }
        guard let result = envelope.result else {
            throw RateLimitDecodeError.invalidEnvelope
        }
        for value in [result.summary?.lifetimeTokens, result.summary?.peakDailyTokens, result.summary?.currentStreakDays, result.summary?.longestStreakDays].compactMap({ $0 }) {
            guard value >= 0 else { throw RateLimitDecodeError.invalidEnvelope }
        }
        if let seconds = result.summary?.longestRunningTurnSec, !seconds.isFinite || seconds < 0 {
            throw RateLimitDecodeError.invalidEnvelope
        }
        var dates = Set<String>()
        var sum: Int64 = 0
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        for bucket in result.dailyUsageBuckets ?? [] {
            guard bucket.tokens >= 0, dates.insert(bucket.startDate).inserted,
                  let date = formatter.date(from: bucket.startDate), formatter.string(from: date) == bucket.startDate else {
                throw RateLimitDecodeError.invalidEnvelope
            }
            let addition = sum.addingReportingOverflow(bucket.tokens)
            guard !addition.overflow else { throw RateLimitDecodeError.invalidEnvelope }
            sum = addition.partialValue
        }
        let object = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["result"] as? [String: Any] ?? [:]
        func presence(_ key: String) -> FieldPresence {
            guard let value = object[key] else { return .missing }
            return value is NSNull ? .null : .value
        }
        return AccountTokenUsage(summary: result.summary, dailyUsageBuckets: result.dailyUsageBuckets, fetchedAt: now,
                                 source: "account/usage/read", summaryPresence: presence("summary"),
                                 bucketsPresence: presence("dailyUsageBuckets"), identity: nil,
                                 dayBoundary: "server-defined (timezone not supplied)")
    }
}
