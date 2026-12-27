import AppKit
import CodexQuotaCore
import CodexQuotaFans

/// One definition for the native overlay and menu bar menus.
struct QuotaMenuItem: Identifiable {
    enum Kind {
        case action(title: String, isEnabled: Bool, isChecked: Bool, perform: @MainActor () -> Void)
        case submenu(title: String, items: [QuotaMenuItem])
        case separator
    }

    let id: String
    let kind: Kind

    static func action(
        _ id: String,
        _ title: String,
        enabled: Bool = true,
        checked: Bool = false,
        perform: @escaping @MainActor () -> Void
    ) -> QuotaMenuItem {
        QuotaMenuItem(id: id, kind: .action(title: title, isEnabled: enabled, isChecked: checked, perform: perform))
    }

    static func separator(_ id: String) -> QuotaMenuItem {
        QuotaMenuItem(id: id, kind: .separator)
    }
}

@MainActor
enum QuotaMenu {
    enum Placement {
        case overlay
        /// The menu bar icon exists mainly to get out of a locked (click-through) overlay, so lock comes first.
        case menuBar
    }

    static func items(for state: QuotaAppState, placement: Placement) -> [QuotaMenuItem] {
        let lockItem = QuotaMenuItem.action(
            "lock",
            state.isLocked ? "Unlock Position  ⌃⌥Q" : "Lock and Pass Clicks Through  ⌃⌥Q"
        ) { state.toggleLocked() }

        var eyeRest: [QuotaMenuItem] = []
        switch state.eyeRestPresentation.phase {
        case .idle:
            eyeRest.append(.action("eye.start", "Start 20 Minutes  ⌃⌥R") { state.startEyeRest() })
        case .paused:
            eyeRest.append(.action("eye.resume", "Resume 20-Minute Timer  ⌃⌥R") { state.resumeEyeRest() })
        case .awaiting:
            break
        case .focusing, .resting:
            eyeRest.append(.action("eye.pause", "Pause 20-Minute Timer  ⌃⌥R") { state.pauseEyeRest() })
        }
        eyeRest.append(.action("eye.now", state.eyeRestPresentation.phase == .awaiting ? "Start 20-Second Break  ⌃⌥R" : "Look Away for 20 Seconds",
                               enabled: state.eyeRestPresentation.phase != .resting) { state.startImmediateEyeRest() })
        eyeRest.append(.action("eye.end", "Stop and Reset", enabled: state.eyeRestPresentation.phase != .idle) {
            state.endEyeRest()
        })

        var data: [QuotaMenuItem] = [
            .action("refresh", "Refresh Now") { state.refresh() },
            .action("usage.rebuild", "Rebuild Local Usage Totals") { state.rebuildLocalUsage() },
            .action("api.budget", "Set Daily API Budget…") { state.onEditAPIBudget?() },
            QuotaMenuItem(id: "usage.today", kind: .submenu(title: "Today’s Usage and Sources", items: todayDetails(state))),
            .action("usage.diagnostic", "Copy Redacted Usage Report") { state.copyUsageDiagnostic() }
        ]
        if let report = state.priceSyncReport {
            data.insert(QuotaMenuItem(id: "pricing", kind: .submenu(
                title: "Official Prices · \(report.label)", items: priceDetails(state, report))), at: data.count - 1)
        }

        let opacity = QuotaMenuItem(
            id: "opacity",
            kind: .submenu(
                title: "Opacity",
                items: [0.70, 0.85, 0.92, 1.0].map { value in
                    .action("opacity.\(value)", "\(Int(value * 100))%", checked: abs(state.opacity - value) < 0.01) {
                        state.setOpacity(value)
                    }
                }
            )
        )
        let window: [QuotaMenuItem] = [
            .action("top", state.isAlwaysOnTop ? "Turn Off Always on Top" : "Always on Top") {
                state.setAlwaysOnTop(!state.isAlwaysOnTop)
            },
            opacity,
            .action("reset.position", "Reset Position") { state.resetPosition() }
        ]

        let app: [QuotaMenuItem] = [
            .action("login", state.isLaunchAtLoginEnabled ? "Disable Open at Login" : "Open at Login") {
                state.toggleLaunchAtLogin()
            },
            .action("quit", "Quit Codex Quota") { NSApplication.shared.terminate(nil) }
        ]

        var items: [QuotaMenuItem] = []
        if placement == .menuBar {
            items.append(lockItem)
            items.append(.action("window.padOnly",state.padOnly ? "Show Mac Panel":"Hide Mac Panel and Use Handside") {
                state.setPadOnly(!state.padOnly)
            })
            items.append(.action("keyboard.clean", state.keyboardCleaning.status.title) {
                state.keyboardCleaning.toggle()
            })
            items.append(.separator("s0"))
        }
        items += eyeRest
        items.append(.separator("fan.separator"))
        items.append(.action("fan.panel", state.isFanPanelVisible ? "Hide Fan Controls" : "Fan Controls…") {
            state.showFanPanel(!state.isFanPanelVisible)
        })
        items.append(QuotaMenuItem(id: "fan.mode", kind: .submenu(
            title: "Fan Control Mode",
            items: FanControlSelection.allCases.map { mode in
                .action("fan.mode.\(mode.rawValue)", QuotaUI.label(mode.label),
                        enabled: mode == .system || state.fans.snapshot.canStartControl,
                        checked: state.fans.snapshot.selection == mode) {
                    state.fans.selectMode(mode)
                }
            }
        )))
        items.append(QuotaMenuItem(id: "fan.strategy", kind: .submenu(
            title: "Automatic Fan Profile",
            items: FanAutomaticStrategy.allCases.map { strategy in
                .action("fan.strategy.\(strategy.rawValue)", QuotaUI.label(strategy.label),
                        enabled: state.fans.snapshot.selection == .automatic && state.fans.snapshot.canStartControl,
                        checked: state.fans.snapshot.automatic.strategy == strategy) {
                    state.fans.setStrategy(strategy)
                }
            }
        )))
        items.append(.action("fan.auto", "Return Fan Control to macOS",
                             enabled: !state.fans.snapshot.telemetry.fans.isEmpty) {
            state.fans.restoreSystem()
        })
        items.append(.separator("s1"))
        items += data
        items.append(.separator("s2"))
        if placement == .overlay {
            items.append(lockItem)
            items.append(.action("window.padOnly",state.padOnly ? "Show Mac Panel":"Hide Mac Panel and Use Handside") {
                state.setPadOnly(!state.padOnly)
            })
        }
        items += window
        items.append(.separator("s3"))
        items += app
        return items
    }

    private static func priceDetails(_ state: QuotaAppState, _ report: PriceSyncReport) -> [QuotaMenuItem] {
        func row(_ id: String, _ text: String) -> QuotaMenuItem { .action(id, text, enabled: false) {} }
        let clock = DateFormatter()
        clock.timeZone = TokenFormatting.beijing
        clock.dateFormat = "MM-dd HH:mm"
        let rates = report.schedule
        var rows: [QuotaMenuItem] = [
            .action("pricing.sync", report.checking ? "Updating prices…" : "Update Official Prices Now",
                    enabled: !report.checking) { [weak state] in state?.syncPrices() },
            row("pricing.interval", "Checks at launch and every 6 hours. Uses alternate sources if needed."),
            row("pricing.alerts", "Alerts after 3 failed checks lasting at least 15 minutes.")
        ]
        if let warning = report.warning { rows.append(row("pricing.alert", warning)) }
        if let next = report.nextAttempt {
            rows.append(row("pricing.next", "Next check · \(clock.string(from: next)) Beijing time"))
        }
        rows.append(.separator("pricing.sources"))
        for source in PriceSource.allCases {
            let id = "pricing.\(source.rawValue)"
            if let check = rates.check(source) {
                let coverage = source == .review
                    ? (rates.latest.autoReviewFree == true ? "Free in ChatGPT" : "Price unverified")
                    : "\(check.ids.count) models"
                var origin = QuotaUI.label(check.publication?.label ?? "Official page")
                if check.adapted == true { origin += " · Updated format" }
                rows.append(row(id, "\(QuotaUI.label(source.name))  \(coverage) · \(origin) · \(clock.string(from: check.at))"))
            } else {
                rows.append(row(id, "\(QuotaUI.label(source.name)) · Built-in prices"))
            }
            if let problem = report.failures[source.rawValue] {
                rows.append(row(id + ".warning", "\(problem). Keeping previous rates and retrying."))
            }
        }
        if report.cacheFailed { rows.append(row("pricing.cache", "New prices are in use. Could not save them yet. Retrying.")) }
        if !report.missing.isEmpty {
            rows.append(row("pricing.pending", "To verify · " + report.missing.prefix(4).joined(separator: ", ")))
        }
        if let api = rates.check(.api) {
            let details = api.ids.compactMap { model -> QuotaMenuItem? in
                guard let item = rates.latest.rates[model] else { return nil }
                let name = UsageBreakdownTable.modelName(model)
                let price = item.standard
                return row("pricing.model." + model,
                           "\(name)  \(price.input.formatted()) / \(price.cachedInput?.formatted() ?? "—") / \(price.output.formatted())")
            }
            rows.append(.separator("pricing.values"))
            rows.append(QuotaMenuItem(id: "pricing.standard", kind: .submenu(title: "Standard API · USD per Million Tokens",
                items: [row("pricing.units", "Short context · Input / Cache reads / Output")] + details)))
        }
        if let plan = rates.check(.plan) {
            let details = plan.ids.compactMap { model -> QuotaMenuItem? in
                guard let price = rates.latest.includedSpeeds?[model] else { return nil }
                let speeds = [price.fast.map { "Fast \($0.formatted())×" },
                              price.ultrafast.map { "Ultrafast \($0.formatted())×" }].compactMap { $0 }
                return row("pricing.plan." + model, "\(UsageBreakdownTable.modelName(model))  " + speeds.joined(separator: " · "))
            }
            rows.append(QuotaMenuItem(id: "pricing.included", kind: .submenu(title: "Personal Plan · Tier Multipliers", items: details)))
        }
        rows.append(row("pricing.providers", "Sources · OpenAI API, ChatGPT Learn, OpenAI Help Center"))
        return rows
    }

    private static func todayDetails(_ state: QuotaAppState) -> [QuotaMenuItem] {
        func row(_ id: String, _ text: String) -> QuotaMenuItem { .action(id, text, enabled: false) {} }
        func time(_ date: Date) -> String {
            let f = DateFormatter(); f.timeZone = TokenFormatting.beijing; f.dateFormat = "MM-dd HH:mm"
            return f.string(from: date)
        }
        let day = TokenFormatting.beijingDay(for: Date())
        let official = state.accountUsage?.tokens(on: day).map { QuotaUI.tokens($0) + " tokens" }
            ?? (state.accountUsage == nil ? QuotaUI.label(state.usageFetchState.label) : "No usage returned for this date")
        var rows = [row("today.official", "Official · \(day) · \(official)"),
                    row("today.boundary", "Official dates follow the service. Local totals use Beijing time.")]
        if let usage = state.accountUsage { rows.append(row("today.sample", "Official sample · \(time(usage.fetchedAt)) · \(QuotaUI.label(state.usageFetchState.label))")) }
        if let usage = state.todayUsage, let tally = state.displayedBilling?.all ?? state.displayedLocalTally {
            rows.append(.separator("today.separator"))
            rows.append(row("today.local", "Local · \(usage.day) · \(QuotaUI.tokens(tally.totalTokens)) tokens"))
            rows.append(row("today.scan", "\(QuotaUI.label(usage.health.coverage)) · Scanned \(time(usage.scannedAt))"))
            if let bill = usage.billing {
                let rate = state.exchangeRate
                rows.append(row("today.plan", "Plan value · \(UsageFormatting.money(bill.subscription, rate: rate)) · \(UsageFormatting.dollars(bill.subscription))"))
                if let review = bill.subscription.freeAutoReviews {
                    rows.append(row("today.freeReviews", "Automatic safety reviews · \(review.requests) calls · \(UsageFormatting.exactTokens(review.totalTokens)) tokens · Free, no plan quota used"))
                }
                rows.append(row("today.api", "API estimate · \(UsageFormatting.money(bill.api, rate: rate)) · \(UsageFormatting.dollars(bill.api)) · \(bill.api.requests) requests"))
                rows.append(row("today.api.sources", "\(bill.routerRequests) router records. \(bill.apiDefaultLifetimeRequests) requests use the default cache duration."))
                if bill.cacheReserveUSD > 0 { rows.append(row("today.api.cache", "Maximum extra cost for uncertain cache timing or writes · \(TokenFormatting.yuan(bill.cacheReserveUSD * rate.usdToCNY))")) }
                if bill.unmeteredAPIRuns > 0 { rows.append(row("today.api.pending", "\(bill.unmeteredAPIRuns) completed API runs have no usage figures yet.")) }
                if bill.unresolved.requests > 0 { rows.append(row("today.unassigned", "Payment source unknown · \(bill.unresolved.requests) requests · \(UsageFormatting.exactTokens(bill.unresolved.totalTokens)) tokens")) }
                if bill.possibleRouterOverlap > 0 { rows.append(row("today.overlap", "Possible duplicates · \(bill.possibleRouterOverlap) router records · \(UsageFormatting.exactTokens(bill.pendingRouterTokens)) tokens")) }
                let qualifier = usage.codex.freeAutoReviews == nil ? "" : " (excludes free reviews)"
                rows.append(row("today.compare", "Chat value at API prices\(qualifier) · \(UsageFormatting.money(usage.codex, rate: rate))"))
                rows.append(row("today.coverage", "Coverage · Plan \(bill.subscription.priceCoverage.map(TokenFormatting.percent) ?? "—") · API \(bill.api.priceCoverage.map(TokenFormatting.percent) ?? "—")"))
            } else {
                for (tier, label) in [(OpenAIServiceTier.standard, "Standard"), (.fast, "Fast"), (.ultrafast, "Ultra Fast"), (.unknown, "Unknown tier")] {
                    let item = usage.codex.tier(tier)
                    if tier == .unknown && item.requests == 0 { continue }
                    let price = UsageFormatting.money(item, rate: state.exchangeRate)
                    rows.append(row("today.\(tier.rawValue)", "\(label) · \(QuotaUI.tokens(item.totalTokens)) · API \(price)"))
                }
                rows.append(row("today.coverage", "API coverage \(usage.codex.priceCoverage.map(TokenFormatting.percent) ?? "—") · Prices \(usage.pricing.checkedOn)"))
            }
            if let report = state.priceSyncReport {
                rows.append(row("today.prices", "Official prices · \(report.label) · Last full check \(report.schedule.lastCompleteCheck.map(time) ?? "—")"))
            }
            if usage.codex.assumedTierRequests > 0 { rows.append(row("today.assumed", "\(usage.codex.assumedTierRequests) requests used your fallback tier")) }
        }
        if state.displayedLocalTally == nil {
            rows.append(row("today.local", "Waiting for today’s local usage"))
        }
        rows.append(row("today.fx", "FX · \(QuotaUI.label(state.exchangeRate.source)) · \(state.exchangeRate.asOf) · \(state.exchangeRate.cacheStatus == "live" ? "Live" : "Cached")"))
        rows.append(row("today.identity", state.officialIdentity?.identityVerified == true ? "Current account route verified" : "Account unverified"))
        return rows
    }

    /// Build a tree for the current opening. Submenus inherit the same data snapshot.
    static func populate(_ menu: NSMenu, with items: [QuotaMenuItem]) {
        menu.removeAllItems()
        for item in items {
            switch item.kind {
            case .separator:
                menu.addItem(.separator())
            case let .action(title, isEnabled, isChecked, perform):
                let menuItem = ClosureMenuItem(title: title, perform: perform)
                menuItem.identifier = NSUserInterfaceItemIdentifier(item.id)
                menuItem.isEnabled = isEnabled
                menuItem.state = isChecked ? .on : .off
                menu.addItem(menuItem)
            case let .submenu(title, children):
                let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                parent.identifier = NSUserInterfaceItemIdentifier(item.id)
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                populate(submenu, with: children)
                parent.submenu = submenu
                menu.addItem(parent)
            }
        }
    }
}

@MainActor
final class QuotaMenuController: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private let state: QuotaAppState
    private let placement: QuotaMenu.Placement
    private var isTracking = false

    init(state: QuotaAppState, placement: QuotaMenu.Placement) {
        self.state = state
        self.placement = placement
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Replacing the highlighted item detaches its open submenu.
        guard !isTracking else { return }
        QuotaMenu.populate(menu, with: QuotaMenu.items(for: state, placement: placement))
    }

    func menuWillOpen(_ menu: NSMenu) { isTracking = true }
    func menuDidClose(_ menu: NSMenu) { isTracking = false }
}

private final class ClosureMenuItem: NSMenuItem {
    private let perform: @MainActor () -> Void

    init(title: String, perform: @escaping @MainActor () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func invoke() {
        // AppKit delivers menu actions on the main thread.
        let perform = self.perform
        MainActor.assumeIsolated { perform() }
    }
}
