import AppKit

enum ScreenshotGlobalHotKeyManager {
    private static let hotKeyID: UInt32 = 0x5343_524E // 'SCRN'

    static func register() {
        if ClipyProcessRole.isUIWorker {
            UserDefaults.standard.synchronize()
            _ = UIWorkerClient.shared.requestSync(.reloadGlobalHotKeys)
            return
        }
        guard PreferencesManager.shared.isScreenshotShortcutEnabled,
              let combo = PreferencesManager.shared.screenshotShortcut else {
            HotKeyManager.shared.unregister(id: hotKeyID)
            return
        }

        HotKeyManager.shared.register(keyCode: combo.keyCode, modifiers: combo.modifierFlags, id: hotKeyID) {
            DispatchQueue.main.async {
                if ClipyProcessRole.isResidentHost {
                    let modeName: String
                    switch PreferencesManager.shared.screenshotDefaultMode {
                    case .region: modeName = "region"
                    case .window: modeName = "window"
                    case .fullscreen: modeName = "fullscreen"
                    }
                    let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    UIWorkerHost.shared.startCapture(mode: modeName, fromMenu: false, previousAppPID: frontPID)
                    return
                }
                Task { @MainActor in
                    let mode: ScreenshotSessionCoordinator.Mode
                    switch PreferencesManager.shared.screenshotDefaultMode {
                    case .region: mode = .region
                    case .window: mode = .window
                    case .fullscreen: mode = .fullscreen
                    }
                    ScreenshotSessionCoordinator.shared.startCapture(mode: mode)
                }
            }
        }
    }
}
