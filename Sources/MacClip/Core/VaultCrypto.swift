import Foundation
import CryptoKit
import CommonCrypto
import Security

public enum VaultError: Error, Equatable, Sendable {
    case passphraseTooShort(minimum: Int)
    case wrongPassphrase
    case corruptVaultMetadata
    case cryptoFailure
    case vaultLocked
    case alreadyEnabled
    case notEnabled
}

public struct VaultMetadata: Codable, Equatable, Sendable {
    public let version: Int
    public let kdf: String
    public let iterations: UInt32
    public let salt: Data
    public let verifier: Data

    public init(version: Int = 1, kdf: String = "pbkdf2-hmac-sha256", iterations: UInt32, salt: Data, verifier: Data) {
        self.version = version
        self.kdf = kdf
        self.iterations = iterations
        self.salt = salt
        self.verifier = verifier
    }
}

/// Cryptographic primitives for MacClip's optional passphrase-protected at-rest encryption.
/// Uses PBKDF2-HMAC-SHA256 for key derivation and AES-256-GCM with domain-separated AAD.
public enum VaultCrypto {
    public static let envelopeMagic: [UInt8] = [0x4D, 0x43, 0x4C, 0x50] // "MCLP"
    public static let envelopeVersion: UInt8 = 0x01
    public static let headerLength = 5 // 4-byte magic + 1-byte version
    public static let defaultPBKDF2Iterations: UInt32 = 600_000
    public static let minAcceptedIterations: UInt32 = 1_000
    public static let saltLength = 32
    public static let keyLength = 32
    public static let minPassphraseLength = 8

    private static let verifierPlaintext = Data("MacClipVaultVerifier-v1".utf8)
    private static let verifierAAD = Data("MacClip:verifier:v1".utf8)
    public static let historyAAD = Data("MacClip:history:v1".utf8)

    public static func imageAAD(for fileName: String) -> Data {
        Data("MacClip:image:\(fileName):v1".utf8)
    }

    public static func randomBytes(count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw VaultError.cryptoFailure
        }
        return Data(bytes)
    }

    public static func deriveKey(passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        guard iterations >= minAcceptedIterations, salt.count >= 16 else {
            throw VaultError.corruptVaultMetadata
        }
        var passwordBytes = Array(passphrase.utf8)
        defer {
            if !passwordBytes.isEmpty {
                _ = passwordBytes.withUnsafeMutableBytes { buf in
                    memset_s(buf.baseAddress, buf.count, 0, buf.count)
                }
            }
        }
        var derived = [UInt8](repeating: 0, count: keyLength)
        defer {
            _ = derived.withUnsafeMutableBytes { buf in
                memset_s(buf.baseAddress, buf.count, 0, buf.count)
            }
        }

        let status: Int32 = passwordBytes.withUnsafeBytes { pwBuf in
            salt.withUnsafeBytes { saltBuf in
                derived.withUnsafeMutableBytes { outBuf in
                    let pwPtr = pwBuf.baseAddress?.assumingMemoryBound(to: Int8.self)
                    let saltPtr = saltBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    let outPtr = outBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    return CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwPtr,
                        pwBuf.count,
                        saltPtr,
                        saltBuf.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        outPtr,
                        outBuf.count
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw VaultError.cryptoFailure
        }
        return SymmetricKey(data: derived)
    }

    public static func createMetadata(
        passphrase: String,
        iterations: UInt32 = defaultPBKDF2Iterations
    ) throws -> (metadata: VaultMetadata, key: SymmetricKey) {
        guard passphrase.count >= minPassphraseLength else {
            throw VaultError.passphraseTooShort(minimum: minPassphraseLength)
        }
        let salt = try randomBytes(count: saltLength)
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let verifier = try seal(verifierPlaintext, using: key, authenticating: verifierAAD)
        let metadata = VaultMetadata(
            version: 1,
            kdf: "pbkdf2-hmac-sha256",
            iterations: iterations,
            salt: salt,
            verifier: verifier
        )
        return (metadata, key)
    }

    public static func unlock(passphrase: String, metadata: VaultMetadata) throws -> SymmetricKey {
        guard metadata.version == 1,
              metadata.kdf == "pbkdf2-hmac-sha256",
              metadata.iterations >= minAcceptedIterations,
              metadata.salt.count >= 16 else {
            throw VaultError.corruptVaultMetadata
        }
        let key = try deriveKey(passphrase: passphrase, salt: metadata.salt, iterations: metadata.iterations)
        guard let decrypted = try? open(metadata.verifier, using: key, authenticating: verifierAAD),
              decrypted == verifierPlaintext else {
            throw VaultError.wrongPassphrase
        }
        return key
    }

    public static func isEncryptedEnvelope(_ data: Data) -> Bool {
        // Header (5 bytes) + AES-GCM nonce (12 bytes) + tag (16 bytes)
        guard data.count >= headerLength + 28 else { return false }
        return data.prefix(4).elementsEqual(envelopeMagic) && data[data.startIndex + 4] == envelopeVersion
    }

    public static func seal(_ plaintext: Data, using key: SymmetricKey, authenticating aad: Data) throws -> Data {
        let sealedBox = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        guard let combined = sealedBox.combined else {
            throw VaultError.cryptoFailure
        }
        var out = Data(capacity: headerLength + combined.count)
        out.append(contentsOf: envelopeMagic)
        out.append(envelopeVersion)
        out.append(combined)
        return out
    }

    public static func open(_ envelope: Data, using key: SymmetricKey, authenticating aad: Data) throws -> Data {
        guard isEncryptedEnvelope(envelope) else {
            throw VaultError.cryptoFailure
        }
        let combined = envelope.dropFirst(headerLength)
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }
}
