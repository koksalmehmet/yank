// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Reconcile under a lock using the current setting because replacing a file can drop its backup flag.
final class BackupExclusion: Sendable {
    // UserDefaults is documented as thread-safe but is not annotated Sendable in this SDK.
    nonisolated(unsafe) private let defaults: UserDefaults
    private let files: [URL]
    private let directories: [URL]
    private let lock = NSLock()

    init(context: AppGroupContext) {
        let inbox = context.shareInbox
        self.defaults = context.defaults
        // The history transaction file is a full copy of the history while a write is in flight.
        self.files = [
            context.historyURL,
            HistorySnapshotTransaction.transactionURL(for: context.historyURL),
            context.tombstonesURL,
            context.keyboardProjectionURL,
            context.pinnedWidgetProjectionURL,
            inbox.processedURL
        ]
        // A directory's backup exclusion also covers files created inside it.
        self.directories = [context.blobsURL, inbox.entriesURL, inbox.payloadsURL, inbox.previewsURL]
    }

    /// Backup exclusion failures are retried and do not disable history storage.
    func reconcile() {
        lock.lock()
        defer { lock.unlock() }

        let excluded = !defaults.bool(forKey: SettingsKeys.includeHistoryInBackups)
        let fileManager = FileManager.default
        for directory in directories {
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                clipStoreLog.error(
                    "Failed to create \(directory.lastPathComponent, privacy: .public): \(error.localizedDescription)"
                )
            }
        }
        for url in files + directories where fileManager.fileExists(atPath: url.path) {
            apply(excluded: excluded, to: url)
        }
    }

    private func apply(excluded: Bool, to url: URL) {
        do {
            // Read resource values afresh because a URL can cache a replaced file's attributes.
            var target = url
            target.removeAllCachedResourceValues()
            let current = try target.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            guard current != excluded else { return }
            var values = URLResourceValues()
            values.isExcludedFromBackup = excluded
            try target.setResourceValues(values)
        } catch {
            clipStoreLog.error(
                "Failed to update backup exclusion for \(url.lastPathComponent, privacy: .public): \(error.localizedDescription)"
            )
        }
    }
}
