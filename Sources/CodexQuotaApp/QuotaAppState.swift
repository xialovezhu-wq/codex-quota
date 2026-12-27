@preconcurrency import AppKit
import Combine
import Foundation
import CodexQuotaCore

@MainActor
final class QuotaAppState: ObservableObject {
    @Published private(set) var quotaState: QuotaState = .connecting
    @Published private(set) var snapshot: QuotaSnapshot?
    @Published private(set) var areDetailsVisible = false
    @Published private(set) var isFanPanelVisible = false
    @Published private(set) var fanInteractionGeneration = 0
    let fans = FanViewModel()
    let keyboardCleaning = KeyboardCleaningController()
    @Published var isLocked: Bool
    @Published var isAlwaysOnTop: Bool
    @Published var opacity: Double
    @Published private(set) var isLaunchAtLoginEnabled: Bool
    @Published private(set) var eyeRestPresentation: EyeRestPresentation
    /// Today's (Beijing time) token usage from local Codex logs; nil until the first scan.
    @Published private(set) var todayUsage: DailyTokenUsage?
    @Published private(set) var dailyAPIBudget: Double?
    var onEditAPIBudget: (() -> Void)?
    var displayedBilling: DailyBilling? {
        guard let usage = todayUsage, usage.day == TokenFormatting.beijingDay(for: Date()), let bill = usage.billing,
              bill.api.requests > 0 || displayedLocalTally != nil else { return nil }
        return bill
    }

    @discardableResult func saveAPIBudget(_ raw: String) -> Bool {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.isEmpty {
            defaults.removeObject(forKey: Key.apiBudgetFen); dailyAPIBudget = nil; return true
        }
        guard input.range(of: #"^[0-9]{1,9}(?:\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: input, locale: Locale(identifier: "en_US_POSIX")) else { return false }
        let fen = NSDecimalNumber(decimal: value * 100).int64Value
        defaults.set(fen, forKey: Key.apiBudgetFen)
        dailyAPIBudget = Double(fen) / 100
        return true
    }
    var displayedLocalTally: TokenTally? {
        guard let usage = todayUsage, usage.day == TokenFormatting.beijingDay(for: Date()),
              usage.health.status != .unavailable, usage.health.status != .unknown else { return nil }
        let awaitingHistory = usage.health.liveSample == true && usage.health.historyCheckedAt == nil
        if usage.codex.totalTokens == 0 && (usage.health.inProgress || awaitingHistory) { return nil }
        return usage.codex
    }

    private var latestFullLocalUsage: DailyTokenUsage?
    @Published private(set) var usageScanStartedAt: Date?
    @Published private(set) var lastUsageChangeAt: Date?
    @Published private(set) var accountUsage: AccountTokenUsage?
    @Published private(set) var usageFetchState: UsageFetchState = .notRequested
    @Published private(set) var officialIdentity: OfficialIdentityContext?
    var accountUsageUnavailable: Bool { ![.notRequested, .loading, .live].contains(usageFetchState) }
    @Published private(set) var exchangeRate: ExchangeRate
    @Published private(set) var priceSyncReport: PriceSyncReport?
    private let priceSync: OfficialPriceSync?
    var onPriceWarning: ((String?) -> Void)?

    var onPadOnlyChanged: ((Bool) -> Void)?
    var padOnly: Bool {defaults.bool(forKey:"window.padOnly.v1")}
    func setPadOnly(_ value:Bool){
        defaults.set(value,forKey:"window.padOnly.v1")
        if value {showFanPanel(false);showDetails(false)}
        onPadOnlyChanged?(value)
    }
    var onLockChanged: ((Bool) -> Void)?
    var onAlwaysOnTopChanged: ((Bool) -> Void)?
    var onResetPosition: (() -> Void)?
    var onFanPanelChanged: ((Bool) -> Void)?

    private let provider: QuotaProvider
    private let usageMonitor: TokenUsageMonitor
    private let exchangeRateProvider: ExchangeRateProvider
    private let launchAtLogin = LaunchAtLoginController()
    private let defaults: UserDefaults
    private let eyeRestController: EyeRestController
    private let eyeRestReminderPresenter = EyeRestReminderPresenter()
    private var staleTask: Task<Void, Never>?

    private enum Key {
        static let apiBudgetFen = "billing.dailyAPIBudgetFen.v1"
        static let snapshot = "quota.snapshot.v1"
        static let locked = "window.locked"
        static let alwaysOnTop = "window.alwaysOnTop"
        static let opacity = "window.opacity"
        static let eyeRestSettings = "eyeRest.settings.v1"
        /// The session the user last chose ("running"/"paused"), so a relaunch doesn't silently drop the timer.
        static let eyeRestSession = "eyeRest.session.v1"
        static let eyeCheckpoint = "eyeRest.clock.v2"
    }

    init(
        provider: QuotaProvider = CodexAppServerProvider(),
        usageMonitor: TokenUsageMonitor = TokenUsageMonitor(),
        priceSync: OfficialPriceSync? = nil,
        defaults: UserDefaults = .standard,
        eyeRestClock: any EyeRestClock = SystemEyeRestClock()
    ) {
        let eyeRestSettings = Self.loadEyeRestSettings(from: defaults) ?? EyeRestSettings()
        let eyeRestController = EyeRestController(settings: eyeRestSettings, clock: eyeRestClock)
        self.provider = provider
        self.usageMonitor = usageMonitor
        self.priceSync = priceSync
        priceSyncReport = priceSync?.report
        let exchangeRateProvider = ExchangeRateProvider(defaults: defaults)
        self.exchangeRateProvider = exchangeRateProvider
        exchangeRate = exchangeRateProvider.rate
        self.defaults = defaults
        dailyAPIBudget = (defaults.object(forKey: Key.apiBudgetFen) as? NSNumber).map { $0.doubleValue / 100 }
        self.eyeRestController = eyeRestController
        eyeRestPresentation = eyeRestController.presentation
        isLocked = defaults.object(forKey: Key.locked) as? Bool ?? false
        isAlwaysOnTop = defaults.object(forKey: Key.alwaysOnTop) as? Bool ?? true
        let storedOpacity = defaults.object(forKey: Key.opacity) as? Double ?? 0.92
        opacity = min(1, max(0.70, storedOpacity))
        isLaunchAtLoginEnabled = launchAtLogin.isEnabled
        // Old persistent quota entries lack a verifiable account binding. Never restore them.
        defaults.removeObject(forKey: Key.snapshot)
        defaults.removeObject(forKey: "claude.snapshot.v1")
        Self.persistEyeRestSettings(eyeRestSettings, to: defaults)

        provider.onEvent = { [weak self] event in
            self?.handle(event)
        }
        if let priceSync {
            usageMonitor.setPricing(priceSync.report.schedule)
            priceSync.onChange = { [weak self] report in
                if self?.priceSyncReport?.warning != report.warning {
                    self?.onPriceWarning?(report.warning)
                }
                self?.priceSyncReport = report
                self?.usageMonitor.setPricing(report.schedule)
            }
            priceSync.onNotice = { [weak self] message in
                self?.eyeRestReminderPresenter.updatePriceNotice(message)
            }
        }
        usageMonitor.onUpdate = { [weak self] usage in
            guard let self else { return }
            if todayUsage?.codex.totalTokens != usage.codex.totalTokens {
                lastUsageChangeAt = usage.scannedAt
            }
            todayUsage = usage
            self.priceSync?.observe(usage)
        }
        usageMonitor.onHistoryUpdate = { [weak self] audit in
            self?.latestFullLocalUsage = audit
            if audit == nil {
                self?.todayUsage = nil
                self?.lastUsageChangeAt = nil
            }
        }
        usageMonitor.onScanStateChange = { [weak self] startedAt in
            self?.usageScanStartedAt = startedAt
        }
        exchangeRateProvider.onUpdate = { [weak self] rate in
            self?.exchangeRate = rate
        }
        eyeRestController.onChange = { [weak self] presentation in
            guard let self else { return }
            let old = self.eyeRestPresentation.phase
            self.eyeRestPresentation = presentation
            if old != presentation.phase {
                if old == .awaiting { self.eyeRestReminderPresenter.clearPrompt() }
                if let data = self.eyeRestController.checkpoint() {
                    self.defaults.set(data, forKey: Key.eyeCheckpoint)
                }
            }
        }
        eyeRestController.onAutomaticRestPrompt = { [weak self] in
            self?.eyeRestReminderPresenter.presentAutomaticRestPrompt()
        }
        eyeRestController.onRestFinished = { [weak self] in
            self?.eyeRestReminderPresenter.presentRestFinished()
        }
        fans.onInteraction = { [weak self] in self?.cancelUsageHoverForFanInteraction() }
    }

    deinit {
        staleTask?.cancel()
    }

    func start() {
        fans.start()
        provider.start()
        usageMonitor.start()
        priceSync?.start()
        exchangeRateProvider.start()
        eyeRestController.startLifecycle()
        let checkpoint = defaults.data(forKey: Key.eyeCheckpoint)
        switch defaults.string(forKey: Key.eyeRestSession) {
        case "running":
            if checkpoint.map({ eyeRestController.restore($0) }) != true { startEyeRest() }
        case "paused":
            if checkpoint.map({ eyeRestController.restore($0) }) != true {
                startEyeRest()
                pauseEyeRest()
            }
        default:
            break
        }
        staleTask?.cancel()
        staleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                self?.updateFreshness()
            }
        }
    }

    func stop() {
        keyboardCleaning.stop()
        fans.stop()
        staleTask?.cancel()
        if let data = eyeRestController.checkpoint() { defaults.set(data, forKey: Key.eyeCheckpoint) }
        eyeRestController.stopLifecycle()
        provider.stop()
        usageMonitor.stop()
        priceSync?.stop()
        exchangeRateProvider.stop()
    }

    func refresh() {
        quotaState = .connecting
        provider.refresh()
        usageMonitor.scanNow()
        priceSync?.networkAvailable()
    }

    func syncPrices() { priceSync?.syncNow() }

    func startEyeRest() {
        eyeRestReminderPresenter.prepareAuthorization()
        eyeRestController.startSession()
        rememberEyeRestSession()
    }

    func pauseEyeRest() {
        eyeRestController.pauseSession()
        rememberEyeRestSession()
    }

    func resumeEyeRest() {
        eyeRestController.resumeSession()
        rememberEyeRestSession()
    }

    func toggleEyeRest() {
        if eyeRestPresentation.phase == .idle {
            eyeRestReminderPresenter.prepareAuthorization()
        }
        eyeRestController.toggleSession()
        rememberEyeRestSession()
    }

    private func rememberEyeRestSession() {
        let phase = eyeRestController.presentation.phase
        switch phase {
        case .focusing, .awaiting, .resting:
            defaults.set("running", forKey: Key.eyeRestSession)
        case .paused:
            defaults.set("paused", forKey: Key.eyeRestSession)
        case .idle:
            defaults.removeObject(forKey: Key.eyeRestSession)
            defaults.removeObject(forKey: Key.eyeCheckpoint)
        }
    }

    func endEyeRest() {
        eyeRestController.endSession()
        rememberEyeRestSession()
    }

    func startImmediateEyeRest() {
        eyeRestReminderPresenter.prepareAuthorization()
        eyeRestController.startImmediateRest()
        rememberEyeRestSession()
    }

    var eyeRestTicket: String { eyeRestController.ticket }
    var eyeReturnSeconds: Int { eyeRestController.returnSeconds }

    func screenAwayBegan(reason: EyeRestAwayReason) {
        keyboardCleaning.stop()
        eyeRestController.screenAwayBegan(reason: reason)
    }

    func screenAwayEnded(reason: EyeRestAwayReason) {
        eyeRestController.screenAwayEnded(reason: reason)
    }

    func setLocked(_ locked: Bool) {
        isLocked = locked
        if locked { showDetails(false) }
        defaults.set(locked, forKey: Key.locked)
        onLockChanged?(locked)
    }

    func toggleLocked() {
        setLocked(!isLocked)
    }

    func setAlwaysOnTop(_ enabled: Bool) {
        isAlwaysOnTop = enabled
        defaults.set(enabled, forKey: Key.alwaysOnTop)
        onAlwaysOnTopChanged?(enabled)
    }

    func setOpacity(_ newValue: Double) {
        opacity = min(1, max(0.70, newValue))
        defaults.set(opacity, forKey: Key.opacity)
    }

    func toggleLaunchAtLogin() {
        do {
            try launchAtLogin.setEnabled(!isLaunchAtLoginEnabled)
            isLaunchAtLoginEnabled = launchAtLogin.isEnabled
        } catch {
            isLaunchAtLoginEnabled = launchAtLogin.isEnabled
        }
    }

    func resetPosition() {
        onResetPosition?()
    }

    var displayWindow: QuotaWindow? {
        guard quotaState != .signedOut, let snapshot, !snapshot.hasExpiredLimit() else { return nil }
        return snapshot.limitingWindow
    }

    var isDataStale: Bool {
        guard let snapshot else { return true }
        return snapshot.isStale() || quotaState != .live
    }

    #if DEBUG
    /// Offline QA only: drive the view with fixed data instead of live providers.
    func qaInject(
        codex: QuotaSnapshot?,
        codexState: QuotaState,
        claude: ClaudeUsageSnapshot?,
        claudeState: ClaudeUsageState,
        eyeRest: EyeRestPresentation? = nil,
        todayUsage: DailyTokenUsage? = nil,
        accountUsage: AccountTokenUsage? = nil,
        usageState: UsageFetchState? = nil,
        priceWarning: String? = nil
    ) {
        snapshot = codex
        quotaState = codexState
        if let eyeRest { eyeRestPresentation = eyeRest }
        self.todayUsage = todayUsage
        self.accountUsage = accountUsage
        if let priceWarning { priceSyncReport = PriceSyncReport(warning: priceWarning) }
        usageFetchState = usageState ?? (accountUsage == nil ? .notRequested : .live)
        exchangeRate = .fallback
    }
    #endif

    private func handle(_ event: ProviderEvent) {
        switch event {
        case let .snapshot(newSnapshot):
            snapshot = newSnapshot
            quotaState = .live

        case let .tokenActivity(activity):
            accountUsage = activity
            usageFetchState = .live
        case let .usageState(value):
            usageFetchState = value
        case let .identity(value):
            officialIdentity = value
        case .identityInvalidated:
            snapshot = nil
            accountUsage = nil
            officialIdentity = nil
            usageFetchState = .notRequested
            quotaState = .connecting
        case let .configurationHome(home):
            usageMonitor.setConfigurationHome(home)
            priceSync?.setCatalogHome(home)
        case let .state(newState):
            if newState == .signedOut {
                snapshot = nil
                accountUsage = nil
                officialIdentity = nil
                usageFetchState = .signedOut
            }
            if newState == .offline { usageFetchState = .offline }
            if newState == .offline, snapshot != nil {
                quotaState = .stale
            } else {
                quotaState = newState
            }
        }
    }

    private func updateFreshness() {
        guard let snapshot else { return }
        if snapshot.hasExpiredLimit() {
            quotaState = .connecting
            provider.refresh()
        } else if snapshot.isStale(), quotaState == .live {
            quotaState = .stale
        }
    }

    func showDetails(_ visible: Bool) {
        let value = visible && !isLocked && !isFanPanelVisible
        guard value != areDetailsVisible else { return }
        areDetailsVisible = value
    }

    func cancelUsageHoverForFanInteraction() {
        fanInteractionGeneration &+= 1
        showDetails(false)
    }

    func showFanPanel(_ visible: Bool = true) {
        cancelUsageHoverForFanInteraction()
        isFanPanelVisible = visible
        onFanPanelChanged?(visible)
    }

    func rebuildLocalUsage() { usageMonitor.rebuild() }

    func copyUsageDiagnostic() {
        let report = UsageDiagnosticReport(quota: snapshot, usage: accountUsage, usageState: usageFetchState,
            identity: officialIdentity, local: todayUsage, exchangeRate: exchangeRate, fullAudit: latestFullLocalUsage)
        guard let data = try? report.json(), let text = String(data: data, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private static func persistEyeRestSettings(_ settings: EyeRestSettings, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Key.eyeRestSettings)
        }
    }

    private static func loadEyeRestSettings(from defaults: UserDefaults) -> EyeRestSettings? {
        guard let data = defaults.data(forKey: Key.eyeRestSettings) else { return nil }
        return try? JSONDecoder().decode(EyeRestSettings.self, from: data)
    }
}
