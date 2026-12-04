import AppKit
import Foundation

/// UI-worker proxy helpers for `ClipboardManager`.
///
/// In `--clipy-ui-child`, read operations query the WAL SQLite database directly
/// (read-only), while clipboard writes, simulated pastes, history mutations, and
/// screenshot ingestion forward to the Resident Host so there is a single
/// authoritative pasteboard observer and database writer.
extension ClipboardManager {
    func handleWorkerHistoryChanged() {
        reloadLoadedSummaries()
        notifyHistoryChanged()
    }

    func applyWorkerReencryptionState(_ active: Bool) {
        setWorkerReencryptingFlag(active)
    }

    func workerRefreshPasteboard() {
        _ = UIWorkerClient.shared.requestSync(.clipboardRefreshPasteboard)
        reloadLoadedSummaries()
    }

    func workerWriteToPasteboard(_ item: HistoryItem, textPath: String?) {
        _ = UIWorkerClient.shared.requestSync(.clipboardWrite(item: item, textPath: textPath))
    }

    func workerWritePlainTextToPasteboard(_ item: HistoryItem, textPath: String?) {
        _ = UIWorkerClient.shared.requestSync(.clipboardWritePlainText(item: item, textPath: textPath), timeout: 10.0)
    }

    func workerWriteFileNamesToPasteboard(_ urls: [URL]) {
        _ = UIWorkerClient.shared.requestSync(.clipboardWriteFileNames(urls: urls.map(\.path)))
    }

    func workerSimulatePaste(to pid: pid_t? = nil) -> Bool {
        let resp = UIWorkerClient.shared.requestSync(.clipboardSimulatePaste(targetPID: pid))
        if resp?.accessibilityRequired == true {
            _ = AccessibilityManager.ensureTrustedForPaste()
            return false
        }
        return resp?.ok ?? false
    }

    func workerMoveHistoryEntryToFront(_ entry: HistoryEntry) {
        _ = UIWorkerClient.shared.requestSync(.clipboardMoveToFront(entry: entry))
        reloadLoadedSummaries()
    }

    func workerTogglePin(for entry: HistoryEntry) {
        _ = UIWorkerClient.shared.requestSync(.clipboardTogglePin(entry: entry))
        reloadLoadedSummaries()
    }

    func workerRemoveHistoryEntry(_ entry: HistoryEntry) {
        _ = UIWorkerClient.shared.requestSync(.clipboardRemoveEntries(entries: [entry]))
        reloadLoadedSummaries()
    }

    func workerRemoveHistoryEntries(_ entries: [HistoryEntry]) -> [HistoryEntry] {
        let removed = UIWorkerClient.shared.requestSync(.clipboardRemoveEntries(entries: entries))?.removedEntries ?? []
        reloadLoadedSummaries()
        return removed
    }

    func workerRestoreHistoryEntries(_ entries: [HistoryEntry]) {
        _ = UIWorkerClient.shared.requestSync(.clipboardRestoreEntries(entries: entries))
        reloadLoadedSummaries()
    }

    func workerClearHistory() {
        _ = UIWorkerClient.shared.requestSync(.clipboardClearHistory)
        reloadLoadedSummaries()
    }

    func workerApplyHistoryLimit() {
        let limit = PreferencesManager.shared.historyLimit
        let retentionDays = PreferencesManager.shared.historyRetentionDays
        UserDefaults.standard.synchronize()
        _ = UIWorkerClient.shared.requestSync(.clipboardApplyLimit(limit: limit, retentionDays: retentionDays))
        reloadLoadedSummaries()
    }

    func workerSetHistoryEncryptionEnabled(_ enabled: Bool, completion: ((Bool) -> Void)?) -> Bool {
        guard !isReencryptingHistory else {
            completion?(false)
            return false
        }
        setWorkerReencryptingFlag(true)
        UIWorkerClient.shared.beginAsyncWork()
        UIWorkerClient.shared.requestAsync(.clipboardSetEncryption(enabled: enabled), timeout: 300.0) { [weak self] resp in
            UIWorkerClient.shared.endAsyncWork()
            DispatchQueue.main.async {
                UserDefaults.standard.synchronize()
                self?.setWorkerReencryptingFlag(false)
                completion?(resp?.ok ?? false)
            }
        }
        return true
    }

    func workerIngestCapturedImage(_ pngData: Data, copyToPasteboard: Bool) {
        workerIngestCapturedImageAsync(pngData, copyToPasteboard: copyToPasteboard, completion: nil)
    }

    func workerIngestCapturedImageAsync(
        _ pngData: Data,
        copyToPasteboard: Bool,
        completion: (() -> Void)?
    ) {
        UIWorkerClient.shared.beginAsyncWork()
        DispatchQueue.global(qos: .userInitiated).async {
            guard let stageDir = UIWorkerIPC.captureStagingDirectory() else {
                appLog("UIWorker: failed to create private capture staging directory", level: .warning)
                UIWorkerClient.shared.endAsyncWork()
                completion?()
                return
            }
            let tempFile = stageDir.appendingPathComponent("\(UIWorkerIPC.captureStagePrefix)\(UUID().uuidString).png")
            guard FileManager.default.createFile(
                atPath: tempFile.path,
                contents: pngData,
                attributes: [.posixPermissions: 0o600]
            ) else {
                appLog("UIWorker: failed to stage captured image for host ingest", level: .warning)
                UIWorkerClient.shared.endAsyncWork()
                completion?()
                return
            }
            UIWorkerClient.shared.requestAsync(
                .clipboardIngestCapturedImage(filePath: tempFile.path, copyToPasteboard: copyToPasteboard),
                timeout: 30.0
            ) { response in
                if response == nil {
                    try? FileManager.default.removeItem(at: tempFile)
                }
                UIWorkerClient.shared.endAsyncWork()
                completion?()
            }
        }
    }
}
