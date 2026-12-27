import AppKit
import SwiftUI
import CodexQuotaCore

@MainActor
final class OverlayPanelController: NSObject, NSWindowDelegate {
    private let panel: QuietPanel
    private let contextMenuController: QuotaMenuController
    private let stateStore: WindowStateStore
    private let state: QuotaAppState
    private var fanPanel: QuietPanel?
    private var budgetPanel: NSPanel?
    private var fanHosting: NSHostingController<FanControlView>?

    init(state: QuotaAppState, stateStore: WindowStateStore = WindowStateStore()) {
        self.stateStore = stateStore
        self.state = state
        contextMenuController = QuotaMenuController(state: state, placement: .overlay)
        let frame = stateStore.restoreFrame()
        let targetScreen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) }
        panel = QuietPanel(
            contentRect: frame,
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            screen: targetScreen
        )
        super.init()

        panel.title = "Codex Quota"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.minSize = WindowStateStore.minimumSize
        panel.maxSize = WindowStateStore.maximumSize
        panel.contentAspectRatio = WindowStateStore.baseSize
        // With a locked aspect ratio AppKit resizes by content size, so bound that too (content == frame here).
        panel.contentMinSize = WindowStateStore.minimumSize
        panel.contentMaxSize = WindowStateStore.maximumSize
        panel.level = state.isAlwaysOnTop ? .floating : .normal

        var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        if #available(macOS 26.0, *) {
            behavior.insert(.canJoinAllApplications)
        }
        panel.collectionBehavior = behavior
        let hostingView = OverlayHostingView(
            rootView: QuotaView()
                .environmentObject(state)
                .ignoresSafeArea()
        )
        // The panel's size is the user's (drag to resize, clamped by min/max); never let SwiftUI's
        // ideal content size resize the window.
        hostingView.sizingOptions = []
        hostingView.menu = contextMenuController.menu
        panel.contentView = hostingView
        setLocked(state.isLocked)
        // AppKit may constrain/offset the initial content rect to its default screen.
        // Reapply the global frame after content/size setup, before showing or persisting it.
        panel.setFrame(frame, display: false)
        panel.delegate = self
    }

    #if DEBUG
    var qaFrame: NSRect { panel.frame }
    var qaIsVisible: Bool { panel.isVisible }
    var qaIgnoresMouseEvents: Bool { panel.ignoresMouseEvents }
    var qaFanPanelIgnoresMouseEvents: Bool? { fanPanel?.ignoresMouseEvents }
    var qaFanPanelFrame: NSRect? { fanPanel?.frame }
    #endif

    var mainWindowVisible:Bool {panel.isVisible}
    func show() {
        if !state.padOnly{panel.orderFrontRegardless()}
    }
    func usePad(_ only:Bool){
        if only{panel.orderOut(nil);fanPanel?.orderOut(nil)}
        else{show()}
    }

    func editAPIBudget() {
        if let budgetPanel, budgetPanel.isVisible { budgetPanel.makeKeyAndOrderFront(nil); return }
        guard let screen = panel.screen else { return }
        let size = NSSize(width: 302, height: 140)
        let editor = NSPanel(contentRect: .init(origin: .zero, size: size), styleMask: [.titled, .closable, .nonactivatingPanel],
                             backing: .buffered, defer: false, screen: screen)
        editor.title = "Daily API Budget"
        editor.isReleasedWhenClosed = false
        editor.level = panel.level
        editor.collectionBehavior = panel.collectionBehavior
        editor.becomesKeyOnlyIfNeeded = false
        budgetPanel = editor
        let view = APIBudgetEditor(initial: state.dailyAPIBudget, save: { [weak state] text in
            state?.saveAPIBudget(text) == true
        }, dismiss: { [weak self, weak editor] in
            guard let self, let editor else { return }
            self.panel.removeChildWindow(editor)
            editor.close()
            self.budgetPanel = nil
        })
        editor.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let visible = screen.visibleFrame
        let x = min(max(visible.minX, panel.frame.minX), visible.maxX - editor.frame.width)
        let y = min(max(visible.minY, panel.frame.minY - editor.frame.height - 6), visible.maxY - editor.frame.height)
        editor.setFrameOrigin(.init(x: x, y: y))
        panel.addChildWindow(editor, ordered: .above)
        editor.makeKeyAndOrderFront(nil)
    }

    func setLocked(_ locked: Bool) {
        panel.ignoresMouseEvents = locked
        panel.isMovable = !locked
    }

    func setAlwaysOnTop(_ enabled: Bool) {
        panel.level = enabled ? .floating : .normal
        fanPanel?.level = panel.level
        if !state.padOnly {panel.orderFrontRegardless()}
    }

    func resetPosition() {
        stateStore.reset()
        panel.setFrame(stateStore.defaultFrame(), display: true, animate: false)
        saveFrame()
        positionFanPanel()
    }

    func clampToVisibleScreens() {
        let frame = stateStore.clampToVisibleScreens(panel.frame)
        panel.setFrame(frame, display: true, animate: false)
        saveFrame()
    }

    func windowDidMove(_ notification: Notification) {
        saveFrame()
        positionFanPanel()
    }

    func windowDidResize(_ notification: Notification) {
        saveFrame()
        positionFanPanel()
    }

    func showFanPanel(_ visible: Bool, orderFront: Bool = true) {
        guard visible else {
            if let fanPanel { panel.removeChildWindow(fanPanel); fanPanel.orderOut(nil) }
            return
        }
        if fanPanel == nil {
            let control = QuietPanel(contentRect: .zero,
                                     styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            control.title = "Codex Quota · Fan Controls"
            control.isOpaque = false
            control.appearance = NSAppearance(named: .darkAqua)
            control.backgroundColor = .clear
            control.hasShadow = true
            control.hidesOnDeactivate = false
            control.isReleasedWhenClosed = false
            control.isMovableByWindowBackground = false
            control.ignoresMouseEvents = false
            control.collectionBehavior = panel.collectionBehavior
            let hosting = NSHostingController(rootView: FanControlView(fans: state.fans, opacity: state.opacity) { [weak state] in
                state?.showFanPanel(false)
            })
            hosting.sizingOptions = []
            control.contentView = hosting.view
            fanHosting = hosting
            fanPanel = control
        }
        fanPanel?.level = panel.level
        positionFanPanel()
        if orderFront, let fanPanel {
            panel.addChildWindow(fanPanel, ordered: .above)
            fanPanel.orderFrontRegardless()
        }
    }

    func updateFanPanelLayout() { positionFanPanel() }

    private func positionFanPanel() {
        guard let fanPanel else { return }
        let screen = panel.screen ?? NSScreen.screens.first { $0.frame.contains(panel.frame.origin) }
        guard let visible = screen?.visibleFrame else { return }
        let width = min(320, visible.width)
        // The upstream-style control card changes height between manual, automatic
        // and system. Measure the actual native content instead of guessing by fan count.
        let host = fanPanel.contentView
        host?.setFrameSize(NSSize(width: width, height: max(1, fanPanel.frame.height)))
        host?.layoutSubtreeIfNeeded()
        let measured = fanHosting?.sizeThatFits(in: NSSize(width: width, height: 10_000)).height ?? 560
        let size = NSSize(width: width, height: min(visible.height, max(240, ceil(measured))))
        // Prefer below; stay attached and inside the overlay's existing physical screen.
        var frame = NSRect(x: panel.frame.minX, y: panel.frame.minY - size.height - 8, width: size.width, height: size.height)
        if frame.minY < visible.minY {
            frame.origin = NSPoint(x: panel.frame.maxX + 8, y: panel.frame.maxY - size.height)
            if frame.maxX > visible.maxX { frame.origin.x = panel.frame.minX - size.width - 8 }
        }
        frame.origin.x = min(max(visible.minX, frame.minX), visible.maxX - size.width)
        frame.origin.y = min(max(visible.minY, frame.minY), visible.maxY - size.height)
        fanPanel.setFrame(frame, display: false)
    }

    private func saveFrame() {
        stateStore.save(frame: panel.frame, screen: panel.screen)
    }
}

private final class OverlayHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { menu }
}

private final class QuietPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct APIBudgetEditor: View {
    @State private var amount: String
    @State private var invalid = false
    @FocusState private var focused: Bool
    let save: (String) -> Bool
    let dismiss: () -> Void

    init(initial: Double?, save: @escaping (String) -> Bool, dismiss: @escaping () -> Void) {
        _amount = State(initialValue: initial.map { String(format: "%.2f", $0) } ?? "")
        self.save = save; self.dismiss = dismiss
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Daily limit in CNY").font(.headline)
            TextField("Leave blank to clear the limit", text: $amount).focused($focused)
                .accessibilityLabel("Daily API budget")
            Text(invalid ? "Enter a nonnegative amount with up to two decimal places." : "API only. Resets at midnight Beijing time.")
                .font(.caption).foregroundStyle(invalid ? Color.red : .secondary)
            HStack { Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button("Save") { if save(amount) { dismiss() } else { invalid = true } }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(14).onAppear { focused = true }
    }
}
