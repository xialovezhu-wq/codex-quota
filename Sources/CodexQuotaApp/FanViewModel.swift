import AppKit
import Combine
import CodexQuotaFans
import Foundation
import ServiceManagement

/// Lightweight main-actor facade. Views observe this object, so fan ticks do not
/// publish quota state, start providers, or recreate the eye-rest controller.
@MainActor
final class FanViewModel: ObservableObject {
    @Published private(set) var snapshot = FanSnapshot() {
        didSet {
            if oldValue.telemetry.sampledAt != snapshot.telemetry.sampledAt {
                let current = [snapshot.telemetry.cpuTemperature, snapshot.telemetry.gpuTemperature]
                    .compactMap { $0 }.filter(\.isFinite).max()
                if let current {
                    temperatureHistory.append(current)
                    if temperatureHistory.count > 60 { temperatureHistory.removeFirst(temperatureHistory.count - 60) }
                } else { temperatureHistory = [] }
            }
            if oldValue.telemetry.fans.count != snapshot.telemetry.fans.count || oldValue.helper != snapshot.helper ||
                oldValue.selection != snapshot.selection || oldValue.mode != snapshot.mode ||
                oldValue.protectionReason != snapshot.protectionReason ||
                oldValue.manualUnavailableReason != snapshot.manualUnavailableReason ||
                oldValue.message != snapshot.message ||
                (FanSafetyPolicy.temperatureWarning(for: oldValue.telemetry) == nil) !=
                (FanSafetyPolicy.temperatureWarning(for: snapshot.telemetry) == nil) {
                onLayoutChanged?()
            }
        }
    }
    @Published private(set) var temperatureHistory: [Double] = []
    @Published private(set) var permissionError: String?
    @Published private(set) var isRegistering = false
    private let service: FanControlService
    private let configuration: FanHelperConfiguration
    private let defaults: UserDefaults
    private var automaticSettings: [String: FanAutomaticSettings] = [:]
    private let helper = SMAppService.daemon(plistName: FanHelperConfiguration.plistName)
    private var updateTask: Task<Void, Never>?
    private var helperCheckTask: Task<Void, Never>?
    private var didAttemptRepair = false
    private var started = false
    var onInteraction: (() -> Void)?
    var onLayoutChanged: (() -> Void)?

    init(configuration: FanHelperConfiguration = .bundled(), defaults: UserDefaults = .standard) {
        self.configuration = configuration
        self.defaults = defaults
        service = FanControlService(reader: SMCTelemetryReader(),
                                    transport: SMCDaemonTransport(configuration: configuration),
                                    requiresUIHeartbeat: true)
        if let data = defaults.data(forKey: "fans.automatic.settings.v1"),
           let saved = try? JSONDecoder().decode([String: FanAutomaticSettings].self, from: data) {
            automaticSettings = saved.mapValues(\.normalized)
        }
        let active = defaults.string(forKey: "fans.automatic.strategy.v1")
            .flatMap(FanAutomaticStrategy.init(rawValue:)) ?? .balanced
        snapshot.automatic = automaticSettings[active.rawValue] ?? .init(strategy: active)
    }

    deinit { updateTask?.cancel() }

    func start() {
        guard !started, ProcessInfo.processInfo.environment["CODEX_QUOTA_DISABLE_FANS"] != "1" else { return }
        started = true
        updateTask = Task { [weak self] in
            guard let self else { return }
            await service.setAutomaticSettings(snapshot.automatic)
            await service.start()
            var tick = 0
            while !Task.isCancelled {
                await service.noteUIHeartbeat()
                if tick % 10 == 0 {
                    await service.setHelperStatus(registrationStatus)
                    checkConnection()
                }
                let value = await service.snapshot()
                if value != snapshot { snapshot = value }
                tick += 1
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func stop() {
        guard started else { return }
        updateTask?.cancel()
        helperCheckTask?.cancel()
        helperCheckTask = nil
        updateTask = nil
        started = false
        Task { await service.shutdown() }
    }

    func shutdown() async {
        updateTask?.cancel()
        helperCheckTask?.cancel()
        helperCheckTask = nil
        updateTask = nil
        started = false
        await service.shutdown()
        snapshot = await service.snapshot()
    }

    func setManual() {
        onInteraction?()
        Task { await service.beginManual(); snapshot = await service.snapshot() }
    }

    func selectMode(_ mode: FanControlSelection) {
        switch mode {
        case .system: restoreSystem()
        case .manual: setManual()
        case .automatic:
            onInteraction?()
            let settings = snapshot.automatic
            Task { await service.beginAutomatic(settings: settings); snapshot = await service.snapshot() }
        }
    }

    func setStrategy(_ strategy: FanAutomaticStrategy) {
        applyAutomatic(automaticSettings[strategy.rawValue] ?? .init(strategy: strategy))
    }

    func setAutomaticThreshold(_ threshold: Double) {
        var value = snapshot.automatic
        value.threshold = threshold
        applyAutomatic(value)
    }

    func setAutomaticMaximum(_ rpm: Int) {
        guard let maximum = snapshot.commonMaximumRPM, maximum > 0 else { return }
        var value = snapshot.automatic
        value.maximumFraction = Double(rpm) / Double(maximum)
        applyAutomatic(value)
    }

    private func applyAutomatic(_ value: FanAutomaticSettings) {
        onInteraction?()
        let normalized = value.normalized
        snapshot.automatic = normalized
        automaticSettings[normalized.strategy.rawValue] = normalized
        defaults.set(normalized.strategy.rawValue, forKey: "fans.automatic.strategy.v1")
        if let data = try? JSONEncoder().encode(automaticSettings) {
            defaults.set(data, forKey: "fans.automatic.settings.v1")
        }
        Task { await service.setAutomaticSettings(normalized); snapshot = await service.snapshot() }
    }

    func setTarget(fan: Int, rpm: Int) {
        onInteraction?()
        Task { await service.setTarget(fan: fan, rpm: rpm); snapshot = await service.snapshot() }
    }

    func restoreSystem() {
        onInteraction?()
        Task { await service.restoreSystem(); snapshot = await service.snapshot() }
    }

    func sleep() { Task { await service.sleep() } }
    func wake() { Task { await service.wake() } }

    var registrationStatus: FanHelperStatus {
        guard configuration.canAuthenticate, Bundle.main.bundleURL.pathExtension == "app" else { return .notPackaged }
        switch helper.status {
        case .enabled: return .connecting
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }

    /// Registration is explicit. Do not open or activate System Settings on a study screen.
    func registerHelper() {
        onInteraction?()
        guard configuration.canAuthenticate, !isRegistering else { return }
        isRegistering = true
        permissionError = nil
        Task {
            defer { isRegistering = false }
            do {
                if helper.status != .enabled && helper.status != .requiresApproval { try helper.register() }
            } catch {
                if helper.status != .requiresApproval { permissionError = error.localizedDescription }
            }
            await service.setHelperStatus(registrationStatus)
            await service.probeConnection()
            snapshot = await service.snapshot()
        }
    }

    private func checkConnection() {
        guard helperCheckTask == nil else { return }
        helperCheckTask = Task { [weak self] in
            guard let self else { return }
            defer { helperCheckTask = nil }
            await service.probeConnection()
            let value = await service.snapshot()
            guard !Task.isCancelled else { return }
            snapshot = value
            // Repair only this host's already-approved job, once per launch and while
            // hardware is observed in system mode. Never touch FanFan's services.
            if value.helper == .unavailable, value.mode == .system,
               helper.status == .enabled, !didAttemptRepair {
                didAttemptRepair = true
                do {
                    try await helper.unregister()
                    try helper.register()
                    await service.setHelperStatus(registrationStatus)
                    await service.probeConnection()
                } catch {
                    permissionError = error.localizedDescription
                }
            }
        }
    }

    #if DEBUG
    func qaInject(_ value: FanSnapshot, history: [Double] = []) { snapshot = value; temperatureHistory = history }
    #endif
}
