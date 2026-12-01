// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import AppKit

private enum ClipboardStoreFileSecurity {
    static let directoryPermissions = 0o700
    static let filePermissions = 0o600
    static let fileProtection: FileProtectionType = .complete
    static let writeOptions: Data.WritingOptions = .atomic

    static var directoryAttributes: [FileAttributeKey: Any] {
        [.posixPermissions: directoryPermissions]
    }

    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: writeOptions)
        try applyPrivateFileAttributes(to: url)
    }

    static func applyPrivateFileAttributes(to url: URL) throws {
        try PrivateFileAttributes.apply(to: url, permissions: filePermissions, protection: fileProtection)
    }

    static func applyPrivateDirectoryAttributes(to url: URL) throws {
        try PrivateFileAttributes.apply(to: url, permissions: directoryPermissions, protection: fileProtection)
    }

    static func secureExistingFiles(in directories: [URL]) {
        Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            let keys: [URLResourceKey] = [.isRegularFileKey]
            for directory in directories {
                guard let enumerator = fileManager.enumerator(
                    at: directory,
                    includingPropertiesForKeys: keys,
                    options: [.skipsHiddenFiles]
                ) else { continue }
                while let url = enumerator.nextObject() as? URL {
                    let values = try? url.resourceValues(forKeys: Set(keys))
                    guard values?.isRegularFile == true else { continue }
                    do {
                        try applyPrivateFileAttributes(to: url)
                    } catch {
                        // Privacy-relevant: surface a failure to lock down an existing clip file
                        // rather than letting it pass silently.
                        Log.store.warning("Failed to secure existing clip file: \(error.localizedDescription)")
                    }
                }
            }
        }
    }
}

enum ClipboardCapturePrimaryBlob: Equatable, Sendable {
    case text(String)
    case image(Data)

    var kind: SyncBlobKind {
        switch self {
        case .text: .text
        case .image: .image
        }
    }
}

struct PersistedClipboardCaptureBlobs: Sendable {
    let primaryKind: SyncBlobKind?
    let primaryFilename: String?
    let richFilename: String?

    var references: [ClipboardBlobReference] {
        var result: [ClipboardBlobReference] = []
        if let primaryKind, let primaryFilename {
            let referenceKind: ClipboardBlobReference.Kind
            switch primaryKind {
            case .image:
                referenceKind = .image
            case .text:
                referenceKind = .text
            case .rich:
                assertionFailure("A rich archive cannot be a primary capture blob")
                referenceKind = .rich
            }
            result.append(ClipboardBlobReference(
                kind: referenceKind,
                filename: primaryFilename
            ))
        }
        if let richFilename {
            result.append(ClipboardBlobReference(kind: .rich, filename: richFilename))
        }
        return result
    }
}

enum ClipboardCaptureBlobPersistence {
    struct Directories: Sendable {
        let images: URL
        let texts: URL
        let rich: URL
    }

    nonisolated static func persist(
        primary: ClipboardCapturePrimaryBlob?,
        richArchive: PasteboardArchive?,
        directories: Directories,
        richMaximumBytes: Int = SyncBlobKind.rich.maximumBytes
    ) -> PersistedClipboardCaptureBlobs? {
        let primaryFilename: String?
        if let primary {
            let data: Data
            switch primary {
            case .text(let text):
                data = Data(text.utf8)
            case .image(let imageData):
                data = imageData
            }
            guard !data.isEmpty, data.count <= primary.kind.maximumBytes else {
                Log.store.error("Rejected oversized or empty \(String(describing: primary.kind)) capture blob")
                return nil
            }

            let filename = UUID().uuidString + ".\(primary.kind.allowedExtension)"
            let directory = primary.kind == .image ? directories.images : directories.texts
            let url = directory.appendingPathComponent(filename)
            do {
                try ClipboardStoreFileSecurity.write(data, to: url)
                primaryFilename = filename
            } catch {
                try? FileManager.default.removeItem(at: url)
                Log.store.error("Failed to save capture blob: \(error.localizedDescription)")
                return nil
            }
        } else {
            primaryFilename = nil
        }

        var richFilename: String?
        if let richArchive, !richArchive.isEmpty {
            do {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                let encoded = try encoder.encode(richArchive)
                guard encoded.count <= richMaximumBytes else {
                    Log.store.error("Rejected oversized encoded rich capture archive")
                    return PersistedClipboardCaptureBlobs(
                        primaryKind: primary?.kind,
                        primaryFilename: primaryFilename,
                        richFilename: nil
                    )
                }
                let filename = UUID().uuidString + ".\(SyncBlobKind.rich.allowedExtension)"
                let url = directories.rich.appendingPathComponent(filename)
                do {
                    try ClipboardStoreFileSecurity.write(encoded, to: url)
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    throw error
                }
                richFilename = filename
            } catch {
                Log.store.error("Failed to save rich archive: \(error.localizedDescription)")
            }
        }

        return PersistedClipboardCaptureBlobs(
            primaryKind: primary?.kind,
            primaryFilename: primaryFilename,
            richFilename: richFilename
        )
    }

    nonisolated static func discard(
        _ persisted: PersistedClipboardCaptureBlobs,
        directories: Directories
    ) {
        let fileManager = FileManager.default
        for reference in persisted.references {
            let directory: URL
            switch reference.kind {
            case .image:
                directory = directories.images
            case .text:
                directory = directories.texts
            case .rich:
                directory = directories.rich
            }
            try? fileManager.removeItem(at: directory.appendingPathComponent(reference.filename))
        }
    }
}

@MainActor
final class ClipBlobStore {
    private let fileManager = FileManager.default
    private let storageDirectoryOverride: URL?

    /// Filenames named by history elements this build cannot read. No deletion path removes
    /// them, even when a readable clip shares the same file.
    var protectedFilenames: Set<String> = []

    /// Security parameters for the history snapshot writer and synced-blob writes, which
    /// live on `ClipboardStore` but must use the same permissions/protection as blob files.
    nonisolated static var writeOptions: Data.WritingOptions { ClipboardStoreFileSecurity.writeOptions }
    nonisolated static var filePermissions: Int { ClipboardStoreFileSecurity.filePermissions }
    nonisolated static var fileProtection: FileProtectionType { ClipboardStoreFileSecurity.fileProtection }

    init(storageDirectoryOverride: URL?) {
        self.storageDirectoryOverride = storageDirectoryOverride
    }

    // MARK: - Directory layout

    var storageDirectory: URL {
        if let storageDirectoryOverride { return storageDirectoryOverride }
        // Fall back to the temporary directory if Application Support cannot be resolved.
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("Yank", isDirectory: true)
    }

    private var imagesDirectory: URL {
        storageDirectory.appendingPathComponent("images", isDirectory: true)
    }

    private var textsDirectory: URL {
        storageDirectory.appendingPathComponent("texts", isDirectory: true)
    }

    private var richDirectory: URL {
        storageDirectory.appendingPathComponent("rich", isDirectory: true)
    }

    @discardableResult
    func ensureDirectoriesExist(includesHistoryInBackups: Bool = false) -> Bool {
        let directories = [storageDirectory, imagesDirectory, textsDirectory, richDirectory]
        var succeeded = true
        for directory in directories {
            do {
                try fileManager.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: ClipboardStoreFileSecurity.directoryAttributes
                )
                try ClipboardStoreFileSecurity.applyPrivateDirectoryAttributes(to: directory)
            } catch {
                succeeded = false
                Log.store.error(
                    "Failed to create storage directory \(directory.lastPathComponent, privacy: .public): \(error.localizedDescription)"
                )
            }
        }
        ClipboardStoreFileSecurity.secureExistingFiles(in: directories)
        if succeeded || !includesHistoryInBackups {
            do {
                try setIncludesHistoryInBackups(includesHistoryInBackups)
            } catch {
                Log.store.error("Failed to apply the clipboard backup preference: \(error.localizedDescription)")
            }
        }
        return succeeded
    }

    func setIncludesHistoryInBackups(_ included: Bool) throws {
        if included, storageDirectoryOverride == nil {
            for name in ["Launcher", "ServerSync", "Updates"] {
                let directory = storageDirectory.appendingPathComponent(name, isDirectory: true)
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: ClipboardStoreFileSecurity.directoryAttributes)
                try setBackupExclusion(true, at: directory)
            }
        }
        try setBackupExclusion(!included, at: storageDirectory)
    }

    private func setBackupExclusion(_ excluded: Bool, at url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        try url.setResourceValues(values)
    }

    // MARK: - Blob URL resolution

    func blobURL(for item: ClipboardItem) -> URL? {
        if let filename = item.imageFilename {
            return SyncBlobPolicy.containedURL(directory: imagesDirectory, filename: filename, kind: .image)
        }
        if let filename = item.textFilename {
            return SyncBlobPolicy.containedURL(directory: textsDirectory, filename: filename, kind: .text)
        }
        return nil
    }

    func blobURL(for reference: ClipboardBlobReference) -> URL? {
        switch reference.kind {
        case .image:
            SyncBlobPolicy.containedURL(directory: imagesDirectory, filename: reference.filename, kind: .image)
        case .text:
            SyncBlobPolicy.containedURL(directory: textsDirectory, filename: reference.filename, kind: .text)
        case .rich:
            SyncBlobPolicy.containedURL(directory: richDirectory, filename: reference.filename, kind: .rich)
        }
    }

    func richArchiveURL(for item: ClipboardItem) -> URL? {
        guard let filename = item.richFilename else { return nil }
        return SyncBlobPolicy.containedURL(directory: richDirectory, filename: filename, kind: .rich)
    }

    func textURL(filename: String) -> URL? {
        SyncBlobPolicy.containedURL(directory: textsDirectory, filename: filename, kind: .text)
    }

    func imageURL(filename: String) -> URL? {
        SyncBlobPolicy.containedURL(directory: imagesDirectory, filename: filename, kind: .image)
    }

    func directory(for kind: SyncBlobKind) -> URL {
        switch kind {
        case .image:
            imagesDirectory
        case .text:
            textsDirectory
        case .rich:
            richDirectory
        }
    }

    // MARK: - Blob writes

    func persistCaptureBlobs(
        primary: ClipboardCapturePrimaryBlob?,
        richArchive: PasteboardArchive?
    ) async -> PersistedClipboardCaptureBlobs? {
        let directories = ClipboardCaptureBlobPersistence.Directories(
            images: imagesDirectory,
            texts: textsDirectory,
            rich: richDirectory
        )
        return await Task.detached(priority: .utility) {
            ClipboardCaptureBlobPersistence.persist(
                primary: primary,
                richArchive: richArchive,
                directories: directories
            )
        }.value
    }

    func discardCaptureBlobs(_ persisted: PersistedClipboardCaptureBlobs) async {
        let directories = ClipboardCaptureBlobPersistence.Directories(
            images: imagesDirectory,
            texts: textsDirectory,
            rich: richDirectory
        )
        await Task.detached(priority: .utility) {
            ClipboardCaptureBlobPersistence.discard(persisted, directories: directories)
        }.value
    }

    func writeSyncedBlob(_ data: Data, reference: SyncBlobReference) async throws {
        let directory = directory(for: reference.kind)
        guard let url = reference.containedURL(in: directory) else {
            throw SyncBlobStorage.Error.unsafeFilename
        }
        do {
            try await SyncBlobStorage.write(
                data,
                to: url,
                maxBytes: reference.maximumBytes,
                writeOptions: ClipboardStoreFileSecurity.writeOptions,
                filePermissions: ClipboardStoreFileSecurity.filePermissions,
                fileProtection: ClipboardStoreFileSecurity.fileProtection
            )
        } catch {
            Log.store.error("Failed to write synced blob \(reference.filename, privacy: .public): \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - Blob deletion

    func deleteBlobReferences(_ references: [ClipboardBlobReference]) {
        for reference in references where !protectedFilenames.contains(reference.filename) {
            guard let url = blobURL(for: reference) else { continue }
            try? fileManager.removeItem(at: url)
        }
    }

    /// Skip the sweep if any directory listing fails to avoid acting on a partial inventory.
    func allBlobReferences() -> Set<ClipboardBlobReference>? {
        var result: Set<ClipboardBlobReference> = []
        for kind in [SyncBlobKind.image, .text, .rich] {
            guard let filenames = try? fileManager.contentsOfDirectory(atPath: directory(for: kind).path) else {
                return nil
            }
            let referenceKind: ClipboardBlobReference.Kind
            switch kind {
            case .image: referenceKind = .image
            case .text: referenceKind = .text
            case .rich: referenceKind = .rich
            }
            for filename in filenames {
                result.insert(ClipboardBlobReference(kind: referenceKind, filename: filename))
            }
        }
        return result
    }

    func deleteSyncedBlob(_ reference: SyncBlobReference) {
        guard !protectedFilenames.contains(reference.filename) else { return }
        let directory = directory(for: reference.kind)
        guard let url = reference.containedURL(in: directory) else { return }
        try? fileManager.removeItem(at: url)
    }

    func blobURL(for reference: SyncBlobReference) -> URL? {
        let directory = directory(for: reference.kind)
        return reference.containedURL(in: directory)
    }

    // MARK: - Blob reads

    func fileSize(at url: URL) -> Int? {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? Int
    }

    func copyImageBlob(from source: URL, to destination: URL) throws {
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.copyItem(at: source, to: destination)
    }
}
