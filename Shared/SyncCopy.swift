// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum SyncCopy {
    static let secureStorageUnavailable = "Secure sync storage is unavailable."
    static let recoveryKeyCopiedDuration: TimeInterval = 2
    static let keyChangeLibraries = "Shared libraries stay with the old account. Libraries you owned are closed; members can still save them for 30 days. Ask each library's owner to invite you again. Passkeys were removed, so add one again."
    static let libraryClosed = "This library is closed."

    static func closedLibraryNotice(closesAt: Date, locale: Locale) -> String {
        let date = closesAt.formatted(Date.FormatStyle(date: .long, time: .shortened).locale(locale))
        return "This library is closed. Save anything you need before \(date)."
    }
    static let sectionDescription = "Your clips can follow you across devices through your own iCloud — free, no separate Yank account needed."
    static let optInDescription = "Off by default. When on, clips sync through your private iCloud database."
    static let localOnlySectionDescription = "This build keeps clips on this device. iCloud sync is available in the official signed app."

    static let protectedClips = "Pinned, bookmarked, and tagged clips are always kept."

    static let welcomeSyncDescription = "When on, your clips sync through your private iCloud database and merge with your other devices. Removing a clip, the auto-delete window and the history limit apply on every device you sync."

    /// A synced limit can trim history on every device.
    static func historyLimitScope(syncEnabled: Bool, serverSync: Bool = false) -> String {
        if serverSync { return "This limit applies to every device in your server sync account." }
        return syncEnabled
            ? "This limit applies to every device signed in to your iCloud — changing it here changes it everywhere."
            : "This limit applies to this device."
    }

    static func backupFooter(syncEnabled: Bool) -> String {
        let restore = syncEnabled
            ? "When off, a restored iPhone starts without history and gets recent clips back from iCloud sync, up to your history limit."
            : "Sync is off, so a restored iPhone would start without history."
        return "Off by default. \(restore) iOS treats this as a request and may still include the files."
    }

    /// Only the device making the reduction asks for confirmation.
    static func historyLimitReduction(syncEnabled: Bool, serverSync: Bool = false) -> String {
        let scope = if serverSync { "on every device in your server sync account" }
        else if syncEnabled { "on this device and on every device signed in to your iCloud" }
        else { "on this device" }
        return "This permanently deletes your oldest unprotected clips to fit the new size, \(scope). \(protectedClips) This cannot be undone."
    }

    static func clearHistoryTitle(syncEnabled: Bool, serverSync: Bool = false) -> String {
        if serverSync { return "Clear history across devices?" }
        return syncEnabled ? "Clear all clips on every device?" : "Clear all clips on this device?"
    }

    /// Clearing history also removes protected clips.
    static func clearHistoryMessage(syncEnabled: Bool, serverSync: Bool = false) -> String {
        if serverSync {
            return "This permanently deletes every clip on this Mac. Clips this Mac knows about will also be deleted from other devices as they sync."
        }
        let scope = syncEnabled
            ? "from this device and from every device signed in to your iCloud"
            : "from this device"
        let timing = syncEnabled
            ? " History clears on this device now. iCloud and your other devices finish clearing when they next sync; clips another device has not synced yet may remain."
            : ""
        return "This permanently deletes every clip, including pinned, bookmarked, and tagged clips, \(scope). This cannot be undone.\(timing)"
    }

    private static func duration(minutes: Int) -> String {
        let minutesPerHour = 60
        let (count, unit): (Int, String) =
            if minutes % SyncedSettings.minutesPerDay == 0 { (minutes / SyncedSettings.minutesPerDay, "day") }
            else if minutes % minutesPerHour == 0 { (minutes / minutesPerHour, "hour") }
            else { (minutes, "minute") }
        return count == 1 ? "1 \(unit)" : "\(count) \(unit)s"
    }

    /// Zero disables auto-delete.
    static func retentionLabel(minutes: Int) -> String {
        minutes == 0 ? "Never" : duration(minutes: minutes)
    }

    static func retentionScope(syncEnabled: Bool) -> String? {
        syncEnabled ? "The window applies to every device signed in to your iCloud." : nil
    }

    static func retentionCaption(syncEnabled: Bool, serverSync: Bool = false) -> String {
        let scope = serverSync
            ? "The window applies to every device in your server sync account."
            : retentionScope(syncEnabled: syncEnabled)
        return [scope, protectedClips].compactMap { $0 }.joined(separator: " ")
    }

    static func retentionReductionTitle(minutes: Int) -> String {
        "Delete Clips Older Than \(duration(minutes: minutes).capitalized)?"
    }

    /// `deleting` counts this device's clips only. Each synced device applies the window to its own history.
    static func retentionReduction(minutes: Int, deleting: Int?, syncEnabled: Bool, serverSync: Bool = false) -> String {
        let age = duration(minutes: minutes)
        let syncEnabled = syncEnabled || serverSync
        let everywhere = serverSync ? "every device in your server sync account" : "every device signed in to your iCloud"
        let opening: String
        switch deleting {
        case .some(let count) where count > 0:
            let clips = count == 1 ? "1 unprotected clip" : "\(count) unprotected clips"
            opening = syncEnabled
                ? "This permanently deletes \(clips) older than \(age) from this device, and \(everywhere) deletes its matching clips too."
                : "This permanently deletes \(clips) older than \(age) from this device."
        case .some(0) where syncEnabled:
            opening = "No clips on this device are older than \(age), but \(everywhere) will permanently delete its unprotected clips older than that."
        default:
            opening = syncEnabled
                ? "This permanently deletes unprotected clips older than \(age) from this device and from \(everywhere)."
                : "This permanently deletes unprotected clips older than \(age) from this device."
        }
        return "\(opening) \(protectedClips) This cannot be undone."
    }

    static func encryption(_ status: SyncEncryptionStatus) -> String {
        switch status {
        case .finishing(let earliestCompletion, let olderDeviceLastSeen):
            var parts = ["Finishing encryption. Update Yank on your other devices so clip text in iCloud can be kept private."]
            if let olderDeviceLastSeen {
                parts.append("Activity from an older version of Yank was last seen \(encryptionDate(olderDeviceLastSeen)).")
            }
            if let earliestCompletion, earliestCompletion > Date() {
                parts.append("The earliest this can finish is \(encryptionDate(earliestCompletion)).")
            }
            return parts.joined(separator: " ")
        case .removingReadableCopies:
            return "Removing readable copies of your clips from iCloud."
        case .complete:
            return "Clip details such as short text, tags and search data are end-to-end encrypted in iCloud. Images and large text use CloudKit's default encryption."
        case .olderDeviceSeen(let lastSeen):
            return "A device on an older version of Yank cannot show new clips and can put readable copies back. Update Yank on it. Last seen \(encryptionDate(lastSeen))."
        }
    }

    private static func encryptionDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    static let routeOff = "Sync is off."
    static let disabled = "iCloud sync is off."
    static let signedOut = "Sign in to iCloud to sync your clips across devices."
    static let notProvisioned = "iCloud sync is not available in this build."

    // MARK: - Status vocabulary shared by both apps

    static let syncingHeadline = "Syncing…"
    static let syncedHeadline = "Synced"
    static let problemHeadline = "Sync problem"
    static let inboxNeedsAnotherDevice = "Another device can import some inbox items. Yank left them waiting."
    static let syncNow = "Sync Now"
    static let tryAgain = "Try Again"

    /// The count tracks records received from iCloud during this pull.
    static func receivedCount(_ count: Int) -> String {
        count == 1 ? "1 clip received" : "\(count.formatted()) clips received"
    }

    static func syncingWithCount(_ count: Int) -> String {
        "\(syncingHeadline) \(receivedCount(count))"
    }

    static let syncingYourClipsLabel = "Syncing your clips"

    static func receivedSoFar(_ count: Int) -> String {
        count == 1 ? "1 clip received so far" : "\(count.formatted()) clips received so far"
    }

    enum Symbol {
        static let syncing = "arrow.triangle.2.circlepath"
        static let synced = "checkmark.icloud"
        static let problem = "exclamationmark.icloud"
        static let off = "xmark.icloud"
    }

    private static let justNowSeconds: TimeInterval = 60

    static func syncedText(lastSynced: Date, now: Date = Date()) -> String {
        if now.timeIntervalSince(lastSynced) < justNowSeconds {
            return "\(syncedHeadline) just now"
        }
        return "\(syncedHeadline) \(lastSynced.formatted(.relative(presentation: .named)))"
    }

    enum FailureAction: Equatable {
        case openSettings
        case tryAgain
    }

    /// An unknown failure cause has no suggested action beyond retrying.
    static func actions(for kind: SyncFailureKind?) -> [FailureAction] {
        switch kind {
        case .some(.signedOut), .some(.accountRestricted):
            [.openSettings]
        case .some(.storageFull):
            [.openSettings, .tryAgain]
        default:
            [.tryAgain]
        }
    }

    #if os(macOS)
    static let openSettingsTitle = "Open System Settings"
    private static let storageFullPathHint = "On this Mac: System Settings, then Apple ID, then iCloud."
    #else
    static let openSettingsTitle = "Open Settings"
    private static let storageFullPathHint = "On this iPhone: Settings, then your name, then iCloud."
    #endif

    static func title(for action: FailureAction) -> String {
        switch action {
        case .openSettings: openSettingsTitle
        case .tryAgain: tryAgain
        }
    }

    static func pathHint(for kind: SyncFailureKind?) -> String? {
        kind == .storageFull ? storageFullPathHint : nil
    }

    // MARK: - Clips that cannot upload

    static let keepOnDevice = "Keep on This Device"
    static let keepAllOnDevice = "Keep All on This Device"
    static let deleteWaitingClip = "Delete"

    static func waitingCount(_ count: Int) -> String {
        count == 1 ? "1 clip waiting to sync" : "\(count) clips waiting to sync"
    }

    static func waitingReason(_ reason: SyncWaitingReason) -> String {
        switch reason {
        case .contentInvalid: "Its saved data is damaged and can't be uploaded"
        default: "Its saved file is missing on this device"
        }
    }

    static func problemLine(status: SyncStatus, waitingCount: Int) -> String? {
        if case .failed(let message) = status { return message }
        return waitingCount > 0 ? Self.waitingCount(waitingCount) : nil
    }
}
