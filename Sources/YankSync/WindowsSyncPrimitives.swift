// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if os(Windows)
import Foundation
import WinSDK
#if canImport(WinSDK.UM.Security.WinCrypt)
import WinSDK.UM.Security.WinCrypt
#elseif canImport(WinSDK.Security.WinCrypt)
import WinSDK.Security.WinCrypt
#endif

public struct WindowsSyncPrimitives: SyncPrimitives {
    public init() {
        _ = curve25519Probe
    }

    public func randomBytes(count: Int) throws(SyncError) -> Data {
        guard count >= 0 else { throw .invalidLength }
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buffer -> NTSTATUS in
            guard let base = buffer.bindMemory(to: UCHAR.self).baseAddress else { return 0 }
            var offset = 0
            while offset < buffer.count {
                let amount = min(buffer.count - offset, maxCNGBufferSize)
                let status = BCryptGenRandom(nil, base + offset, ULONG(amount), systemPreferredRNG)
                if status != 0 { return status }
                offset += amount
            }
            return 0
        }
        guard status == 0 else {
            bytes.withUnsafeMutableBytes(wipeWindowsBytes)
            throw .randomFailure
        }
        return bytes
    }

    public func makeSHA256() throws(SyncError) -> any SyncSHA256 {
        try WindowsHash.makeSHA256()
    }

    public func hkdfExtract(salt: Data, ikm: Data) throws(SyncError) -> Data {
        let algorithm = try openAlgorithm("SHA256", flags: hmacAlgorithmFlag)
        var digest = [UInt8](repeating: 0, count: Wire.keySize)
        defer { digest.withUnsafeMutableBytes(wipeWindowsBytes) }
        if salt.isEmpty || salt.count > sha256BlockSize {
            var normalized = [UInt8](repeating: 0, count: Wire.keySize)
            defer { normalized.withUnsafeMutableBytes(wipeWindowsBytes) }
            if !salt.isEmpty {
                let hash = try HashBox()
                try withInputBytes(salt) { bytes throws(SyncError) in
                    try hashData(hash.hash.raw, bytes)
                }
                try hash.finish(into: &normalized)
            }
            try withInputBytes(normalized) { bytes throws(SyncError) in
                try hmacSHA256(algorithm.raw, key: bytes, message: ikm, into: &digest)
            }
        } else {
            try withInputBytes(salt) { bytes throws(SyncError) in
                try hmacSHA256(algorithm.raw, key: bytes, message: ikm, into: &digest)
            }
        }
        guard algorithm.close() == 0 else { throw .cryptographicFailure }
        return Data(digest)
    }

    public func hkdfExpand(prk: Data, info: Data, count: Int) throws(SyncError) -> Data {
        guard prk.count == Wire.keySize, (0...(255 * Wire.keySize)).contains(count) else { throw .invalidLength }
        if count == 0 { return Data() }

        let algorithm = try openAlgorithm("SHA256", flags: hmacAlgorithmFlag)
        var block = [UInt8](repeating: 0, count: Wire.keySize)
        var output = [UInt8](repeating: 0, count: count)
        defer {
            block.withUnsafeMutableBytes(wipeWindowsBytes)
            output.withUnsafeMutableBytes(wipeWindowsBytes)
        }
        try withInputBytes(prk) { key throws(SyncError) in
            for (index, offset) in stride(from: 0, to: count, by: Wire.keySize).enumerated() {
                let hash = try createHash(algorithm.raw, key: key)
                try withCNGHandle(hash) { hash throws(SyncError) in
                    if index > 0 {
                        try withInputBytes(block) { bytes throws(SyncError) in
                            try hashData(hash, bytes)
                        }
                    }
                    try withInputBytes(info) { bytes throws(SyncError) in
                        try hashData(hash, bytes)
                    }
                    try withInputBytes([UInt8(index + 1)]) { bytes throws(SyncError) in
                        try hashData(hash, bytes)
                    }
                    try finishHash(hash, into: &block)
                }
                let end = min(offset + Wire.keySize, count)
                output.replaceSubrange(offset..<end, with: block.prefix(end - offset))
            }
        }
        guard algorithm.close() == 0 else { throw .cryptographicFailure }
        return Data(output)
    }

    public func gcmSeal(key: Data, nonce: Data, plaintext: Data, aad: Data) throws(SyncError) -> Data {
        guard key.count == Wire.keySize, nonce.count == Wire.nonceSize else { throw .invalidLength }
        return try aesGCM(key: key, nonce: nonce, input: plaintext, aad: aad, sealing: true)
    }

    public func gcmOpen(key: Data, nonce: Data, ciphertext: Data, aad: Data) throws(SyncError) -> Data {
        guard key.count == Wire.keySize, nonce.count == Wire.nonceSize, ciphertext.count >= Wire.tagSize
        else { throw .invalidLength }
        return try aesGCM(key: key, nonce: nonce, input: ciphertext, aad: aad, sealing: false)
    }

    public func x25519PrivateKey() throws(SyncError) -> Data {
        try randomBytes(count: Wire.keySize)
    }

    public func x25519PublicKey(privateKey: Data) throws(SyncError) -> Data {
        guard privateKey.count == Wire.keySize else { throw .invalidLength }
        let encoding = try curve25519Encoding()
        return try withCurve25519 { algorithm throws(SyncError) in
            try withCNGHandle(importPrivateKey(privateKey, order: encoding.scalar, on: algorithm)) { key throws(SyncError) in
                let (x, y) = try exportPublicCoordinates(key)
                guard y.allSatisfy({ $0 == 0 }) else { throw .cryptographicFailure }
                return Data(encoding.coordinate.convert(x))
            }
        }
    }

    public func x25519SharedSecret(privateKey: Data, publicKey: Data) throws(SyncError) -> Data {
        guard privateKey.count == Wire.keySize, publicKey.count == Wire.keySize else { throw .invalidLength }
        let peer = reducePublicKey(publicKey)
        guard peer.reduce(0, |) != 0 else { throw .invalidPublicKey }
        let encoding = try curve25519Encoding()
        var secret = [UInt8](repeating: 0, count: Wire.keySize)
        defer { secret.withUnsafeMutableBytes(wipeWindowsBytes) }
        do {
            try withCurve25519 { algorithm throws(SyncError) in
                try withCNGHandle(importPrivateKey(privateKey, order: encoding.scalar, on: algorithm)) { mine throws(SyncError) in
                    try deriveRawSecret(mine, peer: encoding.coordinate.convert(peer), on: algorithm, into: &secret)
                }
            }
        } catch {
            throw .invalidPublicKey
        }
        guard secret.reduce(0, |) != 0 else { throw .invalidPublicKey }
        if encoding.secret == .bigEndian { secret.reverse() }
        return Data(secret)
    }

    @_spi(SelfTest) public static func x25519ProviderReport() throws -> String {
        let encoding = try curve25519Probe.get()
        return "scalar blob \(encoding.scalar.rawValue), public X blob \(encoding.coordinate.rawValue), "
            + "zero-X import reconstructed X, export Y zero, raw secret \(encoding.secret.rawValue)"
    }
}

private let maxCNGBufferSize = Int(ULONG.max)
private let systemPreferredRNG: ULONG = 0x00000002
private let hmacAlgorithmFlag: ULONG = 0x00000008
private let noKeyValidation: ULONG = 0x00000008
private let authTagMismatch = NTSTATUS(bitPattern: 0xC000A002)
private let authModeInfoVersion: ULONG = 1
private let sha256BlockSize = 64
private let wipeBlock = [UInt8](repeating: 0, count: 4096)

func withWindowsWideString<T>(_ value: String, _ body: (UnsafePointer<WCHAR>) -> T) -> T {
    value.withCString(encodedAs: UTF16.self, body)
}

func wipeWindowsBytes(_ bytes: UnsafeMutableRawBufferPointer) {
    guard let base = bytes.baseAddress, !bytes.isEmpty else { return }
    wipeBlock.withUnsafeBytes { zero in
        let process = GetCurrentProcess()
        for offset in stride(from: 0, to: bytes.count, by: zero.count) {
            let count = min(bytes.count - offset, zero.count)
            guard WriteProcessMemory(process, base + offset, zero.baseAddress, SIZE_T(count), nil) else {
                fatalError("YankSync could not wipe a Windows buffer")
            }
        }
    }
}

private func withInputBytes<T>(_ input: some ContiguousBytes,
                               _ body: (UnsafeRawBufferPointer) throws(SyncError) -> T) throws(SyncError) -> T {
    try input.withUnsafeBytes { bytes in
        Result { () throws(SyncError) in try body(bytes) }
    }.get()
}

private func inputPointer(_ buffer: UnsafeRawBufferPointer) -> UnsafeMutablePointer<UCHAR>? {
    buffer.isEmpty ? nil : UnsafeMutablePointer(mutating: buffer.bindMemory(to: UCHAR.self).baseAddress)
}

private final class CNGHandle {
    let raw: BCRYPT_HANDLE
    private var destroy: ((BCRYPT_HANDLE) -> NTSTATUS)?

    init(acquire: (inout BCRYPT_HANDLE?) -> NTSTATUS, destroy: @escaping (BCRYPT_HANDLE) -> NTSTATUS) throws(SyncError) {
        var handle: BCRYPT_HANDLE?
        let status = acquire(&handle)
        guard status == 0, let handle else {
            if let handle { reportCleanupFailure(destroy(handle)) }
            throw .cryptographicFailure
        }
        raw = handle
        self.destroy = destroy
    }

    func close() -> NTSTATUS {
        guard let destroy else { return 0 }
        self.destroy = nil
        let status = destroy(raw)
        reportCleanupFailure(status)
        return status
    }

    deinit { _ = close() }
}

private func reportCleanupFailure(_ status: NTSTATUS) {
    if status != 0 {
        withWindowsWideString("YankSync CNG cleanup failed: \(String(UInt32(bitPattern: status), radix: 16))") {
            OutputDebugStringW($0)
        }
    }
}

private func withCNGHandle<T>(_ handle: CNGHandle, body: (BCRYPT_HANDLE) throws(SyncError) -> T) throws(SyncError) -> T {
    let result: Result<T, SyncError>
    do {
        result = .success(try body(handle.raw))
    } catch {
        result = .failure(error)
    }
    guard handle.close() == 0 else { throw .cryptographicFailure }
    return try result.get()
}

private func openAlgorithm(_ name: String, flags: ULONG = 0) throws(SyncError) -> CNGHandle {
    try CNGHandle(acquire: { handle in
        withWindowsWideString(name) { algorithm in
            withWindowsWideString("Microsoft Primitive Provider") { provider in
                BCryptOpenAlgorithmProvider(&handle, algorithm, provider, flags)
            }
        }
    }, destroy: { BCryptCloseAlgorithmProvider($0, 0) })
}

private func setWideProperty(_ algorithm: BCRYPT_ALG_HANDLE, _ name: String, _ value: String) throws(SyncError) {
    var encoded: [UInt8] = []
    for unit in value.utf16 {
        encoded.append(UInt8(truncatingIfNeeded: unit))
        encoded.append(UInt8(unit >> UInt8.bitWidth))
    }
    encoded += [0, 0]
    let status = withWindowsWideString(name) { property in
        encoded.withUnsafeMutableBufferPointer { buffer in
            BCryptSetProperty(algorithm, property, buffer.baseAddress, ULONG(buffer.count), 0)
        }
    }
    guard status == 0 else { throw .cryptographicFailure }
}

private func createHash(_ algorithm: BCRYPT_ALG_HANDLE, key: UnsafeRawBufferPointer = .init(start: nil, count: 0))
    throws(SyncError) -> CNGHandle {
    guard let keyCount = ULONG(exactly: key.count) else { throw .invalidLength }
    return try CNGHandle(acquire: { handle in
        BCryptCreateHash(algorithm, &handle, nil, 0, inputPointer(key), keyCount, 0)
    }, destroy: { BCryptDestroyHash($0) })
}

private func hashData(_ hash: BCRYPT_HASH_HANDLE, _ bytes: UnsafeRawBufferPointer) throws(SyncError) {
    guard let input = inputPointer(bytes) else { return }
    var offset = 0
    while offset < bytes.count {
        let amount = min(bytes.count - offset, maxCNGBufferSize)
        guard BCryptHashData(hash, input + offset, ULONG(amount), 0) == 0 else { throw .cryptographicFailure }
        offset += amount
    }
}

private func finishHash(_ hash: BCRYPT_HASH_HANDLE, into digest: inout [UInt8]) throws(SyncError) {
    let status = digest.withUnsafeMutableBufferPointer { output in
        BCryptFinishHash(hash, output.baseAddress, ULONG(output.count), 0)
    }
    guard status == 0 else { throw .cryptographicFailure }
}

private func hmacSHA256(_ algorithm: BCRYPT_ALG_HANDLE, key: UnsafeRawBufferPointer, message: Data,
                        into digest: inout [UInt8]) throws(SyncError) {
    try withCNGHandle(createHash(algorithm, key: key)) { hash throws(SyncError) in
        try withInputBytes(message) { bytes throws(SyncError) in try hashData(hash, bytes) }
        try finishHash(hash, into: &digest)
    }
}

public enum WindowsHash {
    public enum Algorithm {
        case md5, sha1, sha256

        fileprivate var provider: String {
            switch self {
            case .md5: "MD5"
            case .sha1: "SHA1"
            case .sha256: "SHA256"
            }
        }

        fileprivate var digestSize: Int {
            switch self {
            case .md5: 16
            case .sha1: 20
            case .sha256: 32
            }
        }
    }

    public static func makeSHA256() throws(SyncError) -> any SyncSHA256 {
        try WindowsSHA256()
    }

    public static func digest(_ data: Data, using algorithm: Algorithm) throws(SyncError) -> Data {
        let box = try HashBox(provider: algorithm.provider)
        try withInputBytes(data) { bytes throws(SyncError) in try hashData(box.hash.raw, bytes) }
        var digest = [UInt8](repeating: 0, count: algorithm.digestSize)
        defer { digest.withUnsafeMutableBytes(wipeWindowsBytes) }
        try box.finish(into: &digest)
        return Data(digest)
    }
}

private struct WindowsSHA256: SyncSHA256 {
    private var box: HashBox

    init() throws(SyncError) {
        box = try HashBox()
    }

    mutating func update(_ bytes: Data) throws(SyncError) {
        try makeUnique()
        try withInputBytes(bytes) { [box] buffer throws(SyncError) in
            try hashData(box.hash.raw, buffer)
        }
    }

    func finalize() throws(SyncError) -> Data {
        let copy = try box.duplicate()
        var digest = [UInt8](repeating: 0, count: Wire.keySize)
        defer { digest.withUnsafeMutableBytes(wipeWindowsBytes) }
        try copy.finish(into: &digest)
        return Data(digest)
    }

    private mutating func makeUnique() throws(SyncError) {
        if !isKnownUniquelyReferenced(&box) { box = try box.duplicate() }
    }
}

private final class HashBox: @unchecked Sendable {
    private let algorithm: CNGHandle
    private let lock = NSLock()
    let hash: CNGHandle

    init(provider: String = "SHA256") throws(SyncError) {
        let algorithm = try openAlgorithm(provider)
        hash = try createHash(algorithm.raw)
        self.algorithm = algorithm
    }

    private init(algorithm: CNGHandle, hash: CNGHandle) {
        self.hash = hash
        self.algorithm = algorithm
    }

    func duplicate() throws(SyncError) -> HashBox {
        lock.lock()
        defer { lock.unlock() }
        let copy = try CNGHandle(acquire: { handle in
            BCryptDuplicateHash(hash.raw, &handle, nil, 0, 0)
        }, destroy: { BCryptDestroyHash($0) })
        return HashBox(algorithm: algorithm, hash: copy)
    }

    func finish(into digest: inout [UInt8]) throws(SyncError) {
        try withCNGHandle(hash) { hash throws(SyncError) in try finishHash(hash, into: &digest) }
    }

    deinit { _ = hash.close() }
}

private func aesGCM(key: Data, nonce: Data, input: Data, aad: Data, sealing: Bool) throws(SyncError) -> Data {
    let bodyCount = sealing ? input.count : input.count - Wire.tagSize
    guard bodyCount <= maxCNGBufferSize, aad.count <= maxCNGBufferSize else { throw .invalidLength }
    let size = ULONG(bodyCount)
    let aadSize = ULONG(aad.count)
    let provider = try openAlgorithm("AES")
    try setWideProperty(provider.raw, "ChainingMode", "ChainingModeGCM")
    var output = Data(count: bodyCount)
    var tag = sealing ? Data(count: Wire.tagSize) : Data(input.suffix(Wire.tagSize))
    do {
        try withCNGHandle(provider) { algorithm throws(SyncError) in
            let symmetric = try CNGHandle(acquire: { handle in
                key.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                    BCryptGenerateSymmetricKey(algorithm, &handle, nil, 0, inputPointer(bytes), ULONG(bytes.count), 0)
                }
            }, destroy: { BCryptDestroyKey($0) })
            try withCNGHandle(symmetric) { symmetric throws(SyncError) in
                try cryptGCM(key: symmetric, nonce: nonce, input: input, size: size, aad: aad, aadSize: aadSize,
                             tag: &tag, output: &output, sealing: sealing)
            }
        }
    } catch {
        output.withUnsafeMutableBytes(wipeWindowsBytes)
        throw error
    }
    if sealing { output.append(tag) }
    return output
}

private func cryptGCM(key: BCRYPT_KEY_HANDLE, nonce: Data, input: Data, size: ULONG, aad: Data, aadSize: ULONG,
                      tag: inout Data, output: inout Data, sealing: Bool) throws(SyncError) {
    var written: ULONG = 0
    let status = nonce.withUnsafeBytes { (nonce: UnsafeRawBufferPointer) in
        aad.withUnsafeBytes { (aad: UnsafeRawBufferPointer) in
            input.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                tag.withUnsafeMutableBytes { (tag: UnsafeMutableRawBufferPointer) in
                    output.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                        var info = BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO()
                        info.cbSize = ULONG(MemoryLayout<BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO>.size)
                        info.dwInfoVersion = authModeInfoVersion
                        info.pbNonce = inputPointer(nonce)
                        info.cbNonce = ULONG(nonce.count)
                        info.pbAuthData = inputPointer(aad)
                        info.cbAuthData = aadSize
                        info.pbTag = tag.bindMemory(to: UCHAR.self).baseAddress
                        info.cbTag = ULONG(tag.count)
                        let source = size == 0 ? nil : inputPointer(input)
                        let destination = size == 0 ? nil : output.bindMemory(to: UCHAR.self).baseAddress
                        return withUnsafeMutablePointer(to: &info) { pointer in
                            if sealing {
                                return BCryptEncrypt(key, source, size, UnsafeMutableRawPointer(pointer), nil, 0,
                                                     destination, size, &written, 0)
                            }
                            return BCryptDecrypt(key, source, size, UnsafeMutableRawPointer(pointer), nil, 0,
                                                 destination, size, &written, 0)
                        }
                    }
                }
            }
        }
    }
    if !sealing, status == authTagMismatch { throw .authenticationFailed }
    guard status == 0, written == size else { throw .cryptographicFailure }
}

private let ecdhPublicMagic: ULONG = 0x504B4345
private let ecdhPrivateMagic: ULONG = 0x564B4345
private let eccHeaderSize = MemoryLayout<BCRYPT_ECCKEY_BLOB>.size
private let publicBlobSize = eccHeaderSize + 2 * Wire.keySize
private let publicXRange = eccHeaderSize..<(eccHeaderSize + Wire.keySize)

private enum ByteOrder: String {
    case bigEndian = "big-endian"
    case littleEndian = "little-endian"

    func convert(_ bytes: [UInt8]) -> [UInt8] {
        self == .bigEndian ? Array(bytes.reversed()) : bytes
    }
}

private struct Curve25519Encoding: Sendable {
    let scalar: ByteOrder
    let coordinate: ByteOrder
    let secret: ByteOrder
}

private struct Curve25519ProbeFailure: Error, CustomStringConvertible {
    let description: String
}

private let curve25519Probe: Result<Curve25519Encoding, Curve25519ProbeFailure> = {
    do {
        return try withCurve25519(probeCurve25519)
    } catch {
        return .failure(.init(description: "Curve25519 provider expected ECDH with curve25519, actual \(error)"))
    }
}()

private func curve25519Encoding() throws(SyncError) -> Curve25519Encoding {
    guard case .success(let encoding) = curve25519Probe else { throw .cryptographicFailure }
    return encoding
}

private func probeCurve25519(_ algorithm: BCRYPT_ALG_HANDLE) -> Result<Curve25519Encoding, Curve25519ProbeFailure> {
    let alice = Data(curve25519Vector("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
    let aliceX = curve25519Vector("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
    let bobX = curve25519Vector("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
    let shared = curve25519Vector("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
    var attempts: [String] = []
    for scalarOrder in [ByteOrder.bigEndian, .littleEndian] {
        let key: CNGHandle
        do {
            key = try importPrivateKey(alice, order: scalarOrder, on: algorithm)
        } catch {
            attempts.append("\(scalarOrder.rawValue) zero-X import rejected (\(error))")
            continue
        }
        defer { _ = key.close() }

        let x: [UInt8]
        let y: [UInt8]
        do {
            (x, y) = try exportPublicCoordinates(key.raw)
        } catch {
            attempts.append("\(scalarOrder.rawValue) zero-X import accepted, export failed (\(error))")
            continue
        }
        let coordinateOrder: ByteOrder
        if x == Array(aliceX.reversed()) {
            coordinateOrder = .bigEndian
        } else if x == aliceX {
            coordinateOrder = .littleEndian
        } else {
            attempts.append("\(scalarOrder.rawValue) zero-X import accepted, export X \(Wire.hex(Data(x)))")
            continue
        }
        let zeroY = [UInt8](repeating: 0, count: Wire.keySize)
        guard y == zeroY else {
            return .failure(.init(description: "export Y expected \(Wire.hex(Data(zeroY))), actual \(Wire.hex(Data(y)))"))
        }
        var secret = [UInt8](repeating: 0, count: Wire.keySize)
        let expected = Wire.hex(Data(shared))
        do {
            try deriveRawSecret(key.raw, peer: coordinateOrder.convert(bobX), on: algorithm, into: &secret)
        } catch {
            return .failure(.init(description: "raw secret byte order expected \(expected), actual agreement failed (\(error))"))
        }
        let secretOrder: ByteOrder
        if secret == shared {
            secretOrder = .littleEndian
        } else if secret == Array(shared.reversed()) {
            secretOrder = .bigEndian
        } else {
            return .failure(.init(description: "raw secret byte order expected \(expected), actual \(Wire.hex(Data(secret)))"))
        }
        guard key.close() == 0 else {
            return .failure(.init(description: "Curve25519 private key cleanup expected success, actual failure"))
        }
        return .success(.init(scalar: scalarOrder, coordinate: coordinateOrder, secret: secretOrder))
    }
    let expected = Wire.hex(Data(aliceX))
    return .failure(.init(description: "ECC blob byte order and zero-X private-key import expected RFC 7748 X \(expected), "
        + "actual \(attempts.joined(separator: "; "))"))
}

private func curve25519Vector(_ hex: String) -> [UInt8] {
    stride(from: 0, to: hex.count, by: 2).map { offset in
        let start = hex.index(hex.startIndex, offsetBy: offset)
        guard let byte = UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16) else {
            fatalError("Invalid RFC 7748 test vector")
        }
        return byte
    }
}

private func withCurve25519<T>(_ body: (BCRYPT_ALG_HANDLE) throws(SyncError) -> T) throws(SyncError) -> T {
    try withCNGHandle(openAlgorithm("ECDH")) { algorithm throws(SyncError) in
        try setWideProperty(algorithm, "ECCCurveName", "curve25519")
        return try body(algorithm)
    }
}

private func reducePublicKey(_ key: Data) -> [UInt8] {
    var bytes = [UInt8](key)
    bytes[Wire.keySize - 1] &= 0x7f
    let primeLowByte: UInt8 = 0xed
    if bytes[0] >= primeLowByte, bytes[Wire.keySize - 1] == 0x7f,
       bytes[1..<(Wire.keySize - 1)].allSatisfy({ $0 == 0xff }) {
        let remainder = bytes[0] - primeLowByte
        bytes = [UInt8](repeating: 0, count: Wire.keySize)
        bytes[0] = remainder
    }
    return bytes
}

private func importPrivateKey(_ scalar: Data, order: ByteOrder, on algorithm: BCRYPT_ALG_HANDLE) throws(SyncError) -> CNGHandle {
    var blob = eccBlob(magic: ecdhPrivateMagic, size: publicBlobSize + Wire.keySize)
    defer { blob.withUnsafeMutableBytes(wipeWindowsBytes) }
    let scalarRange = publicBlobSize..<blob.count
    blob.replaceSubrange(scalarRange, with: scalar)
    blob[publicBlobSize] &= 0xf8
    blob[blob.count - 1] = (blob[blob.count - 1] & 0x7f) | 0x40
    if order == .bigEndian {
        for offset in 0..<(Wire.keySize / 2) {
            blob.swapAt(publicBlobSize + offset, blob.count - 1 - offset)
        }
    }
    return try importBlob(&blob, type: "ECCPRIVATEBLOB", on: algorithm)
}

private func importPublicKey(_ x: [UInt8], on algorithm: BCRYPT_ALG_HANDLE) throws(SyncError) -> CNGHandle {
    var blob = eccBlob(magic: ecdhPublicMagic, size: publicBlobSize)
    blob.replaceSubrange(publicXRange, with: x)
    return try importBlob(&blob, type: "ECCPUBLICBLOB", on: algorithm)
}

private func eccBlob(magic: ULONG, size: Int) -> [UInt8] {
    var blob = [UInt8](repeating: 0, count: size)
    var header = BCRYPT_ECCKEY_BLOB(dwMagic: magic, cbKey: ULONG(Wire.keySize))
    withUnsafeBytes(of: &header) { blob.replaceSubrange(0..<eccHeaderSize, with: $0) }
    return blob
}

private func importBlob(_ blob: inout [UInt8], type: String, on algorithm: BCRYPT_ALG_HANDLE) throws(SyncError) -> CNGHandle {
    try CNGHandle(acquire: { handle in
        withWindowsWideString(type) { name in
            blob.withUnsafeMutableBufferPointer {
                BCryptImportKeyPair(algorithm, nil, name, &handle, $0.baseAddress, ULONG($0.count), noKeyValidation)
            }
        }
    }, destroy: { BCryptDestroyKey($0) })
}

private func exportPublicCoordinates(_ key: BCRYPT_KEY_HANDLE) throws(SyncError) -> (x: [UInt8], y: [UInt8]) {
    var blob = [UInt8](repeating: 0, count: publicBlobSize)
    var written: ULONG = 0
    let status = withWindowsWideString("ECCPUBLICBLOB") { name in
        blob.withUnsafeMutableBufferPointer {
            BCryptExportKey(key, nil, name, $0.baseAddress, ULONG($0.count), &written, 0)
        }
    }
    guard status == 0, written == publicBlobSize else { throw .cryptographicFailure }
    let header = blob.withUnsafeBytes { $0.loadUnaligned(as: BCRYPT_ECCKEY_BLOB.self) }
    guard header.dwMagic == ecdhPublicMagic, header.cbKey == Wire.keySize else { throw .cryptographicFailure }
    return (Array(blob[publicXRange]), Array(blob[publicXRange.upperBound...]))
}

private func deriveRawSecret(_ key: BCRYPT_KEY_HANDLE, peer: [UInt8], on algorithm: BCRYPT_ALG_HANDLE,
                             into secret: inout [UInt8]) throws(SyncError) {
    try withCNGHandle(importPublicKey(peer, on: algorithm)) { peerKey throws(SyncError) in
        try deriveRawSecret(key, peer: peerKey, into: &secret)
    }
}

private func deriveRawSecret(_ key: BCRYPT_KEY_HANDLE, peer: BCRYPT_KEY_HANDLE,
                             into secret: inout [UInt8]) throws(SyncError) {
    let agreement = try CNGHandle(acquire: { handle in BCryptSecretAgreement(key, peer, &handle, 0) },
                                  destroy: { BCryptDestroySecret($0) })
    try withCNGHandle(agreement) { handle throws(SyncError) in
        var written: ULONG = 0
        let status = withWindowsWideString("TRUNCATE") { name in
            secret.withUnsafeMutableBufferPointer {
                BCryptDeriveKey(handle, name, nil, $0.baseAddress, ULONG($0.count), &written, 0)
            }
        }
        guard status == 0, written == Wire.keySize else { throw .cryptographicFailure }
    }
}
#endif
