import CryptoKit
import Darwin
import Foundation
import Security

/// Storage for the at-rest history encryption key.
///
/// The key lives in a 0600 file under Application Support rather than the
/// Keychain: the app is distributed with a development/ad-hoc signature, and a
/// Keychain item's ACL is bound to the signing identity, so every re-sign would
/// lock the user out of their own history. `loadKey` still migrates any key left
/// behind by older Keychain-based builds.
enum HistoryKeychain {
    private static let service = "com.yourdomain.ClipyClone.history-key"
    private static let account = "default"
    private static let keyFileName = ".history-encryption-key"

    /// Cached so encrypt/decrypt on the hot path doesn't hit the disk per item.
    private static let cacheLock = NSLock()
    private static var cachedKey: SymmetricKey?

    private static var keyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClipyClone", isDirectory: true)
        return appSupport.appendingPathComponent(keyFileName)
    }

    static func loadOrCreateKey() -> SymmetricKey? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let existing = loadKeyLocked() {
            return existing
        }

        var keyData = Data(count: 32)
        let status = keyData.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, 32, buffer.baseAddress!)
        }
        guard status == errSecSuccess, saveKeyData(keyData) else {
            return nil
        }
        let key = SymmetricKey(data: keyData)
        cachedKey = key
        return key
    }

    static func loadKey() -> SymmetricKey? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return loadKeyLocked()
    }

    private static func loadKeyLocked() -> SymmetricKey? {
        if let cached = cachedKey { return cached }

        if let data = loadKeyDataFromFile() {
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        }
        if let data = loadKeyDataFromKeychain() {
            if saveKeyData(data) {
                deleteKeyFromKeychain()
            }
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        }
        return nil
    }

    private static func loadKeyDataFromFile() -> Data? {
        let url = keyFileURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              data.count == 32 else {
            return nil
        }
        return data
    }

    /// Writes the 32-byte key atomically with `0600` mode from creation (no 0644 umask window).
    private static func saveKeyData(_ data: Data) -> Bool {
        let url = keyFileURL
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return false
        }
        let tempURL = directory.appendingPathComponent(".history-key-\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { return false }
        let wroteAll = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 { offset += n }
                else if n == -1 && errno == EINTR { continue }
                else { return false }
            }
            return true
        }
        let synced = wroteAll && (fsync(fd) == 0)
        _ = close(fd)
        guard synced else {
            unlink(tempURL.path)
            return false
        }
        guard rename(tempURL.path, url.path) == 0 else {
            unlink(tempURL.path)
            return false
        }
        return true
    }

    private static func loadKeyDataFromKeychain() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return data
    }

    private static func deleteKeyFromKeychain() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
