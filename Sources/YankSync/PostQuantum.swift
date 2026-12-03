// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

enum PostQuantum {
    static let mlkemPublicSize = 1184
    static let mlkemCiphertextSize = 1088
    static let mlkemSeedSize = 64
    static let xwingPublicSize = 1216
    static let xwingEncapsulatedSize = 1120
    static let hybridCapability: UInt8 = 1

    static let mlkemWorks: Bool = probe(.mlkem)
    static let xwingWorks: Bool = probe(.xwing)

    static func generateMLKEMSeed() throws(SyncError) -> Data {
        guard #available(macOS 26, iOS 26, *), mlkemWorks else { throw .cryptographicFailure }
        return try generateMLKEMSeedAvailable()
    }

    static func mlkemPublicKey(seed: Data) throws(SyncError) -> Data {
        guard seed.count == mlkemSeedSize else { throw .invalidLength }
        guard #available(macOS 26, iOS 26, *), mlkemWorks else { throw .cryptographicFailure }
        return try mlkemPublicKeyAvailable(seed)
    }

    static func mlkemEncapsulate(publicKey: Data) throws(SyncError) -> (shared: Data, ciphertext: Data) {
        guard publicKey.count == mlkemPublicSize else { throw .invalidLength }
        guard #available(macOS 26, iOS 26, *), mlkemWorks else { throw .cryptographicFailure }
        return try mlkemEncapsulateAvailable(publicKey)
    }

    static func mlkemDecapsulate(seed: Data, ciphertext: Data) throws(SyncError) -> Data {
        guard seed.count == mlkemSeedSize, ciphertext.count == mlkemCiphertextSize else { throw .invalidLength }
        guard #available(macOS 26, iOS 26, *), mlkemWorks else { throw .cryptographicFailure }
        return try mlkemDecapsulateAvailable(seed, ciphertext)
    }

    static func xwingPublicKey(seed: Data) throws(SyncError) -> Data {
        guard seed.count == Wire.keySize else { throw .invalidLength }
        guard #available(macOS 26, iOS 26, *), xwingWorks else { throw .cryptographicFailure }
        return try xwingPublicKeyAvailable(seed)
    }

    static func xwingPublicKeyParses(_ bytes: Data) -> Bool {
        guard bytes.count == xwingPublicSize, #available(macOS 26, iOS 26, *), xwingWorks else { return false }
        return xwingPublicKeyParsesAvailable(bytes)
    }

    static func openXWing(seed: Data, info: Data, encapsulated: Data, ciphertext: Data) throws(SyncError) -> Data {
        guard seed.count == Wire.keySize, encapsulated.count == xwingEncapsulatedSize, !ciphertext.isEmpty else {
            throw .invalidLength
        }
        guard #available(macOS 26, iOS 26, *), xwingWorks else { throw .inboxNeedsAnotherDevice }
        return try openXWingAvailable(seed, info, encapsulated, ciphertext)
    }

    static func authenticatedExport(recipientPublicKey: Data, senderPrivateKey: Data,
                                    info: Data) throws(SyncError) -> (enc: Data, exporter: Data) {
        guard recipientPublicKey.count == Wire.keySize, senderPrivateKey.count == Wire.keySize else { throw .invalidLength }
        #if canImport(CryptoKit)
        do {
            let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientPublicKey)
            let sender = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: senderPrivateKey)
            let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)
            let context = try HPKE.Sender(recipientKey: recipient, ciphersuite: suite, info: info, authenticatedBy: sender)
            let secret = try context.exportSecret(context: exporterContext, outputByteCount: Wire.keySize)
            return (context.encapsulatedKey, symmetricBytes(secret))
        } catch let error as SyncError {
            throw error
        } catch {
            throw .cryptographicFailure
        }
        #else
        throw .cryptographicFailure
        #endif
    }

    static func authenticatedExporter(recipientPrivateKey: Data, senderPublicKey: Data, encapsulated: Data,
                                      info: Data) throws(SyncError) -> Data {
        guard recipientPrivateKey.count == Wire.keySize, senderPublicKey.count == Wire.keySize,
              encapsulated.count == Wire.keySize else { throw .invalidLength }
        #if canImport(CryptoKit)
        do {
            let recipient = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: recipientPrivateKey)
            let sender = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: senderPublicKey)
            let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)
            let context = try HPKE.Recipient(privateKey: recipient, ciphersuite: suite, info: info,
                                             encapsulatedKey: encapsulated, authenticatedBy: sender)
            return symmetricBytes(try context.exportSecret(context: exporterContext, outputByteCount: Wire.keySize))
        } catch let error as SyncError {
            throw error
        } catch {
            throw .cryptographicFailure
        }
        #else
        throw .cryptographicFailure
        #endif
    }

    static let exporterContext = Data("yank-sync/1/pairing-pq".utf8)

    private enum ProbeKind { case mlkem, xwing }

    private static func probe(_ kind: ProbeKind) -> Bool {
        #if canImport(CryptoKit)
        guard #available(macOS 26, iOS 26, *) else { return false }
        switch kind {
        case .mlkem: return probeMLKEM()
        case .xwing: return probeXWing()
        }
        #else
        return false
        #endif
    }

    @available(macOS 26, iOS 26, *)
    private static func generateMLKEMSeedAvailable() throws(SyncError) -> Data {
        #if canImport(CryptoKit)
        do { return try MLKEM768.PrivateKey().seedRepresentation }
        catch { throw .cryptographicFailure }
        #else
        throw .cryptographicFailure
        #endif
    }

    @available(macOS 26, iOS 26, *)
    private static func mlkemPublicKeyAvailable(_ seed: Data) throws(SyncError) -> Data {
        #if canImport(CryptoKit)
        do { return try MLKEM768.PrivateKey(seedRepresentation: seed, publicKey: nil).publicKey.rawRepresentation }
        catch { throw .cryptographicFailure }
        #else
        throw .cryptographicFailure
        #endif
    }

    @available(macOS 26, iOS 26, *)
    private static func mlkemEncapsulateAvailable(_ publicKey: Data) throws(SyncError) -> (shared: Data, ciphertext: Data) {
        #if canImport(CryptoKit)
        do {
            let key = try MLKEM768.PublicKey(rawRepresentation: publicKey)
            let encapsulated = try key.encapsulate()
            return (symmetricBytes(encapsulated.sharedSecret), encapsulated.encapsulated)
        } catch {
            throw .cryptographicFailure
        }
        #else
        throw .cryptographicFailure
        #endif
    }

    @available(macOS 26, iOS 26, *)
    private static func mlkemDecapsulateAvailable(_ seed: Data, _ ciphertext: Data) throws(SyncError) -> Data {
        #if canImport(CryptoKit)
        do {
            let key = try MLKEM768.PrivateKey(seedRepresentation: seed, publicKey: nil)
            return symmetricBytes(try key.decapsulate(ciphertext))
        } catch {
            throw .cryptographicFailure
        }
        #else
        throw .cryptographicFailure
        #endif
    }

    @available(macOS 26, iOS 26, *)
    private static func xwingPublicKeyAvailable(_ seed: Data) throws(SyncError) -> Data {
        #if canImport(CryptoKit)
        do { return try XWingMLKEM768X25519.PrivateKey(seedRepresentation: seed, publicKey: nil).publicKey.rawRepresentation }
        catch { throw .cryptographicFailure }
        #else
        throw .cryptographicFailure
        #endif
    }

    @available(macOS 26, iOS 26, *)
    private static func xwingPublicKeyParsesAvailable(_ bytes: Data) -> Bool {
        #if canImport(CryptoKit)
        return (try? XWingMLKEM768X25519.PublicKey(rawRepresentation: bytes)) != nil
        #else
        return false
        #endif
    }

    @available(macOS 26, iOS 26, *)
    private static func openXWingAvailable(_ seed: Data, _ info: Data, _ encapsulated: Data,
                                           _ ciphertext: Data) throws(SyncError) -> Data {
        #if canImport(CryptoKit)
        do {
            let key = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: seed, publicKey: nil)
            let suite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256
            var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info,
                                               encapsulatedKey: encapsulated)
            return try recipient.open(ciphertext, authenticating: Data())
        } catch {
            throw .cryptographicFailure
        }
        #else
        throw .cryptographicFailure
        #endif
    }

    @available(macOS 26, iOS 26, *)
    private static func probeMLKEM() -> Bool {
        #if canImport(CryptoKit)
        do {
            let key = try MLKEM768.PrivateKey()
            let encapsulated = try key.publicKey.encapsulate()
            let opened = try key.decapsulate(encapsulated.encapsulated)
            return symmetricBytes(encapsulated.sharedSecret) == symmetricBytes(opened)
                && key.publicKey.rawRepresentation.count == mlkemPublicSize
                && encapsulated.encapsulated.count == mlkemCiphertextSize
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    @available(macOS 26, iOS 26, *)
    private static func probeXWing() -> Bool {
        #if canImport(CryptoKit)
        do {
            let key = try XWingMLKEM768X25519.PrivateKey()
            guard key.publicKey.rawRepresentation.count == xwingPublicSize else { return false }
            let suite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256
            let info = Data("yank-sync/1/probe".utf8)
            let message = Data("probe".utf8)
            var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: suite, info: info)
            guard sender.encapsulatedKey.count == xwingEncapsulatedSize else { return false }
            let sealed = try sender.seal(message, authenticating: Data())
            var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info,
                                               encapsulatedKey: sender.encapsulatedKey)
            return try recipient.open(sealed, authenticating: Data()) == message
        } catch {
            return false
        }
        #else
        return false
        #endif
    }
}

#if canImport(CryptoKit)
private func symmetricBytes(_ key: SymmetricKey) -> Data {
    key.withUnsafeBytes { Data($0) }
}
#endif
