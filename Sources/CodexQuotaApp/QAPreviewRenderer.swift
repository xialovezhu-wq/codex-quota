#if DEBUG
import AppKit
import CodexQuotaCore
import CodexQuotaFans
import SwiftUI

/// Renders the overlay in fixed states to PNGs (`CODEX_QUOTA_QA_RENDER=<dir>`), without live data or a window.
@MainActor
enum QAPreviewRenderer {
    /// Scans the real local logs twice (cold, then incremental) and prints the totals with timings.
    static func printTodayUsage() {
        let rules = UserDefaults.standard.dictionary(forKey: "billing.missingCodexServiceTiers.v1") as? [String: String] ?? [:]
        let scanner = TokenUsageScanner(assumedCodexTiers: rules)
        for pass in ["cold", "warm"] {
            let started = Date()
            let usage = scanner.scan()
            let elapsed = Date().timeIntervalSince(started)
            print("[\(pass)] \(usage.day) in \(String(format: "%.3f", elapsed))s")
            for (name, tally) in [("claude", usage.claude), ("codex", usage.codex)] {
                print("  \(name): requests=\(tally.requests) tokens=\(tally.totalTokens) input=\(tally.uncachedInputTokens) cacheWrite=\(tally.cacheWriteTokens) cacheRead=\(tally.cacheReadTokens) output=\(tally.outputTokens) usd=\(String(format: "%.4f", tally.usd)) unpriced=\(tally.unpricedTokens)")
            }
        }
    }

    static func render(to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date()
        let codex = QuotaSnapshot(
            bucketID: "codex",
            windows: [
                QuotaWindow(id: "primary", remainingPercent: 96, durationMinutes: 300, resetsAt: now.addingTimeInterval(3 * 3600 + 720)),
                QuotaWindow(id: "secondary", remainingPercent: 82, durationMinutes: 10_080, resetsAt: now.addingTimeInterval(5 * 86_400))
            ],
            fetchedAt: now,
            sourceVersion: "qa"
        )
        let claude = ClaudeUsageSnapshot(
            windows: [
                ClaudeUsageWindow(kind: .fiveHour, remainingPercent: 58, resetsAt: now.addingTimeInterval(2 * 3600 + 300)),
                ClaudeUsageWindow(kind: .sevenDay, remainingPercent: 71, resetsAt: now.addingTimeInterval(3 * 86_400))
            ],
            fetchedAt: now
        )
        let lowClaude = ClaudeUsageSnapshot(
            windows: [
                ClaudeUsageWindow(kind: .fiveHour, remainingPercent: 7, resetsAt: now.addingTimeInterval(40 * 60)),
                ClaudeUsageWindow(kind: .sevenDay, remainingPercent: 22, resetsAt: now.addingTimeInterval(3 * 86_400))
            ],
            fetchedAt: now
        )
        let focusing = EyeRestPresentation(phase: .focusing, remainingSeconds: 481, isWarning: false, promptCount: 0)
        let idle = EyeRestPresentation(phase: .idle, remainingSeconds: 1_200, isWarning: false, promptCount: 0)
        let weeklyOnly = QuotaSnapshot(
            bucketID: "codex",
            windows: [QuotaWindow(id: "secondary", remainingPercent: 82, durationMinutes: 10_080, resetsAt: now.addingTimeInterval(5 * 86_400))],
            fetchedAt: now,
            sourceVersion: "qa"
        )
        // Synthetic large counters include requests with assumed speed tiers.
        var claudeToday = TokenTally()
        claudeToday.requests = 400
        claudeToday.uncachedInputTokens = 1_000
        claudeToday.cacheWriteTokens = 2_000_000
        claudeToday.cacheReadTokens = 110_000_000
        claudeToday.outputTokens = 300_000
        claudeToday.usd = 98.75
        claudeToday.standardRequests = 400
        var codexToday = TokenTally()
        codexToday.requests = 600
        codexToday.uncachedInputTokens = 2_000_000
        codexToday.cacheReadTokens = 120_000_000
        codexToday.outputTokens = 500_000
        codexToday.usd = 450.50
        codexToday.standardRequests = 30
        codexToday.fastRequests = 60
        codexToday.ultrafastRequests = 270
        codexToday.unknownTierRequests = 240
        codexToday.assumedTierRequests = 240
        var standard = ServiceTierTally(); standard.requests = 30; standard.totalTokens = 10_000_000; standard.usd = 50
        var fast = ServiceTierTally(); fast.requests = 60; fast.totalTokens = 20_000_000; fast.usd = 100
        var ultra = ServiceTierTally(); ultra.requests = 270; ultra.totalTokens = 50_000_000; ultra.usd = 225
        var unknown = ServiceTierTally(); unknown.requests = 240; unknown.totalTokens = codexToday.totalTokens - 80_000_000
        unknown.usd = codexToday.usd - 375; unknown.assumedRequests = 240
        codexToday.serviceTiers = ["standard": standard, "fast": fast, "ultrafast": ultra, "unknown": unknown]
        var usage = DailyTokenUsage(day: TokenFormatting.beijingDay(for: now), claude: claudeToday, codex: codexToday, scannedAt: now)
        usage.health.status = .complete
        let env = ProcessInfo.processInfo.environment
        if let path = env["CODEX_QUOTA_QA_USAGE"], let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            if let actual = (try? decoder.decode(DailyTokenUsage.self, from: data))
                ?? (try? JSONDecoder().decode(DailyTokenUsage.self, from: data)) { usage = actual }
            else { print("QA input cannot decode DailyTokenUsage; regenerate with current parser"); exit(2) }
        }
        let official = env["CODEX_QUOTA_QA_OFFICIAL"].flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
            .flatMap { try? AccountTokenUsage.decodeResponse($0) }
        let selected = env["CODEX_QUOTA_QA_SCENARIOS"].map { Set($0.split(separator: ",").map(String.init)) }
        let resting = EyeRestPresentation(phase: .resting, remainingSeconds: 14, isWarning: false, promptCount: 1)

        var scenarios: [(String, CGSize, (QuotaAppState) -> Void)] = [
            ("price-warning", WindowStateStore.minimumSize, {
                $0.qaInject(codex: weeklyOnly, codexState: .live, claude: nil, claudeState: .signedOut,
                            eyeRest: idle, todayUsage: usage, priceWarning: "API price updates failed.")
            }),
            ("hover-claude", WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, eyeRest: focusing, todayUsage: usage) }),
            ("hover-total", WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, eyeRest: focusing, todayUsage: usage) }),
            ("hover-min", WindowStateStore.minimumSize, { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, eyeRest: focusing, todayUsage: usage) }),
            ("hover-scanning", WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, eyeRest: focusing) }),
            ("default", WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, todayUsage: usage) }),
            ("focusing", WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, eyeRest: focusing, todayUsage: usage) }),
            ("low", WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .stale, claude: lowClaude, claudeState: .live, todayUsage: usage) }),
            ("signed-out", WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .live, claude: nil, claudeState: .signedOut, todayUsage: usage) }),
            ("resting", WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, eyeRest: resting, todayUsage: usage) }),
            ("real-idle", WindowStateStore.defaultSize, { $0.qaInject(codex: weeklyOnly, codexState: .live, claude: nil, claudeState: .signedOut, eyeRest: idle, todayUsage: usage) }),
            ("min", WindowStateStore.minimumSize, { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, eyeRest: focusing, todayUsage: usage) }),
            ("scanning", WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, eyeRest: focusing) }),
            ("large", NSSize(width: WindowStateStore.baseSize.width * 1.5, height: WindowStateStore.baseSize.height * 1.5), { $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, eyeRest: focusing, todayUsage: usage) })
        ]

        for name in ["official-missing-day", "official-zero", "official-null", "official-empty", "usage-unsupported", "offline-usage", "account-signed-out", "local-unavailable"] {
            scenarios.append((name, WindowStateStore.defaultSize, { $0.qaInject(codex: codex, codexState: .live,
                claude: nil, claudeState: .signedOut, todayUsage: usage, accountUsage: official) }))
        }
        for name in ["fan-normal", "fan-fanless", "fan-unavailable", "fan-approval", "fan-manual", "fan-panel", "fan-panel-system", "fan-panel-auto", "fan-panel-saving", "fan-panel-performance", "fan-panel-hot-manual", "fan-panel-fanless", "fan-panel-unavailable", "fan-panel-approval"] {
            scenarios.append((name, WindowStateStore.defaultSize, {
                $0.qaInject(codex: codex, codexState: .live, claude: claude, claudeState: .live, todayUsage: usage)
            }))
        }

        // Menu bar icons, drawn the way the menu bar draws a template image, 4x.
        for (name, icon) in [("menubar-icon", StatusItemController.quotaIcon), ("menubar-locked", StatusItemController.lockedIcon)] {
            let size = NSSize(width: 72, height: 72)
            let tinted = NSImage(size: size, flipped: false) { rect in
                NSColor(white: 0.93, alpha: 1).setFill()
                rect.fill()
                let iconRect = NSRect(x: 0, y: 0, width: 72, height: 72).insetBy(dx: (72 - icon.size.width * 4) / 2, dy: (72 - icon.size.height * 4) / 2)
                icon.draw(in: iconRect)
                return true
            }
            if let tiff = tinted.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: directory.appendingPathComponent("\(name).png"))
            }
        }

        for (name, size, configure) in scenarios {
            if let selected, !selected.contains(name) { continue }
            let defaults = UserDefaults(suiteName: "codexquota.qa.\(UUID().uuidString)")!
            let grouping = env["CODEX_QUOTA_QA_GROUPING"].flatMap(TodayUsageGrouping.init(rawValue:)) ?? .tier
            defaults.set(grouping.rawValue, forKey: TodayUsageGrouping.storageKey)
            let state = QuotaAppState(defaults: defaults)
            configure(state)
            var fan = FanSnapshot()
            fan.helper = .ready
            fan.mode = .system
            fan.telemetry = FanTelemetry(cpuTemperature: 57, gpuTemperature: 49, rawMaximumTemperature: 57,
                temperatureSourcesFresh: true, fanCount: 2, fans: [
                    FanReading(id: 0, actualRPM: 2_012, targetRPM: 2_000, firmwareIdleRPM: 1_200, maximumRPM: 6_000, hardwareMode: 0),
                    FanReading(id: 1, actualRPM: 1_993, targetRPM: 2_000, firmwareIdleRPM: 1_200, maximumRPM: 5_500, hardwareMode: 3)
                ])
            switch name {
            case "fan-fanless", "fan-panel-fanless": fan.telemetry.fanCount = 0; fan.telemetry.fans = []
            case "fan-unavailable", "fan-panel-unavailable":
                fan.telemetry = FanTelemetry(fanCount: 2, fans: [
                    FanReading(id: 0, actualRPM: nil, targetRPM: 2_000, firmwareIdleRPM: nil, maximumRPM: nil, hardwareMode: nil),
                    FanReading(id: 1, actualRPM: nil, targetRPM: nil, firmwareIdleRPM: nil, maximumRPM: nil, hardwareMode: nil)
                ], error: "SMC readings unavailable")
                fan.mode = .unknown
            case "fan-approval", "fan-panel-approval": fan.helper = .requiresApproval
            case "fan-manual", "fan-panel", "fan-panel-hot-manual":
                fan.mode = .manual; fan.selection = .manual; fan.requestedTargets = [0: 2_000, 1: 2_100]
                if name == "fan-panel-hot-manual" {
                    fan.telemetry.rawMaximumTemperature = 102
                    fan.telemetry.cpuTemperature = 100
                }
            case "fan-panel-auto", "fan-panel-saving", "fan-panel-performance":
                fan.mode = .automatic; fan.selection = .automatic
                fan.automatic = .init(strategy: name == "fan-panel-saving" ? .powerSaving : name == "fan-panel-performance" ? .performance : .balanced)
                fan.requestedTargets = [0: 1_800, 1: 1_800]
            default: break
            }
            state.fans.qaInject(fan, history: [49, 51, 55, 52, 51, 53, 58, 60, 58, 57])
            if let official {
                state.qaInject(codex: state.snapshot, codexState: state.quotaState, claude: nil, claudeState: .signedOut,
                               todayUsage: state.todayUsage, accountUsage: official)
            }
            switch name {
            case "official-zero", "official-null", "official-empty":
                let raw = name == "official-zero"
                    ? "{\"result\":{\"dailyUsageBuckets\":[{\"startDate\":\"\(TokenFormatting.beijingDay(for: now))\",\"tokens\":0}]}}"
                    : name == "official-empty" ? #"{"result":{"dailyUsageBuckets":[]}}"#
                    : #"{"result":{"summary":null,"dailyUsageBuckets":null}}"#
                state.qaInject(codex: codex, codexState: .live, claude: nil, claudeState: .signedOut, todayUsage: usage,
                               accountUsage: try? AccountTokenUsage.decodeResponse(Data(raw.utf8)))
            case "usage-unsupported":
                state.qaInject(codex: codex, codexState: .live, claude: nil, claudeState: .signedOut, todayUsage: usage,
                               usageState: .methodUnsupported)
            case "account-signed-out":
                state.qaInject(codex: nil, codexState: .signedOut, claude: nil, claudeState: .signedOut, todayUsage: usage,
                               usageState: .signedOut)
            case "offline-usage":
                let old = env["CODEX_QUOTA_QA_OFFICIAL"].flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
                    .flatMap { try? AccountTokenUsage.decodeResponse($0, now: now.addingTimeInterval(-7200)) }
                state.qaInject(codex: codex, codexState: .offline, claude: nil, claudeState: .signedOut, todayUsage: usage,
                               accountUsage: old, usageState: .offline)
            case "local-unavailable":
                var absent = DailyTokenUsage(day: usage.day, scannedAt: now); absent.health.status = .unavailable
                state.qaInject(codex: codex, codexState: .live, claude: nil, claudeState: .signedOut, todayUsage: absent,
                               accountUsage: official)
            default: break
            }
            let hover = name.hasPrefix("hover") || name.hasPrefix("official-") || ["usage-unsupported", "offline-usage", "local-unavailable"].contains(name)
            let renderSize = size
            let view = QuotaView(previewHover: hover, tracksHover: false)
                .environmentObject(state)
                .defaultAppStorage(defaults)
                .frame(width: renderSize.width, height: renderSize.height)
                .padding(16)
                .background(Color(red: 0.55, green: 0.58, blue: 0.62))
                .environment(\.colorScheme, .dark)
                .transaction { $0.animation = nil; $0.disablesAnimations = true }
            // Both tabs contain NSViewRepresentable hit regions and a desktop material.
            // ImageRenderer replaces those views with opaque placeholders.
            renderNativeControls(view, size: NSSize(width: size.width + 32, height: size.height + 32),
                                 to: directory.appendingPathComponent("\(name).png"))
            if name.hasPrefix("fan-panel") {
                let panel = FanControlView(fans: state.fans, opacity: state.opacity, close: {})
                    .frame(width: 320)
                    .padding(16)
                    .background(Color(red: 0.55, green: 0.58, blue: 0.62))
                // ImageRenderer omits NSScrollView/NSSlider and inserts a placeholder
                // for native buttons. Capture their actual, never-shown AppKit views.
                renderNativeControls(panel, size: NSSize(width: 352, height: 760),
                                     to: directory.appendingPathComponent("\(name)-controls.png"))
            }
        }
    }

    private static func renderNativeControls<V: View>(_ root: V, size: NSSize, to url: URL) {
        let physical = NSScreen.screens.filter {
            !$0.localizedName.localizedCaseInsensitiveContains("ipad") &&
            !$0.localizedName.localizedCaseInsensitiveContains("opendisplay")
        }
        guard let screen = physical.min(by: { $0.frame.minX < $1.frame.minX }) else { return }
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        let host = controller.view
        let frame = NSRect(x: screen.visibleFrame.minX + 24,
                           y: screen.visibleFrame.minY + 24, width: size.width, height: size.height)
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false, screen: screen)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.setFrame(frame, display: false)
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        let fitted = NSSize(width: size.width,
                            height: ceil(controller.sizeThatFits(in: NSSize(width: size.width, height: 10_000)).height))
        window.setContentSize(fitted)
        host.setFrameSize(fitted)
        host.layoutSubtreeIfNeeded()
        // Realize native controls without ordering, activating or touching hardware.
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        host.layoutSubtreeIfNeeded()
        precondition(!window.isVisible, "Offline QA must never show a window")
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            fatalError("Cannot capture native fan controls at \(host.bounds)")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            fatalError("Cannot encode native fan controls")
        }
        do { try png.write(to: url) } catch { fatalError("Cannot write native QA: \(error)") }
        window.contentView = nil
        window.close()
    }
}
#endif
