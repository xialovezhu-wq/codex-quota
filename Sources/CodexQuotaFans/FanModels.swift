import Foundation

/// SMC readback, never substituted with a requested target. Zero is a valid stopped fan.
public struct FanReading: Sendable, Equatable, Codable, Identifiable {
    public let id: Int
    public var actualRPM: Int?
    public var targetRPM: Int?
    /// F<n>Mn is the firmware's idle speed, not the minimum writable RPM.
    public var firmwareIdleRPM: Int?
    public var maximumRPM: Int?
    public var hardwareMode: Int?

    public init(id: Int, actualRPM: Int?, targetRPM: Int?, firmwareIdleRPM: Int?,
                maximumRPM: Int?, hardwareMode: Int?) {
        self.id = id
        self.actualRPM = actualRPM
        self.targetRPM = targetRPM
        self.firmwareIdleRPM = firmwareIdleRPM
        self.maximumRPM = maximumRPM
        self.hardwareMode = hardwareMode
    }

    /// FPE2 encodes at most 16383 RPM. Use the actual hardware maximum, including
    /// this Mac's 8250 RPM ceiling, instead of upstream's Intel-era 8000 assumption.
    public var writableMaximum: Int? {
        guard let maximumRPM, (1...16_383).contains(maximumRPM) else { return nil }
        return maximumRPM
    }
}

public struct FanTelemetry: Sendable, Equatable, Codable {
    public var sampledAt: Date
    public var cpuTemperature: Double?
    public var gpuTemperature: Double?
    /// The unfiltered maximum is a separate safety channel.
    public var rawMaximumTemperature: Double?
    public var temperatureSourcesFresh: Bool
    /// nil means the count is unknown; zero requires an actual FNum = 0 read.
    public var fanCount: Int?
    public var fans: [FanReading]
    public var thermalPressure: Bool
    public var error: String?

    public init(sampledAt: Date = Date(), cpuTemperature: Double? = nil,
                gpuTemperature: Double? = nil, rawMaximumTemperature: Double? = nil,
                temperatureSourcesFresh: Bool = false, fanCount: Int? = nil,
                fans: [FanReading] = [], thermalPressure: Bool = false, error: String? = nil) {
        self.sampledAt = sampledAt
        self.cpuTemperature = cpuTemperature
        self.gpuTemperature = gpuTemperature
        self.rawMaximumTemperature = rawMaximumTemperature
        self.temperatureSourcesFresh = temperatureSourcesFresh
        self.fanCount = fanCount
        self.fans = fans
        self.thermalPressure = thermalPressure
        self.error = error
    }
}

public enum FanHelperStatus: String, Sendable, Codable {
    case notPackaged, notRegistered, requiresApproval, connecting, ready, unavailable

    public var label: String {
        switch self {
        case .notPackaged: return "控制服务未签名或未打包"
        case .notRegistered: return "尚未启用后台控制"
        case .requiresApproval: return "等待系统授权"
        case .connecting: return "正在连接控制服务"
        case .ready: return "控制服务已连接"
        case .unavailable: return "控制服务连接不可用"
        }
    }
}

public enum FanControlMode: String, Sendable, Codable {
    case system, acquiring, manual, automatic, restoring, unknown, external

    public var label: String {
        switch self {
        case .system: return "系统自动"
        case .acquiring: return "正在接管"
        case .manual: return "手动"
        case .automatic: return "自动"
        case .restoring: return "正在恢复系统"
        case .unknown: return "模式不可用"
        case .external: return "外部手动控制"
        }
    }
}

public enum FanControlSelection: String, Sendable, Codable, CaseIterable {
    case manual, automatic, system

    public var label: String {
        switch self {
        case .manual: return "手动"
        case .automatic: return "自动"
        case .system: return "系统"
        }
    }
}

public struct FanSnapshot: Sendable, Equatable, Codable {
    public var telemetry = FanTelemetry()
    public var helper: FanHelperStatus = .notPackaged
    public var mode: FanControlMode = .unknown
    /// User-facing selection stays distinct from transient acquisition/restoration.
    public var selection: FanControlSelection = .system
    public var automatic = FanAutomaticSettings()
    public var thermalProtectionActive = false
    public var requestedTargets: [Int: Int] = [:]
    public var message: String?
    public var protectionReason: String?
    public var isSuspended = false

    public init() {}

    public var canStartControl: Bool { controlUnavailableReason(at: Date()) == nil }

    public var canStartManual: Bool {
        canStartControl
    }

    public func controlUnavailableReason(at now: Date) -> String? {
        if helper != .ready { return helper.label }
        if isSuspended { return "睡眠期间暂停风扇控制" }
        if let protectionReason { return protectionReason }
        if let issue = FanSafetyPolicy.reason(for: telemetry, at: now) { return issue }
        if ![.system, .manual, .automatic, .acquiring].contains(mode) { return mode.label }
        return nil
    }

    public var manualUnavailableReason: String? {
        controlUnavailableReason(at: Date())
    }

    public var commonMaximumRPM: Int? {
        let maxima = telemetry.fans.compactMap(\.writableMaximum)
        guard maxima.count == telemetry.fans.count else { return nil }
        return maxima.min()
    }

    public var automaticMaximumRPM: Int? {
        commonMaximumRPM.map { automatic.maximumRPM(hardwareMaximum: $0) }
    }

    public var isControlling: Bool {
        mode == .manual || mode == .automatic || mode == .acquiring
    }

    public var temperatureLabel: String {
        func value(_ t: Double?) -> String { t.map { "\(Int($0.rounded()))°C" } ?? "不可用" }
        return "CPU \(value(telemetry.cpuTemperature)) · GPU \(value(telemetry.gpuTemperature))"
    }

    public var actualRPMLabel: String {
        if telemetry.fanCount == 0 { return "无风扇" }
        guard !telemetry.fans.isEmpty else { return "实际转速不可用" }
        if telemetry.fans.count <= 3 {
            return telemetry.fans.map { "F\($0.id + 1) \($0.actualRPM.map(String.init) ?? "不可用")" }
                .joined(separator: " · ") + " RPM"
        }
        let actual = telemetry.fans.compactMap(\.actualRPM)
        let range = actual.min().flatMap { lo in actual.max().map { "\(lo)–\($0) RPM" } } ?? "不可用"
        return "\(telemetry.fans.count) 个风扇 · 实际 \(range)"
    }
}

public enum FanCommand: Sendable, Equatable {
    case ping, renew, set(fan: Int, rpm: Int), auto(fan: Int)
    public var line: String {
        switch self {
        case .ping: return "PINGV2"
        case .renew: return "RENEWV2"
        case let .set(fan, rpm): return "SETV2 \(fan) \(rpm)"
        case let .auto(fan): return "AUTOV2 \(fan)"
        }
    }
}

public struct FanReply: Sendable, Equatable {
    public var text: String?
    public init(_ text: String?) { self.text = text }
    public var succeeded: Bool { text == "OK" }
    public var leaseState: String? {
        guard let fields = text?.split(separator: " "), fields.count == 4,
              fields[0] == "OK", fields[1] == "pong", fields[2] == "2",
              ["idle", "active", "restoring"].contains(String(fields[3])) else { return nil }
        return String(fields[3])
    }
}

public protocol FanTelemetryReading: Sendable {
    func sample() async -> FanTelemetry
    func reset() async
}

public protocol FanCommandTransport: Sendable {
    func send(_ command: FanCommand) async -> FanReply
    func disconnect() async
}

public enum FanSafetyPolicy {
    /// Invalid telemetry hands control back to firmware. Temperature never disables
    /// manual selection or changes its target; the user explicitly owns that mode.
    /// Automatic control independently retains its raw 85–95°C protection channel.
    public static func reason(for telemetry: FanTelemetry, at now: Date) -> String? {
        if now.timeIntervalSince(telemetry.sampledAt) > 10 ||
            !telemetry.temperatureSourcesFresh ||
            telemetry.rawMaximumTemperature.map({ !$0.isFinite || $0 <= 0 }) != false {
            return "关键温度读数失效"
        }
        if telemetry.fanCount == 0 { return "这台 Mac 未报告风扇" }
        if telemetry.fanCount == nil || telemetry.fans.isEmpty ||
            telemetry.fanCount != telemetry.fans.count { return "风扇遥测不可用" }
        if telemetry.fans.contains(where: { $0.actualRPM == nil || $0.hardwareMode == nil || $0.writableMaximum == nil }) {
            return "关键风扇读数不可用"
        }
        if telemetry.fans.contains(where: { ![0, 1, 3].contains($0.hardwareMode!) }) {
            return "硬件控制模式不可用"
        }
        return nil
    }

    public static func temperatureWarning(for telemetry: FanTelemetry) -> String? {
        if telemetry.thermalPressure { return "系统报告较高温度压力；手动模式仍按你的目标调速" }
        if let temperature = telemetry.rawMaximumTemperature, temperature >= 85 {
            return "原始温度 \(Int(temperature.rounded()))°C；手动模式仍按你的目标调速"
        }
        return nil
    }
}
