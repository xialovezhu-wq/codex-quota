import AppKit
import CodexQuotaCore
import SwiftUI

/// A fixed-size instrument: quota at rest, local usage on hover. Content changes, geometry does not.
struct QuotaView: View {
    @EnvironmentObject private var state: QuotaAppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selection
    @State private var hoverTask: Task<Void, Never>?
    var previewHover = false
    var tracksHover = true

    private var showsUsage: Bool { previewHover || state.areDetailsVisible }
    private var localTally: TokenTally? { state.displayedBilling?.all ?? state.displayedLocalTally }

    var body: some View {
        GeometryReader { proxy in
            let s = LayoutMetrics.scale(for: proxy.size)
            let resting = state.eyeRestPresentation.phase == .resting
            ZStack {
                OverlaySurface(radius: 25 * s, density: state.opacity)
                VStack(spacing: 0) {
                    Group {
                        if resting {
                            restContent(scale: s)
                                .padding(18 * s)
                        } else {
                            VStack(alignment: .leading, spacing: 5 * s) {
                                header(scale: s)
                                Group {
                                    if showsUsage { usageContent(scale: s) }
                                    else { quotaContent(scale: s) }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .background {
                                    if tracksHover { HoverTracker { hoverChanged($0) } }
                                }
                                .transition(.opacity)
                                footer(scale: s)
                            }
                            .padding(.horizontal, 17 * s)
                            .padding(.top, 13 * s)
                            .padding(.bottom, 9 * s)
                        }
                    }
                    .frame(height: 222 * s)
                    VStack(spacing: 0) {
                        StudyTimerStrip(scale: s)
                            .frame(height: 47 * s)
                        Rectangle().fill(Palette.divider)
                            .frame(height: 0.65 * s)
                            .padding(.horizontal, 19 * s)
                            .accessibilityHidden(true)
                        FanSummaryView(fans: state.fans, scale: s, expanded: state.isFanPanelVisible) {
                            state.showFanPanel(!state.isFanPanelVisible)
                        }
                        .frame(height: 46.35 * s)
                        .receivesPanelClicks()
                    }
                    .background {
                        LinearGradient(colors: [.white.opacity(0.061), .white.opacity(0.022)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                    .overlay(alignment: .top) {
                        Rectangle().fill(Palette.divider).frame(height: 0.6 * s)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 25 * s, style: .continuous))
            }
            .overlayPreferenceValue(PanelClickRegions.self) { anchors in
                GeometryReader { geometry in
                    WindowDragArea(controlFrames: anchors.map { geometry[$0] })
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .accessibilityHidden(true)
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.88), value: showsUsage)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: resting)
            .onChange(of: resting) { value in if value { cancelHover() } }
            .onChange(of: state.isLocked) { value in if value { cancelHover() } }
            .onChange(of: state.fanInteractionGeneration) { _ in cancelHover() }
            .onDisappear { hoverTask?.cancel() }
            .accessibilityElement(children: .contain)
            // The palette is intentionally dark; material adapts to the desktop, not to text color.
            .environment(\.colorScheme, .dark)
        }
    }

    private func header(scale s: CGFloat) -> some View {
        HStack(spacing: 7 * s) {
            if let warning = state.priceSyncReport?.warning {
                Button { state.syncPrices() } label: {
                    HStack(spacing: 5 * s) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text("Price alert")
                    }
                    .font(.system(size: 11.5 * s, weight: .semibold))
                    .foregroundStyle(Palette.warning)
                    .padding(.horizontal, 7 * s)
                    .frame(height: 25 * s)
                    .background(Palette.warning.opacity(0.12), in: Capsule())
                    .lineLimit(1).minimumScaleFactor(0.84)
                }
                .buttonStyle(.plain).receivesPanelClicks()
                .accessibilityLabel("Price sync failed. Click to retry.")
                .help(warning + " Click to retry.")
            } else {
                TerminalMark(scale: s)
                Text("Codex")
                    .font(.system(size: 16 * s, weight: .semibold))
                    .tracking(-0.35 * s)
                    .foregroundStyle(Palette.primary)
            }
            Spacer(minLength: 2 * s)
            HStack(spacing: 8 * s) {
                KeyboardCleaningButton(cleaning: state.keyboardCleaning, scale: s)
                HStack(spacing: 0) {
                    pageButton("Quota", detail: false, scale: s)
                    pageButton("Today", detail: true, scale: s)
                }
                .padding(2 * s)
                .liquid(in: Capsule(), interactive: false)
            }
        }
        .frame(height: 28 * s)
    }

    private func pageButton(_ title: String, detail: Bool, scale s: CGFloat) -> some View {
        let selected = showsUsage == detail
        return Button {
            hoverTask?.cancel()
            state.showDetails(detail)
        } label: {
            Text(title)
                .font(.system(size: 11.5 * s, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Palette.ink : Palette.secondary)
                .frame(width: 45 * s, height: 24 * s)
                .background {
                    if selected {
                        Capsule()
                            .fill(LinearGradient(colors: [.white, Color(red: 0.88, green: 0.92, blue: 0.96)],
                                                 startPoint: .top, endPoint: .bottom))
                            .matchedGeometryEffect(id: "page", in: selection)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).receivesPanelClicks()
        .help(detail ? "View local usage today. Move away to return to quota." : "View remaining quota")
        .accessibilityLabel(detail ? "Today’s local usage" : "Official quota left")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func quotaContent(scale s: CGFloat) -> some View {
        VStack(spacing: 9 * s) {
            if let window = state.displayWindow {
                let remaining = window.remainingPercent
                let other = state.snapshot?.windows.first { $0.id != window.id && !$0.isExpired() }
                VStack(spacing: 7 * s) {
                    HStack(alignment: .lastTextBaseline, spacing: 8 * s) {
                        HStack(alignment: .firstTextBaseline, spacing: 1.5 * s) {
                            Text("\(remaining)")
                                .font(.system(size: 40 * s, weight: .semibold, design: .rounded))
                                .tracking(-1.8 * s)
                            Text("%")
                                .font(.system(size: 21 * s, weight: .medium, design: .rounded))
                        }
                        .fixedSize()
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(remaining)% left")
                        VStack(alignment: .leading, spacing: 3 * s) {
                            if state.isDataStale {
                                Text("Pending").font(.system(size: 10 * s, weight: .medium))
                                    .foregroundStyle(Palette.warning)
                            }
                            Text(window.durationMinutes == 10_080 ? "left this week" : QuotaUI.duration(window.durationMinutes) + " left")
                                .font(.system(size: 12.5 * s, weight: .medium))
                                .foregroundStyle(Palette.secondary)
                                .accessibilityLabel(windowLabel(window))
                        }
                        Spacer(minLength: 2 * s)
                        VStack(alignment: .trailing, spacing: 4 * s) {
                            if let other {
                                Text("\(windowLabel(other)) · \(other.remainingPercent)% left")
                                    .font(.system(size: 10.5 * s, weight: .medium))
                                    .foregroundStyle(Palette.primary)
                            }
                            HStack(spacing: 4 * s) {
                                Image(systemName: "clock")
                                    .accessibilityHidden(true)
                                Text(QuotaUI.reset(window.resetsAt))
                            }
                            .font(.system(size: 11 * s, weight: .medium))
                            .foregroundStyle(Palette.secondary)
                        }
                    }
                    .monospacedDigit()
                    .foregroundStyle(Palette.primary)
                    QuotaMeter(percent: remaining, tint: quotaColor(remaining), scale: s)
                }
                .frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 12 * s) {
                    Image(systemName: "gauge.with.dots.needle.0percent")
                        .font(.system(size: 30 * s, weight: .light))
                        .foregroundStyle(Palette.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4 * s) {
                        Text("Quota")
                            .font(.system(size: 17 * s, weight: .semibold))
                            .foregroundStyle(Palette.primary)
                        Text(quotaMessage)
                            .font(.system(size: 12 * s)).foregroundStyle(Palette.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxHeight: .infinity)
            }
            summary(exact: false, scale: s)
                .frame(height: 47 * s)
        }
        .padding(.horizontal, 2 * s)
        .lineLimit(1)
        .minimumScaleFactor(0.74)
        .accessibilityElement(children: .combine)
    }


    private func summary(exact: Bool, scale s: CGFloat) -> some View {
        let bill = state.displayedBilling
        return UsageSummary(tally: localTally, billing: bill, rate: state.exchangeRate, scale: s, exact: exact,
                            tokenHelp: exactTokenHelp, apiHelp: bill.map(apiBudgetHelp) ?? "",
                            pricingHelp: state.priceSyncReport?.help ?? "")
    }

    private func usageContent(scale s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 7 * s) {
            summary(exact: true, scale: s)
                .padding(.horizontal, 4 * s)
            if let tally = localTally {
                UsageBreakdownTable(tally: tally, rate: state.exchangeRate, scale: s, billing: state.displayedBilling,
                                    pricing: state.todayUsage?.pricing ?? ModelPriceBook.provenance)
                    .padding(.top, 1 * s)
            } else {
                Text(QuotaUI.label(state.todayUsage?.health.coverage ?? "Reading local usage…"))
                    .font(.system(size: 12 * s))
                    .foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.65)
        .monospacedDigit()
        .accessibilityElement(children: .contain)
    }

    private func apiBudgetHelp(_ bill: DailyBilling) -> String {
        let fx = state.exchangeRate.usdToCNY
        var lines = ["Local API estimate · \(TokenFormatting.dollars(bill.api.usd)), or \(TokenFormatting.yuan(bill.api.usd * fx)).",
                     "Daily totals use Beijing time. \(bill.apiDefaultLifetimeRequests) requests lack a cache duration and use 30 minutes."]
        if bill.routerMissingWriteSplit > 0 { lines.append("\(bill.routerMissingWriteSplit) router records do not separate new input from cache writes.") }
        if bill.api.unknownTierRequests > 0 { lines.append("\(bill.api.unknownTierRequests) API requests have no confirmed tier. Standard pricing is assumed.") }
        if bill.cacheReserveUSD > 0 { lines.append("If every uncertain write lasts 12 hours, the additional cost is at most \(TokenFormatting.yuan(bill.cacheReserveUSD * fx)). It is shown separately.") }
        if let limit = state.dailyAPIBudget { lines.append("Daily limit \(TokenFormatting.yuan(limit)). The balance uses the local API estimate.") }
        if bill.unresolved.requests > 0 { lines.append("\(bill.unresolved.requests) requests have no confirmed payment source.") }
        if bill.unmeteredAPIRuns > 0 { lines.append("\(bill.unmeteredAPIRuns) completed API runs have no token counts. Their cost is pending.") }
        if !bill.routerReadable || !bill.authLogReadable { lines.append("Some local usage records are unavailable.") }
        if bill.possibleRouterOverlap > 0 { lines.append("\(bill.possibleRouterOverlap) forwarded records may overlap with router records. They are listed separately.") }
        if bill.api.unpricedTokens > 0 { lines.append("\(UsageFormatting.exactTokens(bill.api.unpricedTokens)) API tokens still need prices.") }
        if let report = state.priceSyncReport { lines.append(report.help) }
        lines.append("Check OpenAI Costs for the official bill.")
        return lines.joined(separator: "\n")
    }

    private func budgetLabel(_ bill: DailyBilling) -> String {
        guard let limit = state.dailyAPIBudget else { return "Set API budget" }
        let available = limit - bill.api.usd * state.exchangeRate.usdToCNY
        return available < 0 ? "Over by \(TokenFormatting.yuan(-available))" : "Left \(TokenFormatting.yuan(available))"
    }

    private func footer(scale s: CGFloat) -> some View {
        HStack(spacing: 8 * s) {
            if showsUsage, let bill = state.displayedBilling {
                Button { state.onEditAPIBudget?() } label: {
                    Label(budgetLabel(bill), systemImage: "slider.horizontal.3")
                        .font(.system(size: 10 * s, weight: .medium)).foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain).receivesPanelClicks()
                .lineLimit(1).minimumScaleFactor(0.35).allowsTightening(true)
                .layoutPriority(1).help(apiBudgetHelp(bill))
                if bill.unresolved.requests > 0 {
                    Text("\(bill.unresolved.requests) unassigned").font(.system(size: 9 * s)).foregroundStyle(Palette.warning)
                        .help("Payment source unknown for \(UsageFormatting.exactTokens(bill.unresolved.totalTokens)) tokens. At API prices, the value is \(UsageFormatting.money(bill.unresolved, rate: state.exchangeRate)).")
                } else if bill.unmeteredAPIRuns > 0 {
                    Text("\(bill.unmeteredAPIRuns) pending").font(.system(size: 9 * s)).foregroundStyle(Palette.warning)
                        .help("Some completed API runs lack token data. Their charges are listed separately.")
                }
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let status = localStatus(at: context.date)
                    HStack(spacing: 5 * s) {
                        Circle().fill(status.attention ? Palette.warning : Palette.live)
                            .frame(width: 5 * s, height: 5 * s)
                            .overlay(Circle().stroke((status.attention ? Palette.warning : Palette.live).opacity(0.18), lineWidth: 3 * s))
                        Text(status.text)
                            .font(.system(size: 10 * s, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Palette.secondary)
                    }
                    .help(freshnessHelp)
                    .accessibilityLabel("Local usage · \(status.text). \(freshnessHelp)")
                }
            }
            Spacer(minLength: 0)
            Button { state.toggleEyeRest() } label: {
                HStack(spacing: 4 * s) {
                    Image(systemName: state.eyeRestPresentation.phase == .paused ? "pause.circle" : "eye")
                    Text(eyeRestLabel)
                }
                .font(.system(size: 10.5 * s, weight: .medium))
                .foregroundStyle(state.eyeRestPresentation.isWarning ? Palette.warning : Palette.secondary)
                .padding(.horizontal, 6 * s)
                .frame(height: 22 * s)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain).receivesPanelClicks()
            .help("Start, pause or resume the eye timer · ⌃⌥R")
            Button { state.refresh() } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11 * s, weight: .medium))
                    .foregroundStyle(Palette.secondary)
                    .frame(width: 23 * s, height: 23 * s)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain).receivesPanelClicks()
            .help("Refresh quota and local usage")
            .accessibilityLabel("Refresh Now")
        }
        .frame(height: 22 * s)
        .padding(.leading, 3 * s)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private func localStatus(at now: Date) -> (text: String, attention: Bool) {
        if let began = state.usageScanStartedAt {
            let elapsed = max(0, Int(now.timeIntervalSince(began)))
            if elapsed >= 30 { return ("Slow check · \(elapsed)s", true) }
            if state.todayUsage?.health.inProgress == true, let h = state.todayUsage?.health {
                return ("\(h.readFiles)/\(h.discoveredFiles) files", false)
            }
            return ("Checking…", false)
        }
        guard let usage = state.todayUsage else { return ("Waiting for data", false) }
        if usage.health.status == .unavailable { return ("Logs unavailable", true) }
        if usage.health.inProgress { return ("Reading…", false) }
        if usage.health.liveSample == true && localTally == nil { return ("Waiting for usage", false) }
        if now.timeIntervalSince(usage.scannedAt) > 60 { return ("Delayed · Refresh", true) }
        if state.priceSyncReport?.warning != nil { return ("Old rates · Retrying", true) }
        return ("Updated \(UsageFormatting.clock(usage.scannedAt))", false)
    }

    private var freshnessHelp: String {
        var lines = ["Active logs are checked about every 3 seconds. History is checked separately."]
        if let usage = state.todayUsage {
            lines.append("Last scan · \(UsageFormatting.clock(usage.scannedAt)). \(QuotaUI.label(usage.health.coverage)).")
        }
        if let changed = state.lastUsageChangeAt { lines.append("Last count change · \(UsageFormatting.clock(changed)).") }
        if let report = state.priceSyncReport { lines.append(report.help + " Right-click to view official prices.") }
        lines.append("Local records cover only activity visible on this Mac.")
        return lines.joined(separator: "\n")
    }

    private var exactTokenHelp: String {
        localTally.map { "Today · \(UsageFormatting.exactTokens($0.totalTokens)) tokens, including input, cached reads and output" }
            ?? "Reading local logs"
    }

    private var eyeRestLabel: String {
        switch state.eyeRestPresentation.phase {
        case .idle: return "Eye timer"
        case .paused: return "Resume"
        case .focusing: return "Break in \(EyeRestFormatting.countdown(seconds: state.eyeRestPresentation.remainingSeconds))"
        case .awaiting: return "Look away · 20s"
        case .resting: return "On break"
        }
    }

    private var quotaMessage: String {
        switch state.quotaState {
        case .connecting: return "Connecting…"
        case .signedOut: return "Sign in to Codex"
        case .offline: return "Quota offline"
        case .unsupported: return "No quota data yet"
        case .stale: return "Awaiting quota"
        case .live: return "Reading quota"
        }
    }

    private func windowLabel(_ window: QuotaWindow) -> String {
        window.durationMinutes == 10_080 ? "Weekly quota" : QuotaUI.duration(window.durationMinutes) + " quota"
    }

    private func quotaColor(_ remaining: Int) -> Color {
        remaining < 10 ? Palette.critical : remaining < 25 ? Palette.warning : Palette.accent
    }

    private func restContent(scale s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10 * s) {
            HStack {
                Label("Rest your eyes", systemImage: "eye")
                    .font(.system(size: 13 * s, weight: .medium)).foregroundStyle(Palette.accent)
                Spacer()
                KeyboardCleaningButton(cleaning: state.keyboardCleaning, scale: s)
            }
            HStack(alignment: .firstTextBaseline, spacing: 4 * s) {
                Text("\(state.eyeRestPresentation.remainingSeconds)")
                    .font(.system(size: 55 * s, weight: .light, design: .rounded))
                Text("sec").font(.system(size: 16 * s))
            }
            .foregroundStyle(Palette.primary).monospacedDigit()
            Text("Look 6 meters away and blink naturally.")
                .font(.system(size: 13 * s)).foregroundStyle(Palette.secondary)
            Spacer(minLength: 0)
            MeterBar(progress: CGFloat(state.eyeRestPresentation.remainingSeconds) / 20,
                     color: Palette.accent, height: 4 * s)
        }
        .accessibilityElement(children: .contain)
    }

    private func cancelHover() {
        hoverTask?.cancel()
        state.showDetails(false)
    }

    private func hoverChanged(_ inside: Bool) {
        hoverTask?.cancel()
        if inside && !state.isFanPanelVisible {
            let interaction = state.fanInteractionGeneration
            hoverTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, state.eyeRestPresentation.phase != .resting,
                      !state.isFanPanelVisible, interaction == state.fanInteractionGeneration else { return }
                state.showDetails(true)
            }
        } else { state.showDetails(false) }
    }
}

enum UsageFormatting {
    private static let clockFormatter: DateFormatter = {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(identifier: "Asia/Shanghai")
        clock.dateFormat = "HH:mm:ss"
        return clock
    }()

    static func money(_ tally: TokenTally, rate: ExchangeRate) -> String {
        UsagePrice(tally, rate: rate).spoken
    }
    static func dollars(_ tally: TokenTally) -> String {
        if tally.unpricedTokens > 0 && tally.usd == 0 { return "Unpriced" }
        return (tally.unpricedTokens > 0 ? "Partial ≈" : "≈") + TokenFormatting.dollars(tally.usd)
    }
    static func money(_ tally: UsageSubtotal, rate: ExchangeRate) -> String {
        UsagePrice(tally, rate: rate).spoken
    }
    static func exactTokens(_ count: Int64) -> String {
        count.formatted(.number.locale(Locale(identifier: "en_US")))
    }
    static func clock(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }
}

private struct KeyboardCleaningButton: View {
    @ObservedObject var cleaning: KeyboardCleaningController
    @State private var hovered = false
    let scale: CGFloat

    var body: some View {
        let active = cleaning.status == .cleaning
        let tint = active ? Palette.live : (cleaning.status == .idle ? Palette.secondary : Palette.warning)
        Button(action: cleaning.toggle) {
            HStack(spacing: 4 * scale) {
                Image(systemName: active ? "lock.open.fill" : "keyboard")
                Text(cleaning.status.title)
            }
            .font(.system(size: 10.5 * scale, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(tint)
            .padding(.horizontal, 7 * scale)
            .frame(height: 27 * scale)
            .background(tint.opacity(active ? 0.18 : (hovered ? 0.10 : 0)), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).receivesPanelClicks()
        .onHover { hovered = $0 }
        .accessibilityLabel(cleaning.status.title)
        .accessibilityHint(Text(cleaning.status.help))
        .help(cleaning.status.help)
    }
}

/// A single vector drawing. The mask cuts through a tick for fractional progress, so zero and
/// 100% have no phantom end caps and the filled length follows the reported percentage.
private struct QuotaMeter: View {
    let percent: Int
    let tint: Color
    let scale: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Canvas { context, size in
            let count = 50
            let gap = 2.4 * scale
            let step = (size.width + gap) / CGFloat(count)
            var bars = Path()
            for i in 0..<count {
                let rect = CGRect(x: CGFloat(i) * step, y: 0, width: max(1, step - gap), height: size.height)
                bars.addRoundedRect(in: rect, cornerSize: CGSize(width: rect.width / 2, height: rect.width / 2))
            }
            context.fill(bars, with: .color(.white.opacity(contrast == .increased ? 0.25 : 0.14)))
            let width = size.width * CGFloat(min(100, max(0, percent))) / 100
            guard width > 0 else { return }
            let colors = percent < 25 ? [tint, tint.opacity(0.86)] : [Palette.aqua, Palette.accent]
            context.clip(to: Path(CGRect(x: 0, y: 0, width: width, height: size.height)))
            context.fill(bars, with: .linearGradient(Gradient(colors: colors),
                                                     startPoint: .zero, endPoint: CGPoint(x: width, y: 0)))
        }
        .frame(height: 12 * scale)
        .accessibilityHidden(true)
    }
}


private struct MeterBar: View {
    let progress: CGFloat
    let color: Color
    let height: CGFloat
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.09))
                Capsule().fill(LinearGradient(colors: [color.opacity(0.65), color], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(progress > 0 ? height : 0, proxy.size.width * min(1, max(0, progress))))
            }
        }
        .frame(height: height)
    }
}

/// Always-active tracking preserves hover in the nonactivating panel and never intercepts a control.
/// Controls publish their actual bounds so the panel can drag everywhere else, at any zoom.
private struct PanelClickRegions: PreferenceKey {
    static let defaultValue: [Anchor<CGRect>] = []
    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func receivesPanelClicks() -> some View {
        anchorPreference(key: PanelClickRegions.self, value: .bounds) { [$0] }
    }
}

private struct WindowDragArea: NSViewRepresentable {
    let controlFrames: [CGRect]

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) { view.controlFrames = controlFrames }

    final class DragView: NSView {
        var controlFrames: [CGRect] = []
        // Match the top-left coordinate system of the SwiftUI anchors.
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .leftMouseDown,
                  !event.modifierFlags.contains(.control) else { return nil }
            let local = convert(point, from: superview)
            // Preserve the native resize edges, scroller and controls. Wheels and contextual
            // clicks pass straight through, including while the usage table is changing.
            guard bounds.insetBy(dx: 4, dy: 4).contains(local),
                  !controlFrames.contains(where: { $0.contains(local) }) else { return nil }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            guard let window, window.isMovable, !window.ignoresMouseEvents else { return }
            window.performDrag(with: event)
        }
    }
}

private struct HoverTracker: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void
    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView(); view.onChange = onChange; return view
    }
    func updateNSView(_ view: TrackingView, context: Context) { view.onChange = onChange }
    final class TrackingView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private var trackingArea: NSTrackingArea?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(area); trackingArea = area
        }
        override func mouseEntered(with event: NSEvent) { onChange?(true) }
        override func mouseExited(with event: NSEvent) { onChange?(false) }
    }
}

enum LayoutMetrics {
    static func scale(for size: CGSize) -> CGFloat {
        max(0.5, min(size.width / WindowStateStore.baseSize.width, size.height / WindowStateStore.baseSize.height))
    }
}


// Presentation only. Keep the existing model, billing units, fan protocol
// and stored state unchanged. Never use this text to route an action.
enum QuotaUI {
    static func tokens(_ count: Int64) -> String {
        let n = max(0, count)
        if n < 1_000 { return String(n) }
        return n.formatted(.number.locale(Locale(identifier: "en_US"))
            .notation(.compactName).precision(.fractionLength(0...2)))
    }

    static func duration(_ minutes: Int) -> String {
        guard minutes > 0 else { return "Period" }
        if minutes % 10_080 == 0 { return minutes == 10_080 ? "7 d" : "\(minutes / 10_080) wk" }
        if minutes % 1_440 == 0 { return "\(minutes / 1_440) d" }
        if minutes % 60 == 0 { return "\(minutes / 60) h" }
        return "\(minutes) min"
    }

    static func reset(_ date: Date) -> String {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US")
        clock.timeZone = .current
        clock.dateFormat = Calendar.current.isDateInToday(date) ? "'Resets' HH:mm" : "'Resets' EEE HH:mm"
        return clock.string(from: date)
    }

    static func label(_ raw: String) -> String {
        if let value = labels[raw] { return value }
        if raw.hasPrefix("正在扫描 ") { return "Scanning " + raw.dropFirst(5) }
        if raw.hasPrefix("原始温度 ") {
            return "Sensor " + raw.dropFirst(5).replacingOccurrences(of: "；手动模式仍按你的目标调速", with: ". Manual mode uses your target.")
        }
        return raw.replacingOccurrences(of: "无法读取 AppleSMC（", with: "AppleSMC read failed (")
            .replacingOccurrences(of: "）", with: ")")
            .replacingOccurrences(of: "，正在交还系统控制", with: ". Restoring macOS control.")
            .replacingOccurrences(of: "个风扇 · 实际", with: "fans · Actual")
            .replacingOccurrences(of: "不可用", with: "N/A")
    }

    private static let labels: [String: String] = [
        "睡眠期间暂停风扇控制": "Fan control pauses during sleep",
        "控制服务未签名或未打包": "Unsigned or missing service",
        "尚未启用后台控制": "Service off",
        "等待系统授权": "Approval pending",
        "正在连接控制服务": "Connecting",
        "控制服务已连接": "Connected",
        "控制服务连接不可用": "Service offline",
        "系统自动": "macOS",
        "正在接管": "Applying",
        "手动": "Manual",
        "自动": "Auto",
        "正在恢复系统": "Restoring macOS control",
        "模式不可用": "Unavailable",
        "外部手动控制": "External control",
        "系统": "System",
        "省电": "Eco",
        "均衡": "Balanced",
        "性能": "High",
        "无风扇": "No fans",
        "实际转速不可用": "RPM unavailable",
        "不可用": "N/A",
        "关键温度读数失效": "Temperature data unavailable",
        "关键风扇读数不可用": "Critical fan data unavailable",
        "硬件控制模式不可用": "Hardware control mode unavailable",
        "这台 Mac 未报告风扇": "No fans reported",
        "风扇遥测不可用": "Fan data unavailable",
        "系统报告较高温度压力；手动模式仍按你的目标调速": "High thermal pressure. Manual mode still uses your target.",
        "控制服务尚未就绪": "Control service not ready",
        "正在恢复系统自动控制": "Returning control to macOS",
        "正在设置目标，实际转速以读回为准": "Setting target. Check measured RPM.",
        "CPU／GPU 当前温度读数不可用": "CPU/GPU temperature unavailable",
        "风扇未反馈起转": "No fan rotation detected",
        "关键遥测超过 10 秒未更新": "No readings in 10 seconds",
        "关键遥测失效，正在交还系统控制": "Data lost. Restoring macOS control.",
        "后台控制连接失效，正在恢复系统控制": "Service disconnected. Restoring macOS control.",
        "控制连接失效，正在恢复系统控制": "Connection lost. Restoring macOS control.",
        "应用超过 10 秒未响应，正在恢复系统控制": "No response for 10 seconds. Restoring macOS control.",
        "风扇未反馈起转，正在交还系统控制": "No fan rotation. Restoring macOS control.",
        "固件已改变控制模式；保留系统控制": "Firmware changed mode. Keeping system control.",
        "需要有效遥测和已授权的控制服务": "Current readings and service approval required.",
        "恢复尚未确认，后台会继续重试；租约不再续期": "Restoration unconfirmed. Retrying without renewing the lease.",
        "连接超时": "Connection timed out",
        "退出前恢复系统控制": "Restoring macOS control before exit",
        "睡眠前恢复系统控制": "Restoring macOS control before sleep",
        "官方原页": "Official page",
        "官方目录": "Official index",
        "目录新址": "New location",
        "网页表格": "Web table",
        "官方合订本": "Official reference",
        "官方费率说明": "Official rate card",
        "API 单价": "API prices",
        "套餐倍率": "Plan multipliers",
        "自动审核": "Automatic review",
        "正在读取": "Loading",
        "已更新": "Updated",
        "此 CLI 版本不支持": "Unsupported CLI version",
        "此认证模式不支持": "Unsupported sign-in method",
        "未登录": "Signed out",
        "无权读取": "Access denied",
        "读取超时": "Timed out",
        "服务暂不可用": "Service unavailable",
        "返回格式不可用": "Invalid response",
        "离线": "Offline",
        "内置": "Built-in",
        "未提供": "Unavailable",
        "今日日志 · 历史核对中": "Today · Checking history",
        "已发现日志完整": "All known logs checked",
        "日志不可用": "Logs unavailable",
        "尚无可判定记录": "No data yet",
        "部分记录": "Partial history",
    ]
}
