// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Testing
@_spi(SelfTest) @testable import YankSync

@Suite(.enabled(if: TestBackend.primitives != nil))
struct FileSealingTests {
    @Test(arguments: [0, 1, YankSync.fileChunkSize, YankSync.fileChunkSize + 1])
    func streamedRoundTrip(length: Int) throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let scratch = try ScratchFiles()
        defer { #expect(throws: Never.self) { try scratch.remove() } }
        let plain = Data(repeating: 0x8e, count: length)
        let input = try scratch.handle("plain", contents: plain)
        let sealed = try scratch.handle("sealed")
        let opened = try scratch.handle("opened")
        let descriptor = try sync.sealFile(from: input, to: sealed)
        #expect(descriptor.length == UInt64(length))
        #expect(descriptor.chunks == (length > YankSync.fileChunkSize ? 2 : 1))
        #expect(try descriptor.sha256 == sync.crypto.sha256(plain))
        try sealed.seek(toOffset: 0)
        try sync.openFile(from: sealed, to: opened, descriptor: descriptor)
        try opened.seek(toOffset: 0)
        #expect(try (opened.readToEnd() ?? Data()) == plain)
        let json = try JSONEncoder().encode(descriptor)
        #expect(try JSONDecoder().decode(SyncFileDescriptor.self, from: json) == descriptor)
    }

    @Test func rejectsSwappedMissingTruncatedAndMismatchedChunks() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let scratch = try ScratchFiles()
        defer { #expect(throws: Never.self) { try scratch.remove() } }
        let size = YankSync.fileChunkSize
        let id = Data(repeating: 0xae, count: 16)
        let key = Data(repeating: 0xe4, count: 32)
        let first = Data(repeating: 1, count: size)
        let second = Data(repeating: 2, count: size)
        let last = Data([3, 4, 5])
        let digest = try sync.crypto.sha256(first + second + last)
        let length = UInt64(first.count + second.count + last.count)
        let one = try sync.sealFileChunk(first, fileID: id, fileKey: key, index: 0, final: false)
        let two = try sync.sealFileChunk(second, fileID: id, fileKey: key, index: 1, final: false)
        let three = try sync.sealFileChunk(last, fileID: id, fileKey: key, index: 2, final: true)
        let descriptor = try SyncFileDescriptor(id: id, key: key, length: length, chunks: 3, sha256: digest)
        let header = Data([1])
        let stored = header + one + two + three

        #expect(try sync.openFileChunk(one, descriptor: descriptor, index: 0) == first)
        #expect(try sync.openFileChunk(three, descriptor: descriptor, index: 2) == last)
        #expect(throws: SyncError.invalidChunk) { try sync.openFileChunk(three, descriptor: descriptor, index: 3) }
        #expect(throws: SyncError.invalidChunk) {
            try sync.sealFileChunk(last, fileID: id, fileKey: key, index: 2, final: false)
        }
        #expect(throws: SyncError.invalidFileDescriptor) {
            try SyncFileDescriptor(id: id, key: key, length: length, chunks: 2, sha256: digest)
        }

        let output = try scratch.handle("opened")
        func reject(_ input: Data, _ expected: SyncError, using other: SyncFileDescriptor? = nil) throws {
            let file = try scratch.handle(UUID().uuidString, contents: input)
            #expect(throws: expected) { try sync.openFile(from: file, to: output, descriptor: other ?? descriptor) }
        }

        try reject(header + two + one + three, .authenticationFailed)
        try reject(header + one + two, .fileLengthMismatch)
        try reject(stored.dropLast(), .fileLengthMismatch)
        try reject(stored + three, .fileLengthMismatch)
        try reject(changed(stored), .invalidVersion)

        let wrongLength = try SyncFileDescriptor(id: id, key: key, length: length + 1, chunks: 3, sha256: digest)
        try reject(stored, .fileLengthMismatch, using: wrongLength)
        let wrongHash = try SyncFileDescriptor(id: id, key: key, length: length, chunks: 3, sha256: changed(digest))
        try reject(stored, .fileHashMismatch, using: wrongHash)
        let wrongID = try SyncFileDescriptor(id: changed(id), key: key, length: length, chunks: 3, sha256: digest)
        try reject(stored, .authenticationFailed, using: wrongID)
        let wrongKey = try SyncFileDescriptor(id: id, key: changed(key), length: length, chunks: 3, sha256: digest)
        try reject(stored, .authenticationFailed, using: wrongKey)

        let earlyFinal = try sync.sealFileChunk(first, fileID: id, fileKey: key, index: 0, final: true)
        try reject(header + earlyFinal + two + three, .authenticationFailed)
        let noFinal = try sync.sealFileChunk(first, fileID: id, fileKey: key, index: 2, final: false)
        let fullLength = try SyncFileDescriptor(id: id, key: key, length: UInt64(3 * size), chunks: 3, sha256: digest)
        try reject(header + one + two + noFinal, .authenticationFailed, using: fullLength)
        try checkFramedChanges([Data("yank-sync/1/file-chunk".utf8), id], error: .authenticationFailed) { aad in
            _ = try sync.crypto.gcmOpen(key: key, nonce: sync.fileNonce(index: 0, final: false), ciphertext: one, aad: aad)
        }
    }
}
