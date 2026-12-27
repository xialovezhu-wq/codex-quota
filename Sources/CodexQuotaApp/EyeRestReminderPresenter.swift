@preconcurrency import AppKit
@preconcurrency import UserNotifications
import Foundation

@MainActor
final class EyeRestReminderPresenter: NSObject, UNUserNotificationCenterDelegate {
    private static let notificationIdentifier = "eye-rest-prompt"
    private static let pricingIdentifier = "codex-quota-price-sync"
    private var priceNoticeTask: Task<Void, Never>?
    private var notificationCenter: UNUserNotificationCenter?
    private var activeSound: NSSound?
    private var soundTask: Task<Void, Never>?
    private var reminderTask: Task<Void, Never>?

    func prepareAuthorization() {
        guard let notificationCenter = configuredNotificationCenter() else { return }
        Task { [notificationCenter] in
            let settings = await notificationCenter.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { return }
            _ = try? await notificationCenter.requestAuthorization(options: [.alert])
        }
    }

    func presentAutomaticRestPrompt() {
        playRepeatedSound(named: "Tink", volume: 0.75)
        announce(title: "20 minutes are up. Look away.", text: "Tap Look Away on Handside or press ⌃⌥R to start the 20-second break.")
    }

    func clearPrompt() {
        soundTask?.cancel()
        activeSound?.stop()
        reminderTask?.cancel()
        notificationCenter?.removeDeliveredNotifications(withIdentifiers: [Self.notificationIdentifier])
    }

    private func announce(title: String, text: String) {
        reminderTask?.cancel()

        guard let notificationCenter = configuredNotificationCenter() else { return }
        reminderTask = Task { [notificationCenter] in
            let settings = await notificationCenter.notificationSettings()
            guard !Task.isCancelled, settings.authorizationStatus == .authorized
                    || settings.authorizationStatus == .provisional
            else {
                return
            }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = text
            content.sound = nil

            notificationCenter.removeDeliveredNotifications(
                withIdentifiers: [Self.notificationIdentifier]
            )
            let request = UNNotificationRequest(
                identifier: Self.notificationIdentifier,
                content: content,
                trigger: nil
            )
            try? await notificationCenter.add(request)
        }
    }

    func presentRestFinished() {
        playRepeatedSound(named: "Pop", volume: 0.75)
        announce(title: "Your 20-second break is over", text: "Return to your task. The next eye timer has started.")
    }

    /// Use the same native notification delegate as the reminder, without playing its
    /// sounds, asking for permissions, or clearing any unrelated notifications.
    func updatePriceNotice(_ message: String?) {
        priceNoticeTask?.cancel()
        guard let center = configuredNotificationCenter() else { return }
        let identifier = Self.pricingIdentifier
        guard let message else {
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
            return
        }
        priceNoticeTask = Task { [center] in
            let settings = await center.notificationSettings()
            guard !Task.isCancelled, settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "Check OpenAI price updates"
            content.body = message
            content.sound = nil
            try? await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
            if Task.isCancelled { center.removeDeliveredNotifications(withIdentifiers: [identifier]) }
        }
    }

    private func playRepeatedSound(named name: String, volume: Float) {
        soundTask?.cancel()
        soundTask = Task { @MainActor [weak self] in
            for index in 0 ..< 3 {
                guard !Task.isCancelled, let self else { return }
                self.playSound(named: name, volume: volume)
                if index < 2 {
                    try? await Task.sleep(for: .milliseconds(750))
                }
            }
        }
    }

    private func playSound(named name: String, volume: Float) {
        guard let sound = NSSound(named: NSSound.Name(name)) else { return }
        activeSound?.stop()
        sound.volume = volume
        activeSound = sound
        sound.play()
    }

    private func configuredNotificationCenter() -> UNUserNotificationCenter? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        if let notificationCenter { return notificationCenter }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        notificationCenter = center
        return center
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
