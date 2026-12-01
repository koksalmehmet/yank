// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

enum ClipFile: String, Hashable {
    case text, image, rich

    private static let sha256Length = 32

    var kind: SyncBlobKind {
        switch self {
        case .text: .text
        case .image: .image
        case .rich: .rich
        }
    }

    static func references(_ item: ClipboardItem) throws(SyncError) -> [Self: SyncBlobReference] {
        let filenames: [Self: String?] = [.text: item.textFilename, .image: item.imageFilename, .rich: item.richFilename]
        guard item.textFilename == nil || item.type == .text,
              item.imageFilename == nil || item.type == .image else { throw .invalidFileDescriptor }
        var result: [Self: SyncBlobReference] = [:]
        for (file, name) in filenames {
            guard let name else { continue }
            guard let reference = SyncBlobReference(filename: name, kind: file.kind) else { throw .invalidFileDescriptor }
            result[file] = reference
        }
        return result
    }

    func reference(id: Data, content: SyncFileContent) throws(SyncError) -> SyncBlobReference {
        guard content.sha256.count == Self.sha256Length else {
            throw .invalidFileDescriptor
        }
        let bytes = id + Data(rawValue.utf8) + content.sha256
        #if os(Windows)
        let hash = try WindowsHash.digest(bytes, using: .sha256)
        #else
        let hash = SHA256.hash(data: bytes)
        #endif
        let uuid = try UUID(syncBytes: Data(hash.prefix(16)))
        let name = uuid.uuidString + "." + kind.allowedExtension
        guard let reference = SyncBlobReference(filename: name, kind: kind) else { throw .invalidFileDescriptor }
        return reference
    }

    static func richRepresentations(_ bytes: Data) throws(SyncError) -> Data {
        do {
            let archive = try PropertyListDecoder().decode(PasteboardArchive.self, from: bytes)
            let allowed = archive.representations.filter { PasteboardArchive.richUTIs.contains($0.uti) }
            guard !allowed.isEmpty else { throw SyncError.invalidFileDescriptor }
            guard allowed.count != archive.representations.count else { return bytes }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return try encoder.encode(PasteboardArchive(representations: allowed))
        } catch { throw .invalidFileDescriptor }
    }

    func matches(_ url: URL?, content: SyncFileContent) -> Bool {
        guard let url, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        do {
            defer { handle.closeFile() }
            guard try handle.seekToEnd() == content.length,
                  content.length <= UInt64(kind.maximumBytes) else { return false }
            try handle.seek(toOffset: 0)
            #if os(Windows)
            var hash = try WindowsHash.makeSHA256()
            while let bytes = try handle.read(upToCount: YankSync.fileChunkSize), !bytes.isEmpty {
                try hash.update(bytes)
            }
            return try hash.finalize() == content.sha256
            #else
            var hash = SHA256()
            while let bytes = try handle.read(upToCount: YankSync.fileChunkSize), !bytes.isEmpty {
                hash.update(data: bytes)
            }
            return Data(hash.finalize()) == content.sha256
            #endif
        } catch { return false }
    }
}
