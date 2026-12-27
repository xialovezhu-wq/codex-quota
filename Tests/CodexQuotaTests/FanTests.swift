import CodexQuotaFans
import Foundation

private enum FanTestError: Error { case failed(String) }
private func fanExpect(_ value: Bool, _ message: String) throws {
    if !value { throw FanTestError.failed(message) }
}

private final class FanFixtureClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date()
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: Double) { lock.lock(); date += seconds; lock.unlock() }
}

private actor FanFixtureReader: FanTelemetryReading {
    var value: FanTelemetry
    let now: @Sendable () -> Date
    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        value = FanTelemetry(cpuTemperature: 50, gpuTemperature: 45, rawMaximumTemperature: 50,
            temperatureSourcesFresh: true, fanCount: 2, fans: [
                .init(id: 0, actualRPM: 1_500, targetRPM: 1_500, firmwareIdleRPM: 1_200, maximumRPM: 6_000, hardwareMode: 0),
                .init(id: 1, actualRPM: 1_700, targetRPM: 1_700, firmwareIdleRPM: 1_300, maximumRPM: 5_500, hardwareMode: 3)
            ])
    }
    func sample() -> FanTelemetry { value.sampledAt = now(); return value }
    func reset() {}
    func replace(_ newValue: FanTelemetry) { value = newValue }
    func apply(_ command: FanCommand) {
        switch command {
        case let .set(id, rpm):
            value.fans[id].targetRPM = rpm
            value.fans[id].actualRPM = rpm == 0 ? 0 : rpm + 13
            value.fans[id].hardwareMode = 1
        case let .auto(id): value.fans[id].hardwareMode = 0
        default: break
        }
    }
}

private actor FanFixtureTransport: FanCommandTransport {
    let reader: FanFixtureReader
    var trace: [FanCommand] = []
    var holdFirstSet = false
    var held: CheckedContinuation<Void, Never>?
    var failSetFan: Int?
    var failRenew = false
    var failAutoOnce = false
    var disconnects = 0

    init(_ reader: FanFixtureReader) { self.reader = reader }
    func configure(hold: Bool = false, failFan: Int? = nil, renew: Bool = false, auto: Bool = false) {
        holdFirstSet = hold; failSetFan = failFan; failRenew = renew; failAutoOnce = auto
    }
    func release() { held?.resume(); held = nil }
    func commands() -> [FanCommand] { trace }
    func isHeld() -> Bool { held != nil }
    func send(_ command: FanCommand) async -> FanReply {
        trace.append(command)
        if case let .set(id, _) = command {
            if holdFirstSet {
                holdFirstSet = false
                await withCheckedContinuation { held = $0 }
            }
            if id == failSetFan { return .init("ERR injected-write") }
        }
        if command == .renew && failRenew { return .init("ERR lease-inactive") }
        if case .auto = command, failAutoOnce { failAutoOnce = false; return .init(nil) }
        await reader.apply(command)
        return .init(command == .ping ? "OK pong 2 idle" : "OK")
    }
    func disconnect() { disconnects += 1 }
}

private func fanFixture() async -> (FanControlService, FanFixtureReader, FanFixtureTransport, FanFixtureClock) {
    let clock = FanFixtureClock()
    let reader = FanFixtureReader(now: { clock.now() })
    let transport = FanFixtureTransport(reader)
    let service = FanControlService(reader: reader, transport: transport, now: { clock.now() })
    await service.setHelperStatus(.ready)
    await service.refresh()
    return (service, reader, transport, clock)
}

func runFanTests() async throws {
    // The fixtures replace both hardware and XPC. No app, daemon or AppleSMC is opened.
    let (service, _, transport, _) = await fanFixture()
    try fanExpect(await service.snapshot().mode == .system, "default is observed system control")
    try fanExpect(await transport.commands().isEmpty, "monitoring must never send SET or AUTO")
    await service.setHelperStatus(.requiresApproval)
    await service.restoreSystem(); await service.waitForCommands()
    try fanExpect(await service.snapshot().mode == .system, "observed system mode remains accurate before helper approval")
    try fanExpect(await transport.commands().isEmpty, "already-system hardware does not require an unauthorized AUTO")
    await service.setHelperStatus(.ready)
    await transport.configure(hold: true)
    await service.beginManual()
    for _ in 0..<100 {
        if await transport.isHeld() { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    try fanExpect(await transport.isHeld(), "fixture must suspend a real in-flight SET")
    await service.setTarget(fan: 0, rpm: 2_000)
    await service.setTarget(fan: 0, rpm: 2_500)
    await service.restoreSystem()
    await transport.release()
    await service.waitForCommands()
    let barrier = await transport.commands()
    try fanExpect(barrier.filter { if case .set = $0 { true } else { false } }.count == 1,
                  "AUTO discards every coalesced pre-barrier SET")
    try fanExpect(barrier.last == .auto(fan: 1), "AUTO must be the final command, including the peer fan")
    try fanExpect(await service.snapshot().mode == .system, "restore requires hardware mode readback")
    print("PASS: fan default / in-flight SET / AUTO barrier")

    let (perFan, _, perTransport, _) = await fanFixture()
    await perFan.beginManual(); await perFan.waitForCommands()
    await perFan.setTarget(fan: 1, rpm: 99_999); await perFan.waitForCommands()
    let independent = await perFan.snapshot()
    try fanExpect(independent.requestedTargets[1] == 5_500 && independent.requestedTargets[0] == 1_500,
                  "targets clamp to each actual hardware ceiling without changing the peer")
    await perFan.refresh()
    let readback = await perFan.snapshot().telemetry.fans[1]
    try fanExpect(readback.actualRPM == 5_513 && readback.targetRPM == 5_500,
                  "actual RPM remains independent from target RPM")
    await perFan.shutdown()
    try fanExpect(await perTransport.commands().suffix(2) == [.auto(fan: 0), .auto(fan: 1)],
                  "shutdown restores all partially or fully controlled fans")
    print("PASS: per-fan limits / actual versus target / exit handoff")

    let (partial, _, partialTransport, _) = await fanFixture()
    await partialTransport.configure(failFan: 1)
    await partial.beginManual(); await partial.waitForCommands()
    try fanExpect(await partial.snapshot().mode == .system, "partial batch failure must restore every acquired fan")
    try fanExpect(await partialTransport.commands().contains(.auto(fan: 0)), "first successful fan is rolled back")

    let (hot, hotReader, _, _) = await fanFixture()
    await hot.beginManual(); await hot.waitForCommands()
    var hotValue = await hotReader.sample()
    hotValue.rawMaximumTemperature = 105
    hotValue.cpuTemperature = 50 // The display filter cannot hide a safety spike.
    await hotReader.replace(hotValue)
    await hot.refresh(); await hot.waitForCommands()
    let hotSnapshot = await hot.snapshot()
    try fanExpect(hotSnapshot.mode == .manual && hotSnapshot.protectionReason == nil,
                  "raw high temperature must not disable manual mode or force another selection")
    await hot.setTarget(fan: 0, rpm: 2_200); await hot.waitForCommands()
    try fanExpect(await hot.snapshot().requestedTargets[0] == 2_200,
                  "hot manual targets must not be silently raised by automatic thermal logic")
    await hot.shutdown()
    for temperature in [35.0, 85, 90, 95, 105, 115] {
        let (unrestricted, reader, _, _) = await fanFixture()
        var value = await reader.sample()
        value.rawMaximumTemperature = temperature
        value.cpuTemperature = temperature
        value.thermalPressure = true
        await reader.replace(value); await unrestricted.refresh()
        try fanExpect(await unrestricted.snapshot().canStartManual,
                      "manual selection remains available at \(temperature)C even under thermal pressure")
        await unrestricted.beginManual(); await unrestricted.waitForCommands()
        await unrestricted.setTarget(fan: 0, rpm: 1_200); await unrestricted.waitForCommands()
        await unrestricted.refresh()
        let manual = await unrestricted.snapshot()
        try fanExpect(manual.mode == .manual && manual.requestedTargets[0] == 1_200,
                      "manual must keep the user's RPM at \(temperature)C")
        await unrestricted.shutdown()
    }
    print("PASS: partial failure / manual selection at 35–115C / no hidden thermal RPM override")

    for kind in ["stale", "missing-rpm"] {
        let (fault, reader, _, _) = await fanFixture()
        await fault.beginManual(); await fault.waitForCommands()
        var value = await reader.sample()
        if kind == "stale" { value.temperatureSourcesFresh = false; value.rawMaximumTemperature = nil }
        if kind == "missing-rpm" { value.fans[1].actualRPM = nil }
        await reader.replace(value)
        await fault.refresh(); await fault.waitForCommands()
        try fanExpect(await fault.snapshot().mode != .manual, "\(kind) cannot retain control")
        try fanExpect(await fault.snapshot().requestedTargets.isEmpty, "\(kind) clears future SET commands")
    }
    print("PASS: stale temperature / missing RPM handoff")

    // Automatic control is real, explicit, and uses per-fan hardware limits.
    let (automatic, autoReader, autoTransport, autoClock) = await fanFixture()
    await automatic.setAutomaticSettings(.init(strategy: .performance))
    try fanExpect(await autoTransport.commands().isEmpty,
                  "choosing/editing a strategy while in system mode cannot acquire hardware")
    await automatic.beginAutomatic(); await automatic.waitForCommands()
    try fanExpect(await automatic.snapshot().mode == .automatic, "explicit automatic selection acquires control")
    var rawSpike = await autoReader.sample()
    rawSpike.rawMaximumTemperature = 96
    rawSpike.cpuTemperature = 50
    await autoReader.replace(rawSpike)
    autoClock.advance(1)
    await automatic.refresh(); await automatic.waitForCommands()
    let protected = await automatic.snapshot()
    try fanExpect(protected.requestedTargets == [0: 6_000, 1: 5_500] && protected.thermalProtectionActive,
                  "raw critical heat immediately bypasses smoothing/hold/ceiling and uses each hardware max")
    autoClock.advance(4)
    await automatic.refresh(); await automatic.waitForCommands()
    try fanExpect(await autoTransport.commands().contains(.renew), "automatic mode renews the same lease")
    rawSpike.temperatureSourcesFresh = false
    await autoReader.replace(rawSpike)
    await automatic.refresh(); await automatic.waitForCommands()
    try fanExpect(await automatic.snapshot().mode == .system, "automatic sensor failure hands back to firmware")
    await automatic.shutdown()
    print("PASS: explicit automatic ownership / per-fan raw critical protection / automatic lease and fault recovery")

    let (autoBarrier, _, autoBarrierTransport, _) = await fanFixture()
    await autoBarrierTransport.configure(hold: true)
    await autoBarrier.beginAutomatic()
    for _ in 0..<100 {
        if await autoBarrierTransport.isHeld() { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    try fanExpect(await autoBarrierTransport.isHeld(), "automatic fixture must suspend its in-flight SET")
    await autoBarrier.setAutomaticSettings(.init(strategy: .powerSaving))
    await autoBarrier.restoreSystem()
    await autoBarrierTransport.release(); await autoBarrier.waitForCommands()
    let autoTrace = await autoBarrierTransport.commands()
    try fanExpect(autoTrace.filter { if case .set = $0 { true } else { false } }.count == 1 &&
                  autoTrace.suffix(2) == [.auto(fan: 0), .auto(fan: 1)],
                  "strategy edits cannot replay a queued automatic target after system restore")
    print("PASS: automatic strategy edit / in-flight SET / AUTO generation barrier")

    let saving = FanAutomaticSettings(strategy: .powerSaving)
    let balanced = FanAutomaticSettings(strategy: .balanced)
    let performance = FanAutomaticSettings(strategy: .performance)
    let response = [saving, balanced, performance].map {
        $0.response(curveTemperature: 83, safetyTemperature: 83, hardwareMaximum: 8_250, commonMaximum: 8_250)
    }
    try fanExpect(response[0].rpm < response[1].rpm && response[1].rpm < response[2].rpm,
                  "shipped strategies produce distinct, ordered actual curve targets")
    try fanExpect(FanAutomaticSettings.softCeiling(userCeiling: 2_000, hardwareMaximum: 8_250, temperature: 85) == 2_000 &&
                  FanAutomaticSettings.softCeiling(userCeiling: 2_000, hardwareMaximum: 8_250, temperature: 90) == 5_125 &&
                  FanAutomaticSettings.softCeiling(userCeiling: 2_000, hardwareMaximum: 8_250, temperature: 95) == 8_250,
                  "automatic thermal protection follows the upstream smoothstep band")
    print("PASS: shipped strategy curve order / 85–95C soft ceiling")

    let (restart, _, restartTransport, restartClock) = await fanFixture()
    await restart.beginManual(); await restart.waitForCommands()
    await restart.setTarget(fan: 0, rpm: 0); await restart.waitForCommands()
    restartClock.advance(20)
    await restart.refresh()
    try fanExpect(await restart.snapshot().mode == .manual, "an intentional stopped target is not a stalled fan")
    await restartTransport.configure(hold: true)
    await restart.setTarget(fan: 0, rpm: 2_000)
    for _ in 0..<100 {
        if await restartTransport.isHeld() { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    restartClock.advance(9)
    await restart.refresh()
    try fanExpect(await restart.snapshot().mode == .manual, "a new spin-up gets its own ten-second grace period")
    restartClock.advance(2)
    await restart.refresh()
    await restartTransport.release(); await restart.waitForCommands()
    try fanExpect(await restart.snapshot().mode == .system, "a fan which still never starts must hand back to firmware")
    print("PASS: intentional stop / per-target spin-up grace / stalled-fan handoff")

    let (renewal, _, renewalTransport, renewalClock) = await fanFixture()
    await renewal.beginManual(); await renewal.waitForCommands()
    renewalClock.advance(4)
    await renewal.refresh(); await renewal.waitForCommands()
    try fanExpect(await renewalTransport.commands().contains(.renew), "active control renews its lease")
    await renewalTransport.configure(renew: true)
    renewalClock.advance(4)
    await renewal.refresh(); await renewal.waitForCommands()
    try fanExpect(await renewal.snapshot().mode == .system, "failed renewal restores instead of silently re-acquiring")

    let (retry, _, retryTransport, retryClock) = await fanFixture()
    await retry.beginManual(); await retry.waitForCommands()
    await retryTransport.configure(auto: true)
    await retry.restoreSystem(); await retry.waitForCommands()
    try fanExpect(await retry.snapshot().mode == .restoring, "a failed AUTO reply is not success")
    try fanExpect(await retryTransport.disconnects == 1, "failed AUTO disconnects the lease holder before retry")
    retryClock.advance(3)
    await retry.refresh(); await retry.waitForCommands()
    try fanExpect(await retry.snapshot().mode == .system, "failed AUTO retries and verifies hardware readback")
    print("PASS: lease renewal / disconnect fallback / restore retry")

    for kind in ["fanless", "unknown", "missing-max", "unrecognized-mode", "external"] {
        let (blocked, reader, blockedTransport, _) = await fanFixture()
        var value = await reader.sample()
        switch kind {
        case "fanless": value.fanCount = 0; value.fans = []
        case "unknown": value.fanCount = nil; value.fans = []
        case "missing-max": value.fans[0].maximumRPM = nil
        case "unrecognized-mode": value.fans[0].hardwareMode = 2
        default: value.fans[0].hardwareMode = 1
        }
        await reader.replace(value); await blocked.refresh()
        await blocked.beginManual(); await blocked.waitForCommands()
        try fanExpect(await blockedTransport.commands().isEmpty, "\(kind) must never produce SET")
        try fanExpect(!(await blocked.snapshot().canStartManual), "\(kind) cannot enable the slider")
    }
    let (sleep, _, sleepTransport, _) = await fanFixture()
    await sleep.beginManual(); await sleep.waitForCommands()
    await sleep.sleep(); await sleep.waitForCommands()
    let beforeWake = await sleepTransport.commands().count
    await sleep.wake(); await sleep.waitForCommands()
    let woke = await sleep.snapshot()
    try fanExpect(await sleepTransport.commands().count == beforeWake && woke.mode == .system,
                  "wake does not reapply manual mode")
    try fanExpect(FanReply("OK pong 1 idle").leaseState == nil &&
                  FanReply("OK pong 2 restoring").leaseState == "restoring", "protocol version is validated")
    print("PASS: fanless / unknown / missing maximum / external owner / sleep-wake")

    let uiClock = FanFixtureClock()
    let uiReader = FanFixtureReader(now: { uiClock.now() })
    let uiTransport = FanFixtureTransport(uiReader)
    let heartbeat = FanControlService(reader: uiReader, transport: uiTransport,
                                      now: { uiClock.now() }, requiresUIHeartbeat: true)
    await heartbeat.setHelperStatus(.ready); await heartbeat.refresh()
    await heartbeat.noteUIHeartbeat()
    await heartbeat.beginManual(); await heartbeat.waitForCommands()
    uiClock.advance(11)
    await heartbeat.refresh(); await heartbeat.waitForCommands()
    try fanExpect(await heartbeat.snapshot().mode == .system, "main-actor unresponsiveness stops manual control despite fresh background telemetry")
    try fanExpect(FanReading(id: 0, actualRPM: 0, targetRPM: 2_000, firmwareIdleRPM: 2_000,
                             maximumRPM: 8_250, hardwareMode: 0).writableMaximum == 8_250,
                  "actual M6 hardware limits are not truncated to the upstream 8000 assumption")
    print("PASS: UI heartbeat / 8250 RPM hardware capability")
}
