import CryptoKit
import Foundation
import AppKit
import CodexQuotaCore

private enum Failure: Error { case assertion(String) }

@MainActor
private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Failure.assertion(message) }
}

private final class FixtureClock: EyeRestClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 100
    private var reads = 0

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return time
    }

    func set(_ value: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        time = value
    }

    var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }
}

@MainActor
func idleAndPausedDoNotPollOrPublish() async throws {
    let clock = FixtureClock()
    let controller = EyeRestController(clock: clock)
    var publications = 0
    controller.onChange = { _ in publications += 1 }
    controller.startLifecycle()
    defer { controller.stopLifecycle() }
    let idleReads = clock.readCount
    let idlePublications = publications
    try await Task.sleep(for: .milliseconds(650))
    print("idle: reads=\(clock.readCount - idleReads), publications=\(publications - idlePublications)")
    try expect(clock.readCount == idleReads, "idle must not poll")
    try expect(publications == idlePublications, "idle must not republish")

    controller.startSession()
    controller.pauseSession()
    let pausedReads = clock.readCount
    let pausedPublications = publications
    try await Task.sleep(for: .milliseconds(650))
    print("paused: reads=\(clock.readCount - pausedReads), publications=\(publications - pausedPublications)")
    try expect(clock.readCount == pausedReads, "paused must not poll")
    try expect(publications == pausedPublications, "paused must not republish")
}

@MainActor
func unchangedFocusIsPublishedOnce() async throws {
    let clock = FixtureClock()
    let controller = EyeRestController(clock: clock)
    var values: [EyeRestPresentation] = []
    controller.onChange = { values.append($0) }
    controller.startLifecycle()
    controller.startSession()
    defer { controller.stopLifecycle() }
    let count = values.count
    try await Task.sleep(for: .milliseconds(650))
    print("unchanged focus: extra publications=\(values.count - count)")
    try expect(values.count == count, "unchanged focus must not republish")
    clock.set(101)
    try await Task.sleep(for: .milliseconds(400))
    try expect(values.last?.remainingSeconds == 1199, "running countdown must advance")
    try expect(values.count == count + 1, "changed seconds must publish once")
}

@MainActor
private func eventually(_ condition: () -> Bool, _ message: String) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
        if ContinuousClock.now >= deadline { throw Failure.assertion(message) }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
private func restBoundariesAndScreenAwayRemainCorrect() async throws {
    let clock = FixtureClock()
    let controller = EyeRestController(clock: clock)
    var prompts = 0
    var finished = 0
    controller.onAutomaticRestPrompt = { prompts += 1 }
    controller.onRestFinished = { finished += 1 }
    controller.startLifecycle()
    controller.startSession()
    defer { controller.stopLifecycle() }
    clock.set(1300)
    try await eventually({ prompts == 1 }, "focus must reach one rest prompt")
    try expect(controller.presentation.phase == .awaiting, "must wait for explicit confirmation")
    let ticket = controller.ticket
    clock.set(1370)
    try await Task.sleep(for: .milliseconds(380))
    try expect(controller.presentation.phase == .awaiting && finished == 0 && prompts == 1, "70s later still waiting")
    guard let backup = controller.checkpoint() else { throw Failure.assertion("pending checkpoint") }
    let replacement = EyeRestController(clock: clock)
    try expect(replacement.restore(backup) && replacement.presentation.phase == .awaiting, "recover a pending alert")
    controller.startImmediateRest()
    try expect(controller.presentation.phase == .resting && controller.ticket == ticket, "tap must start exactly this interval")
    try expect(controller.presentation.remainingSeconds == 20, "rest lasts twenty seconds")
    clock.set(1389)
    controller.startImmediateRest()
    try expect(controller.presentation.remainingSeconds == 1 && controller.returnSeconds == 0, "duplicate gesture has no effect")
    clock.set(1390)
    try await eventually({ finished == 1 }, "rest must finish once")
    try expect(controller.returnSeconds == 14, "return prompt is distinct and bounded")
    try expect(controller.presentation.remainingSeconds == 1200, "next focus is twenty minutes")
    clock.set(1490)
    controller.screenAwayBegan(reason: .screenLocked)
    try expect(controller.presentation.phase == .paused, "lock pauses the clock")
    clock.set(1495)
    controller.screenAwayEnded(reason: .screenLocked)
    try expect(controller.presentation.remainingSeconds == 1100, "short lock preserves time left")
    controller.screenAwayBegan(reason: .screenLocked)
    controller.screenAwayBegan(reason: .systemSleep)
    clock.set(1520)
    controller.screenAwayEnded(reason: .screenLocked)
    try expect(controller.presentation.phase == .paused, "nested sleep keeps the pause")
    controller.screenAwayEnded(reason: .systemSleep)
    try expect(controller.presentation.phase == .focusing, "wake resumes focus")
    try expect(controller.presentation.remainingSeconds == 1200, "long away starts fresh focus")
    try expect(prompts == 1 && finished == 1, "away events do not duplicate notifications")
}

private struct FakeServer {
    let directory: URL
    let executable: URL
    let log: URL

    init(respond: Bool, exitEarly: Bool = false, rateErrors: [String] = [], reportsOwnHome: Bool = false, usageError: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let silent = !respond && !exitEarly
        executable = directory.appendingPathComponent(silent ? "silent-server.sh" : "fake-server.py")
        log = directory.appendingPathComponent("calls.txt")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let logLiteral = String(data: try encoder.encode(log.path), encoding: .utf8)!
        let errorsLiteral = String(data: try encoder.encode(rateErrors), encoding: .utf8)!
        let homeLiteral = reportsOwnHome ? String(data: try encoder.encode(directory.path), encoding: .utf8)! : "None"
        // Record each request before the short handshake timeout, without starting Python.
        let source = silent ? """
        #!/bin/sh
        while IFS= read -r line; do
            printf '%s\\t%s\\n' "$$" "$line" >> "${0%/*}/calls.txt"
        done
        """ : """
        #!/usr/bin/env python3
        import json, os, sys, time
        path = \(logLiteral)
        errors = \(errorsLiteral)
        prior_launches = 0
        if os.path.exists(path):
            with open(path) as handle:
                prior_launches = sum(line.startswith("pid:") for line in handle)
        rate_error = errors[prior_launches] if prior_launches < len(errors) else None
        def record(value):
            with open(path, "a") as handle:
                handle.write(value + "\\n")
        record("pid:" + str(os.getpid()))
        if \(exitEarly ? "True" : "False"): sys.exit(0)
        for line in sys.stdin:
            message = json.loads(line)
            method = message["method"]
            record(method)
            if \(respond ? "True" : "False") and method == "initialize":
                print(json.dumps({"id": message["id"], "result": {"userAgent": "fixture-server", "codexHome": \(homeLiteral)}}), flush=True)
            if method == "account/read":
                print(json.dumps({"id": message["id"], "result": {"account": {"type": "chatgpt", "email": None, "planType": "pro"}, "workspaceRouting": None}}), flush=True)
            if method == "account/rateLimits/read":
                if rate_error:
                    print(json.dumps({"id": message["id"], "error": {"code": -32000, "message": rate_error}}), flush=True)
                else:
                    print(json.dumps({"id": message["id"], "result": {"rateLimits": {"limitId": "codex", "primary": {"usedPercent": 25, "windowDurationMins": 300, "resetsAt": int(time.time()) + 3600}}}}), flush=True)
            if method == "account/usage/read":
                if \(usageError ? "True" : "False"):
                    print(json.dumps({"id": message["id"], "error": {"code": -32601, "message": "usage unavailable"}}), flush=True)
                else:
                    print(json.dumps({"id": message["id"], "result": {"summary": {"lifetimeTokens": 4900000028}, "dailyUsageBuckets": [{"startDate": "2026-10-25", "tokens": 2800000007}]}}), flush=True)
        """
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    var lines: [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    var launches: Int { lines.filter { $0.hasPrefix("pid:") }.count }
}

@MainActor
private func initializationTimeoutAndCancellation() async throws {
    let silent = try FakeServer(respond: false)
    let timeout = Duration.milliseconds(120)
    let provider = CodexAppServerProvider(
        executableURL: silent.executable,
        initializationTimeout: timeout, restartDelays: [0.02]
    )
    defer { provider.stop(); try? FileManager.default.removeItem(at: silent.directory) }
    var states: [QuotaState] = []
    var firstOffline: Duration?
    var unexpectedEOF = false
    let started = ContinuousClock.now
    provider.onEvent = { event in
        if case let .state(state) = event {
            states.append(state)
            if state == .offline, firstOffline == nil { firstOffline = started.duration(to: .now) }
        }
        if case .usageState(.offline) = event { unexpectedEOF = true }
    }
    provider.start()
    do {
        try await eventually({ silent.lines.count >= 2 }, "silent initialize must time out and retry")
    } catch {
        print("silent fixture diagnostics: requests=\(silent.lines.count), events=\(states.count), first=\(states.prefix(4))")
        throw error
    }
    provider.stop()
    let statesAtStop = states
    let log = try String(contentsOf: silent.log, encoding: .utf8)
    struct Request: Decodable { let id: Int; let method: String }
    var pids = Set<Int>()
    for line in log.split(separator: "\n") {
        let fields = line.split(separator: "\t", maxSplits: 1)
        guard fields.count == 2, let pid = Int(fields[0]), pids.insert(pid).inserted else {
            throw Failure.assertion("each retry must start a distinct server")
        }
        let request = try JSONDecoder().decode(Request.self, from: Data(fields[1].utf8))
        try expect(request.id == 1 && request.method == "initialize", "silent handshake sent an unexpected request")
    }
    try expect(pids.count >= 2 && states.starts(with: [.connecting, .offline, .connecting]),
               "two servers must receive initialize across an offline transition")
    try expect((firstOffline ?? .zero) >= timeout && !unexpectedEOF, "retry must follow a timeout, not early EOF")
    try await Task.sleep(for: .milliseconds(200))
    let afterStop = try String(contentsOf: silent.log, encoding: .utf8)
    try expect(log == afterStop && states == statesAtStop && !unexpectedEOF, "stop cancels timeout and scheduled restart")

    let responding = try FakeServer(respond: true)
    let connected = CodexAppServerProvider(
        executableURL: responding.executable,
        initializationTimeout: .milliseconds(300), restartDelays: [0.02]
    )
    defer { connected.stop(); try? FileManager.default.removeItem(at: responding.directory) }
    var live = false
    var activity: AccountTokenUsage?
    connected.onEvent = { event in
        if case .snapshot = event { live = true }
        if case let .tokenActivity(value) = event { activity = value }
    }
    connected.start()
    try await eventually({ live }, "responding fixture must produce a quota snapshot")
    try await Task.sleep(for: .milliseconds(400))
    try expect(responding.launches == 1, "initialize response cancels its timeout")
    try expect(responding.lines.filter { !$0.hasPrefix("pid:") } == ["initialize", "initialized", "account/read", "account/rateLimits/read", "account/usage/read"], "only initialization and the three read-only account methods are sent")
    try expect(activity?.summary?.lifetimeTokens == 4_900_000_028, "official token response reaches the provider consumer")
    connected.stop()
    print("initialization: silent timeout/retry and response/stop cancellation passed using fake processes")
}

@MainActor
private func accountActivityFailureDoesNotBreakQuota() async throws {
    let fake = try FakeServer(respond: true, usageError: true)
    let provider = CodexAppServerProvider(executableURL: fake.executable, pollInterval: .milliseconds(100))
    defer { provider.stop(); try? FileManager.default.removeItem(at: fake.directory) }
    var quotaReads = 0
    var activityFailed = false
    var offline = false
    provider.onEvent = { event in
        if case .snapshot = event { quotaReads += 1 }
        if case .usageState(.methodUnsupported) = event { activityFailed = true }
        if case .state(.offline) = event { offline = true }
    }
    provider.start()
    try await eventually({ quotaReads >= 2 && activityFailed }, "unsupported token activity should not prevent quota refresh")
    try expect(fake.lines.filter { $0 == "account/usage/read" }.count == 1, "method-not-found is cached for this connection")
    try expect(fake.launches == 1 && !offline, "token activity errors do not reconnect or mark healthy quota offline")
}

@MainActor
private func bundledExecutableDiscovery() async throws {
    let fake = try FakeServer(respond: true)
    defer { try? FileManager.default.removeItem(at: fake.directory) }
    let app = fake.directory.appendingPathComponent("Relocated Codex.app")
    let resources = app.appendingPathComponent("Contents/Resources")
    let contents = resources.appendingPathComponent("codex-cli/CodexCLI.app/Contents")
    let macOS = contents.appendingPathComponent("MacOS")
    let legacy = resources.appendingPathComponent("codex")
    // Resolve the executable from bundle metadata instead of assuming its name.
    let modern = macOS.appendingPathComponent("fixture-codex")
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    let plist = try PropertyListSerialization.data(fromPropertyList: [
        "CFBundleExecutable": modern.lastPathComponent,
        "CFBundleIdentifier": "test.codex-quota.cli",
        "CFBundlePackageType": "APPL"
    ], format: .xml, options: 0)
    try plist.write(to: contents.appendingPathComponent("Info.plist"))
    try expect(CodexAppServerProvider.bundledExecutable(in: app) == nil, "missing bundled CLIs must not resolve")
    try FileManager.default.copyItem(at: fake.executable, to: legacy)
    try expect(CodexAppServerProvider.bundledExecutable(in: app) == legacy, "legacy app layout remains supported")
    try FileManager.default.copyItem(at: fake.executable, to: modern)
    try expect(CodexAppServerProvider.bundledExecutable(in: app) == modern, "nested CLI bundle takes priority in a relocated app")
    try FileManager.default.removeItem(at: legacy)
    try expect(CodexAppServerProvider.bundledExecutable(in: app) == modern, "current layout works without a legacy executable")
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: modern.path)
    try expect(CodexAppServerProvider.bundledExecutable(in: app) == nil, "non-executable bundle files must not resolve")
}

@MainActor
private func missingExecutableRecovers() async throws {
    let fake = try FakeServer(respond: true)
    let delayedExecutable = fake.directory.appendingPathComponent("installed-later")
    let provider = CodexAppServerProvider(
        executableURL: delayedExecutable,
        initializationTimeout: .seconds(1), restartDelays: [0.05]
    )
    defer { provider.stop(); try? FileManager.default.removeItem(at: fake.directory) }
    var missingCount = 0
    var live = false
    provider.onEvent = { event in
        if case .state(.unsupported) = event { missingCount += 1 }
        if case .snapshot = event { live = true }
    }
    provider.start()
    try await eventually({ missingCount >= 2 }, "missing executable must keep rediscovering after backoff")
    try expect(fake.launches == 0, "missing executable must not launch an unrelated CLI")
    try FileManager.default.copyItem(at: fake.executable, to: delayedExecutable)
    try await eventually({ live }, "newly installed executable must recover without manual refresh")
    try expect(fake.launches == 1, "recovery starts exactly one server")
    provider.stop()
    try FileManager.default.removeItem(at: delayedExecutable)
    provider.start()
    try await eventually({ missingCount >= 3 }, "restarted provider must report missing executable")
    provider.stop()
    try FileManager.default.copyItem(at: fake.executable, to: delayedExecutable)
    try await Task.sleep(for: .milliseconds(200))
    try expect(fake.launches == 1, "stop cancels rediscovery even if the executable appears later")
}

@MainActor
private func loginFileChangesReconnect() async throws {
    for usesOverride in [false, true] {
        let fake = try FakeServer(respond: true, reportsOwnHome: true)
        let credentials = fake.directory.appendingPathComponent(usesOverride ? "override-auth.json" : "auth.json")
        let fixedModificationDate = Date(timeIntervalSince1970: 100)
        try Data("first".utf8).write(to: credentials, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: fixedModificationDate], ofItemAtPath: credentials.path)
        let provider = CodexAppServerProvider(
            executableURL: fake.executable,
            credentialsURL: usesOverride ? credentials : nil,
            initializationTimeout: .seconds(1), pollInterval: .milliseconds(80), restartDelays: [0.02]
        )
        defer { provider.stop(); try? FileManager.default.removeItem(at: fake.directory) }
        var snapshots = 0
        provider.onEvent = { event in if case .snapshot = event { snapshots += 1 } }
        provider.start()
        try await eventually({ snapshots >= 2 }, "unchanged login must keep polling")
        try expect(fake.launches == 1, "unchanged login must keep the existing connection")

        // Atomic replacement must be noticed even when size and mtime match.
        try Data("other".utf8).write(to: credentials, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: fixedModificationDate], ofItemAtPath: credentials.path)
        try await eventually({ fake.launches == 2 && snapshots >= 3 }, "replaced login must reconnect automatically")
        try FileManager.default.removeItem(at: credentials)
        try await eventually({ fake.launches == 3 }, "deleted login must reconnect automatically")
        try Data("again".utf8).write(to: credentials, options: .atomic)
        try await eventually({ fake.launches == 4 && snapshots >= 4 }, "new login must reconnect automatically")

        provider.stop()
        let launchesAtStop = fake.launches
        try Data("later".utf8).write(to: credentials, options: .atomic)
        try await Task.sleep(for: .milliseconds(200))
        try expect(fake.launches == launchesAtStop, "stop cancels login-change polling")
        try expect(fake.lines.filter { !$0.hasPrefix("pid:") }.allSatisfy {
            RPCRequestFactory.allowedOutboundMethods.contains($0)
        }, "login recovery only uses allowed read methods")
    }
}

@MainActor
private func rateErrorsReconnectAndRecover() async throws {
    let fake = try FakeServer(respond: true, rateErrors: ["401 Unauthorized", "Service temporarily unavailable"])
    let provider = CodexAppServerProvider(
        executableURL: fake.executable,
        credentialsURL: fake.directory.appendingPathComponent("auth.json"),
        initializationTimeout: .seconds(1), restartDelays: [0.02]
    )
    defer { provider.stop(); try? FileManager.default.removeItem(at: fake.directory) }
    var states: [QuotaState] = []
    provider.onEvent = { event in if case let .state(state) = event { states.append(state) } }
    provider.start()
    try await eventually({ states.contains(.live) }, "authentication and service errors must recover without manual refresh")
    try expect(states.contains(.signedOut) && states.contains(.offline), "failed reads must publish their actual state")
    try expect(fake.launches == 3, "each failed connection restarts once before recovery")
    provider.stop()
    try await Task.sleep(for: .milliseconds(200))
    try expect(fake.launches == 3, "recovered connection does not keep retrying after stop")
}

@MainActor
private func eofDetachesReadersOnce() async throws {
    let fake = try FakeServer(respond: false, exitEarly: true)
    let provider = CodexAppServerProvider(
        executableURL: fake.executable,
        initializationTimeout: .seconds(2), restartDelays: [1]
    )
    defer { provider.stop(); try? FileManager.default.removeItem(at: fake.directory) }
    var offlineCount = 0
    provider.onEvent = { event in if case .state(.offline) = event { offlineCount += 1 } }
    provider.start()
    try await eventually({ offlineCount > 0 }, "EOF must report offline")
    try await Task.sleep(for: .milliseconds(200))
    try expect(offlineCount == 1, "EOF must detach readers and publish offline once")
    try expect(fake.launches == 1, "EOF must honor restart backoff")
}

private struct ControlledServer {
    let directory: URL
    let executable: URL
    init(_ values: [String: Any]) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("controlled-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        executable = directory.appendingPathComponent("server")
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FakeAppServer/stateful.py")
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        try ("#!/bin/sh\nexec /usr/bin/env python3 " + quote(script.path) + " " + quote(directory.path) + "\n")
            .write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try set(values)
    }
    func set(_ values: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: values).write(to: directory.appendingPathComponent("control.json"), options: .atomic)
    }
}

@MainActor
private func usageTimeoutAndPermissionIsolation() async throws {
    for (mode, expected) in [("silent", UsageFetchState.timedOut), ("forbidden", .permissionDenied)] {
        let fake = try ControlledServer(["usage": mode])
        let requestTimeout: Duration = mode == "forbidden" ? .milliseconds(600) : .milliseconds(120)
        let provider = CodexAppServerProvider(executableURL: fake.executable, requestTimeout: requestTimeout, pollInterval: .milliseconds(80))
        defer { provider.stop(); try? FileManager.default.removeItem(at: fake.directory) }
        var states: [UsageFetchState] = []
        var quotas = 0
        var usageAttempts = 0
        var quotaAtError: Int?
        var started = 0
        var identityReady = false
        var disconnected = false
        func diagnostics(_ stage: String) -> String {
            "usage diagnostics mode=\(mode) stage=\(stage) states=\(states.map(\.rawValue)) quotas=\(quotas) usageAttempts=\(usageAttempts) quotaAtError=\(String(describing: quotaAtError)) started=\(started) disconnected=\(disconnected)"
        }
        provider.onEvent = { event in
            if case .identity = event { identityReady = true }
            if case .state(.connecting) = event { started += 1 }
            if case .state(.offline) = event { disconnected = true }
            if case let .usageState(value) = event {
                states.append(value)
                if value == .loading { usageAttempts += 1 }
                if value == expected, usageAttempts > 0, quotaAtError == nil { quotaAtError = quotas }
            }
            if case .snapshot = event { quotas += 1 }
        }
        provider.start()
        let startupDeadline = ContinuousClock.now + .seconds(5)
        while !identityReady {
            if ContinuousClock.now >= startupDeadline {
                print(diagnostics("startup"))
                throw Failure.assertion("fixture never reached its first account response")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        do {
            try await eventually({
                guard let errorQuota = quotaAtError else { return false }
                return states.contains(expected) && quotas >= 2 && quotas > errorQuota
            }, "usage failure must stay independent from quota polling")
        } catch {
            let calls = (try? String(contentsOf: fake.directory.appendingPathComponent("calls.jsonl"), encoding: .utf8)) ?? ""
            print(diagnostics("business") + " calls=\(calls.replacingOccurrences(of: "\\n", with: ";"))")
            throw error
        }
        try expect(!states.contains(.signedOut), "permission/timeout is not logout")
        try expect(!states.contains(.live), "usage request must receive the expected error, not a live response")
        let calls = try String(contentsOf: fake.directory.appendingPathComponent("calls.jsonl"), encoding: .utf8)
        let usageCallCount = calls.split(separator: "\n").filter { $0.contains("account/usage/read") }.count
        try expect(usageAttempts == 1 && usageCallCount == 1, "usage request must be sent once and receive its typed error")
        try expect(started == 1 && !disconnected, "usage failure must not restart or disconnect the provider")
    }
    let fake = try ControlledServer(["mode": "apiKey"])
    let provider = CodexAppServerProvider(executableURL: fake.executable)
    defer { provider.stop(); try? FileManager.default.removeItem(at: fake.directory) }
    var unsupported = false
    provider.onEvent = { if case .usageState(.authenticationUnsupported) = $0 { unsupported = true } }
    provider.start()
    try await eventually({ unsupported }, "API-key mode gets its own unsupported state")
    let calls = try String(contentsOf: fake.directory.appendingPathComponent("calls.jsonl"), encoding: .utf8)
    try expect(!calls.contains("account/usage/read"), "unsupported auth never sends token-activity requests")
}

@MainActor
private func accountUpdateRejectsLateResponses() async throws {
    let fake = try ControlledServer(["usage": "switch-late"])
    let provider = CodexAppServerProvider(executableURL: fake.executable, pollInterval: .milliseconds(150))
    defer { provider.stop(); try? FileManager.default.removeItem(at: fake.directory) }
    var values: [Int64] = []
    var identities: [OfficialIdentityContext] = []
    var invalidations = 0
    provider.onEvent = { event in
        if case let .tokenActivity(value) = event, let count = value.summary?.lifetimeTokens { values.append(count) }
        if case let .identity(value) = event { identities.append(value) }
        if case .identityInvalidated = event { invalidations += 1 }
    }
    provider.start()
    try await eventually({ values.contains(50) }, "switched account must publish its own response")
    try expect(!values.contains(999999), "late old-account response is rejected by auth generation")
    try expect(invalidations >= 2 && Set(identities.compactMap(\.routingFingerprint)).count == 2, "account/updated invalidates and rereads routing identity")
    try fake.set(["tokens": 25, "routing": "B"])
    provider.refresh()
    try await eventually({ values.last == 25 }, "server correction can lower an existing day's value")
    try fake.set(["mode": "signedOut"])
    var signedOut = false
    provider.onEvent = { if case .state(.signedOut) = $0 { signedOut = true } }
    provider.refresh()
    try await eventually({ signedOut }, "account null invalidates official data")
}

@MainActor
private final class ManualProvider: QuotaProvider {
    var onEvent: ((ProviderEvent) -> Void)?
    func start() {}
    func stop() {}
    func refresh() {}
}

@MainActor
private func displayStateIsolation() async throws {
    let provider = ManualProvider()
    let suite = "quota-state-test-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(Data("unbound legacy cache".utf8), forKey: "quota.snapshot.v1")
    let state = QuotaAppState(provider: provider, usageMonitor: TokenUsageMonitor(roots: []), defaults: defaults)
    try expect(state.snapshot == nil && defaults.data(forKey: "quota.snapshot.v1") == nil, "unverified persistent quota cache is never reused")
    let sampled = Date().addingTimeInterval(-100)
    let quota = QuotaSnapshot(bucketID: "codex", windows: [.init(id: "week", remainingPercent: 80, durationMinutes: 10080, resetsAt: Date().addingTimeInterval(3600))], fetchedAt: sampled, sourceVersion: "fixture")
    let usage = try AccountTokenUsage.decodeResponse(Data(#"{"result":{"dailyUsageBuckets":[{"startDate":"2026-10-26","tokens":100}]}}"#.utf8), now: sampled)
    provider.onEvent?(.snapshot(quota)); provider.onEvent?(.tokenActivity(usage))
    provider.onEvent?(.state(.offline))
    try expect(state.snapshot?.fetchedAt == sampled && state.accountUsage?.fetchedAt == sampled && state.isDataStale && state.usageFetchState == .offline, "offline data keeps true sample time and stale state")
    provider.onEvent?(.identityInvalidated)
    try expect(state.displayWindow == nil && state.accountUsage == nil, "connection/auth changes clear both official scopes")
    provider.onEvent?(.snapshot(quota)); provider.onEvent?(.tokenActivity(usage)); provider.onEvent?(.state(.signedOut))
    try expect(state.snapshot == nil && state.accountUsage == nil && state.displayWindow == nil, "signed-out state never shows old live values")
    try expect(!state.areDetailsVisible, "drawer is collapsed by default")
    state.showDetails(true); state.showDetails(true); state.showDetails(false)
    try expect(!state.areDetailsVisible, "hover exit restores the quota content")
    state.showDetails(true); state.setLocked(true); state.showDetails(true)
    try expect(!state.areDetailsVisible, "locking restores quota content and disables hover")
    state.stop()
}

@MainActor
private func externalFakeServer() async throws {
    guard let path = ProcessInfo.processInfo.environment["CODEX_QUOTA_EXTERNAL_FAKE"],
          let audit = ProcessInfo.processInfo.environment["CODEX_QUOTA_FAKE_AUDIT"] else {
        throw Failure.assertion("external fixture environment required")
    }
    let provider = CodexAppServerProvider(executableURL: URL(fileURLWithPath: path), restartDelays: [2])
    defer { provider.stop() }
    var counts: [Int] = []
    var usage: AccountTokenUsage?
    var offline = false
    provider.onEvent = { event in
        if case let .snapshot(value) = event, let remaining = value.limitingWindow?.remainingPercent { counts.append(remaining) }
        if case let .tokenActivity(value) = event { usage = value }
        if case .state(.offline) = event { offline = true }
    }
    provider.start()
    try await eventually({ counts.count >= 2 && usage != nil && offline }, "fragmentation, notification reread, usage and EOF must complete")
    let methods = try String(contentsOfFile: audit, encoding: .utf8).split(separator: "\n").map(String.init)
    try expect(Array(methods.prefix(3)) == ["initialize", "initialized", "account/read"], "read-only identity handshake")
    try expect(methods.allSatisfy { RPCRequestFactory.allowedOutboundMethods.contains($0) }, "all outbound methods read-only")
    try expect(methods.filter { $0 == "account/usage/read" }.count == 1, "quota notification does not request usage")
    try expect(counts == [30, 31] && usage?.tokens(on: "2026-10-26") == 0, "out-of-order typed responses keep independent data")
}

@MainActor
private func nativeOverlayContentSwapFrames() async throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let suite = "overlay-frame-test-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let physical = NSScreen.screens.filter { !$0.localizedName.lowercased().contains("ipad") && !$0.localizedName.lowercased().contains("opendisplay") }
    guard let left = physical.min(by: { $0.frame.minX < $1.frame.minX }) else { throw Failure.assertion("no physical test screen") }
    let store = WindowStateStore(defaults: defaults)
    store.save(frame: NSRect(x: left.visibleFrame.maxX - 380, y: left.visibleFrame.maxY - 240, width: 360, height: 220), screen: left)
    let state = QuotaAppState(provider: ManualProvider(), usageMonitor: TokenUsageMonitor(roots: []), defaults: defaults)
    let controller = OverlayPanelController(state: state, stateStore: store)
    let compact = controller.qaFrame
    try expect(!controller.qaIsVisible && !state.areDetailsVisible, "native overlay initializes collapsed and hidden in this test")
    state.showDetails(true)
    let expanded = controller.qaFrame
    try expect(expanded == compact && state.areDetailsVisible, "hover swaps content without changing any AppKit frame dimension")
    try expect(expanded.minY >= left.visibleFrame.minY, "hover content stays on the work screen")
    state.showDetails(false)
    try expect(controller.qaFrame == compact && !controller.qaIsVisible, "mouse exit preserves the fixed frame without opening a window")
    state.showDetails(true); state.setLocked(true)
    try expect(controller.qaFrame == compact, "locking preserves the fixed panel")
    try expect(store.restoreFrame().height == compact.height, "content switching never changes saved size")
    state.stop()
}

@MainActor
private func fanPanelPreservesLockTimerAndLegacyFrame() async throws {
    var countdown = StudyTimerReading(subject: "math", status: "倒计时中", milliseconds: 150_000,
                                      roundsUp: true, sideMilliseconds: 50_000)
    try expect(countdown.elapsedFraction == 0.25, "study ring uses elapsed time over the whole countdown")
    countdown.sideMilliseconds = nil
    try expect(countdown.elapsedFraction == nil, "no implied progress without elapsed time")
    let suite = "fan-overlay-test-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let physical = NSScreen.screens.filter {
        !$0.localizedName.localizedCaseInsensitiveContains("ipad") &&
        !$0.localizedName.localizedCaseInsensitiveContains("opendisplay")
    }
    guard let left = physical.min(by: { $0.frame.minX < $1.frame.minX }) else {
        throw Failure.assertion("no physical test screen")
    }
    let store = WindowStateStore(defaults: defaults)
    store.save(frame: NSRect(x: left.visibleFrame.maxX - 460, y: left.visibleFrame.maxY - 360,
                             width: 432, height: 326.4), screen: left)
    let saved = defaults.data(forKey: "window.frame.v6")!
    var old = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
    old["height"] = 264.0
    defaults.set(try JSONSerialization.data(withJSONObject: old), forKey: "window.frame.v5")
    defaults.removeObject(forKey: "window.frame.v6")
    let migrated = store.restoreFrame()
    try expect(abs(migrated.width - 432) <= 1 && abs(migrated.height - WindowStateStore.baseSize.height * 1.2) <= 1,
               "v5 zoom migrates to the current overlay aspect ratio")
    try expect(left.visibleFrame.contains(migrated), "legacy frame stays on its saved physical screen")
    try expect(defaults.data(forKey: "window.frame.v5") != nil, "migration preserves the historical preference")

    let clock = FixtureClock()
    let state = QuotaAppState(provider: ManualProvider(), usageMonitor: TokenUsageMonitor(roots: []),
                              defaults: defaults, eyeRestClock: clock)
    let controller = OverlayPanelController(state: state, stateStore: store)
    state.startEyeRest()
    let before = state.eyeRestPresentation
    clock.set(400)
    state.showDetails(true)
    let interaction = state.fanInteractionGeneration
    state.showFanPanel()
    try expect(!state.areDetailsVisible && state.fanInteractionGeneration > interaction,
               "fan interaction cancels the old hover generation")
    state.showDetails(true)
    try expect(!state.areDetailsVisible, "an open fan panel suppresses delayed usage-hover changes")
    state.setLocked(true)
    controller.setLocked(true)
    controller.showFanPanel(true, orderFront: false)
    try expect(controller.qaIgnoresMouseEvents && controller.qaFanPanelIgnoresMouseEvents == false,
               "a locked overlay is click-through while its separate fan panel accepts controls")
    try expect(controller.qaFanPanelFrame.map { left.visibleFrame.contains($0) } == true && !controller.qaIsVisible,
               "offline panel checks never open a visible window or leave the work screen")
    state.showFanPanel(false)
    controller.showFanPanel(false)
    try expect(state.eyeRestPresentation == before, "fan open/close does not reset the eye-rest presentation")
    clock.set(410)
    state.pauseEyeRest()
    try expect(state.eyeRestPresentation.remainingSeconds == 890,
               "the original eye-rest session clock survives fan controls")
    try expect(controller.qaFrame.size == migrated.size, "attached controls do not resize the quota card")
    state.stop()
}

@MainActor
private func localMonitorFreshnessAndAppend() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("quota-refresh-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("用量.jsonl")
    let stamp = ISO8601DateFormatter().string(from: Date())
    let meta = "{\"timestamp\":\"\(stamp)\",\"type\":\"session_meta\",\"payload\":{\"id\":\"fixture\",\"session_id\":\"execution\",\"timestamp\":\"\(stamp)\"}}\n"
    func row(_ id: String, _ count: Int) -> String {
        "{\"timestamp\":\"\(stamp)\",\"type\":\"token_usage_record\",\"payload\":{\"response_id\":\"\(id)\",\"thread_id\":\"fixture\",\"session_id\":\"execution\",\"model\":\"gpt-6.1-sol\",\"service_tier\":\"default\",\"usage\":{\"input_tokens\":\(count),\"output_tokens\":0,\"total_tokens\":\(count)}}}\n"
    }
    try (meta + row("one", 100)).write(to: file, atomically: false, encoding: .utf8)
    let monitor = TokenUsageMonitor(roots: [.init(source: .codex, directory: root)], cacheDirectory: nil)
    var activity: [Bool] = []
    var updates: [DailyTokenUsage] = []
    monitor.onScanStateChange = { activity.append($0 != nil) }
    monitor.onUpdate = { updates.append($0) }
    defer { monitor.stop() }
    monitor.scanNow()
    try expect(activity == [true], "scan activity is visible before the background result")
    try await eventually({ updates.count == 1 }, "initial local scan completes")
    try expect(updates[0].codex.totalTokens == 100 && activity == [true, false], "completed scan clears activity and publishes exact usage")
    monitor.scanNow()
    try await eventually({ updates.count == 2 }, "an unchanged scan still completes")
    try expect(updates[1].scannedAt > updates[0].scannedAt && updates[1].codex == updates[0].codex,
               "freshness advances without inventing token growth")
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd(); try handle.write(contentsOf: Data(row("two", 50).utf8)); try handle.close()
    monitor.scanNow()
    try await eventually({ updates.count == 3 }, "appended usage reaches the UI callback")
    try expect(updates[2].codex.totalTokens == 150 && activity == [true, false, true, false, true, false],
               "new usage is counted once and every scan has a start and a finish")
}

@MainActor
private func automaticLiveUsage() async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("quota-automatic-\(UUID().uuidString)")
    let suite = "quota-automatic-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { try? FileManager.default.removeItem(at: temp); defaults.removePersistentDomain(forName: suite) }
    let now = Date()
    let dayPath = TokenFormatting.beijingDay(for: now).replacingOccurrences(of: "-", with: "/")
    let today = temp.appendingPathComponent("sessions").appendingPathComponent(dayPath)
    let archive = temp.appendingPathComponent("archived_sessions")
    for directory in [today, archive] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let roots = TokenUsageScanner.defaultRoots(codexHome: temp)
    let monitor = TokenUsageMonitor(roots: roots, interval: .milliseconds(100),
                                    assumedCodexTiers: ["astra": "ultrafast"], cacheDirectory: nil)
    let state = QuotaAppState(provider: ManualProvider(), usageMonitor: monitor, defaults: defaults)
    defer { monitor.stop() }
    monitor.scanNow()
    try await eventually({ state.todayUsage != nil }, "empty first live sample is returned")
    try expect(state.displayedLocalTally == nil, "a pending history check does not show a confirmed zero")
    let stamp = ISO8601DateFormatter().string(from: now)
    func row(_ id: String, api: Bool = false) -> Data {
        let auth = api ? "apikey" : "chatgpt"
        let tier = api ? #""service_tier":"priority","# : ""
        let line = #"{"timestamp":"\#(stamp)","type":"token_usage_record","payload":{"response_id":"\#(id)","thread_id":"live-fixture","model":"gpt-6.3-astra","auth_mode":"\#(auth)",\#(tier)"usage":{"input_tokens":50,"output_tokens":0,"total_tokens":50}}}"#
        return Data((line + "\n").utf8)
    }
    let file = today.appendingPathComponent("live.jsonl")
    try row("first").write(to: file)
    monitor.start()
    try await eventually({ state.displayedLocalTally?.totalTokens == 50 }, "automatic polling discovers a new chat")
    let plan = state.displayedBilling?.subscription
    try expect(plan?.unknownTierRequests == 1 && plan?.unpricedTokens == 0 && plan?.assumedTierRequests == 0
               && abs((plan?.usd ?? 0) - 0.0004) < 1e-9,
               "missing 6.3 tier stays unknown at Standard instead of inheriting Astra Ultrafast")
    monitor.rebuild()
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd(); try handle.write(contentsOf: row("second", api: true)); try handle.close()
    try await eventually({ state.displayedLocalTally?.totalTokens == 100 && state.todayUsage?.health.historyCheckedAt != nil },
                         "an append reaches the display during full reconciliation without a manual refresh")
    let bill = state.displayedBilling
    try expect(bill?.subscription == plan && bill?.api.fastRequests == 1
               && abs((bill?.api.modelBreakdown["gpt-6.3-astra"]?.usd ?? 0) - 0.0008) < 1e-9
               && bill?.all.modelBreakdown["gpt-6.3-astra"]?.totalTokens == 100,
               "live 6.3 Fast API append updates the shared model, keeping subscription value separate")
    let auto = #"{"timestamp":"\#(stamp)","type":"token_usage_record","payload":{"response_id":"review","thread_id":"live-fixture","model":"codex-auto-review","auth_mode":"chatgpt","service_tier":"priority","usage":{"input_tokens":87,"output_tokens":13,"total_tokens":100}}}"#
    let appended = try FileHandle(forWritingTo: file)
    try appended.seekToEnd()
    try appended.write(contentsOf: Data((auto + "\n" + auto + "\n").utf8))
    try appended.close()
    try await eventually({ state.displayedBilling?.subscription.freeAutoReviews?.requests == 1 },
                         "a new review reaches the card on the timer without a refresh or manual rebuild")
    guard let refreshed = state.displayedBilling, let review = refreshed.subscription.modelBreakdown["codex-auto-review"] else {
        throw Failure.assertion("missing auto-review subtotal")
    }
    try expect(refreshed.api == bill?.api && refreshed.subscription.usd == plan?.usd && refreshed.all.totalTokens == 200
               && refreshed.subscription.unpricedTokens == 0 && refreshed.subscription.priceCoverage == 1,
               "automatic approval usage changes only the local counters, not either cost")
    try expect(UsagePrice(review, rate: state.exchangeRate).spoken == "Free ¥0"
               && !UsagePrice(refreshed.subscription, rate: state.exchangeRate).partial,
               "the reviewer row distinguishes free checks from incomplete pricing")
    try FileManager.default.moveItem(at: file, to: archive.appendingPathComponent("moved.jsonl"))
    let lastAudit = state.todayUsage?.health.historyCheckedAt
    monitor.rebuild()
    try await eventually({ state.todayUsage?.health.historyCheckedAt != lastAudit && state.displayedLocalTally?.totalTokens == 200
                           && state.displayedBilling?.subscription.freeAutoReviews?.requests == 1 },
                         "archiving an active file preserves its deduplicated total after reconciliation")
}

@MainActor
private func pricePresentation() async throws {
    let fx = ExchangeRate(usdToCNY: 7.0, asOf: "2026-01-01", source: "fixture")
    var total = TokenTally()
    total.usd = 1_500.25
    total.unpricedTokens = 1_000_000
    let mixed = UsagePrice(total, rate: fx)
    try expect(mixed.partial && mixed.value == "≈¥10,501.75" && mixed.spoken == "Partial ≈¥10,501.75",
               "the label retains partial coverage while the value shows all digits")
    try expect(UsageFormatting.money(total, rate: fx) == mixed.spoken, "menu and card use the same amount")
    total.unpricedTokens = 0
    try expect(!UsagePrice(total, rate: fx).partial && UsagePrice(total, rate: fx).value == mixed.value,
               "coverage never changes the accumulated priced value")
    let pending = UsageSubtotal(requests: 1, totalTokens: 123, unpricedTokens: 123)
    try expect(UsagePrice(pending, rate: fx).spoken == "Unpriced" && UsagePrice(TokenTally(), rate: fx).value == "¥0",
               "unpriced usage and a zero balance stay distinct")
    for scale: CGFloat in [WindowStateStore.minimumScale, 289.0 / 360.0, 1, WindowStateStore.maximumScale] {
        let available = 308 * scale
        let gap = 13 * scale
        let typical = [79, 119, 46].map { CGFloat($0) * scale }
        try expect(UsageColumns.widths(ideal: typical, available: available, gap: gap) == typical,
                   "a five-digit price can use its intrinsic width next to a zero API amount")
        let large = [123, 145, 131].map { CGFloat($0) * scale }
        let sizes = UsageColumns.widths(ideal: large, available: available, gap: gap)
        try expect(abs(sizes.reduce(0, +) + 2 * gap - available) < 0.01 &&
                   zip(sizes, large).allSatisfy { $0.0 > 0.7 * $0.1 },
                   "long simultaneous amounts use all available width with proportional compression")
    }
}

@MainActor
private func dailyAPIBudget() async throws {
    let suite = "quota-budget-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = QuotaAppState(usageMonitor: TokenUsageMonitor(roots: []), defaults: defaults)
    try expect(first.dailyAPIBudget == nil, "user chooses the daily limit")
    try expect(first.saveAPIBudget(" 25.05 ") && first.dailyAPIBudget == 25.05, "daily yuan limit stores cents")
    for invalid in ["-3", "abc", "0.001", "NaN"] {
        try expect(!first.saveAPIBudget(invalid) && first.dailyAPIBudget == 25.05, "invalid input preserves last budget")
    }
    let next = QuotaAppState(usageMonitor: TokenUsageMonitor(roots: []), defaults: defaults)
    try expect(next.dailyAPIBudget == 25.05 && next.saveAPIBudget("0") && next.dailyAPIBudget == 0, "relaunch retains budget and allows zero")
    try expect(next.saveAPIBudget("") && next.dailyAPIBudget == nil, "clearing removes the daily cap")
}

@MainActor
private func sourceMenuRemainsOpenAcrossUpdates() async throws {
    let suite = "quota-menu-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let state = QuotaAppState(usageMonitor: TokenUsageMonitor(roots: []), defaults: defaults)
    func inject(_ fetchState: UsageFetchState) {
        state.qaInject(codex: nil, codexState: .connecting, claude: nil, claudeState: .offline, usageState: fetchState)
    }
    func sources(_ menu: NSMenu) throws -> NSMenu {
        guard let submenu = menu.items.first(where: { $0.identifier?.rawValue == "usage.today" })?.submenu else {
            throw Failure.assertion("source submenu missing")
        }
        return submenu
    }
    for placement in [QuotaMenu.Placement.overlay, .menuBar] {
        inject(.notRequested)
        let controller = QuotaMenuController(state: state, placement: placement)
        let menu = controller.menu
        controller.menuNeedsUpdate(menu)
        let opened = try sources(menu)
        let title = opened.items.first?.title
        controller.menuWillOpen(menu)
        inject(.timedOut)
        controller.menuNeedsUpdate(menu)
        let stillOpen = try sources(menu)
        try expect(stillOpen === opened && stillOpen.items.first?.title == title, "refresh replaced the open source menu")
        controller.menuDidClose(menu)
        controller.menuNeedsUpdate(menu)
        let reopened = try sources(menu)
        try expect(reopened.items.first?.title.contains("Timed out") == true &&
                   reopened.items.first?.title != title, "reopening must read the latest source data")
    }
}

@MainActor
private func keyboardCleaningFilter() async throws {
    let sample = CGEvent(source: nil)!
    for type in [CGEventType.keyDown, .keyUp, .flagsChanged] {
        try expect(KeyboardBlocker.shouldBlock(type, event: sample), "keyboard event must be blocked")
    }
    for type in [CGEventType.leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .scrollWheel, .mouseMoved] {
        try expect(!KeyboardBlocker.shouldBlock(type, event: sample), "pointer must be available to unlock")
    }
    // The same Quartz event type carries media keys (8), eject (10), and auxiliary mouse buttons (7).
    for (subtype, shouldBlock) in [(Int16(8), true), (10, true), (7, false)] {
        let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                                       timestamp: 0, windowNumber: 0, context: nil, subtype: subtype,
                                       data1: 0, data2: 0)!.cgEvent!
        try expect(KeyboardBlocker.shouldBlock(event.type, event: event) == shouldBlock,
                   "wrong keyboard cleaning decision for system subtype \(subtype)")
    }
    let controller = KeyboardCleaningController()
    controller.stop()
    try expect(controller.status == .idle, "launching and stopping must leave the keyboard available")
}

@MainActor
private func dashboardProjection() async throws {
    let suite="quota-hand-fixture-"+UUID().uuidString
    let d=UserDefaults(suiteName:suite)!
    defer{d.removePersistentDomain(forName:suite)}
    let state=QuotaAppState(provider:ManualProvider(),usageMonitor:TokenUsageMonitor(roots:[]),defaults:d)
    let now=Date()
    let quota=QuotaSnapshot(bucketID:"fixture",windows:[.init(id:"week",remainingPercent:37,durationMinutes:10080,
            resetsAt:now.addingTimeInterval(60))],fetchedAt:now,sourceVersion:"fixture")
    state.qaInject(codex:quota,codexState:.live,claude:nil,claudeState:.unsupported)
    let channel=QuotaPadService(state:state,visible:{!state.padOnly},eligible:{false})
    let k=SymmetricKey(size:.bits256)
    let sample=try QuotaPacket("snapshot")
    let cipher=try QuotaPadWire.seal(sample,key:k)
    let decoded=try QuotaPadWire.decode(cipher,key:k)
    try expect(decoded.id==sample.id && decoded.action=="snapshot","local response identity")
    try expect((try? QuotaPadWire.decode(cipher,key:SymmetricKey(size:.bits256)))==nil,"foreign key refused")
    var corrupt=cipher;corrupt[corrupt.count-1]^=1
    let rejected=try? QuotaPadWire.decode(corrupt,key:k)
    try expect(rejected==nil,"altered payload refused")
    let before=channel.dispatch(sample)
    try expect((before["windows"] as? [[String:Any]])?.first?["remaining"] as? Int == 37,"official quota received")
    let encoded=try JSONSerialization.data(withJSONObject:before)
    try expect(encoded.count<64_000 && !String(decoding:encoded,as:UTF8.self).contains("bucketID"),"no raw source ids")
    try expect(before["onMac"] as? Bool==true,"original surface remains available before migration")
    let sid=before["instance"] as! String
    for operation in ["fan.manual","fan.automatic","fan.target","fan.strategy","fan.system","clean.start","eye.start","sync","refresh"] {
        let item=try QuotaPacket(operation,["instance":sid,"confirmed":true])
        try expect(channel.dispatch(item)["ok"] as? Bool==false,"non-panel mutation refused")
    }
    var observed=false
    state.onPadOnlyChanged={observed=$0}
    state.setPadOnly(true)
    let moved=channel.packet()
    try expect(observed && state.padOnly && moved["onMac"] as? Bool==false,"hide window but keep state")
    try expect(state.displayWindow?.remainingPercent==37,"same quota source")
    let fresh=QuotaAppState(provider:ManualProvider(),usageMonitor:TokenUsageMonitor(roots:[]),defaults:d)
    try expect(fresh.padOnly,"restart remembers the display")
    state.setPadOnly(false)
    try expect(!observed && !state.padOnly,"menu restores overlay")
    let controls=QuotaPadService(state:state,visible:{false},eligible:{true})
    let id=controls.packet()["instance"] as! String
    for op in ["unknown","fan.target","fan.manual","clean.start","eye.resume"]{
        let cmd=try QuotaPacket(op,["instance":id])
        try expect(controls.dispatch(cmd)["ok"] as? Bool==false,"invalid action/state/confirmation declined")
    }
    try expect(state.keyboardCleaning.status == .idle,"keyboard remained live")
    try expect(state.eyeRestPresentation.phase == .idle,"test did not activate an actual reminder")
}

@main
private enum LifecycleTests {
    @MainActor static func main() async throws {
        let filter = CommandLine.arguments.dropFirst().first
        var ranTest = false
        var failures = 0
        for (name, test) in [
            ("idle/paused", idleAndPausedDoNotPollOrPublish),
            ("deduplication", unchangedFocusIsPublishedOnce),
            ("rest/lock/wake", restBoundariesAndScreenAwayRemainCorrect),
            ("initialization lifecycle", initializationTimeoutAndCancellation),
            ("account activity isolation", accountActivityFailureDoesNotBreakQuota),
            ("usage timeout/permission/auth", usageTimeoutAndPermissionIsolation),
            ("account update late responses", accountUpdateRejectsLateResponses),
            ("display state isolation", displayStateIsolation),
            ("native overlay content swap", nativeOverlayContentSwapFrames),
            ("keyboard cleaning filter", keyboardCleaningFilter),
            ("paired service dashboard", dashboardProjection),
            ("source menu snapshot", sourceMenuRemainsOpenAcrossUpdates),
            ("daily API budget", dailyAPIBudget),
            ("full prices and partial coverage", pricePresentation),
            ("fan panel/timer/frame compatibility", fanPanelPreservesLockTimerAndLegacyFrame),
            ("local monitor freshness", localMonitorFreshnessAndAppend),
            ("automatic live usage", automaticLiveUsage),
            ("automatic official pricing", automaticOfficialPricing),
            ("pricing catalog discovery", pricingCatalogDiscovery),
            ("adaptive pricing recovery", adaptivePricingRecovery),
            ("price outage alerts", priceFailureAlerts),
            ("bundled executable discovery", bundledExecutableDiscovery),
            ("missing executable recovery", missingExecutableRecovers),
            ("login file change recovery", loginFileChangesReconnect),
            ("rate error recovery", rateErrorsReconnectAndRecover),
            ("EOF cleanup", eofDetachesReadersOnce),
            ("external fake", externalFakeServer),
        ] {
            if let filter, !name.contains(filter) { continue }
            if name == "external fake", filter != name,
               ProcessInfo.processInfo.environment["CODEX_QUOTA_EXTERNAL_FAKE"] == nil { continue }
            ranTest = true
            do { try await test(); print("PASS: \(name)") }
            catch { failures += 1; print("FAIL: \(name): \(error)") }
        }
        guard ranTest else {
            print("FAIL: no lifecycle tests matched the filter")
            exit(1)
        }
        if failures > 0 { exit(1) }
    }
}

private actor PricingFixture {
    enum Mode { case first, published, change, offline, invalidPlan }
    var mode: Mode = .first
    private var requests = 0
    func count() -> Int { requests }
    func set(_ value: Mode) { mode = value }

    func read(_ source: PriceSource) throws -> Data {
        requests += 1
        if mode == .offline { throw URLError(.notConnectedToInternet) }
        switch source {
        case .review:
            return Data("<p>When you’re signed in with a ChatGPT account, auto-review safety checks are free and don’t count toward your plan’s usage limits.</p>".utf8)
        case .plan:
            if mode == .invalidPlan { return Data("<html>Temporary error</html>".utf8) }
            return Data("""
            # Pricing
            ## Speed multipliers
            Fast
            | Model | Included usage | Credits / PAYG |
            | --- | --- | --- |
            | GPT-6.3 Astra<br />GPT-89 Nova | 3x | 2x |
            Ultrafast
            | Model | Included usage | Credits / PAYG |
            | --- | --- | --- |
            | GPT-6.2 Astra | 6x | 3x |
            ## Token rates
            """.utf8)
        case .api:
            let header = "| Model | Input | Output | Cached input |\n| --- | --- | --- | --- |"
            let base = ["gpt-5.2","gpt-5.4-mini","gpt-5.4-nano","gpt-5.1","gpt-4o","gpt-4o-mini"]
                .map { "| \($0) | $1 | $8 | $0.2 |" }.joined(separator: "\n")
            let price = mode == .change || mode == .invalidPlan ? 7 : 5
            let added = mode == .first ? "" : "| gpt-89-nova | $\(price) | $33 | $0.5 |"
            let fast = mode == .first ? "" : "| gpt-89-nova | $\(price * 2) | $66 | $1 |"
            return Data("""
            # Pricing
            Prices per 1M tokens.
            ### Standard pricing data
            \(header)
            \(base)
            \(added)
            ### Fast pricing data
            \(header)
            | gpt-5.1 | $2 | $16 | $0.4 |
            | gpt-5.2 | $2 | $16 | $0.4 |
            \(fast)
            ### Ultrafast pricing data
            \(header)
            | gpt-5.2 | $3 | $24 | $0.6 |
            Short context: ≤272K input tokens. Long context: >272K input tokens.
            ### Batch pricing data
            """.utf8)
        }
    }
}

@MainActor
private func pricingCatalogDiscovery() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("price-catalog-\(UUID())")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let file = home.appendingPathComponent("models_cache.json")
    let model = "gpt-89-nova"
    let start = Date()
    func replace(_ slugs: [String], _ seconds: Double) throws {
        let payload = ["models": slugs.map { ["slug": $0] }]
        try JSONSerialization.data(withJSONObject: payload).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(seconds)], ofItemAtPath: file.path)
    }
    try replace(["gpt-5.2"], 0)
    let source = PricingFixture()
    let sync = OfficialPriceSync(cache: nil, catalogHome: home, interval: 3600, throttle: 0, pollInterval: 0.08, fetch: {
        try await source.read($0.source)
    })
    defer { sync.stop() }
    sync.start()
    try await eventually({ !sync.report.checking && sync.report.schedule.lastCompleteCheck != nil }, "catalog baseline")
    try expect(sync.report.schedule.latest.rates[model] == nil, "new model missing before catalog publication")
    await source.set(.published)
    try replace(["gpt-5.2",model], 1)
    try await eventually({ sync.report.schedule.latest.rates[model] != nil }, "new cache ID prefetches rates without a token event")
    let count = await source.count()
    try replace([model,"gpt-5.2"], 2)
    try await Task.sleep(for: .milliseconds(250))
    let updatedCount = await source.count()
    try expect(count == 6 && updatedCount == count, "catalog reordering does not re-request the same rates")
}

@MainActor
private func automaticOfficialPricing() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-pricing-\(UUID())")
    let suite = "test-pricing-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let home = dir.appendingPathComponent("home")
    let today = home.appendingPathComponent("sessions/" + TokenFormatting.beijingDay(for: Date()).replacingOccurrences(of: "-", with: "/"))
    let cache = PriceCache(directory: dir.appendingPathComponent("cache"))
    defer { try? FileManager.default.removeItem(at: dir) }
    for folder in [today, home.appendingPathComponent("archived_sessions")] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let fixture = PricingFixture()
    let sync = OfficialPriceSync(cache: cache, interval: 3600, retry: 1, throttle: 0, fetch: { try await fixture.read($0.source) })
    let monitor = TokenUsageMonitor(roots: TokenUsageScanner.defaultRoots(codexHome: home), interval: .milliseconds(70),
                                    defaults: defaults, cacheDirectory: nil)
    let state = QuotaAppState(provider: ManualProvider(), usageMonitor: monitor, priceSync: sync, defaults: defaults)
    defer { sync.stop(); monitor.stop() }
    // Start only the two components under test. No real account, FX or hardware requests.
    monitor.start(); sync.start()
    try await eventually({ sync.report.schedule.lastCompleteCheck != nil && !sync.report.checking }, "initial price sync")
    try expect(sync.report.failures.isEmpty && !sync.report.cacheFailed, "the verified schedule is on disk")
    let file = today.appendingPathComponent("sample.jsonl")
    func row(_ id: String, _ auth: String, _ at: Date) -> Data {
        let stamp = at.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let line = #"{"timestamp":"\#(stamp)","type":"token_usage_record","payload":{"thread_id":"test","response_id":"\#(id)","auth_mode":"\#(auth)","model":"gpt-89-nova","service_tier":"priority","usage":{"input_tokens":1000000,"output_tokens":0,"total_tokens":1000000}}}"#
        return Data((line + "\n").utf8)
    }
    await fixture.set(.published)
    let old = Date().addingTimeInterval(-0.01)
    try (row("a","chatgpt",old) + row("b","apikey",old)).write(to: file)
    try await eventually({ state.displayedBilling?.subscription.usd == 15 && state.displayedBilling?.api.usd == 10
                           && sync.report.missing.isEmpty }, "new model triggers a download and reprices existing live events")
    let attempts = await fixture.count()
    try expect(attempts == 6, "one pricing request per source per refresh without rescan loops")
    try expect(state.todayUsage?.pricing.rates["gpt-89-nova"]?.standard.input == 5
               && state.todayUsage?.pricingChecks?["plan"] != nil, "the diagnostic and UI use the same rate table")
    let menu = QuotaMenu.items(for: state, placement: .overlay)
    guard let top = menu.first(where: { $0.id == "pricing" }), case .submenu(_, let items) = top.kind,
          let action = items.first(where: { $0.id == "pricing.sync" }), case .action(_,true,_,let perform) = action.kind
    else { throw Failure.assertion("price menu missing") }
    await fixture.set(.invalidPlan)
    perform()
    try await eventually({ !sync.report.checking && sync.report.failures["plan"] != nil }, "outage must be visible")
    try expect(sync.report.schedule.latest.rates["gpt-89-nova"]?.standard.input == 7
               && sync.report.schedule.latest.includedSpeeds?["gpt-89-nova"]?.fast == 3,
               "a corrupt plan source cannot erase a good plan or block an independent API change")
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: row("c","chatgpt",Date()) + row("d","apikey",Date()))
    try handle.close()
    try await eventually({ state.displayedBilling?.subscription.usd == 36 && state.displayedBilling?.api.usd == 24 },
                         "price changes apply to new requests, with no double booking or rewriting earlier amounts")
    let saved = sync.report.schedule
    await fixture.set(.offline)
    sync.syncNow()
    try await eventually({ !sync.report.checking && sync.report.failures.count == 3 }, "offline check completes")
    try expect(sync.report.schedule == saved && cache.load() == saved, "network failure preserves the verified schedule")
    let reboot = OfficialPriceSync(cache: cache, interval: 0.1, retry: 0.1, throttle: 0, fetch: { try await fixture.read($0.source) })
    defer { reboot.stop() }
    try expect(reboot.report.schedule == saved && reboot.report.label == "Cached", "restart can value requests from disk before networking")
    await fixture.set(.change)
    reboot.start()
    try await eventually({ !reboot.report.checking && reboot.report.lastAttempt != nil }, "restart sync")
    let last = reboot.report.lastAttempt
    try await eventually({ !reboot.report.checking && reboot.report.lastAttempt != last }, "recurring timer does not require a user action")
    try expect(reboot.report.failures.isEmpty && reboot.report.schedule.revisions.count == saved.revisions.count,
               "recovery keeps the same price history for identical data")
}

@MainActor
private func adaptivePricingRecovery() async throws {
    let fixture = PricingFixture()
    let sync = OfficialPriceSync(cache: nil, fetch: { pub in
        switch (pub.source, pub.route) {
        case (_, .primary): return Data("<html>Layout replaced</html>".utf8)
        case (.api, .index):
            return Data("- [Pricing](https://developers.openai.com/api/docs/billing/new-rates.md): current pricing".utf8)
        case (.api, .relocated):
            guard pub.url.path == "/api/docs/billing/new-rates.md" else { throw URLError(.badURL) }
            return try await fixture.read(.api)
        case (.plan, .web):
            return Data("""
            <html><body>
            <table data-tier="priority"><tr><th>Included allowance</th><th>Model ID</th><th>Credits</th></tr>
            <tr><td>2x</td><td>GPT-6.3 Astra<br>GPT-6.2 Sol</td><td>4x</td></tr></table>
            <h2>Ultra Fast mode</h2><table><tr><th>Model name</th><th>Included usage</th></tr>
            <tr><td>GPT-6.2 Sol</td><td>6×</td></tr></table></body></html>
            """.utf8)
        case (.review, .rateCard): return try await fixture.read(.review)
        default: throw URLError(.badServerResponse)
        }
    })
    var notices = 0
    sync.onNotice = { _ in notices += 1 }
    defer { sync.stop() }
    sync.start()
    try await eventually({ !sync.report.checking }, "fallback cycle completed")
    let prices = sync.report.schedule
    try expect(sync.report.failures.isEmpty && prices.check(.api)?.publication == .relocated
               && prices.check(.plan)?.publication == .web && prices.check(.plan)?.adapted == true
               && prices.check(.review)?.publication == .rateCard && notices == 0,
               "relocation, HTML and policy fallback recover independently and silently")
    try expect(prices.latest.includedSpeeds?["gpt-6.2-sol"] == PlanSpeed(fast: 2, ultrafast: 6),
               "the website's paid credits multiplier must not replace the included multiplier")
}

@MainActor
private final class PriceTestClock {
    var now = Date()
    func advance(_ seconds: Double) { now = now.addingTimeInterval(seconds) }
}

@MainActor
private func priceFailureAlerts() async throws {
    let key = "quota-price-alerts-\(UUID())"
    let defaults = UserDefaults(suiteName: key)!
    defer { defaults.removePersistentDomain(forName: key) }
    let fixture = PricingFixture()
    let time = PriceTestClock()
    var notices: [String] = [], clears = 0
    func make() -> OfficialPriceSync {
        let result = OfficialPriceSync(cache: nil, retry: 3600, throttle: 0, incidentDefaults: defaults,
                                       clock: { time.now }, fetch: { try await fixture.read($0.source) })
        result.onNotice = { text in
            if let text { notices.append(text) } else { clears += 1 }
        }
        return result
    }
    func complete(_ sync: OfficialPriceSync, _ seconds: Double = 0) async throws {
        time.advance(seconds)
        sync.syncNow()
        try await eventually({ !sync.report.checking }, "pricing attempt completed")
    }

    await fixture.set(.invalidPlan)
    let sync = make()
    sync.start()
    try await eventually({ !sync.report.checking }, "initial failed plan check")
    try await complete(sync, 2)
    try await complete(sync, 298)
    try await complete(sync, 299)
    try expect(notices.isEmpty && sync.report.warning == nil, "no alerts for retries inside the grace period")
    await fixture.set(.published)
    try await complete(sync, 1)
    try expect(notices.isEmpty && sync.report.failures.isEmpty, "a transient problem recovers quietly")
    await fixture.set(.offline)
    try await complete(sync, 1)
    try await complete(sync, 300)
    try expect(notices.isEmpty, "two failed rounds do not alert")
    let good = sync.report.schedule
    try await complete(sync, 600)
    try expect(notices.count == 1 && notices[0].contains("API prices") && notices[0].contains("Plan multipliers")
               && sync.report.warning != nil && sync.report.schedule == good,
               "one grouped alert after three complete failures and fifteen minutes with prices intact")
    try await complete(sync, 1200)
    sync.stop()
    let reboot = make()
    defer { reboot.stop() }
    try expect(reboot.report.warning != nil, "reopening preserves the visible warning")
    reboot.start()
    try await eventually({ !reboot.report.checking }, "reboot check")
    try expect(notices.count == 1 && clears == 0, "a persistent outage does not notify again after reboot")
    await fixture.set(.published)
    try await complete(reboot, 61)
    try expect(reboot.report.warning == nil && notices.count == 1 && clears == 1,
               "success withdraws the old warning without sending a recovery message")
    await fixture.set(.invalidPlan)
    for dt: Double in [1, 300, 600] { try await complete(reboot, dt) }
    try expect(notices.count == 2 && notices[1].contains("Plan multipliers") && !notices[1].contains("API prices"),
               "a subsequent, independent incident can alert again and names only its broken source")

    var tracker = PriceIncident()
    let names = ["gpt-unknown"]
    let start = time.now
    let first = tracker.record(missing: names, at: start)
    let second = tracker.record(missing: names, at: start.addingTimeInterval(1800))
    let third = tracker.record(missing: names, at: start.addingTimeInterval(3600))
    try expect(first == .quiet && second == .quiet && third == .notify && tracker.warning?.contains("One model price") == true,
               "unpublished rates after repeated repricing have their own persistent warning")
    let repaired = tracker.record(missing: [], at: start.addingTimeInterval(3700))
    try expect(repaired == .clear && tracker.warning == nil, "recovered model prices reset the missing-model incident")
}
