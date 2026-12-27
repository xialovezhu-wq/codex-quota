@preconcurrency import AppKit
@preconcurrency import Foundation
import CodexQuotaCore

@MainActor
protocol QuotaProvider: AnyObject {
    var onEvent: ((ProviderEvent) -> Void)? { get set }
    func start()
    func stop()
    func refresh()
}

enum ProviderEvent {
    case snapshot(QuotaSnapshot)
    case state(QuotaState)
    case tokenActivity(AccountTokenUsage)
    case usageState(UsageFetchState)
    case identity(OfficialIdentityContext)
    case identityInvalidated
    case configurationHome(URL)
}

@MainActor
final class CodexAppServerProvider: QuotaProvider {
    var onEvent: ((ProviderEvent) -> Void)?

    private var process: Process?
    private var inputHandle: FileHandle?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var lineBuffer = JSONLineBuffer()
    private var nextRequestID = 2
    private enum RequestKind { case account, quota, usage }
    private struct PendingRequest {
        let kind: RequestKind
        let connection: Int
        let auth: Int
    }
    private var pending: [Int: PendingRequest] = [:]
    private var accountFingerprint: String?
    private var identity: OfficialIdentityContext?
    private var authGeneration = 0
    private var usageUnsupported = false
    private var accountUnsupported = false
    private var usageFailures = 0
    private var retryUsageAfter = Date.distantPast
    private var configurationHome: URL
    private let requestTimeout: Duration
    private var timeoutTasks: [Int: Task<Void, Never>] = [:]
    private var pollTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var notificationRefreshTask: Task<Void, Never>?
    private var notificationRefreshDue = false
    private var initializationTimeoutTask: Task<Void, Never>?
    private var backoff: BackoffSchedule
    private let executableOverride: URL?
    private let credentialsURLOverride: URL?
    private var credentialsURL: URL
    private var credentialsRevision: CredentialsRevision?
    private let initializationTimeout: Duration
    private let pollInterval: Duration
    private var generation = 0
    private var sourceVersion = "app-server-v2"
    private var stopped = true
    private var isInitialized = false
    private let outputReadLock = NSLock()

    init(
        executableURL: URL? = nil,
        credentialsURL: URL? = nil,
        homeURL: URL? = nil,
        requestTimeout: Duration = .seconds(15),
        initializationTimeout: Duration = .seconds(10),
        pollInterval: Duration = .seconds(60),
        restartDelays: [TimeInterval] = [5, 15, 30, 60]
    ) {
        executableOverride = executableURL
        credentialsURLOverride = credentialsURL
        configurationHome = CodexConfiguration.home(explicit: homeURL)
        self.credentialsURL = credentialsURL ?? configurationHome.appendingPathComponent("auth.json")
        self.requestTimeout = requestTimeout
        self.initializationTimeout = initializationTimeout
        self.pollInterval = pollInterval
        backoff = BackoffSchedule(delays: restartDelays)
    }

    func start() {
        guard stopped else { return }
        stopped = false
        launch()
    }

    func stop() {
        stopped = true
        restartTask?.cancel()
        pollTask?.cancel()
        restartTask = nil
        pollTask = nil
        terminateCurrentProcess()
    }

    func refresh() {
        guard process?.isRunning == true, isInitialized else {
            if restartTask == nil, !stopped {
                if process?.isRunning != true {
                    launch()
                }
            }
            return
        }
        retryUsageAfter = .distantPast
        requestAccount()
    }

    private func launch() {
        guard !stopped else { return }
        restartTask?.cancel()
        restartTask = nil
        terminateCurrentProcess()
        invalidateIdentity()
        usageUnsupported = false
        accountUnsupported = false
        retryUsageAfter = .distantPast
        usageFailures = 0
        onEvent?(.state(.connecting))

        guard let executableURL = locateCodexExecutable() else {
            onEvent?(.state(.unsupported))
            // App updates can temporarily remove the CLI. Rediscover it on each
            // retry instead of permanently leaving the last quota in the UI.
            scheduleRestart()
            return
        }

        generation += 1
        let activeGeneration = generation
        isInitialized = false
        credentialsRevision = CredentialsRevision(at: credentialsURL)
        lineBuffer.reset()
        pending.removeAll()
        timeoutTasks.values.forEach { $0.cancel() }
        timeoutTasks.removeAll()

        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        let inputPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = ["app-server", "--listen", "stdio://"]
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = configurationHome.path
        process.environment = environment
        identity = OfficialIdentityContext(configurationHome: configurationHome.path,
            executablePath: executableURL.path, sourceVersion: sourceVersion,
            connectionGeneration: activeGeneration, authGeneration: authGeneration)
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let outputReadLock = self.outputReadLock
        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            outputReadLock.lock()
            let data = handle.availableData
            DispatchQueue.main.async { [weak self] in
                self?.consumeStdout(data, generation: activeGeneration)
            }
            outputReadLock.unlock()
        }
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.processDidTerminate(generation: activeGeneration)
            }
        }

        self.process = process
        self.outputPipe = outputPipe
        self.errorPipe = errorPipe
        inputHandle = inputPipe.fileHandleForWriting

        do {
            try process.run()
            try write(RPCRequestFactory.initialize(id: 1))
            initializationTimeoutTask = Task { @MainActor [weak self, initializationTimeout] in
                try? await Task.sleep(for: initializationTimeout)
                guard !Task.isCancelled, let self,
                      self.generation == activeGeneration,
                      !self.stopped, !self.isInitialized else { return }
                self.terminateCurrentProcess()
                self.onEvent?(.state(.offline))
                self.scheduleRestart()
            }
        } catch {
            terminateCurrentProcess()
            onEvent?(.state(.offline))
            scheduleRestart()
        }
    }

    private func locateCodexExecutable() -> URL? {
        let fileManager = FileManager.default
        if let executableOverride {
            return fileManager.isExecutableFile(atPath: executableOverride.path) ? executableOverride : nil
        }
        var candidates: [URL] = []

        #if DEBUG
        if let testPath = ProcessInfo.processInfo.environment["CODEX_QUOTA_TEST_APP_SERVER"],
           !testPath.isEmpty {
            candidates.append(URL(fileURLWithPath: testPath))
        }
        #endif

        var applications: [URL] = []
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            applications.append(appURL)
        }
        applications.append(URL(fileURLWithPath: "/Applications/Codex.app"))
        applications.append(URL(fileURLWithPath: "/Applications/ChatGPT.app"))
        candidates.append(contentsOf: applications.compactMap { Self.bundledExecutable(in: $0) })

        return candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    static func bundledExecutable(in applicationURL: URL) -> URL? {
        let resources = applicationURL.appendingPathComponent("Contents/Resources")
        let cliContents = resources.appendingPathComponent("codex-cli/CodexCLI.app/Contents")
        var candidates: [URL] = []
        // Read current metadata on each retry: Bundle caches missing executables
        // and can retain that result across an in-place application update.
        if let data = try? Data(contentsOf: cliContents.appendingPathComponent("Info.plist")),
           let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let name = info["CFBundleExecutable"] as? String, !name.isEmpty {
            candidates.append(cliContents.appendingPathComponent("MacOS").appendingPathComponent(name))
        }
        candidates.append(resources.appendingPathComponent("codex"))
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func consumeStdout(_ data: Data, generation activeGeneration: Int) {
        guard activeGeneration == generation else { return }
        if data.isEmpty {
            processDidTerminate(generation: activeGeneration)
            return
        }
        for line in lineBuffer.append(data) {
            consumeLine(line)
        }
        // Process any newer notification or account change in this batch first.
        refreshIfDue()
    }

    private func consumeLine(_ line: Data) {
        guard let header = try? JSONDecoder().decode(RPCHeader.self, from: line) else {
            return
        }

        if header.id == 1 {
            initializationTimeoutTask?.cancel()
            initializationTimeoutTask = nil
            if header.error != nil {
                onEvent?(.state(.unsupported))
                scheduleRestart()
                return
            }
            if let initialize = try? JSONDecoder().decode(InitializeEnvelope.self, from: line) {
                if let userAgent = initialize.result?.userAgent {
                    sourceVersion = sanitizedSourceVersion(userAgent)
                }
                if credentialsURLOverride == nil,
                   let home = initialize.result?.codexHome, !home.isEmpty {
                    configurationHome = URL(fileURLWithPath: home).standardizedFileURL
                    onEvent?(.configurationHome(configurationHome))
                    let resolved = configurationHome.appendingPathComponent("auth.json")
                    if resolved != credentialsURL {
                        credentialsURL = resolved
                        credentialsRevision = CredentialsRevision(at: resolved)
                    }
                }
            }
            do {
                try write(RPCRequestFactory.initialized())
                isInitialized = true
                identity?.sourceVersion = sourceVersion
                identity?.configurationHome = configurationHome.path
                requestAccount()
                startPolling()
            } catch {
                onEvent?(.state(.offline))
                scheduleRestart()
            }
            return
        }

        if let id = header.id, let request = pending.removeValue(forKey: id) {
            timeoutTasks.removeValue(forKey: id)?.cancel()
            guard request.connection == generation, request.auth == authGeneration else { return }
            if request.kind == .account {
                if let error = header.error {
                    accountUnsupported = UsageFetchState.failure(code: error.code, message: error.message) == .methodUnsupported
                    if UsageFetchState.failure(code: error.code, message: error.message) == .signedOut {
                        signedOut(); return
                    }
                    invalidateIdentity()
                    // Old servers can still expose the two read methods; identity remains unverified.
                    requestRateLimits(); requestAccountUsage()
                } else if let account = try? OfficialAccountRead.decodeResponse(line) {
                    if let old = accountFingerprint, old != account.changeFingerprint { invalidateIdentity() }
                    accountFingerprint = account.changeFingerprint
                    identity?.authenticationMode = account.mode
                    identity?.routingFingerprint = account.routingFingerprint
                    identity?.authGeneration = authGeneration
                    if let identity { onEvent?(.identity(identity)) }
                    guard let mode = account.mode else { signedOut(); return }
                    requestRateLimits()
                    if mode == "chatgpt" { requestAccountUsage() }
                    else { onEvent?(.usageState(.authenticationUnsupported)) }
                } else {
                    // A malformed identity read cannot certify old data as current.
                    invalidateIdentity()
                    onEvent?(.usageState(.invalidResponse))
                }
                return
            }
            if request.kind == .usage {
                if let error = header.error {
                    let failure = UsageFetchState.failure(code: error.code, message: error.message)
                    if failure == .methodUnsupported { usageUnsupported = true }
                    if failure == .signedOut { signedOut(); return }
                    failUsage(failure)
                } else if var activity = try? AccountTokenUsage.decodeResponse(line) {
                    activity.identity = identity
                    usageFailures = 0
                    retryUsageAfter = .distantPast
                    onEvent?(.tokenActivity(activity))
                    onEvent?(.usageState(.live))
                } else { failUsage(.invalidResponse) }
                return
            }
            do {
                let snapshot = try RateLimitDecoder.decodeResponse(line, now: Date(), sourceVersion: sourceVersion)
                backoff.reset()
                onEvent?(.snapshot(snapshot))
                onEvent?(.state(.live))
            } catch let error as RateLimitDecodeError { handleRateLimitError(error) }
            catch { onEvent?(.state(.offline)); scheduleRestart() }
            return
        }

        if header.method == "account/updated" {
            invalidateIdentity()
            requestAccount()
            return
        }

        if header.method == "account/rateLimits/updated" {
            cancelNotificationRefresh()
            notificationRefreshTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                self.notificationRefreshTask = nil
                self.notificationRefreshDue = true
                self.refreshIfDue()
            }
        }
    }

    private func refreshIfDue() {
        guard notificationRefreshDue, !hasPending(.quota) else { return }
        notificationRefreshDue = false
        requestRateLimits()
    }

    private func cancelNotificationRefresh() {
        notificationRefreshTask?.cancel()
        notificationRefreshTask = nil
        notificationRefreshDue = false
    }

    private func handleRateLimitError(_ error: RateLimitDecodeError) {
        switch error {
        case let .remoteError(message):
            let lowered = message.lowercased()
            if UsageFetchState.failure(code: nil, message: message) == .authenticationUnsupported {
                onEvent?(.state(.unsupported))
                onEvent?(.usageState(.authenticationUnsupported))
                return
            }
            if lowered.contains("auth") || lowered.contains("login") || lowered.contains("401") {
                signedOut()
            } else {
                onEvent?(.state(.offline))
            }
            // A long-running server can retain a login that was replaced by the
            // desktop app. A new process reloads the current login from disk.
            scheduleRestart()
        case .missingCodexBucket, .missingWindows:
            onEvent?(.state(.unsupported))
        case .invalidEnvelope:
            onEvent?(.state(.offline))
            scheduleRestart()
        }
    }

    private func hasPending(_ kind: RequestKind) -> Bool {
        pending.values.contains { $0.kind == kind }
    }

    private func invalidateIdentity() {
        cancelNotificationRefresh()
        authGeneration += 1
        accountFingerprint = nil
        identity?.authGeneration = authGeneration
        identity?.authenticationMode = nil
        identity?.routingFingerprint = nil
        timeoutTasks.values.forEach { $0.cancel() }
        timeoutTasks.removeAll()
        pending.removeAll()
        onEvent?(.identityInvalidated)
    }

    private func signedOut() {
        invalidateIdentity()
        onEvent?(.state(.signedOut))
        onEvent?(.usageState(.signedOut))
    }

    private func failUsage(_ state: UsageFetchState) {
        usageFailures = min(usageFailures + 1, 6)
        retryUsageAfter = Date().addingTimeInterval(min(300, 15 * pow(2, Double(usageFailures - 1))))
        onEvent?(.usageState(state))
    }

    private func requestAccount() {
        guard ready() else { return }
        if accountUnsupported { requestRateLimits(); requestAccountUsage(); return }
        send(.account)
    }

    private func requestRateLimits() {
        guard ready() else { return }
        send(.quota)
    }

    private func requestAccountUsage() {
        guard ready(), !usageUnsupported, Date() >= retryUsageAfter else { return }
        if let mode = identity?.authenticationMode, mode != "chatgpt" { return }
        send(.usage)
    }

    private func ready() -> Bool {
        guard process?.isRunning == true, isInitialized, restartTask == nil else { return false }
        // Metadata only; never read or retain credentials.
        if CredentialsRevision(at: credentialsURL) != credentialsRevision { launch(); return false }
        return true
    }

    private func send(_ kind: RequestKind) {
        guard !hasPending(kind) else { return }
        let requestID = nextRequestID
        nextRequestID += 1
        do {
            let data: Data
            switch kind {
            case .account: data = try RPCRequestFactory.readAccount(id: requestID)
            case .quota: data = try RPCRequestFactory.readRateLimits(id: requestID)
            case .usage: data = try RPCRequestFactory.readAccountUsage(id: requestID)
            }
            pending[requestID] = PendingRequest(kind: kind, connection: generation, auth: authGeneration)
            try write(data)
            if kind == .usage { onEvent?(.usageState(.loading)) }
            timeoutTasks[requestID] = Task { @MainActor [weak self, requestTimeout] in
                try? await Task.sleep(for: requestTimeout)
                guard !Task.isCancelled, let self, let request = self.pending.removeValue(forKey: requestID),
                      request.connection == self.generation, request.auth == self.authGeneration else { return }
                self.timeoutTasks.removeValue(forKey: requestID)
                switch kind {
                case .usage: self.failUsage(.timedOut)
                case .account:
                    self.onEvent?(.usageState(.timedOut))
                    self.requestRateLimits(); self.requestAccountUsage()
                case .quota: self.onEvent?(.state(.offline)); self.scheduleRestart()
                }
            }
        } catch {
            pending.removeValue(forKey: requestID)
            if kind == .usage { failUsage(.temporarilyUnavailable) }
            else { onEvent?(.state(.offline)); scheduleRestart() }
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self, pollInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: pollInterval)
                guard !Task.isCancelled else { return }
                self?.requestAccount()
            }
        }
    }

    private func scheduleRestart() {
        guard !stopped, restartTask == nil else { return }
        cancelNotificationRefresh()
        pollTask?.cancel()
        pollTask = nil
        let delay = backoff.next()
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.stopped else { return }
            self.restartTask = nil
            self.launch()
        }
    }

    private func processDidTerminate(generation activeGeneration: Int) {
        guard activeGeneration == generation, !stopped else { return }
        // EOF and Process termination may both arrive; invalidate this generation
        // and detach readers once so EOF cannot keep queuing offline events.
        terminateCurrentProcess()
        onEvent?(.state(.offline))
        onEvent?(.usageState(.offline))
        scheduleRestart()
    }

    private func terminateCurrentProcess() {
        cancelNotificationRefresh()
        generation += 1
        initializationTimeoutTask?.cancel()
        initializationTimeoutTask = nil
        timeoutTasks.values.forEach { $0.cancel() }
        timeoutTasks.removeAll()
        pending.removeAll()
        isInitialized = false
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        try? inputHandle?.close()
        if process?.isRunning == true {
            process?.terminate()
        }
        process = nil
        inputHandle = nil
        outputPipe = nil
        errorPipe = nil
    }

    private func write(_ data: Data) throws {
        guard let inputHandle else { throw ProviderFailure.noInput }
        try inputHandle.write(contentsOf: data)
    }

    private func sanitizedSourceVersion(_ userAgent: String) -> String {
        let prefix = userAgent.split(separator: " ").prefix(2).joined(separator: " ")
        return prefix.isEmpty ? "app-server-v2" : prefix
    }
}

private struct RPCHeader: Decodable {
    let id: Int?
    let method: String?
    let error: RPCHeaderError?
}

private struct RPCHeaderError: Decodable {
    let code: Int?
    let message: String?
}

private struct InitializeEnvelope: Decodable {
    struct Result: Decodable {
        let userAgent: String?
        let codexHome: String?
    }
    let result: Result?
}

private enum ProviderFailure: Error {
    case noInput
}

private struct CredentialsRevision: Equatable {
    let modifiedAt: Date?
    let fileNumber: UInt64?
    let size: UInt64?

    init?(at url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        modifiedAt = attributes[.modificationDate] as? Date
        fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        size = (attributes[.size] as? NSNumber)?.uint64Value
    }
}
