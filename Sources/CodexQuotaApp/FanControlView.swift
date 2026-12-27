import CodexQuotaFans
import SwiftUI

struct FanSummaryView: View {
    @ObservedObject var fans: FanViewModel
    let scale: CGFloat
    let expanded: Bool
    let open: () -> Void

    var body: some View {
        Button {
            fans.onInteraction?()
            open()
        } label: {
            HStack(spacing: 9 * scale) {
                PanelSymbol(name: "fanblades.fill", color: Palette.accent, scale: scale)
                let sensors = fans.snapshot.telemetry
                if sensors.fans.count == 1, let fan = sensors.fans.first,
                   let actual = fan.actualRPM, let cpu = sensors.cpuTemperature, let gpu = sensors.gpuTemperature {
                    HStack(spacing: 16 * scale) {
                        reading("CPU", "\(Int(cpu.rounded()))°C")
                        reading("GPU", "\(Int(gpu.rounded()))°C")
                        reading("F\(fan.id + 1) · RPM", String(actual))
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2 * scale) {
                        Text(QuotaUI.label(fans.snapshot.temperatureLabel))
                            .font(.system(size: 11.5 * scale, weight: .semibold))
                            .foregroundStyle(Palette.primary)
                        Text(QuotaUI.label(fans.snapshot.actualRPMLabel))
                    }
                    .monospacedDigit()
                }
                Spacer(minLength: 2 * scale)
                HStack(spacing: 4 * scale) {
                    Text(modeLabel)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8 * scale, weight: .semibold))
                }
                .padding(.horizontal, 8 * scale)
                .frame(height: 22 * scale)
                .foregroundStyle(fans.snapshot.protectionReason == nil ? Palette.primary : Palette.warning)
                .liquid(in: Capsule())
            }
            .font(.system(size: 10 * scale, weight: .medium))
            .foregroundStyle(Palette.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 19 * scale)
            .padding(.bottom, 3 * scale)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Fan controls, \(QuotaUI.label(fans.snapshot.temperatureLabel)), \(QuotaUI.label(fans.snapshot.actualRPMLabel)), \(modeLabel)")
        .accessibilityHint(expanded ? "Hide fan controls" : "Open fan controls")
        .help(expanded ? "Hide Fan Controls" : "Show fan controls")
    }

    private func reading(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2 * scale) {
            Text(name).font(.system(size: 10 * scale, weight: .medium))
            Text(verbatim: value)
                .font(.system(size: 13.5 * scale, weight: .medium, design: .rounded))
                .monospacedDigit().foregroundStyle(Palette.primary)
        }
    }

    private var modeLabel: String {
        if fans.snapshot.helper == .requiresApproval { return "Approval needed" }
        return QuotaUI.label(fans.snapshot.mode.label)
    }
}

// Controls, card spacing, typography and segmented layout adapted from FanFan v2.4.0.
// Copyright (c) 2026 hoobnn. MIT; see ThirdPartyLicenses/FanFan-LICENSE.txt.
/// Native mouse controls work in a non-key panel; the panel never needs text focus.
struct FanControlView: View {
    @ObservedObject var fans: FanViewModel
    let opacity: Double
    var close: () -> Void
    private let scheme: ColorScheme = .dark

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Fans", systemImage: "fanblades")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .frame(width: 24, height: 24).liquid(in: Circle())
                }
                    .buttonStyle(.plain).foregroundStyle(FanPanelTheme.secondaryText)
                    .accessibilityLabel("Hide fan controls")
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .overlay(alignment: .bottom) { Rectangle().fill(FanPanelTheme.separator(scheme)).frame(height: 0.5) }

            VStack(spacing: 8) {
                hero
                temperatureCurve
                HStack(spacing: 5) {
                    metric("CPU", temperature: fans.snapshot.telemetry.cpuTemperature)
                    metric("GPU", temperature: fans.snapshot.telemetry.gpuTemperature)
                }
                FanModeControls(fans: fans)
                status
            }
            .padding(10)

            HStack(spacing: 6) {
                Image(systemName: fans.snapshot.helper == .ready ? "checkmark.shield" : "exclamationmark.shield")
                Text(QuotaUI.label(fans.snapshot.helper.label)).lineLimit(1)
                Spacer(minLength: 2)
                Button { fans.restoreSystem() } label: {
                    Label("Use macOS", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .disabled(fans.snapshot.telemetry.fans.isEmpty || fans.snapshot.helper == .notPackaged)
                .accessibilityLabel("Return fan control to macOS and stop app speed commands")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(FanPanelTheme.secondaryText)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .overlay(alignment: .top) { Rectangle().fill(FanPanelTheme.separator(scheme)).frame(height: 0.5) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background {
            OverlaySurface(radius: 23, density: opacity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 23, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    private var displayMaximum: Double? {
        [fans.snapshot.telemetry.cpuTemperature, fans.snapshot.telemetry.gpuTemperature]
            .compactMap { $0 }.max()
    }

    private var accent: Color { FanPanelTheme.accent(for: displayMaximum, scheme: scheme) }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Circle().fill(accent).frame(width: 4.5, height: 4.5)
                            .overlay(Circle().stroke(accent.opacity(0.25), lineWidth: 2.6))
                        Text(FanTemperatureLevel.of(displayMaximum)?.label ?? "N/A")
                            .foregroundStyle(FanPanelTheme.tertiaryText)
                        Text("· Peak").foregroundStyle(FanPanelTheme.tertiaryText)
                    }
                    .font(.system(size: 10, weight: .semibold)).tracking(0.4)
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(displayMaximum.map { String(format: "%.0f", $0) } ?? "—")
                            .font(FanPanelTheme.display(40, weight: .regular))
                            .foregroundStyle(FanPanelTheme.heroText(scheme))
                        Text("°C").font(.system(size: 14, weight: .medium)).foregroundStyle(FanPanelTheme.tertiaryText)
                    }
                    .padding(.top, 1)
                }
                Spacer(minLength: 0)
                if fans.snapshot.telemetry.fanCount != 0 {
                    FanRotorView(rpm: fans.snapshot.telemetry.fans.compactMap(\.actualRPM).max() ?? 0,
                                 maxRpm: fans.snapshot.telemetry.fans.compactMap(\.writableMaximum).max() ?? 1,
                                 accent: accent)
                        .frame(width: 80, height: 80)
                        .background(Circle().fill(accent.opacity(0.16)).blur(radius: 12).padding(8))
                        .accessibilityHidden(true)
                }
            }
            VStack(spacing: 3) {
                FanHeatBar(value: displayMaximum, accent: accent, height: 3)
                HStack {
                    Text("30°"); Spacer(); Text("50°"); Spacer(); Text("70°"); Spacer(); Text("90°"); Spacer(); Text("100°")
                }
                .font(FanPanelTheme.num(9, weight: .medium)).foregroundStyle(FanPanelTheme.tertiaryText)
            }
            Divider()
            HStack(alignment: .firstTextBaseline) {
                Text(QuotaUI.label(fans.snapshot.actualRPMLabel))
                    .font(FanPanelTheme.num(11.5)).lineLimit(2)
                    .accessibilityLabel("Actual RPM · \(QuotaUI.label(fans.snapshot.actualRPMLabel))")
                Spacer(minLength: 4)
                Text(QuotaUI.label(fans.snapshot.mode.label))
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(FanPanelTheme.secondaryText)
            }
        }
        .padding(12).fanThemedCard()
    }

    private var temperatureCurve: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Temperature").font(.system(size: 10, weight: .semibold)).tracking(0.4).foregroundStyle(FanPanelTheme.tertiaryText)
                Spacer()
                Text("Last 60 readings").font(FanPanelTheme.num(9, weight: .medium)).foregroundStyle(FanPanelTheme.tertiaryText)
            }
            if fans.temperatureHistory.count >= 2 {
                FanTemperatureCurveView(samples: fans.temperatureHistory, accent: accent).frame(height: 38)
                    .accessibilityLabel("Recent peak CPU and GPU temperature")
            } else {
                Text(displayMaximum == nil ? "Temperature unavailable" : "Collecting readings…")
                    .font(.system(size: 10)).foregroundStyle(FanPanelTheme.tertiaryText)
                    .frame(maxWidth: .infinity, minHeight: 38)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8).fanThemedCard()
    }

    private func metric(_ label: String, temperature: Double?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 9, weight: .bold)).tracking(0.6).foregroundStyle(FanPanelTheme.tertiaryText)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(temperature.map { String(format: "%.0f", $0) } ?? "—")
                    .font(FanPanelTheme.display(20, weight: .light))
                    .foregroundStyle(FanPanelTheme.heroText(scheme))
                Text("°").font(.system(size: 11)).foregroundStyle(FanPanelTheme.tertiaryText)
            }
            .padding(.bottom, 2)
            FanHeatBar(value: temperature, accent: FanPanelTheme.accent(for: temperature, scheme: scheme))
        }
        .padding(.horizontal, 8).padding(.top, 7).padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading).fanThemedCard(cornerRadius: 8)
        .accessibilityLabel("\(label) temperature, \(temperature.map { String(format: "%.0f°C", $0) } ?? "N/A")")
    }

    @ViewBuilder private var status: some View {
        let snapshot = fans.snapshot
        VStack(alignment: .leading, spacing: 5) {
            if let reason = snapshot.controlUnavailableReason(at: Date()) {
                Text(QuotaUI.label(reason)).foregroundStyle(FanPanelTheme.danger(scheme))
            }
            if snapshot.selection == .manual, let warning = FanSafetyPolicy.temperatureWarning(for: snapshot.telemetry) {
                Label(QuotaUI.label(warning), systemImage: "thermometer.high").foregroundStyle(accent)
            } else if snapshot.thermalProtectionActive {
                Label("Heat protection may exceed the profile limit.", systemImage: "thermometer.high")
                    .foregroundStyle(accent)
            }
            if snapshot.helper == .requiresApproval {
                Text("Allow Codex Quota to run in the background in System Settings → General → Login Items & Extensions.")
            }
            if snapshot.telemetry.fanCount == 0 { Text("No fans detected. Temperature is still available.") }
            if let error = fans.permissionError ?? snapshot.telemetry.error {
                Text(QuotaUI.label(error)).foregroundStyle(FanPanelTheme.danger(scheme))
            }
            if let message = snapshot.message, snapshot.mode == .restoring || snapshot.mode == .acquiring {
                Text(QuotaUI.label(message))
            }
            if snapshot.helper != .ready && snapshot.helper != .notPackaged {
                Button(fans.isRegistering ? "Connecting…" : snapshot.helper == .requiresApproval ? "Check access" : "Enable control") {
                    fans.registerHelper()
                }
                .disabled(fans.isRegistering)
                .accessibilityLabel("Check or enable background fan control")
            }
        }
        .font(.system(size: 10.5)).foregroundStyle(FanPanelTheme.secondaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FanModeControls: View {
    @ObservedObject var fans: FanViewModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Mode").font(.system(size: 11.5, weight: .medium)).fixedSize()
                Spacer(minLength: 8)
                Picker("Mode", selection: Binding(
                    get: { fans.snapshot.selection },
                    set: { fans.selectMode($0) }
                )) {
                    ForEach(FanControlSelection.allCases, id: \.self) { mode in
                        Text(QuotaUI.label(mode.label)).tag(mode)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!fans.snapshot.canStartControl && fans.snapshot.mode != .acquiring)
                .accessibilityLabel("Manual, automatic or system control")
                .help("Manual uses your target. Auto follows the app’s temperature curve. System uses macOS.")
            }
            if fans.snapshot.selection == .automatic {
                automaticControls
            } else if fans.snapshot.selection == .manual {
                VStack(spacing: 10) {
                    ForEach(fans.snapshot.telemetry.fans) { fan in
                        FanSliderRow(fans: fans, fan: fan)
                    }
                }
            } else {
                Text("macOS manages fan speed.")
                    .font(.system(size: 10.5)).foregroundStyle(FanPanelTheme.secondaryText)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10).fanThemedCard()
        .accessibilityElement(children: .contain)
    }

    private var automaticControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Profile").font(.system(size: 11.5, weight: .medium)).fixedSize()
                Spacer(minLength: 8)
                Picker("Auto profile", selection: Binding(
                    get: { fans.snapshot.automatic.strategy },
                    set: { fans.setStrategy($0) }
                )) {
                    ForEach(FanAutomaticStrategy.allCases, id: \.self) { strategy in
                        Text(QuotaUI.label(strategy.label)).tag(strategy)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityLabel("Low power, balanced or performance")
                .help("Changes the fan curve only. The macOS power mode stays the same.")
            }
            FanSettingSlider(label: "Threshold", value: fans.snapshot.automatic.threshold,
                             range: 40...90, step: 1, thermal: true,
                             format: { String(format: "%.0f°C", $0) }, interaction: fans.onInteraction) {
                fans.setAutomaticThreshold($0)
            }
            if let maximum = fans.snapshot.commonMaximumRPM, let target = fans.snapshot.automaticMaximumRPM {
                FanSettingSlider(label: "Max RPM", value: Double(target), range: 0...Double(maximum),
                                 step: 50, format: { "\(Int($0.rounded())) rpm" }, interaction: fans.onInteraction) {
                    fans.setAutomaticMaximum(Int($0))
                }
            }
            ForEach(fans.snapshot.telemetry.fans) { fan in
                HStack {
                    Text("Fan \(fan.id + 1) · Actual \(fan.actualRPM.map(String.init) ?? "N/A") rpm")
                    Spacer(minLength: 4)
                    Text("Target \((fans.snapshot.requestedTargets[fan.id] ?? fan.targetRPM).map(String.init) ?? "N/A") rpm")
                }
                .font(FanPanelTheme.num(9.5, weight: .medium)).foregroundStyle(FanPanelTheme.secondaryText)
            }
        }
    }
}

private struct FanSliderRow: View {
    @ObservedObject var fans: FanViewModel
    let fan: FanReading

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let maximum = fan.writableMaximum {
                FanSettingSlider(label: fans.snapshot.telemetry.fans.count == 1 ? "Fan speed" : "Fan \(fan.id + 1)",
                                 value: Double(fans.snapshot.requestedTargets[fan.id] ?? fan.targetRPM ?? fan.actualRPM ?? 0),
                                 range: 0...Double(maximum), step: 50,
                                 format: { "\(Int($0.rounded())) rpm" }, interaction: fans.onInteraction) {
                    fans.setTarget(fan: fan.id, rpm: Int($0))
                }
                .disabled(fans.snapshot.mode != .manual && fans.snapshot.mode != .acquiring)
                HStack {
                    Text("Actual \(fan.actualRPM.map(String.init) ?? "N/A") rpm")
                    Spacer(minLength: 4)
                    Text("Target \((fans.snapshot.requestedTargets[fan.id] ?? fan.targetRPM).map(String.init) ?? "N/A") rpm")
                }
                .font(FanPanelTheme.num(9.5, weight: .medium)).foregroundStyle(FanPanelTheme.secondaryText)
                .accessibilityLabel("Fan \(fan.id + 1), actual \(fan.actualRPM.map(String.init) ?? "N/A"), target \((fans.snapshot.requestedTargets[fan.id] ?? fan.targetRPM).map(String.init) ?? "N/A") RPM")
                Text("Range 0–\(maximum) rpm")
                    .font(FanPanelTheme.num(9, weight: .medium)).foregroundStyle(FanPanelTheme.tertiaryText)
            } else {
                Text("Fan \(fan.id + 1) has no known upper limit. Speed control is disabled.")
                    .font(.system(size: 11)).foregroundStyle(FanPanelTheme.secondaryText)
            }
        }
        .id(fans.snapshot.selection)
        .accessibilityElement(children: .contain)
    }
}

/// Same labeled native slider as upstream. Debounced writes are cancelled with the
/// view; the actor additionally rejects stale manual writes after a mode change.
private struct FanSettingSlider: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    var thermal = false
    let format: (Double) -> String
    var interaction: (() -> Void)?
    let apply: (Double) -> Void
    @State private var draft: Double?
    @State private var pending: Task<Void, Never>?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.system(size: 11.5, weight: .medium))
                Spacer()
                Text(format(draft ?? value)).font(FanPanelTheme.num(11.5))
            }
            Slider(value: Binding(
                get: { draft ?? min(range.upperBound, max(range.lowerBound, value)) },
                set: { raw in
                    interaction?()
                    let snapped = min(range.upperBound, max(range.lowerBound,
                        range.lowerBound + ((raw - range.lowerBound) / step).rounded() * step))
                    draft = snapped
                    pending?.cancel()
                    pending = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(500))
                        guard !Task.isCancelled else { return }
                        apply(snapped)
                        draft = nil
                        pending = nil
                    }
                }
            ), in: range)
            .tint(thermal ? FanPanelTheme.thermalColor(forTemperature: draft ?? value, scheme: scheme)
                         : FanPanelTheme.sliderTint(scheme))
            .accessibilityLabel(label == "Fan speed" ? "Fan 1 target RPM" : label)
            .accessibilityValue(format(draft ?? value))
        }
        .onChange(of: value) { newValue in
            if draft == newValue { draft = nil }
        }
        .onDisappear { pending?.cancel(); pending = nil; draft = nil }
    }
}
