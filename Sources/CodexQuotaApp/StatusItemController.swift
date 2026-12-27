import AppKit

/// Menu bar icon: the one control that still works while the overlay is locked (click-through).
/// Clicking it opens the same menu as the overlay's right-click menu, with unlock first.
@MainActor
final class StatusItemController: NSObject {
    private let statusItem: NSStatusItem
    private let menuController: QuotaMenuController
    private var locked = false
    private var priceWarning: String?

    init(state: QuotaAppState) {
        menuController = QuotaMenuController(state: state, placement: .menuBar)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        statusItem.menu = menuController.menu
        priceWarning = state.priceSyncReport?.warning
        setLocked(state.isLocked)
    }

    func setLocked(_ locked: Bool) {
        self.locked = locked
        updateButton()
    }

    func setPriceWarning(_ message: String?) {
        priceWarning = message
        updateButton()
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        if let priceWarning {
            button.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Price sync failed") ?? Self.quotaIcon
            button.toolTip = "Codex Quota · \(priceWarning)"
            button.setAccessibilityLabel("Codex Quota, price sync failed" + (locked ? ", panel locked" : ""))
            return
        }
        button.image = locked ? Self.lockedIcon : Self.quotaIcon
        button.toolTip = locked ? "Codex Quota (locked, click to unlock)" : "Codex Quota"
        button.setAccessibilityLabel(locked ? "Codex Quota, panel locked" : "Codex Quota")
    }

    /// A small remaining-quota bar, echoing the app icon; template so it follows the menu bar's color.
    static let quotaIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let track = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 5.25, width: 15, height: 7.5), xRadius: 3.75, yRadius: 3.75)
            track.lineWidth = 1.4
            track.stroke()
            NSBezierPath(roundedRect: NSRect(x: 3.6, y: 7.35, width: 7.2, height: 3.3), xRadius: 1.65, yRadius: 1.65).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    static let lockedIcon: NSImage = {
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Locked")?
            .withSymbolConfiguration(configuration) ?? quotaIcon
        image.isTemplate = true
        return image
    }()
}
