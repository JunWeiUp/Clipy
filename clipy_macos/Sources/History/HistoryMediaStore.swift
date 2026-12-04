import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum HistoryMediaKind: String {
    case image
    case rtf
    case pdf
    case html

    var fileExtension: String { rawValue == "image" ? "png" : rawValue }
}

struct StoredTextReference {
    let path: String
    let preview: String
}

final class HistoryMediaStore {
    static let shared = HistoryMediaStore()

    static let textPreviewLength = 200

    let imagesDirectory: URL
    let richTextDirectory: URL
    let documentsDirectory: URL
    let textDirectory: URL

    private let fileManager = FileManager.default
    private var legacyMigrationNeeded = false

    private init() {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClipyClone", isDirectory: true)
        imagesDirectory = appSupport.appendingPathComponent("images", isDirectory: true)
        richTextDirectory = appSupport.appendingPathComponent("rich_text", isDirectory: true)
        documentsDirectory = appSupport.appendingPathComponent("documents", isDirectory: true)
        textDirectory = appSupport.appendingPathComponent("text", isDirectory: true)
        for directory in [imagesDirectory, richTextDirectory, documentsDirectory, textDirectory] {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    func store(data: Data, kind: HistoryMediaKind, preferredHash: String? = nil) -> String {
        let hash = preferredHash ?? sha256Hex(data)
        let url = fileURL(for: kind, hash: hash)
        if !fileManager.fileExists(atPath: url.path) {
            switch kind {
            case .image:
                writeImageData(data, to: url)
            default:
                writeProtectedData(data, to: url)
            }
        }
        return url.path
    }

    func storeLegacy(data: Data, kind: HistoryMediaKind) -> String {
        legacyMigrationNeeded = true
        return store(data: data, kind: kind)
    }

    func consumeLegacyMigrationNeeded() -> Bool {
        defer { legacyMigrationNeeded = false }
        return legacyMigrationNeeded
    }

    func storeText(_ text: String, preferredHash: String? = nil) -> StoredTextReference {
        let data = Data(text.utf8)
        let hash = preferredHash ?? sha256Hex(data)
        let url = textDirectory.appendingPathComponent("\(hash).txt")
        if !fileManager.fileExists(atPath: url.path) {
            writeProtectedData(data, to: url)
        }
        let preview = String(text.prefix(Self.textPreviewLength))
        return StoredTextReference(path: url.path, preview: preview)
    }

    func text(at path: String) -> String? {
        guard let data = data(at: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func data(at path: String) -> Data? {
        let url = URL(fileURLWithPath: path)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        guard let raw = try? Data(contentsOf: url) else { return nil }
        return decryptIfNeeded(raw)
    }

    func reencryptReferencedFiles(
        keeping referencedPaths: Set<String>,
        wasEncrypted: Bool,
        targetEncrypted: Bool? = nil
    ) {
        let shouldEncrypt = targetEncrypted ?? PreferencesManager.shared.isHistoryEncryptionEnabled
        for path in referencedPaths where isManagedPath(path) {
            let url = URL(fileURLWithPath: path)
            guard let raw = try? Data(contentsOf: url) else { continue }
            let plain: Data
            if SecureStorageCrypto.isTaggedEncrypted(raw) {
                guard let key = HistoryKeychain.loadKey(),
                      let decrypted = try? SecureStorageCrypto.decrypt(raw, using: key) else { continue }
                plain = decrypted
            } else if wasEncrypted {
                if let key = HistoryKeychain.loadKey(),
                   let decrypted = try? SecureStorageCrypto.decrypt(raw, using: key) {
                    plain = decrypted
                } else {
                    plain = raw
                }
            } else {
                plain = raw
            }
            writeProtectedData(plain, to: url, encrypted: shouldEncrypt)
        }
    }

    /// Writes `data`, encrypted when `encrypted` (or the user preference) is enabled.
    ///
    /// Never falls back to plaintext on an encryption failure: reads always try
    /// to decrypt, so a silent plaintext write produced a file that could not be
    /// read back — the entry looked present but its content was gone.
    @discardableResult
    private func writeProtectedData(_ data: Data, to url: URL, encrypted: Bool? = nil) -> Bool {
        let encryptOutput = encrypted ?? PreferencesManager.shared.isHistoryEncryptionEnabled
        if encryptOutput {
            guard let key = HistoryKeychain.loadOrCreateKey() else {
                appLog("HistoryMediaStore: no encryption key available, refusing to store \(url.lastPathComponent) as plaintext", level: .error)
                return false
            }
            do {
                let ciphertext = try SecureStorageCrypto.encrypt(data, using: key)
                try ciphertext.write(to: url, options: .atomic)
                return true
            } catch {
                appLog("HistoryMediaStore: failed to encrypt \(url.lastPathComponent) — \(error.localizedDescription)", level: .error)
                return false
            }
        }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            appLog("HistoryMediaStore: failed to write \(url.lastPathComponent) — \(error.localizedDescription)", level: .error)
            return false
        }
    }

    /// Decrypts tagged encrypted blobs regardless of the current preference flag
    /// (self-healing across toggle-off crashes or cfprefsd lag) and legacy
    /// headerless ciphertext when encryption is enabled.
    private func decryptIfNeeded(_ data: Data) -> Data? {
        if SecureStorageCrypto.isTaggedEncrypted(data) {
            guard let key = HistoryKeychain.loadKey(),
                  let decrypted = try? SecureStorageCrypto.decrypt(data, using: key) else {
                return nil
            }
            return decrypted
        }
        guard PreferencesManager.shared.isHistoryEncryptionEnabled,
              let key = HistoryKeychain.loadKey() else {
            return data
        }
        if let decrypted = try? SecureStorageCrypto.decrypt(data, using: key) {
            return decrypted
        }
        return data
    }

    func fileURL(for item: HistoryItem) -> URL? {
        guard let path = item.storedMediaPath else { return nil }
        return URL(fileURLWithPath: path)
    }

    func contentHash(forPath path: String) -> String? {
        if isManagedPath(path) {
            let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            if name.count == 64, name.allSatisfy(\.isHexDigit) {
                return name.lowercased()
            }
        }
        guard let data = data(at: path) else { return nil }
        return sha256Hex(data)
    }

    func isManagedPath(_ path: String) -> Bool {
        let prefixes = [
            imagesDirectory.path + "/",
            richTextDirectory.path + "/",
            documentsDirectory.path + "/",
            textDirectory.path + "/",
        ]
        return prefixes.contains { path.hasPrefix($0) }
    }

    func collectReferencedPaths(from history: [HistoryEntry]) -> Set<String> {
        var paths = Set<String>()
        for entry in history {
            if let path = entry.item.storedMediaPath {
                paths.insert(path)
            }
            if let textPath = entry.textPath {
                paths.insert(textPath)
            }
        }
        return paths
    }

    func removeUnreferencedFiles(keeping referencedPaths: Set<String>) {
        for directory in [imagesDirectory, richTextDirectory, documentsDirectory, textDirectory] {
            guard let files = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ) else { continue }
            for file in files where file.hasDirectoryPath == false {
                if !referencedPaths.contains(file.path) {
                    try? fileManager.removeItem(at: file)
                }
            }
        }
    }

    func removeAllManagedFiles() {
        for directory in [imagesDirectory, richTextDirectory, documentsDirectory, textDirectory] {
            guard let files = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ) else { continue }
            for file in files {
                try? fileManager.removeItem(at: file)
            }
        }
    }

    private func fileURL(for kind: HistoryMediaKind, hash: String) -> URL {
        let directory: URL
        switch kind {
        case .image:
            directory = imagesDirectory
        case .rtf, .html:
            directory = richTextDirectory
        case .pdf:
            directory = documentsDirectory
        }
        return directory.appendingPathComponent("\(hash).\(kind.fileExtension)")
    }

    private func writeImageData(_ data: Data, to url: URL) {
        autoreleasepool {
            if let pngData = Self.pngData(from: data) {
                writeProtectedData(pngData, to: url)
                return
            }
            writeProtectedData(data, to: url)
        }
    }

    private static func pngData(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension HistoryItem {
    var storedMediaPath: String? {
        switch self {
        case .image(let path), .rtf(let path), .pdf(let path), .html(let path):
            return path
        default:
            return nil
        }
    }

    var storedMediaURL: URL? {
        guard let path = storedMediaPath else { return nil }
        return URL(fileURLWithPath: path)
    }

    func loadStoredData() -> Data? {
        guard let path = storedMediaPath else { return nil }
        return HistoryMediaStore.shared.data(at: path)
    }
}
