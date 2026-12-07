// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The slice of user settings the capture critical path reads, injected into
/// `ClipboardStore`/`ClipboardWatcher` as a value instead of the `SettingsManager.shared`
/// singleton, so capture logic is testable in isolation and only depends on this value.
struct CaptureSettings: Equatable, Sendable {
    /// Maximum number of live clips to retain on this device. `0` disables the cap.
    var historyLimit: Int

    /// Auto-delete unprotected clips older than this many minutes. `0` keeps them forever.
    var retentionMinutes: Int

    /// Copies whose trimmed length is below this are never captured. `0` disables the rule.
    var minCaptureLength: Int

    /// Bundle identifiers whose copies are never captured.
    var excludedBundleIDs: Set<String>
    var privateClipLifetime: ClipLifetime?

    /// Clear the system clipboard this many seconds after any copy. `0` is off.
    var autoClearSeconds: Int

    /// Copy links without tracking parameters. The original stays in history.
    var cleanLinks: Bool

    init(
        historyLimit: Int,
        retentionMinutes: Int,
        minCaptureLength: Int,
        excludedBundleIDs: Set<String>,
        privateClipLifetime: ClipLifetime? = nil,
        autoClearSeconds: Int = 0,
        cleanLinks: Bool = false
    ) {
        self.historyLimit = historyLimit
        self.retentionMinutes = retentionMinutes
        self.minCaptureLength = minCaptureLength
        self.excludedBundleIDs = excludedBundleIDs
        self.privateClipLifetime = privateClipLifetime
        self.autoClearSeconds = autoClearSeconds
        self.cleanLinks = cleanLinks
    }

    /// A no-capture-rules baseline: unbounded history, no expiry, no min length, no
    /// exclusions. Convenient default for tests and for the iOS store, which only needs
    /// the storage-shaped fields.
    static let unbounded = CaptureSettings(
        historyLimit: 0,
        retentionMinutes: 0,
        minCaptureLength: 0,
        excludedBundleIDs: []
    )
}
