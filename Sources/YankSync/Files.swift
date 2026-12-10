// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncFileDescriptor: Codable, Sendable, Equatable {
    public let id: Data
    public let key: Data
    public let length: UInt64
    public let chunks: UInt64
    public let sha256: Data

    public init(id: Data, key: Data, length: UInt64, chunks: UInt64, sha256: Data) throws(SyncError) {
        guard id.count == Wire.idSize, key.count == Wire.keySize, sha256.count == Wire.keySize,
              chunks == YankSync.fileChunkCount(length)
        else { throw .invalidFileDescriptor }
        self.id = id
        self.key = key
        self.length = length
        self.chunks = chunks
        self.sha256 = sha256
    }

    private enum CodingKeys: String, CodingKey {
        case id, key, length, chunks, sha256
    }

    public init(from decoder: any Decoder) throws(SyncError) {
        do {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard let id = Wire.readBase64URL(try values.decode(String.self, forKey: .id), count: Wire.idSize),
                  let key = Wire.readBase64URL(try values.decode(String.self, forKey: .key), count: Wire.keySize),
                  let hash = Wire.readBase64URL(try values.decode(String.self, forKey: .sha256), count: Wire.keySize)
            else { throw SyncError.invalidFileDescriptor }
            try self.init(id: id, key: key, length: values.decode(UInt64.self, forKey: .length),
                          chunks: values.decode(UInt64.self, forKey: .chunks), sha256: hash)
        } catch {
            throw .invalidFileDescriptor
        }
    }

    public func encode(to encoder: any Encoder) throws(SyncError) {
        do {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(Wire.base64URL(id), forKey: .id)
            try values.encode(Wire.base64URL(key), forKey: .key)
            try values.encode(length, forKey: .length)
            try values.encode(chunks, forKey: .chunks)
            try values.encode(Wire.base64URL(sha256), forKey: .sha256)
        } catch {
            throw .invalidFileDescriptor
        }
    }

    func chunkLength(_ index: UInt64) -> Int {
        let offset = index * UInt64(YankSync.fileChunkSize)
        return Int(min(UInt64(YankSync.fileChunkSize), length - offset))
    }
}

public extension YankSync {
    static let fileChunkSize = 1 << 20

    func sealFileChunk(_ plaintext: Data, fileID: Data, fileKey: Data, index: UInt64,
                       final: Bool) throws(SyncError) -> Data {
        guard plaintext.count <= Self.fileChunkSize,
              final ? (!plaintext.isEmpty || index == 0) : plaintext.count == Self.fileChunkSize
        else { throw .invalidChunk }
        return try crypto.gcmSeal(key: fileKey, nonce: fileNonce(index: index, final: final),
                                  plaintext: plaintext, aad: fileAAD(fileID))
    }

    func openFileChunk(_ ciphertext: Data, descriptor: SyncFileDescriptor, index: UInt64) throws(SyncError) -> Data {
        guard index < descriptor.chunks,
              ciphertext.count == descriptor.chunkLength(index) + Wire.tagSize
        else { throw .invalidChunk }
        return try crypto.gcmOpen(key: descriptor.key,
                                  nonce: fileNonce(index: index, final: index == descriptor.chunks - 1),
                                  ciphertext: ciphertext, aad: fileAAD(descriptor.id))
    }

    func sealFile(from input: FileHandle, to output: FileHandle) throws(SyncError) -> SyncFileDescriptor {
        try sealFile(from: input, to: output, fileID: crypto.randomBytes(count: Wire.idSize),
                     fileKey: crypto.randomBytes(count: Wire.keySize))
    }

    func openFile(from input: FileHandle, to output: FileHandle, descriptor: SyncFileDescriptor) throws(SyncError) {
        try Wire.checkVersion(readFile(input, count: 1))
        var hash = try crypto.makeSHA256()
        for index in 0..<descriptor.chunks {
            if Task.isCancelled { throw .cancelled }
            let size = descriptor.chunkLength(index) + Wire.tagSize
            let ciphertext = try readFile(input, count: size)
            guard ciphertext.count == size else { throw .fileLengthMismatch }
            let plaintext = try openFileChunk(ciphertext, descriptor: descriptor, index: index)
            try hash.update(plaintext)
            try writeFile(plaintext, to: output)
        }
        guard try readFile(input, count: 1).isEmpty else { throw .fileLengthMismatch }
        guard try hash.finalize() == descriptor.sha256 else { throw .fileHashMismatch }
    }
}

extension YankSync {
    static func fileChunkCount(_ length: UInt64) -> UInt64 {
        length == 0 ? 1 : (length - 1) / UInt64(fileChunkSize) + 1
    }

    static func sealedFileSize(length: UInt64) -> UInt64? {
        let overhead = 1 + fileChunkCount(length) * UInt64(Wire.tagSize)
        let (size, overflow) = length.addingReportingOverflow(overhead)
        return overflow ? nil : size
    }

    func makeFileDescriptor(length: UInt64, sha256: Data) throws(SyncError) -> SyncFileDescriptor {
        try SyncFileDescriptor(id: crypto.randomBytes(count: Wire.idSize), key: crypto.randomBytes(count: Wire.keySize),
                               length: length, chunks: Self.fileChunkCount(length), sha256: sha256)
    }

    func fileChunkHashes(from input: FileHandle, descriptor: SyncFileDescriptor) throws(SyncError) -> Data {
        var hashes = Data()
        var hash = try crypto.makeSHA256()
        for index in 0..<descriptor.chunks {
            if Task.isCancelled { throw .cancelled }
            let size = descriptor.chunkLength(index)
            let chunk = try readFile(input, count: size)
            guard chunk.count == size else { throw .fileLengthMismatch }
            try hash.update(chunk)
            hashes.append(try crypto.sha256(chunk))
        }
        guard try readFile(input, count: 1).isEmpty else { throw .fileLengthMismatch }
        guard try hash.finalize() == descriptor.sha256 else { throw .fileHashMismatch }
        return hashes
    }

    func sealFileBatch(from input: FileHandle, descriptor: SyncFileDescriptor, hashes: Data,
                       startingAt start: UInt64, maxChunks: UInt64) throws(SyncError) -> Data {
        guard start < descriptor.chunks, UInt64(hashes.count) == descriptor.chunks * UInt64(Wire.keySize) else {
            throw .invalidChunk
        }
        do { try input.seek(toOffset: start * UInt64(Self.fileChunkSize)) }
        catch { throw .inputOutput }
        return try sealFileBatch(descriptor: descriptor, startingAt: start, maxChunks: maxChunks) { index, size throws(SyncError) in
            let chunk = try readFile(input, count: size)
            guard chunk.count == size else { throw .fileLengthMismatch }
            let hashStart = Int(index) * Wire.keySize
            guard try crypto.sha256(chunk) == hashes.subdata(in: hashStart..<(hashStart + Wire.keySize)) else {
                throw .fileHashMismatch
            }
            return chunk
        }
    }

    func sealFileBatch(bytes: Data, descriptor: SyncFileDescriptor, startingAt start: UInt64,
                       maxChunks: UInt64) throws(SyncError) -> Data {
        guard UInt64(bytes.count) == descriptor.length else { throw .fileLengthMismatch }
        return try sealFileBatch(descriptor: descriptor, startingAt: start, maxChunks: maxChunks) { index, size in
            let offset = bytes.startIndex + Int(index) * Self.fileChunkSize
            return bytes.subdata(in: offset..<(offset + size))
        }
    }

    private func sealFileBatch(descriptor: SyncFileDescriptor, startingAt start: UInt64, maxChunks: UInt64,
                               read: (UInt64, Int) throws(SyncError) -> Data) throws(SyncError) -> Data {
        guard start < descriptor.chunks, maxChunks > 0 else { throw .invalidChunk }
        var bytes = start == 0 ? Data([Wire.version]) : Data()
        let end = start + min(maxChunks, descriptor.chunks - start)
        for index in start..<end {
            if Task.isCancelled { throw .cancelled }
            let chunk = try read(index, descriptor.chunkLength(index))
            try bytes.append(sealFileChunk(chunk, fileID: descriptor.id, fileKey: descriptor.key, index: index,
                                           final: index == descriptor.chunks - 1))
        }
        return bytes
    }

    @_spi(SelfTest) public func fileNonce(index: UInt64, final: Bool) -> Data {
        Data(count: 3) + Wire.integer(index) + Data([final ? 1 : 0])
    }

    @_spi(SelfTest) public func fileAAD(_ fileID: Data) throws(SyncError) -> Data {
        guard fileID.count == Wire.idSize else { throw .invalidLength }
        return try Wire.labeled("file-chunk", fileID)
    }

    @_spi(SelfTest) public func sealFile(from input: FileHandle, to output: FileHandle, fileID: Data,
                  fileKey: Data) throws(SyncError) -> SyncFileDescriptor {
        try sealFile(to: output, fileID: fileID, fileKey: fileKey) { count throws(SyncError) in
            try readFile(input, count: count)
        }
    }

    func sealFile(bytes: Data, to output: FileHandle) throws(SyncError) -> SyncFileDescriptor {
        var position = bytes.startIndex
        return try sealFile(to: output, fileID: crypto.randomBytes(count: Wire.idSize),
                            fileKey: crypto.randomBytes(count: Wire.keySize)) { count in
            let end = position + min(count, bytes.endIndex - position)
            let chunk = bytes.subdata(in: position..<end)
            position = end
            return chunk
        }
    }

    private func sealFile(to output: FileHandle, fileID: Data, fileKey: Data,
                          read: (Int) throws(SyncError) -> Data) throws(SyncError) -> SyncFileDescriptor {
        guard fileID.count == Wire.idSize, fileKey.count == Wire.keySize else { throw .invalidFileDescriptor }
        var length: UInt64 = 0
        var index: UInt64 = 0
        var hash = try crypto.makeSHA256()
        var chunk = try read(Self.fileChunkSize)
        try writeFile(Data([Wire.version]), to: output)
        while true {
            if Task.isCancelled { throw .cancelled }
            let nextByte = try read(1)
            let final = nextByte.isEmpty
            let (total, overflow) = length.addingReportingOverflow(UInt64(chunk.count))
            guard !overflow else { throw .invalidLength }
            length = total
            try hash.update(chunk)
            let sealed = try sealFileChunk(chunk, fileID: fileID, fileKey: fileKey, index: index, final: final)
            try writeFile(sealed, to: output)
            index += 1
            if final { break }
            chunk = try nextByte + read(Self.fileChunkSize - nextByte.count)
        }
        return try SyncFileDescriptor(id: fileID, key: fileKey, length: length, chunks: index, sha256: hash.finalize())
    }

    private func readFile(_ handle: FileHandle, count: Int) throws(SyncError) -> Data {
        do {
            var bytes = Data()
            while bytes.count < count {
                guard let next = try handle.read(upToCount: count - bytes.count), !next.isEmpty else { break }
                bytes.append(next)
            }
            return bytes
        } catch {
            throw .inputOutput
        }
    }

    private func writeFile(_ bytes: Data, to handle: FileHandle) throws(SyncError) {
        do {
            try handle.write(contentsOf: bytes)
        } catch {
            throw .inputOutput
        }
    }
}
