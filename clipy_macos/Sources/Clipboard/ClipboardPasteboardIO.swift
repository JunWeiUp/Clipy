import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Foundation

/// Pasteboard serialization, simulated paste dispatch, HTML/file-URL parsing,
/// and canonical content hashing extracted from `ClipboardManager`.
extension ClipboardManager {
    func writeToPasteboard(_ item: HistoryItem, textPath: String? = nil) {
        if ClipyProcessRole.isUIWorker { workerWriteToPasteboard(item, textPath: textPath); return }
        let store = HistoryMediaStore.shared
        pasteboard.clearContents()
        switch item {
        case .text:
            if let text = plainText(for: item, textPath: textPath) {
                pasteboard.setString(text, forType: .string)
            }
        case .image(let path):
            if let data = store.data(at: path) {
                // HistoryMediaStore persists images as PNG; declaring them
                // .tiff made receivers try (and fail) to decode PNG bytes as TIFF.
                pasteboard.setData(data, forType: .png)
            }
        case .rtf(let path):
            if let data = store.data(at: path) {
                pasteboard.setData(data, forType: .rtf)
            }
        case .pdf(let path):
            if let data = store.data(at: path) {
                pasteboard.setData(data, forType: .pdf)
            }
        case .html(let path):
            if let data = store.data(at: path) {
                pasteboard.setData(data, forType: .html)
                if let str = HistoryPreviewSupport.htmlString(from: data) {
                    pasteboard.setString(str, forType: .string)
                }
                let fileURLs = fileURLsFromHTMLData(data)
                if !fileURLs.isEmpty {
                    pasteboard.writeObjects(fileURLs as [NSURL])
                }
            }
        case .files(let urls):
            pasteboard.writeObjects(urls as [NSURL])
        }
        changeCount = pasteboard.changeCount
    }

    func writeFileNamesToPasteboard(_ urls: [URL]) {
        if ClipyProcessRole.isUIWorker { workerWriteFileNamesToPasteboard(urls); return }
        let text = urls.map(\.lastPathComponent).joined(separator: "\n")
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        changeCount = pasteboard.changeCount
    }

    func copyFileNamesToPasteboard(_ urls: [URL], simulatePaste: Bool = true) {
        writeFileNamesToPasteboard(urls)
        guard simulatePaste else { return }
        simulatePasteIfTrusted()
    }

    // Persisted text items contain only a preview; keep the original file
    // reference when copying a history entry from the menu.
    func copyToPasteboard(_ entry: HistoryEntry, simulatePaste: Bool = true) {
        copyToPasteboard(entry.item, textPath: entry.textPath, simulatePaste: simulatePaste)
    }

    func copyToPasteboard(_ item: HistoryItem, textPath: String? = nil, simulatePaste: Bool = true) {
        writeToPasteboard(item, textPath: textPath)
        if case .files = item { return }
        guard simulatePaste, itemSupportsAutoPaste(item) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.simulatePasteIfTrusted()
        }
    }

    func itemSupportsAutoPaste(_ item: HistoryItem) -> Bool {
        switch item {
        case .text, .html, .rtf:
            return true
        default:
            return false
        }
    }

    func simulatePasteIfTrusted() {
        if ClipyProcessRole.isUIWorker { _ = workerSimulatePaste(); return }
        startPasteUsageMonitoringIfNeeded()
        guard AccessibilityManager.ensureTrustedForPaste() else { return }
        paste()
    }

    /// A validated Smart Switch target receives one key pair addressed to its PID.
    /// Returning true confirms dispatch only, not insertion in the remote editor.
    func simulatePasteIfTrusted(to pid: pid_t) -> Bool {
        if ClipyProcessRole.isUIWorker { return workerSimulatePaste(to: pid) }
        guard AccessibilityManager.isTrusted,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false) else { return false }
        startPasteUsageMonitoringIfNeeded()
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    func paste() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKeyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true)
        vKeyDown?.flags = .maskCommand
        let vKeyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false)
        vKeyUp?.flags = .maskCommand
        vKeyDown?.post(tap: .cghidEventTap)
        vKeyUp?.post(tap: .cghidEventTap)
    }

    /// Resolves LAN-syncable plain text for text/HTML/RTF entries only.
    /// Switching on `item` first ensures screenshots, files, and PDFs never read
    /// unrelated pasteboard text (e.g., an excluded password manager secret).
    func plainTextForLANSync(
        from item: HistoryItem,
        pasteboardPlainText: String?
    ) -> (text: String, hash: String)? {
        switch item {
        case .image, .files, .pdf:
            return nil
        case .text(let str):
            guard let hash = contentHash(for: item) else { return nil }
            return (str, hash)
        case .html(let path):
            if let pasted = pasteboardPlainText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !pasted.isEmpty,
               let hash = contentHash(for: .text(pasted)) {
                return (pasted, hash)
            }
            guard let data = HistoryMediaStore.shared.data(at: path),
                  let html = HistoryPreviewSupport.htmlString(from: data) else { return nil }
            let plain = stripHTMLTags(html).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !plain.isEmpty, let hash = contentHash(for: .text(plain)) else { return nil }
            return (plain, hash)
        case .rtf(let path):
            if let pasted = pasteboardPlainText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !pasted.isEmpty,
               let hash = contentHash(for: .text(pasted)) {
                return (pasted, hash)
            }
            guard let data = HistoryMediaStore.shared.data(at: path) else { return nil }
            let rawText: String? = ClipyProcessRole.isResidentHost
                ? OCRSubprocess.extractDocumentText(data: data, kind: .rtfText)
                : NSAttributedString(rtf: data, documentAttributes: nil)?.string
            guard let plain = rawText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !plain.isEmpty, let hash = contentHash(for: .text(plain)) else { return nil }
            return (plain, hash)
        }
    }

    func stripHTMLTags(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    func contentHash(for item: HistoryItem) -> String? {
        switch item {
        case .text(let str):
            let normalized = str.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            guard let data = normalized.data(using: .utf8) else { return nil }
            return sha256Hex(data)
        case .image(let path), .rtf(let path), .pdf(let path), .html(let path):
            return HistoryMediaStore.shared.contentHash(forPath: path)
        case .files(let urls):
            let s = urls.map(\.absoluteString).joined(separator: "\n")
            guard let data = s.data(using: .utf8) else { return nil }
            return sha256Hex(data)
        }
    }

    func readFileURLsFromPasteboard() -> [URL]? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
        ]) as? [URL], !urls.isEmpty {
            return urls
        }

        let legacyType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        if let paths = pasteboard.propertyList(forType: legacyType) as? [String], !paths.isEmpty {
            return paths.map { URL(fileURLWithPath: $0) }
        }

        if let fileURLString = pasteboard.string(forType: .fileURL) {
            if let url = URL(string: fileURLString), url.isFileURL {
                return [url]
            }
            if fileURLString.hasPrefix("/") {
                return [URL(fileURLWithPath: fileURLString)]
            }
        }

        return nil
    }

    func fileURLsFromHTMLData(_ data: Data) -> [URL] {
        guard let html = HistoryPreviewSupport.htmlString(from: data) else { return [] }
        return fileURLsFromHTML(html)
    }

    func fileURLsFromHTML(_ html: String) -> [URL] {
        guard let regex = try? NSRegularExpression(
            pattern: #"href=\"(file://[^\"]+)\""#,
            options: .caseInsensitive
        ) else { return [] }

        var urls: [URL] = []
        let range = NSRange(html.startIndex..., in: html)
        regex.enumerateMatches(in: html, options: [], range: range) { match, _, _ in
            guard let match, match.numberOfRanges > 1,
                  let urlRange = Range(match.range(at: 1), in: html) else { return }
            let urlString = String(html[urlRange])
            if let url = URL(string: urlString), url.isFileURL {
                urls.append(url)
            }
        }
        return urls
    }

    func revealInFinder(for entry: HistoryEntry) {
        guard let urls = entry.item.fileURLs else { return }
        FilePathDisplay.revealInFinder(urls: urls)
    }

    func sha256Hex(_ data: Data) -> String {
        let digest = CryptoKit.SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
