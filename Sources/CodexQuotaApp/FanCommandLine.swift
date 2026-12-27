import AppKit
import CodexQuotaFans
import Foundation
import ServiceManagement

/// Explicit, inspectable diagnostics for a packaged application. Ordinary launch never enters
/// this path. Read-only diagnostics do not register the helper or acquire fan control.
@MainActor
enum FanCommandLine {
    static var requested: Bool {
        CommandLine.arguments.contains { ["--fan-diagnostics", "--fan-register-helper", "--fan-control-check"].contains($0) }
    }

    static func run() async -> Int32 {
        let configuration = FanHelperConfiguration.bundled()
        let helper = SMAppService.daemon(plistName: FanHelperConfiguration.plistName)
        if CommandLine.arguments.contains("--fan-register-helper") {
            guard configuration.canAuthenticate else {
                print("Control unavailable: package has no authenticated signing identity.")
                return 3
            }
            do {
                if helper.status != .enabled && helper.status != .requiresApproval { try helper.register() }
            } catch {
                print("Registration result: \(error.localizedDescription)")
            }
            print("SMAppService status: \(helper.status.rawValue)")
            if helper.status == .requiresApproval {
                print("User approval required: System Settings > General > Login Items & Extensions > Codex 余量.")
                return 2
            }
        }
        let reader = SMCTelemetryReader()
        let service = FanControlService(reader: reader, transport: SMCDaemonTransport(configuration: configuration))
        await service.setHelperStatus(configuration.canAuthenticate ?
            helper.status == .enabled ? .connecting : helper.status == .requiresApproval ? .requiresApproval : .notRegistered
            : .notPackaged)
        await service.refresh()
        await service.probeConnection()
        printSnapshot(await service.snapshot(), stage: "read-only")
        guard let index = CommandLine.arguments.firstIndex(of: "--fan-control-check") else {
            await service.shutdown()
            return 0
        }
        guard CommandLine.arguments.indices.contains(index + 1),
              let rpm = Int(CommandLine.arguments[index + 1]) else {
            print("Usage: --fan-control-check <reasonable test RPM>")
            return 4
        }
        let initial = await service.snapshot()
        guard initial.canStartManual, let fan = initial.telemetry.fans.first,
              let maximum = fan.writableMaximum,
              rpm >= max(1_200, fan.firmwareIdleRPM ?? 0), rpm <= maximum else {
            print("Manual test declined: helper, telemetry, mode or requested RPM is unsuitable.")
            await service.shutdown()
            return 5
        }
        await service.start()
        await service.beginManual()
        await service.waitForCommands()
        await service.setTarget(fan: fan.id, rpm: rpm)
        await service.waitForCommands()
        var sawActualResponse = false
        for _ in 0..<12 {
            try? await Task.sleep(for: .seconds(1))
            await service.refresh()
            let value = await service.snapshot()
            printSnapshot(value, stage: "manual-observation")
            if let actual = value.telemetry.fans.first(where: { $0.id == fan.id })?.actualRPM,
               abs(actual - rpm) <= max(300, rpm / 5), value.mode == .manual {
                sawActualResponse = true
            }
            if value.mode != .manual { break }
        }
        await service.restoreSystem()
        await service.waitForCommands()
        let restored = await service.snapshot()
        printSnapshot(restored, stage: "system-restored")
        await service.shutdown()
        return sawActualResponse && restored.mode == .system ? 0 : 6
    }

    private static func printSnapshot(_ snapshot: FanSnapshot, stage: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snapshot), let text = String(data: data, encoding: .utf8) {
            print("\(stage): \(text)")
            fflush(stdout)
        }
    }
}
