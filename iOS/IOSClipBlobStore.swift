// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Fail closed when the App Group directory cannot be resolved.
@MainActor
struct IOSClipBlobStore {
    private let directory: URL?

    /// Never delete a blob referenced by an unreadable history entry, even if a readable clip also references it.
    var protectedFilenames: Set<String> = []

    init(directory: URL?) {
        self.directory = directory
    }

    var isAvailable: Bool { directory != nil }

    // MARK: - Resolution

    func url(for item: ClipboardItem) -> URL? {
        guard let directory else { return nil }
        if let filename = item.imageFilename {
            return SyncBlobPolicy.containedURL(directory: directory, filename: filename, kind: .image)
        }
        if let filename = item.textFilename {
            return SyncBlobPolicy.containedURL(directory: directory, filename: filename, kind: .text)
        }
        return nil
    }

    func url(for reference: SyncBlobReference) -> URL? {
        guard let directory else { return nil }
        return reference.containedURL(in: directory)
    }

    // MARK: - Writes

    func saveText(_ text: String, filename: String? = nil) async -> String? {
        await save(
            Data(text.utf8),
            kind: .text,
            filename: filename,
            maxBytes: SyncBlobKind.text.maximumBytes,
            label: "text"
        )
    }

    func saveImage(_ data: Data, filename: String? = nil) async -> String? {
        await save(data, kind: .image, filename: filename, maxBytes: nil, label: "image")
    }

    private func save(
        _ data: Data,
        kind: SyncBlobKind,
        filename: String?,
        maxBytes: Int?,
        label: String
    ) async -> String? {
        let filename = filename ?? UUID().uuidString + "." + kind.allowedExtension
        guard let directory,
              let url = SyncBlobPolicy.containedURL(
                directory: directory,
                filename: filename,
                kind: kind
              ) else {
            return nil
        }
        do {
            if let maxBytes {
                try await SyncBlobStorage.write(data, to: url, maxBytes: maxBytes)
            } else {
                try await SyncBlobStorage.write(data, to: url)
            }
            return filename
        } catch {
            clipStoreLog.error("Failed to save iOS \(label) blob: \(error.localizedDescription)")
            return nil
        }
    }

    /// A failed synced blob write must hold back the remote checkpoint.
    func write(_ data: Data, reference: SyncBlobReference) async throws {
        guard let directory, let url = reference.containedURL(in: directory) else {
            throw SyncBlobStorage.Error.unsafeFilename
        }
        try await SyncBlobStorage.write(data, to: url, maxBytes: reference.maximumBytes)
    }

    // MARK: - Deletion

    func delete(_ reference: SyncBlobReference) {
        guard !protectedFilenames.contains(reference.filename) else { return }
        guard let directory, let url = reference.containedURL(in: directory) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func delete(_ references: [ClipboardBlobReference]) {
        guard let directory else { return }
        for reference in references where !protectedFilenames.contains(reference.filename) {
            let kind: SyncBlobKind
            switch reference.kind {
            case .image: kind = .image
            case .text: kind = .text
            case .rich: kind = .rich
            }
            guard let url = SyncBlobPolicy.containedURL(
                directory: directory,
                filename: reference.filename,
                kind: kind
            ) else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Launch sweep

    /// Sweep unreferenced blobs left by interrupted saves or deletions.
    @discardableResult
    func sweepOrphans(referenced: Set<String>) -> Int {
        guard let directory,
              let entries = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else { return 0 }
        var removedCount = 0
        for url in entries where !referenced.contains(url.lastPathComponent)
            && !protectedFilenames.contains(url.lastPathComponent) {
            let isRegularFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile
            guard isRegularFile == true else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil {
                removedCount += 1
            }
        }
        return removedCount
    }
}
