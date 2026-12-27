// Adapted from FanFan v2.4.0 FanController / FanControlViewModel.
// Copyright (c) 2026 hoobnn. MIT; see ThirdPartyLicenses/FanFan-LICENSE.txt.
import Foundation

/// Application-lifetime owner. The actor owns policy, not a View or a window.
/// A single drain serializes SET, renewal and AUTO across all actor suspension points.
public actor FanControlService {
    private let reader: any FanTelemetryReading
    private let transport: any FanCommandTransport
    private let now: @Sendable () -> Date
    private let requiresUIHeartbeat: Bool
    private var lastUIHeartbeat: Date
    private var state = FanSnapshot()
    private var sampler: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var isDraining = false
    private var generation: UInt64 = 0
    private var pendingTargets: [Int: Int]?
    private var restorePending = false
    private var renewPending = false
    private var touchedFans: Set<Int> = []
    private var wantsControl = false
    private var regulator = FanAutomaticRegulator()
    private var stopped = false
    private var lastRenewal = Date.distantPast
    private var nextRestoreAttempt = Date.distantPast
    private var restoreAttempts = 0
    private var spinupBegan: [Int: Date] = [:]

    public init(reader: any FanTelemetryReading, transport: any FanCommandTransport,
                now: @escaping @Sendable () -> Date = { Date() }, requiresUIHeartbeat: Bool = false) {
        self.reader = reader
        self.transport = transport
        self.now = now
        self.requiresUIHeartbeat = requiresUIHeartbeat
        self.lastUIHeartbeat = now()
    }

    public func noteUIHeartbeat() { lastUIHeartbeat = now() }

    public func snapshot() -> FanSnapshot {
        // A stuck SMC read must not leave an apparently live manual UI. Renewal also
        // stops, so the daemon's independent ten-second lease still protects hardware.
        if now().timeIntervalSince(state.telemetry.sampledAt) > 10 {
            state.telemetry.cpuTemperature = nil
            state.telemetry.gpuTemperature = nil
            state.telemetry.rawMaximumTemperature = nil
            state.telemetry.temperatureSourcesFresh = false
            for index in state.telemetry.fans.indices {
                state.telemetry.fans[index].actualRPM = nil
                state.telemetry.fans[index].hardwareMode = nil
            }
            if wantsControl {
                state.protectionReason = "关键遥测超过 10 秒未更新"
                requestRestore(reason: "关键遥测失效，正在交还系统控制")
            } else if !restorePending {
                state.mode = .unknown
            }
        }
        return state
    }

    public func start() {
        guard sampler == nil, !stopped else { return }
        sampler = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    public func setHelperStatus(_ status: FanHelperStatus) {
        // An authorization check is not evidence of a working XPC connection.
        if status == .connecting && state.helper == .ready { return }
        state.helper = status
        if wantsControl && status != .ready && status != .connecting {
            requestRestore(reason: "后台控制连接失效，正在恢复系统控制")
        }
    }

    public func probeConnection() async {
        guard !stopped, [.connecting, .ready, .unavailable].contains(state.helper),
              !isDraining else { return }
        let reply = await transport.send(.ping)
        if reply.leaseState != nil {
            state.helper = .ready
        } else {
            state.helper = .unavailable
            if wantsControl { requestRestore(reason: "控制连接失效，正在恢复系统控制") }
        }
    }

    public func refresh() async {
        guard !stopped, !state.isSuspended else { return }
        let sample = await reader.sample()
        guard !stopped, !state.isSuspended else { return }
        state.telemetry = sample
        let now = now()
        if wantsControl && requiresUIHeartbeat && now.timeIntervalSince(lastUIHeartbeat) > 10 {
            requestRestore(reason: "应用超过 10 秒未响应，正在恢复系统控制")
        }
        let issue = FanSafetyPolicy.reason(for: sample, at: now)
        if wantsControl, let issue {
            state.protectionReason = issue
            requestRestore(reason: "\(issue)，正在交还系统控制")
        } else if state.protectionReason != nil, issue == nil {
            state.protectionReason = nil
        }
        // A live sensor returning zero is different from a missing read. Detect a fan which
        // never spins up under a nonzero target, after allowing ten seconds for acceleration.
        if wantsControl, sample.fans.contains(where: {
               (state.requestedTargets[$0.id] ?? 0) >= 1_000 && ($0.actualRPM ?? 0) == 0 &&
               spinupBegan[$0.id].map { now.timeIntervalSince($0) >= 10 } == true
           }) {
            state.protectionReason = "风扇未反馈起转"
            requestRestore(reason: "风扇未反馈起转，正在交还系统控制")
        }
        if !wantsControl, !restorePending, !isDraining {
            updateObservedMode()
        } else if wantsControl, (state.mode == .manual || state.mode == .automatic),
                  sample.fans.contains(where: { $0.hardwareMode != 1 }) {
            requestRestore(reason: "固件已改变控制模式；保留系统控制")
        }
        if restorePending, now >= nextRestoreAttempt { kickDrain() }
        if wantsControl, state.selection == .automatic { advanceAutomatic() }
        if wantsControl, (state.mode == .manual || state.mode == .automatic), now.timeIntervalSince(lastRenewal) >= 3 {
            renewPending = true
            kickDrain()
        }
    }

    public func beginManual() {
        guard !stopped, state.canStartManual,
              FanSafetyPolicy.reason(for: state.telemetry, at: now()) == nil else {
            state.message = state.manualUnavailableReason ?? "需要有效遥测和已授权的控制服务"
            return
        }
        generation &+= 1
        wantsControl = true
        state.selection = .manual
        state.thermalProtectionActive = false
        regulator.reset()
        spinupBegan = [:]
        let targets = Dictionary(uniqueKeysWithValues: state.telemetry.fans.map { fan in
            // Start at the measured speed or firmware idle; never start by stopping a fan.
            let initial = max(fan.actualRPM ?? 0, fan.firmwareIdleRPM ?? 0)
            return (fan.id, min(fan.writableMaximum!, initial))
        })
        noteTargets(targets)
        pendingTargets = targets
        state.mode = .acquiring
        state.message = "正在设置目标，实际转速以读回为准"
        kickDrain()
    }

    public func setTarget(fan id: Int, rpm: Int) {
        guard wantsControl, state.selection == .manual, !stopped, !restorePending,
              let fan = state.telemetry.fans.first(where: { $0.id == id }),
              let maximum = fan.writableMaximum else { return }
        if let issue = FanSafetyPolicy.reason(for: state.telemetry, at: now()) {
            state.protectionReason = issue
            requestRestore(reason: "\(issue)，正在交还系统控制")
            return
        }
        var targets = state.requestedTargets
        targets[id] = max(0, min(maximum, rpm))
        noteTargets(targets)
        // Coalesce slider changes, including while the initial Ftst handoff takes seconds.
        pendingTargets = state.requestedTargets
        kickDrain()
    }

    public func beginAutomatic(settings: FanAutomaticSettings? = nil) {
        guard !stopped, state.controlUnavailableReason(at: now()) == nil else {
            state.message = state.controlUnavailableReason(at: now()) ?? "控制服务尚未就绪"
            return
        }
        generation &+= 1
        wantsControl = true
        state.selection = .automatic
        if let settings { state.automatic = settings.normalized }
        regulator.reset()
        spinupBegan = [:]
        state.mode = .acquiring
        pendingTargets = nil
        advanceAutomatic(force: true)
    }

    public func setAutomaticSettings(_ settings: FanAutomaticSettings) {
        state.automatic = settings.normalized
        guard wantsControl, state.selection == .automatic, !restorePending else { return }
        // Editing a strategy is a new generation, so an older completed SET cannot
        // publish its mode/status or overwrite the new set of targets.
        generation &+= 1
        pendingTargets = nil
        regulator.reset()
        advanceAutomatic(force: true)
    }

    private func advanceAutomatic(force: Bool = false) {
        guard wantsControl, state.selection == .automatic, !restorePending else { return }
        state.thermalProtectionActive = (state.telemetry.rawMaximumTemperature ?? 0) > 85 || state.telemetry.thermalPressure
        guard let targets = regulator.targets(telemetry: state.telemetry, settings: state.automatic,
                                               at: now(), force: force) else { return }
        noteTargets(targets)
        pendingTargets = targets
        kickDrain()
    }

    private func noteTargets(_ targets: [Int: Int]) {
        for (id, rpm) in targets {
            if rpm < 1_000 {
                spinupBegan[id] = nil
            } else if (state.requestedTargets[id] ?? 0) < 1_000 || spinupBegan[id] == nil {
                spinupBegan[id] = now()
            }
        }
        state.requestedTargets = targets
    }

    public func restoreSystem() {
        if state.helper != .ready, !wantsControl, !restorePending, touchedFans.isEmpty,
           state.mode == .system, now().timeIntervalSince(state.telemetry.sampledAt) <= 10 {
            generation &+= 1
            pendingTargets = nil
            state.message = "当前硬件读回为系统自动控制"
            return
        }
        requestRestore(reason: "正在恢复系统自动控制", includeDetectedFans: true)
    }

    public func sleep() {
        state.isSuspended = true
        requestRestore(reason: "睡眠前恢复系统控制")
    }

    public func wake() async {
        await reader.reset()
        state.isSuspended = false
        // A wake/reconnect never silently re-acquires manual control.
        await refresh()
    }

    public func waitForCommands() async {
        await drainTask?.value
    }

    public func shutdown() async {
        stopped = true
        sampler?.cancel()
        sampler = nil
        requestRestore(reason: "退出前恢复系统控制")
        await drainTask?.value
        await transport.disconnect()
    }

    private func requestRestore(reason: String, includeDetectedFans: Bool = false) {
        generation &+= 1
        wantsControl = false
        state.selection = .system
        state.thermalProtectionActive = false
        regulator.reset()
        pendingTargets = nil
        renewPending = false
        spinupBegan = [:]
        if includeDetectedFans { touchedFans.formUnion(state.telemetry.fans.map(\.id)) }
        state.requestedTargets = [:]
        guard !touchedFans.isEmpty else {
            state.message = reason
            updateObservedMode()
            return
        }
        restorePending = true
        restoreAttempts = 0
        nextRestoreAttempt = .distantPast
        state.mode = .restoring
        state.message = reason
        kickDrain()
    }

    private func kickDrain() {
        guard !isDraining else { return }
        isDraining = true
        drainTask = Task { await self.drain() }
    }

    private func drain() async {
        defer { isDraining = false }
        while true {
            if restorePending {
                guard now() >= nextRestoreAttempt else { return }
                let epoch = generation
                let ids = touchedFans.sorted()
                var succeeded = true
                for id in ids {
                    if !(await transport.send(.auto(fan: id))).succeeded { succeeded = false }
                }
                let readback = await reader.sample()
                guard epoch == generation else { continue }
                state.telemetry = readback
                let modesVerified = ids.allSatisfy { id in
                    readback.fans.first(where: { $0.id == id })?.hardwareMode.map { [0, 3].contains($0) } == true
                }
                if succeeded && modesVerified {
                    restorePending = false
                    touchedFans = []
                    restoreAttempts = 0
                    state.mode = .system
                    state.message = state.protectionReason.map { "\($0)；已恢复系统控制" } ?? "已恢复系统自动控制"
                } else {
                    restoreAttempts += 1
                    nextRestoreAttempt = now().addingTimeInterval(min(30, pow(2, Double(min(restoreAttempts, 5)))))
                    state.mode = .restoring
                    state.message = "恢复尚未确认，后台会继续重试；租约不再续期"
                    // Cancelling this connection is an independent handoff trigger in the daemon.
                    await transport.disconnect()
                    return
                }
            } else if let targets = pendingTargets, wantsControl, !stopped, !state.isSuspended {
                pendingTargets = nil
                let epoch = generation
                var failed = false
                for id in targets.keys.sorted() {
                    guard epoch == generation, wantsControl else { break }
                    if let issue = FanSafetyPolicy.reason(for: state.telemetry, at: now()) {
                        state.protectionReason = issue
                        requestRestore(reason: "\(issue)，正在交还系统控制")
                        break
                    }
                    touchedFans.insert(id) // A failed reply may still mean a write reached SMC.
                    let reply = await transport.send(.set(fan: id, rpm: targets[id]!))
                    guard epoch == generation else { break }
                    if !reply.succeeded {
                        failed = true
                        state.message = "调速失败：\(reply.text ?? "连接超时")"
                        requestRestore(reason: state.message! + "；正在恢复系统控制")
                        break
                    }
                }
                if epoch == generation, wantsControl, !failed {
                    state.mode = state.selection == .automatic ? .automatic : .manual
                    state.message = state.selection == .automatic
                        ? (state.thermalProtectionActive ? "高温保护已提高转速；实际 RPM 独立读取"
                           : "自动 · \(state.automatic.strategy.label)；实际 RPM 独立读取")
                        : "目标已写入；实际 RPM 独立读取"
                    lastRenewal = now()
                }
            } else if renewPending, wantsControl, !stopped, !state.isSuspended {
                renewPending = false
                let epoch = generation
                let reply = await transport.send(.renew)
                guard epoch == generation else { continue }
                if reply.succeeded {
                    lastRenewal = now()
                } else {
                    requestRestore(reason: "续租失败，正在恢复系统控制")
                }
            } else {
                return
            }
        }
    }

    private func updateObservedMode() {
        guard !state.telemetry.fans.isEmpty else {
            state.mode = state.telemetry.fanCount == 0 ? .system : .unknown
            return
        }
        if state.telemetry.fans.contains(where: { $0.hardwareMode.map { ![0, 1, 3].contains($0) } ?? true }) {
            state.mode = .unknown
        } else if state.telemetry.fans.contains(where: { $0.hardwareMode == 1 }) {
            state.mode = .external
        } else {
            state.mode = .system
        }
    }
}
