import AppKit

/// Unified foreground activation and window ordering for this LSUIElement (.accessory) app.
///
/// On macOS 14+, `NSApp.activate(ignoringOtherApps: true)` is deprecated and cooperative
/// activation can ignore or delay activation requests originating outside an active click
/// (e.g. after dismissing a `.nonactivatingPanel`, from `NSMenu.popUp`, or from a Carbon
/// global hotkey). Combining activation with `deminiaturize`, `.moveToActiveSpace`,
/// `orderFrontRegardless()`, and a bounded re-assertion guarantees the target window rises
/// above other applications and becomes visible to the user.
enum AppWindowPresentation {
    private static var presentationGeneration: UInt64 = 0

    /// Requests foreground activation for Clipy.
    static func activateApplication() {
        #if CLIPY_CORE_TESTS
        if ProcessInfo.processInfo.environment["CLIPY_WINDOW_SNAPSHOT_DIR"] != nil { return }
        #endif
        guard let app = NSApp else { return }
        if #available(macOS 14.0, *) {
            app.activate()
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        app.activate(ignoringOtherApps: true)
    }

    /// Configures Space behavior, un-minimizes if needed, activates Clipy, and orders
    /// `window` above all other applications' normal windows.
    static func bringToFront(_ window: NSWindow) {
        if !window.collectionBehavior.contains(.canJoinAllSpaces) {
            window.collectionBehavior.insert(.moveToActiveSpace)
        }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }

        presentationGeneration &+= 1
        let ticket = presentationGeneration

        activateApplication()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        #if CLIPY_CORE_TESTS
        if ProcessInfo.processInfo.environment["CLIPY_WINDOW_SNAPSHOT_DIR"] != nil { return }
        #endif

        // Re-assert once on the next turn and after brief menu/panel teardown if
        // WindowServer restored another application's z-order asynchronously.
        for delay in [0.0, 0.06] {
            let work = { [weak window] in
                guard ticket == presentationGeneration, let window, window.isVisible else { return }
                if NSApp?.isActive != true || !window.isKeyWindow {
                    activateApplication()
                    window.makeKeyAndOrderFront(nil)
                    window.orderFrontRegardless()
                }
            }
            if delay == 0 {
                DispatchQueue.main.async(execute: work)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    /// Orders a non-activating floating panel above other applications without activating Clipy,
    /// preserving the caller application as the auto-paste target.
    static func bringNonActivatingPanelToFront(_ panel: NSPanel) {
        panel.makeKey()
        panel.orderFrontRegardless()
    }

    /// Activates Clipy and runs a standalone modal alert above other applications.
    @discardableResult
    static func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        activateApplication()
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak alert] in
            guard let alert else { return }
            activateApplication()
            alert.window.makeKeyAndOrderFront(nil)
            alert.window.orderFrontRegardless()
        }
        return alert.runModal()
    }

    /// Activates Clipy and runs an NSOpenPanel / NSSavePanel above other applications.
    @discardableResult
    static func runModal(_ panel: NSSavePanel) -> NSApplication.ModalResponse {
        if !panel.collectionBehavior.contains(.canJoinAllSpaces) {
            panel.collectionBehavior.insert(.moveToActiveSpace)
        }
        activateApplication()
        panel.orderFrontRegardless()
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak panel] in
            guard let panel else { return }
            activateApplication()
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
        }
        return panel.runModal()
    }
}
