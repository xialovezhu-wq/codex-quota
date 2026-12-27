import AppKit
import ApplicationServices
import Carbon
import Combine

@MainActor
final class KeyboardCleaningController: ObservableObject {
    enum Status {
        case idle, cleaning, permissionRequired, secureInput, unavailable

        var title: String {
            switch self {
            case .idle: "Clean keys"
            case .cleaning: "Resume"
            case .permissionRequired: "Allow access"
            case .secureInput: "Secure input"
            case .unavailable: "Retry"
            }
        }

        var help: String {
            switch self {
            case .idle: "Temporarily pause typing. The mouse and trackpad remain available. Click again to finish."
            case .cleaning: "Typing is paused. Click to resume. Avoid the power and Touch ID buttons."
            case .permissionRequired:
                if #available(macOS 27, *) {
                    "Enable Codex Quota under Device Control & Data Access in System Settings, then try again."
                } else {
                    "Allow Codex Quota under Privacy & Security → Accessibility, then try again."
                }
            case .secureInput: "The keyboard is still active. Leave secure input and try again."
            case .unavailable: "The keyboard is still active. Check device control access for Codex Quota."
            }
        }
    }

    @Published private(set) var status = Status.idle
    private let blocker = KeyboardBlocker()
    private var healthCheck: Task<Void, Never>?

    func toggle() {
        if status == .cleaning { stop(); return }
        guard AXIsProcessTrusted() else {
            let alreadyPrompted = status == .permissionRequired
            status = .permissionRequired
            if alreadyPrompted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            } else {
                // The system dialog must be attributed to this signed app and follow a user action.
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            return
        }
        guard !IsSecureEventInputEnabled() else { status = .secureInput; return }
        do {
            try blocker.start()
            status = .cleaning
            // Secure Input can start after the click, and macOS can invalidate a live tap.
            // Only poll during a cleaning session. A lost tap must not leave a locked indicator.
            healthCheck = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard let self else { return }
                    if IsSecureEventInputEnabled() { self.stop(showing: .secureInput); return }
                    if !self.blocker.isRunning { self.stop(showing: .unavailable); return }
                }
            }
        } catch {
            stop(showing: .unavailable)
        }
    }

    func stop() { stop(showing: .idle) }

    private func stop(showing result: Status) {
        healthCheck?.cancel()
        healthCheck = nil
        blocker.stop()
        if status != result { status = result }
    }

    deinit { healthCheck?.cancel() }
}
