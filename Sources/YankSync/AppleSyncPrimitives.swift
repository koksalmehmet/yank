// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(CryptoKit)
import CryptoKit
import Foundation
import Security

public struct AppleSyncPrimitives: SyncPrimitives {
    public init() {}

    public func randomBytes(count: Int) throws(SyncError) -> Data {
        guard count >= 0 else { throw .invalidLength }
        var bytes = Data(count: count)
        if count == 0 { return bytes }
        let status = bytes.withUnsafeMutableBytes { buffer in
            guard let address = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, address)
        }
        guard status == errSecSuccess else { throw .randomFailure }
        return bytes
    }

    public func makeSHA256() -> any SyncSHA256 {
        AppleSHA256()
    }

    public func hkdfExtract(salt: Data, ikm: Data) -> Data {
        let prk = HKDF<SHA256>.extract(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt)
        return Data(prk)
    }

    public func hkdfExpand(prk: Data, info: Data, count: Int) throws(SyncError) -> Data {
        guard prk.count == SHA256.Digest.byteCount, (0...255 * SHA256.Digest.byteCount).contains(count)
        else { throw .invalidLength }
        if count == 0 { return Data() }
        return HKDF<SHA256>.expand(pseudoRandomKey: prk, info: info, outputByteCount: count)
            .withUnsafeBytes { Data($0) }
    }

    public func gcmSeal(key: Data, nonce: Data, plaintext: Data, aad: Data) throws(SyncError) -> Data {
        guard key.count == Wire.keySize, nonce.count == Wire.nonceSize else { throw .invalidLength }
        do {
            let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key),
                                       nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
            return box.ciphertext + box.tag
        } catch {
            throw .cryptographicFailure
        }
    }

    public func gcmOpen(key: Data, nonce: Data, ciphertext: Data, aad: Data) throws(SyncError) -> Data {
        guard key.count == Wire.keySize, nonce.count == Wire.nonceSize, ciphertext.count >= Wire.tagSize
        else { throw .invalidLength }
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                            ciphertext: ciphertext.dropLast(Wire.tagSize),
                                            tag: ciphertext.suffix(Wire.tagSize))
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch CryptoKitError.authenticationFailure {
            throw .authenticationFailed
        } catch {
            throw .cryptographicFailure
        }
    }

    public func x25519PrivateKey() throws(SyncError) -> Data {
        try randomBytes(count: Wire.keySize)
    }

    public func x25519PublicKey(privateKey: Data) throws(SyncError) -> Data {
        guard privateKey.count == Wire.keySize else { throw .invalidLength }
        do {
            return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
                .publicKey.rawRepresentation
        } catch {
            throw .cryptographicFailure
        }
    }

    public func x25519SharedSecret(privateKey: Data, publicKey: Data) throws(SyncError) -> Data {
        guard privateKey.count == Wire.keySize, publicKey.count == Wire.keySize else { throw .invalidLength }
        do {
            let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
            let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
            let secret = try key.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
            guard secret.reduce(UInt8(0), |) != 0 else { throw SyncError.invalidPublicKey }
            return secret
        } catch {
            throw .invalidPublicKey
        }
    }
}

private struct AppleSHA256: SyncSHA256 {
    private var state = SHA256()

    mutating func update(_ bytes: Data) {
        state.update(data: bytes)
    }

    func finalize() -> Data {
        Data(state.finalize())
    }
}
#endif
