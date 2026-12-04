import AppKit
import Foundation

/// Shared modal dialogs for explicit Send Text / Send File actions across
/// `DevicesView`, `MenuController`, and `UIWorkerClient`.
///
/// Keeping one owner guarantees identical behavior in both monolith/test mode
/// and the production `--clipy-ui-child` process (where `NSApp.delegate` is
/// `UIWorkerClient.AppDelegateBridge`, not `AppDelegate`).
enum DeviceSendDialogs {
    static func sendText(to peerId: String) {
        let deviceName = SyncManager.shared.availableDeviceEntries
            .first(where: { $0.peerId == peerId })?.displayName ?? peerId
        appLog("Send Text clicked for peer: \(peerId)")

        let alert = NSAlert()
        alert.messageText = L10n.format(.chooseTextToSend, deviceName)
        alert.informativeText = L10n.t(.sendTextHint)
        alert.addButton(withTitle: L10n.t(.send))
        alert.addButton(withTitle: L10n.t(.cancel))

        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        textField.stringValue = NSPasteboard.general.string(forType: .string) ?? ""
        textField.placeholderString = L10n.t(.enterTextToSend)
        textField.isEditable = true
        textField.isSelectable = true
        textField.isBezeled = true
        textField.bezelStyle = .roundedBezel
        textField.maximumNumberOfLines = 0
        textField.cell?.wraps = true
        textField.cell?.isScrollable = true
        alert.accessoryView = textField

        let response = AppWindowPresentation.runModal(alert)
        guard response == .alertFirstButtonReturn else { return }

        let content = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }

        let hash = ClipboardManager.shared.contentHashForPlainText(content) ?? UUID().uuidString
        SyncManager.shared.sendTextToPeer(content, hash: hash, peerId: peerId) { success in
            if !success {
                showSendFailedAlert()
            }
        }
    }

    static func sendFile(to peerId: String) {
        let deviceName = SyncManager.shared.availableDeviceEntries
            .first(where: { $0.peerId == peerId })?.displayName ?? peerId
        appLog("Send File clicked for peer: \(peerId)")

        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.message = L10n.format(.chooseFileToSend, deviceName)
        openPanel.prompt = L10n.t(.send)

        let response = AppWindowPresentation.runModal(openPanel)
        if response == .OK, let url = openPanel.url {
            appLog("Selected file: \(url.lastPathComponent), sending...")
            SyncManager.shared.sendFileToPeer(at: url, peerId: peerId) { success, error in
                if !success {
                    showSendFailedAlert(detail: error.map { _ in L10n.t(.folderSendPreparationFailed) })
                }
            }
        }
    }

    static func showSendFailedAlert(detail: String? = nil) {
        let alert = NSAlert()
        alert.messageText = detail ?? L10n.t(.sendFailed)
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.t(.ok))
        AppWindowPresentation.runModal(alert)
    }
}
