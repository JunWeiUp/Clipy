import AppKit

extension Notification.Name {
    static let globalHotKeysShouldRegister = Notification.Name("globalHotKeysShouldRegister")
}

enum SearchGlobalHotKeyManager {
    private static let hotKeyID: UInt32 = 0x5345_4152 // 'SEAR'

    static func register() {
        if ClipyProcessRole.isUIWorker {
            UserDefaults.standard.synchronize()
            _ = UIWorkerClient.shared.requestSync(.reloadGlobalHotKeys)
            return
        }
        guard PreferencesManager.shared.isSearchGlobalShortcutEnabled,
              let combo = PreferencesManager.shared.searchHistoryShortcut else {
            HotKeyManager.shared.unregister(id: hotKeyID)
            return
        }

        HotKeyManager.shared.register(keyCode: combo.keyCode, modifiers: combo.modifierFlags, id: hotKeyID) {
            DispatchQueue.main.async {
                if ClipyProcessRole.isResidentHost {
                    UIWorkerHost.shared.showMainWindow(section: MainWindowSection.history.rawValue)
                } else {
                    MainWindow.shared.show(.history)
                }
            }
        }
    }
}
