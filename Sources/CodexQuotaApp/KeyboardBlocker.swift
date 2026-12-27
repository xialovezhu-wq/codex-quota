// Adapted from OpenKeyboardCleanTool. See ThirdPartyLicenses/OpenKeyboardCleanTool-MIT.txt.
import AppKit
import CoreGraphics
import Foundation
import IOKit.hidsystem

final class KeyboardBlocker {
    enum StartError: LocalizedError {
        case eventTapUnavailable

        var errorDescription: String? {
            "macOS did not allow the keyboard event tap to start."
        }
    }

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    var isRunning: Bool {
        guard let eventTap else { return false }
        return CFMachPortIsValid(eventTap) && CGEvent.tapIsEnabled(tap: eventTap)
    }

    func start() throws {
        if isRunning { return }
        stop()
        // Use the earliest tap the current user's session permits, ahead of global shortcuts.
        func makeTap(at location: CGEventTapLocation) -> CFMachPort? {
            CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap,
                              eventsOfInterest: Self.eventMask, callback: keyboardEventCallback,
                              userInfo: Unmanaged.passUnretained(self).toOpaque())
        }
        guard let tap = makeTap(at: .cghidEventTap) ?? makeTap(at: .cgSessionEventTap) else {
            throw StartError.eventTapUnavailable
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            throw StartError.eventTapUnavailable
        }
        eventTap = tap
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        guard isRunning else {
            stop()
            throw StartError.eventTapUnavailable
        }
    }

    func stop() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if type == .tapDisabledByTimeout, let eventTap, CFMachPortIsValid(eventTap) {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        return Self.shouldBlock(type, event: event) ? nil : Unmanaged.passUnretained(event)
    }

    static func shouldBlock(_ type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            return true
        case systemDefinedEventType:
            // NX_SYSDEFINED also carries auxiliary mouse buttons. Keep the pointer usable.
            guard let subtype = NSEvent(cgEvent: event)?.subtype.rawValue else { return false }
            return subtype == NX_SUBTYPE_AUX_CONTROL_BUTTONS || subtype == NX_SUBTYPE_EJECT_KEY
        default:
            return false
        }
    }

    private static let eventMask: CGEventMask = [
        CGEventType.keyDown,
        .keyUp,
        .flagsChanged,
        systemDefinedEventType
    ].reduce(0) { mask, type in
        mask | (CGEventMask(1) << CGEventMask(type.rawValue))
    }

    // Quartz exposes NX_SYSDEFINED (media, brightness, and similar keys) as
    // event type 14, but CGEventType does not publish a named Swift constant.
    private static let systemDefinedEventType = CGEventType(rawValue: 14)!

    deinit {
        stop()
    }
}

private func keyboardEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }

    let blocker = Unmanaged<KeyboardBlocker>.fromOpaque(userInfo).takeUnretainedValue()
    return blocker.handle(type: type, event: event)
}
