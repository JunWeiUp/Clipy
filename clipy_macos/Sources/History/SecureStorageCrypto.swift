import CryptoKit
import Foundation

enum SecureStorageCrypto {
    enum CryptoError: Error {
        case invalidPayload
    }

    /// 8-byte header written on newly encrypted history files so readers can
    /// self-heal and decrypt encrypted blobs even across preference toggles or
    /// interrupted re-encryption passes. Legacy headerless blobs remain readable.
    static let magic = Data([0x43, 0x4C, 0x50, 0x59, 0x45, 0x4E, 0x43, 0x31]) // "CLPYENC1"

    static func isTaggedEncrypted(_ data: Data) -> Bool {
        data.count >= magic.count + 28 && data.starts(with: magic)
    }

    static func encrypt(_ data: Data, using key: SymmetricKey) throws -> Data {
        let nonce = AES.GCM.Nonce()
        let sealedBox = try AES.GCM.seal(data, using: key, nonce: nonce)
        var output = Data(capacity: magic.count + 12 + sealedBox.ciphertext.count + 16)
        output.append(magic)
        output.append(contentsOf: nonce)
        output.append(sealedBox.ciphertext)
        output.append(sealedBox.tag)
        return output
    }

    static func decrypt(_ data: Data, using key: SymmetricKey) throws -> Data {
        let payload: Data
        if data.starts(with: magic) {
            payload = Data(data.dropFirst(magic.count))
        } else {
            payload = data
        }
        guard payload.count >= 28 else {
            throw CryptoError.invalidPayload
        }
        let sealedBox = try AES.GCM.SealedBox(combined: payload)
        return try AES.GCM.open(sealedBox, using: key)
    }
}
