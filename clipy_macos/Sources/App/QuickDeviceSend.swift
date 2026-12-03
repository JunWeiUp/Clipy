import AppKit
import Foundation

extension Notification.Name {
    static let lastSentDeviceDidChange = Notification.Name("lastSentDeviceDidChange")
}

/// 最近一次主动发送过内容的对端设备，用于片段快捷悬浮窗的一键直发按钮。
struct LastSentDevice: Codable, Equatable {
    var peerId: String
    var displayName: String
}

/// 最近发送设备持久化存储（UserDefaults）；从未发送过任何设备时返回 nil。
enum LastSentDeviceStore {
    static let defaultsKey = "lastSentDevice"

    static func load(from defaults: UserDefaults = .standard) -> LastSentDevice? {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(LastSentDevice.self, from: data),
              !decoded.peerId.isEmpty else {
            return nil
        }
        let name = decoded.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return LastSentDevice(peerId: decoded.peerId, displayName: name.isEmpty ? decoded.peerId : name)
    }

    static func save(_ device: LastSentDevice?, to defaults: UserDefaults = .standard) {
        guard let device, !device.peerId.isEmpty else {
            defaults.removeObject(forKey: defaultsKey)
            return
        }
        let trimmed = device.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = LastSentDevice(peerId: device.peerId, displayName: trimmed.isEmpty ? device.peerId : trimmed)
        if let data = try? JSONEncoder().encode(normalized) {
            defaults.set(data, forKey: defaultsKey)
        }
    }
}

/// 当前系统剪贴板可用于一键直发的内容（文件优先于纯文本，避免 Finder 复制文件时误发文件名）。
enum QuickClipboardSendPayload: Equatable {
    case files([URL])
    case text(String)

    static func read(from pasteboard: NSPasteboard = .general) -> QuickClipboardSendPayload? {
        let existingFiles = readFileURLs(from: pasteboard).filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        if !existingFiles.isEmpty {
            return .files(existingFiles)
        }
        if let text = pasteboard.string(forType: .string),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(text)
        }
        return nil
    }

    func summary(chinese: Bool) -> String {
        switch self {
        case .files(let urls):
            let first = urls.first?.lastPathComponent ?? ""
            if urls.count <= 1 {
                return chinese ? "剪贴板文件 · \(first)" : "Clipboard file · \(first)"
            }
            return chinese
                ? "剪贴板文件 · \(first) 等 \(urls.count) 项"
                : "Clipboard files · \(first) +\(urls.count - 1)"
        case .text(let value):
            let compact = value
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            let preview = compact.count > 24 ? String(compact.prefix(24)) + "…" : compact
            return chinese ? "剪贴板文本 · \(preview)" : "Clipboard text · \(preview)"
        }
    }

    private static func readFileURLs(from pasteboard: NSPasteboard) -> [URL] {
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
        return []
    }
}

enum QuickDeviceSendError: Error, Equatable {
    case emptyClipboard
    case sendFailed
    case folderPreparationFailed
}

enum QuickDeviceSender {
    /// 返回最近发送过的设备（若在线列表中有最新名称则实时刷新）；从未发送过返回 nil。
    static func resolvedLastSentDevice(
        stored: LastSentDevice? = PreferencesManager.shared.lastSentDevice,
        available: [DeviceEntry] = SyncManager.shared.availableDeviceEntries
    ) -> LastSentDevice? {
        guard let stored, !stored.peerId.isEmpty else { return nil }
        if let live = available.first(where: { $0.peerId == stored.peerId }) {
            return LastSentDevice(peerId: stored.peerId, displayName: live.displayName)
        }
        return stored
    }

    /// 按当前剪贴板内容自动发送文本或文件到目标设备。
    static func sendCurrentClipboard(
        to device: LastSentDevice,
        pasteboard: NSPasteboard = .general,
        completion: @escaping (Result<QuickClipboardSendPayload, QuickDeviceSendError>) -> Void
    ) {
        guard let payload = QuickClipboardSendPayload.read(from: pasteboard) else {
            DispatchQueue.main.async { completion(.failure(.emptyClipboard)) }
            return
        }
        switch payload {
        case .text(let content):
            let hash = ClipboardManager.shared.contentHashForPlainText(content) ?? UUID().uuidString
            SyncManager.shared.sendTextToPeer(content, hash: hash, peerId: device.peerId) { success in
                DispatchQueue.main.async {
                    completion(success ? .success(payload) : .failure(.sendFailed))
                }
            }
        case .files(let urls):
            var remaining = urls.count
            var failed = false
            var folderPrepError = false
            for url in urls {
                SyncManager.shared.sendFileToPeer(at: url, peerId: device.peerId) { success, error in
                    remaining -= 1
                    if !success {
                        failed = true
                        if error != nil { folderPrepError = true }
                    }
                    if remaining == 0 {
                        if !failed {
                            completion(.success(payload))
                        } else {
                            completion(.failure(folderPrepError ? .folderPreparationFailed : .sendFailed))
                        }
                    }
                }
            }
        }
    }
}
