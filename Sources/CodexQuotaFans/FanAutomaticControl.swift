// Adapted from FanFan v2.4.0 FanStrategy / ResponseCurve / FanController.
// Copyright (c) 2026 hoobnn. MIT; see ThirdPartyLicenses/FanFan-LICENSE.txt.
import Foundation

public enum FanAutomaticStrategy: String, Sendable, Codable, CaseIterable {
    case powerSaving, balanced, performance

    public var label: String {
        switch self {
        case .powerSaving: return "省电"
        case .balanced: return "均衡"
        case .performance: return "性能"
        }
    }

    public var shippedThreshold: Double {
        switch self {
        case .powerSaving: return 80
        case .balanced: return 75
        case .performance: return 60
        }
    }

    public var shippedMaximumFraction: Double {
        switch self {
        case .powerSaving: return 0.20
        case .balanced: return 0.35
        case .performance: return 0.65
        }
    }

    public var slope: Double { self == .performance ? 0.15 : 0.06 }
}

/// The three shipped upstream curves. The two visible sliders shift the curve's
/// ramp start and ceiling. This is fan response only; it never changes macOS power mode.
public struct FanAutomaticSettings: Sendable, Equatable, Codable {
    public var strategy: FanAutomaticStrategy
    public var threshold: Double
    public var maximumFraction: Double

    public init(strategy: FanAutomaticStrategy = .balanced, threshold: Double? = nil,
                maximumFraction: Double? = nil) {
        self.strategy = strategy
        self.threshold = min(90, max(40, threshold?.isFinite == true ? threshold! : strategy.shippedThreshold))
        self.maximumFraction = min(1, max(0, maximumFraction?.isFinite == true
                                         ? maximumFraction! : strategy.shippedMaximumFraction))
    }

    public var normalized: FanAutomaticSettings {
        .init(strategy: strategy, threshold: threshold, maximumFraction: maximumFraction)
    }

    public func maximumRPM(hardwareMaximum: Int) -> Int {
        min(hardwareMaximum, max(0, Int((Double(hardwareMaximum) * normalized.maximumFraction).rounded())))
    }

    /// Upstream piecewise-linear curve, with a separate unfiltered safety input.
    /// The common ceiling is literal RPM across the fans. At 95°C each fan uses
    /// its own hardware maximum, including fans above the original 8000 assumption.
    public func response(curveTemperature: Double, safetyTemperature: Double,
                         hardwareMaximum: Int, commonMaximum: Int) -> FanAutomaticResponse {
        let settings = normalized
        let top = settings.maximumRPM(hardwareMaximum: commonMaximum)
        let fraction = min(settings.maximumFraction,
                           max(0, (curveTemperature - settings.threshold) * strategy.slope))
        let base = Double(commonMaximum) * fraction
        let ceiling = Self.softCeiling(userCeiling: top, hardwareMaximum: hardwareMaximum,
                                       temperature: safetyTemperature)
        let floor = Self.softCeiling(userCeiling: 0, hardwareMaximum: hardwareMaximum,
                                     temperature: safetyTemperature)
        let target = safetyTemperature >= 95 ? hardwareMaximum
            : min(ceiling, max(floor, Int(base.rounded())))
        return .init(rpm: target, ceiling: ceiling, userCeiling: top, protectionFloor: floor)
    }

    /// FanFan's smoothstep protection band: user ceiling at 85°C, hardware max at 95°C.
    public static func softCeiling(userCeiling: Int, hardwareMaximum: Int, temperature: Double) -> Int {
        let ceiling = min(userCeiling, hardwareMaximum)
        guard hardwareMaximum > ceiling else { return ceiling }
        if temperature <= 85 { return ceiling }
        if temperature >= 95 { return hardwareMaximum }
        let t = (temperature - 85) / 10
        let eased = t * t * (3 - 2 * t)
        return max(ceiling, min(hardwareMaximum,
                               Int((Double(ceiling) + eased * Double(hardwareMaximum - ceiling)).rounded())))
    }
}

public struct FanAutomaticResponse: Sendable, Equatable {
    public var rpm: Int
    public var ceiling: Int
    public var userCeiling: Int
    public var protectionFloor: Int
}

/// Pure control-loop state, independently testable without SMC, UI or a helper.
/// Mirrors upstream EMA, asymmetric dead bands, 8-second hold, gradual descent,
/// and 30-second stop delay. Raw critical heat bypasses every noise optimisation.
struct FanAutomaticRegulator: Sendable {
    private var smoothed: Double?
    private var lastTargets: [Int: Int] = [:]
    private var lastChanged: Date?
    private var descending: Set<Int> = []
    private var floorSince: [Int: Date] = [:]
    private var lastEvaluation: Date?

    mutating func reset() { self = .init() }

    mutating func targets(telemetry: FanTelemetry, settings: FanAutomaticSettings,
                          at now: Date, force: Bool = false) -> [Int: Int]? {
        guard let rawSafety = telemetry.rawMaximumTemperature,
              let commonMaximum = telemetry.fans.compactMap(\.writableMaximum).min(),
              !telemetry.fans.isEmpty else { return nil }
        let safety = telemetry.thermalPressure ? max(95, rawSafety) : rawSafety
        let critical = safety >= 95
        if !force, !critical, let lastEvaluation, now.timeIntervalSince(lastEvaluation) < 2 { return nil }
        lastEvaluation = now
        let display = max(telemetry.cpuTemperature ?? 0, telemetry.gpuTemperature ?? 0)
        let raw = display > 0 ? display : safety
        smoothed = smoothed.map { $0 + 0.3 * (raw - $0) } ?? raw
        let first = lastTargets.isEmpty
        var output = lastTargets
        for fan in telemetry.fans {
            guard let maximum = fan.writableMaximum else { return nil }
            let response = settings.response(curveTemperature: smoothed!, safetyTemperature: safety,
                                             hardwareMaximum: maximum, commonMaximum: commonMaximum)
            let previous = lastTargets[fan.id] ?? fan.actualRPM ?? fan.firmwareIdleRPM ?? 0
            var target = response.rpm
            if target == 0 {
                if floorSince[fan.id] == nil { floorSince[fan.id] = now }
                if now.timeIntervalSince(floorSince[fan.id]!) < 30 {
                    // Do not stop/restart on every small excursion around the ramp start.
                    target = previous == 0 ? 0 : min(response.ceiling, max(1_000, min(previous, 1_500)))
                }
            } else {
                floorSince[fan.id] = nil
            }
            let delta = target - previous
            let downUnderWay = descending.contains(fan.id)
            let clearsBand = delta >= 200 || delta <= -450 || (delta < 0 && downUnderWay)
            let stopReady = target == 0 && floorSince[fan.id].map { now.timeIntervalSince($0) >= 30 } == true
            let holdFinished = lastChanged.map { now.timeIntervalSince($0) >= 8 } ?? true
            let canChange = first || force || critical || delta >= 500 ||
                (clearsBand && holdFinished) || (downUnderWay && delta < 0) || stopReady
            guard canChange else { continue }
            let next: Int
            if critical {
                next = maximum
            } else if delta > 0 {
                next = min(target, previous + 800)
            } else {
                next = max(target, previous - 250)
            }
            // The raw protection floor is immediate. Cooling can descend gradually,
            // while ordinary targets remain within the visible maximum.
            output[fan.id] = min(maximum, max(response.protectionFloor, min(response.ceiling, next)))
            if output[fan.id]! > target { descending.insert(fan.id) }
            else { descending.remove(fan.id) }
        }
        guard first || output != lastTargets else { return nil }
        lastTargets = output
        lastChanged = now
        return output
    }
}
