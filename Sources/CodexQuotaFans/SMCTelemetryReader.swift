// SMC layout, decoding and sensor discovery adapted from FanFan v2.4.0 SystemMonitor.
// Copyright (c) 2026 hoobnn. MIT; see ThirdPartyLicenses/FanFan-LICENSE.txt.
import Foundation
import IOKit

/// The connection, caches, discovery and every blocking IOKit operation stay on this actor.
/// Initialization does no I/O; offline previews never open AppleSMC.
public actor SMCTelemetryReader: FanTelemetryReading {
    private let smc = SMCReadConnection()
    private var cpuKeys: [String] = []
    private var gpuKeys: [String] = []
    private var discoveryAt = Date.distantPast
    private var knownFanIDs: [Int] = []
    private var lastCPU: Date?
    private var lastGPU: Date?
    private var cpuDisplay = TemperatureDisplaySource(medianWindow: 3)
    private var gpuDisplay = TemperatureDisplaySource(medianWindow: 3)
    private var failures = 0

    public init() {}

    public func reset() {
        smc.close()
        cpuKeys = []
        gpuKeys = []
        discoveryAt = .distantPast
        lastCPU = nil
        lastGPU = nil
        cpuDisplay = TemperatureDisplaySource(medianWindow: 3)
        gpuDisplay = TemperatureDisplaySource(medianWindow: 3)
    }

    public func sample() -> FanTelemetry {
        let now = Date()
        guard smc.open() else {
            return FanTelemetry(sampledAt: now, error: "无法读取 AppleSMC（\(smc.lastError)）")
        }
        if now.timeIntervalSince(discoveryAt) >= 30 && (cpuKeys.isEmpty || gpuKeys.isEmpty) {
            discoverSensors()
            discoveryAt = now
        }
        let cpu = liveTemperatures(cpuKeys)
        let gpu = liveTemperatures(gpuKeys)
        if !cpu.isEmpty { lastCPU = now }
        if !gpu.isEmpty { lastGPU = now }
        let cpuFresh = lastCPU.map { now.timeIntervalSince($0) <= 10 } ?? false
        let gpuFresh = lastGPU.map { now.timeIntervalSince($0) <= 10 } ?? false
        let displayedCPU = cpuDisplay.update(cpu, isFresh: cpuFresh).values.max()
        let displayedGPU = gpuDisplay.update(gpu, isFresh: gpuFresh).values.max()
        let sourcesFresh = (lastCPU != nil || lastGPU != nil) &&
            (lastCPU == nil || cpuFresh) && (lastGPU == nil || gpuFresh)
        let rawMaximum = Array(cpu.values).appending(contentsOf: gpu.values).max()

        var count: Int?
        if let raw = smc.number("FNum"), let n = Int(exactly: raw), (0...8).contains(n) {
            count = n
            knownFanIDs = Array(0..<n)
        } else {
            let detected = (0..<8).filter { smc.number("F\($0)Ac") != nil }
            if !detected.isEmpty { knownFanIDs = detected; count = detected.count }
            // A missing FNum and no readable actual keys is unknown, not a fanless Mac.
        }
        let fans = knownFanIDs.map { id in
            FanReading(
                id: id,
                actualRPM: rpm("F\(id)Ac"),
                targetRPM: rpm("F\(id)Tg"),
                firmwareIdleRPM: rpm("F\(id)Mn"),
                maximumRPM: rpm("F\(id)Mx"),
                hardwareMode: smc.number("F\(id)Md").flatMap(Int.init(exactly:))
                    ?? smc.number("F\(id)md").flatMap(Int.init(exactly:))
            )
        }
        if cpu.isEmpty && gpu.isEmpty { failures += 1 } else { failures = 0 }
        if failures >= 10 {
            // Retry on a new handle; keep previous fan identities while readings are unavailable.
            reset()
            failures = 0
        }
        let pressure = ProcessInfo.processInfo.thermalState
        return FanTelemetry(sampledAt: now, cpuTemperature: displayedCPU, gpuTemperature: displayedGPU,
                            rawMaximumTemperature: rawMaximum, temperatureSourcesFresh: sourcesFresh,
                            fanCount: count, fans: fans,
                            thermalPressure: pressure == .serious || pressure == .critical,
                            error: rawMaximum == nil ? "CPU／GPU 当前温度读数不可用" : nil)
    }

    private func rpm(_ key: String) -> Int? {
        guard let value = smc.number(key), value.isFinite, (0...100_000).contains(value) else { return nil }
        return Int(exactly: value.rounded())
    }

    private func liveTemperatures(_ keys: [String]) -> [String: Double] {
        var values: [String: Double] = [:]
        for key in keys {
            guard let t = smc.number(key), t > 10, t < 150,
                  abs(t - 40) >= 0.001 else { continue }
            values[key] = t
        }
        return values
    }

    private func discoverSensors() {
        var cpu = Set(["TC0P", "TCXC", "TC0E", "TC0F", "TC0D", "TC1C",
                       "TC2C", "TC3C", "TC4C", "Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0b"])
        var gpu = Set(["TGDD", "TG0P", "TG0D", "TG0E", "TG0F"])
        if let count = smc.number("#KEY").flatMap(Int.init(exactly:)), (1..<8192).contains(count) {
            for index in 0..<count {
                guard let key = smc.key(at: index) else { continue }
                // Keep every die key, including currently gated cores. Do not select only
                // today's hot keys or a display-capped subset as tomorrow's safety input.
                if key.hasPrefix("TC") || key.hasPrefix("Tp") { cpu.insert(key) }
                if key.hasPrefix("TG") || key.hasPrefix("Tg") { gpu.insert(key) }
            }
        }
        cpuKeys = cpu.sorted()
        gpuKeys = gpu.sorted()
    }
}

private extension Array {
    func appending<S: Sequence>(contentsOf other: S) -> [Element] where S.Element == Element {
        self + other
    }
}

private typealias SMCBytes = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)

private struct SMCVersion {
    var major: UInt8 = 0
    var minor: UInt8 = 0
    var build: UInt8 = 0
    var reserved: UInt8 = 0
    var release: UInt16 = 0
}
private struct SMCPowerLimits {
    var version: UInt16 = 0
    var length: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
}
private struct SMCKeyInfo {
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
}
private struct SMCParameters {
    var key: UInt32 = 0
    var vers = SMCVersion()
    var pLimitData = SMCPowerLimits()
    var keyInfo = SMCKeyInfo()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: SMCBytes = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
}

/// Actor-confined, read-only SMC connection. There is deliberately no write method.
private final class SMCReadConnection {
    private var connection: io_connect_t = 0
    private var cache: [UInt32: SMCKeyInfo] = [:]
    var lastError: Int32 = 0

    deinit { close() }

    func open() -> Bool {
        if connection != 0 { return true }
        let device = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard device != 0 else { lastError = kIOReturnNotFound; return false }
        defer { IOObjectRelease(device) }
        lastError = IOServiceOpen(device, mach_task_self_, 0, &connection)
        return lastError == kIOReturnSuccess
    }

    func close() {
        if connection != 0 { IOServiceClose(connection); connection = 0 }
        cache = [:]
    }

    private func call(_ input: inout SMCParameters) -> SMCParameters? {
        guard connection != 0 else { return nil }
        var output = SMCParameters()
        var size = MemoryLayout<SMCParameters>.size
        let result = IOConnectCallStructMethod(connection, 2, &input, size, &output, &size)
        guard result == kIOReturnSuccess, output.result == 0 else { return nil }
        return output
    }

    func key(at index: Int) -> String? {
        var input = SMCParameters()
        input.data8 = 8
        input.data32 = UInt32(index)
        guard let code = call(&input)?.key, code != 0 else { return nil }
        return Self.string(code)
    }

    func number(_ key: String) -> Double? {
        let code = key.utf8.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        var info: SMCKeyInfo
        if let existing = cache[code] {
            info = existing
        } else {
            var input = SMCParameters()
            input.key = code
            input.data8 = 9
            guard let output = call(&input), (1...32).contains(output.keyInfo.dataSize) else { return nil }
            info = output.keyInfo
            cache[code] = info
        }
        var input = SMCParameters()
        input.key = code
        input.keyInfo = info
        input.data8 = 5
        guard let output = call(&input) else { return nil }
        let b = output.bytes
        let type = Self.string(info.dataType)
        switch (type, info.dataSize) {
        case ("flt ", 4):
            let bits = UInt32(b.0) | (UInt32(b.1) << 8) | (UInt32(b.2) << 16) | (UInt32(b.3) << 24)
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        case ("sp78", 2):
            return Double(Int16(bitPattern: UInt16(b.0) << 8 | UInt16(b.1))) / 256
        case ("fpe2", 2): return Double((UInt16(b.0) << 8 | UInt16(b.1))) / 4
        case ("ui8 ", 1): return Double(b.0)
        case ("ui16", 2): return Double(UInt16(b.0) << 8 | UInt16(b.1))
        case ("ui32", 4):
            return Double(UInt32(b.0) << 24 | UInt32(b.1) << 16 | UInt32(b.2) << 8 | UInt32(b.3))
        case ("si16", 2): return Double(Int16(bitPattern: UInt16(b.0) << 8 | UInt16(b.1)))
        default: return nil
        }
    }

    private static func string(_ code: UInt32) -> String {
        String(bytes: [UInt8((code >> 24) & 255), UInt8((code >> 16) & 255),
                       UInt8((code >> 8) & 255), UInt8(code & 255)], encoding: .ascii) ?? ""
    }
}
