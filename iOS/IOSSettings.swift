// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

enum IOSCaptureMethod: String, CaseIterable, Identifiable, Sendable {
    case keyboard
    case shareSheet
    case shortcut

    var id: Self { self }
}

enum IOSForegroundCaptureMode: String, CaseIterable, Identifiable, Sendable {
    case undecided
    case automatic
    case explicitOnly

    var id: Self { self }
}

@MainActor
@Observable
final class IOSSettings {
    var themeID: String { didSet { defaults?.set(themeID, forKey: SettingsKeys.themeID) } }
    var viewMode: ClipViewMode { didSet { defaults?.set(viewMode.rawValue, forKey: SettingsKeys.viewMode) } }
    var density: ClipDensity { didSet { defaults?.set(density.rawValue, forKey: SettingsKeys.density) } }
    private var syncedHistoryLimit: SyncedHistoryLimit {
        didSet {
            defaults?.set(syncedHistoryLimit.historyLimit.rawValue, forKey: SettingsKeys.historyLimit)
            defaults?.set(
                syncedHistoryLimit.current.retentionMinutes ?? SettingsDefaults.retentionMinutes,
                forKey: SettingsKeys.retentionMinutes
            )
            defaults?.set(syncedHistoryLimit.updatedAt, forKey: SettingsKeys.historyLimitUpdatedAt)
        }
    }

    var historyLimit: HistoryLimit { syncedHistoryLimit.historyLimit }
    /// When the history limit was last chosen. `distantPast` means "never explicitly chosen on
    /// this device", which lets any device that has made a real choice win the first sync
    /// without silently resizing anyone's history on upgrade.
    var historyLimitUpdatedAt: Date { syncedHistoryLimit.updatedAt }
    var syncedSettings: SyncedSettings { syncedHistoryLimit.current }
    /// Auto-delete window in minutes (0 = keep forever). Synced: expiry mints tombstones that
    /// propagate, so the window must be one account-wide choice.
    var retentionMinutes: Int {
        syncedHistoryLimit.current.retentionMinutes ?? SettingsDefaults.retentionMinutes
    }
    /// The "Keep clips for" choice. A window an earlier build stored rounds up to the next choice, so nothing is deleted early.
    var keepFor: KeepFor { KeepFor.migrated(fromMinutes: retentionMinutes) }
    private(set) var syncRoute: SyncRoute
    var syncEnabled: Bool {
        get { syncRoute == .icloud }
        set {
            guard syncRoute != .yourServer else { return }
            setSyncRoute(newValue ? .icloud : .off)
        }
    }

    var serverAddressDraft: String {
        get { defaults?.string(forKey: Self.serverAddressDraftKey) ?? "" }
        set { defaults?.set(newValue, forKey: Self.serverAddressDraftKey) }
    }

    func clearServerAddressDraft() {
        defaults?.removeObject(forKey: Self.serverAddressDraftKey)
    }

    private static let serverAddressDraftKey = "serverSyncAddressDraft"

    static func storedSyncRoute(in defaults: UserDefaults?) -> SyncRoute {
        SyncRoute(stored: defaults?.string(forKey: SettingsKeys.syncRoute),
                  legacyICloudEnabled: defaults?.object(forKey: SettingsKeys.syncEnabled) as? Bool
                      ?? SettingsDefaults.syncEnabled)
    }

    func setSyncRoute(_ route: SyncRoute) {
        syncRoute = route
        defaults?.set(route.rawValue, forKey: SettingsKeys.syncRoute)
        defaults?.set(syncEnabled, forKey: SettingsKeys.syncEnabled)
    }
    var includeHistoryInBackups: Bool {
        didSet { defaults?.set(includeHistoryInBackups, forKey: SettingsKeys.includeHistoryInBackups) }
    }
    var hapticsEnabled: Bool {
        didSet { defaults?.set(hapticsEnabled, forKey: SettingsKeys.hapticsEnabled) }
    }
    var appLockEnabled: Bool {
        didSet { defaults?.set(appLockEnabled, forKey: SettingsKeys.appLockEnabled) }
    }
    var appLockTimeout: AppLockTimeout {
        didSet { defaults?.set(appLockTimeout.rawValue, forKey: SettingsKeys.appLockTimeoutSeconds) }
    }
    private(set) var foregroundCaptureMode: IOSForegroundCaptureMode
    var confirmedCaptureMethods: Set<IOSCaptureMethod> {
        didSet {
            defaults?.set(
                confirmedCaptureMethods.map(\.rawValue).sorted(),
                forKey: Self.confirmedCaptureMethodsKey
            )
        }
    }
    var captureSetupCompleted: Bool {
        didSet { defaults?.set(captureSetupCompleted, forKey: Self.captureSetupCompletedKey) }
    }
    /// The settings that sync as fields of their own: dictation vocabulary and word swaps, speech model and
    /// language, per-app styles and the daily digest time.
    private(set) var syncedFields: SyncedSettingFields {
        didSet { persistSyncedFields() }
    }
    let storageUnavailable: Bool

    private static let syncedFieldsKey = "iosSyncedSettingFields"
    private static let confirmedCaptureMethodsKey = "iosConfirmedCaptureMethods"
    private static let captureSetupCompletedKey = "iosCaptureSetupCompleted"
    static let foregroundCaptureModeKey = "iosForegroundCaptureMode"
    private static let shareCaptureSource = "Share"
    private static let shortcutCaptureSources: Set<String> = ["Shortcuts", "Action Button"]

    private let defaults: UserDefaults?

    @MainActor
    private struct StoredValues {
        let themeID: String
        let viewMode: ClipViewMode
        let density: ClipDensity
        let syncedHistoryLimit: SyncedHistoryLimit
        let syncRoute: SyncRoute
        let includeHistoryInBackups: Bool
        let hapticsEnabled: Bool
        let appLockEnabled: Bool
        let appLockTimeout: AppLockTimeout
        let foregroundCaptureMode: IOSForegroundCaptureMode
        let confirmedCaptureMethods: Set<IOSCaptureMethod>
        let captureSetupCompleted: Bool
        let syncedFields: SyncedSettingFields

        init(defaults: UserDefaults?, defaultsMayBeUnreadable: Bool = false) {
            themeID = defaults?.string(forKey: SettingsKeys.themeID) ?? SettingsDefaults.themeID
            viewMode = ClipViewMode(
                rawValue: defaults?.string(forKey: SettingsKeys.viewMode) ?? ""
            ) ?? SettingsDefaults.viewMode
            density = ClipDensity(
                rawValue: defaults?.string(forKey: SettingsKeys.density) ?? ""
            ) ?? SettingsDefaults.density
            syncedHistoryLimit = SyncedHistoryLimit(
                historyLimit: HistoryLimit(
                    rawValue: defaults?.integer(forKey: SettingsKeys.historyLimit) ?? -1
                ) ?? SettingsDefaults.historyLimit,
                retentionMinutes: defaults.map {
                    IOSSettings.initialRetentionMinutes(in: $0, defaultsMayBeUnreadable: defaultsMayBeUnreadable)
                } ?? SettingsDefaults.retentionMinutes,
                updatedAt: defaults?.object(forKey: SettingsKeys.historyLimitUpdatedAt) as? Date
                    ?? .distantPast
            )
            syncRoute = IOSSettings.storedSyncRoute(in: defaults)
            includeHistoryInBackups = defaults?.bool(forKey: SettingsKeys.includeHistoryInBackups) ?? false
            hapticsEnabled = defaults?.object(forKey: SettingsKeys.hapticsEnabled) as? Bool ?? true
            appLockEnabled = defaults?.bool(forKey: SettingsKeys.appLockEnabled) ?? SettingsDefaults.appLockEnabled
            appLockTimeout = AppLockTimeout(storedSeconds: defaults?.object(forKey: SettingsKeys.appLockTimeoutSeconds) as? Int)
            foregroundCaptureMode = IOSForegroundCaptureMode(
                rawValue: defaults?.string(forKey: IOSSettings.foregroundCaptureModeKey) ?? ""
            ) ?? .undecided
            confirmedCaptureMethods = Set(
                defaults?.stringArray(forKey: IOSSettings.confirmedCaptureMethodsKey)?
                    .compactMap(IOSCaptureMethod.init(rawValue:)) ?? []
            )
            captureSetupCompleted =
                defaults?.object(forKey: IOSSettings.captureSetupCompletedKey) as? Bool ?? false
            syncedFields = IOSSettings.storedSyncedFields(in: defaults)
        }
    }

    /// `defaultsMayBeUnreadable` is for a launch before the first unlock, when the defaults can
    /// read as empty: nothing is seeded over the real values until `reloadAfterDefaultsReadable()`.
    init(defaults: UserDefaults? = AppGroupContext.live()?.defaults, defaultsMayBeUnreadable: Bool = false) {
        self.defaults = defaults
        self.storageUnavailable = defaults == nil
        let stored = StoredValues(defaults: defaults, defaultsMayBeUnreadable: defaultsMayBeUnreadable)
        self.themeID = stored.themeID
        self.viewMode = stored.viewMode
        self.density = stored.density
        self.syncedHistoryLimit = stored.syncedHistoryLimit
        self.syncRoute = stored.syncRoute
        self.includeHistoryInBackups = stored.includeHistoryInBackups
        self.hapticsEnabled = stored.hapticsEnabled
        self.appLockEnabled = stored.appLockEnabled
        self.appLockTimeout = stored.appLockTimeout
        self.foregroundCaptureMode = stored.foregroundCaptureMode
        self.confirmedCaptureMethods = stored.confirmedCaptureMethods
        self.captureSetupCompleted = stored.captureSetupCompleted
        self.syncedFields = stored.syncedFields
        if !defaultsMayBeUnreadable {
            seedDefaults()
        }
    }

    func reloadAfterDefaultsReadable() {
        let stored = StoredValues(defaults: defaults)
        themeID = stored.themeID
        viewMode = stored.viewMode
        density = stored.density
        syncedHistoryLimit = stored.syncedHistoryLimit
        syncRoute = stored.syncRoute
        includeHistoryInBackups = stored.includeHistoryInBackups
        hapticsEnabled = stored.hapticsEnabled
        appLockEnabled = stored.appLockEnabled
        appLockTimeout = stored.appLockTimeout
        foregroundCaptureMode = stored.foregroundCaptureMode
        confirmedCaptureMethods = stored.confirmedCaptureMethods
        captureSetupCompleted = stored.captureSetupCompleted
        syncedFields = stored.syncedFields
        seedDefaults()
    }

    /// A fresh install, with no stored settings at all, starts at the default "Keep clips for" choice.
    /// An install that stored settings keeps its window, and one that never chose stays at Forever.
    /// Defaults that may read as empty before the first unlock never count as a fresh install.
    private static func initialRetentionMinutes(in defaults: UserDefaults, defaultsMayBeUnreadable: Bool) -> Int {
        let keys = [
            SettingsKeys.themeID, SettingsKeys.historyLimit, SettingsKeys.retentionMinutes,
            SettingsKeys.legacyRetentionDays
        ]
        guard defaultsMayBeUnreadable || keys.contains(where: { defaults.object(forKey: $0) != nil }) else {
            return KeepFor.defaultChoice.minutes
        }
        return SettingsDefaults.storedRetentionMinutes(in: defaults)
    }

    /// Seed missing keys so the store and extensions apply the same limits as the UI.
    private func seedDefaults() {
        guard let defaults else { return }
        if defaults.object(forKey: SettingsKeys.historyLimit) == nil {
            defaults.set(historyLimit.rawValue, forKey: SettingsKeys.historyLimit)
        }
        if defaults.object(forKey: SettingsKeys.historyLimitUpdatedAt) == nil {
            defaults.set(historyLimitUpdatedAt, forKey: SettingsKeys.historyLimitUpdatedAt)
        }
        if defaults.object(forKey: SettingsKeys.retentionMinutes) == nil {
            defaults.set(retentionMinutes, forKey: SettingsKeys.retentionMinutes)
        }
        if defaults.object(forKey: SettingsKeys.themeID) == nil {
            defaults.set(themeID, forKey: SettingsKeys.themeID)
        }
        if defaults.object(forKey: SettingsKeys.viewMode) == nil {
            defaults.set(viewMode.rawValue, forKey: SettingsKeys.viewMode)
        }
        if defaults.object(forKey: SettingsKeys.density) == nil {
            defaults.set(density.rawValue, forKey: SettingsKeys.density)
        }
        if defaults.string(forKey: SettingsKeys.syncRoute) != syncRoute.rawValue
            || defaults.object(forKey: SettingsKeys.syncEnabled) as? Bool != syncEnabled {
            setSyncRoute(syncRoute)
        }
        if defaults.object(forKey: SettingsKeys.hapticsEnabled) == nil {
            defaults.set(hapticsEnabled, forKey: SettingsKeys.hapticsEnabled)
        }
        if defaults.object(forKey: SettingsKeys.appLockEnabled) == nil {
            defaults.set(appLockEnabled, forKey: SettingsKeys.appLockEnabled)
        }
        if defaults.object(forKey: SettingsKeys.appLockTimeoutSeconds) == nil {
            defaults.set(appLockTimeout.rawValue, forKey: SettingsKeys.appLockTimeoutSeconds)
        }
        if defaults.object(forKey: Self.confirmedCaptureMethodsKey) == nil {
            defaults.set([String](), forKey: Self.confirmedCaptureMethodsKey)
        }
        if defaults.object(forKey: Self.captureSetupCompletedKey) == nil {
            defaults.set(captureSetupCompleted, forKey: Self.captureSetupCompletedKey)
        }
    }

    private static func storedSyncedFields(in defaults: UserDefaults?) -> SyncedSettingFields {
        guard let data = defaults?.data(forKey: syncedFieldsKey) else { return SyncedSettingFields() }
        do {
            return SyncedSettingFields(try JSONDecoder().decode([String: LauncherField<ItemJSON>].self, from: data))
        } catch {
            clipStoreLog.error("Could not read the synced setting fields; starting without them.")
            return SyncedSettingFields()
        }
    }

    private func persistSyncedFields() {
        guard let defaults else { return }
        do {
            defaults.set(try JSONEncoder().encode(syncedFields.fields), forKey: Self.syncedFieldsKey)
        } catch {
            clipStoreLog.error("Could not save the synced setting fields.")
        }
    }

    /// A local choice of one of the synced fields, stamped now and published to the other devices.
    func chooseFields(
        _ change: (inout SyncedSettingFields, Date) throws(SyncedSettingFieldsError) -> Void
    ) throws(SyncedSettingFieldsError) {
        var next = syncedFields
        try change(&next, Date())
        guard next != syncedFields else { return }
        syncedFields = next
        NotificationCenter.default.post(name: .yankSyncedSettingsChanged, object: nil)
    }

    /// The fields another device settled on. Stays silent on `.yankSyncedSettingsChanged` so they are not
    /// echoed back where they came from.
    func adoptSyncedFields(_ fields: SyncedSettingFields) {
        syncedFields = fields
    }

    func setHistoryLimit(_ value: HistoryLimit) {
        guard syncedHistoryLimit.choose(value) else { return }
        NotificationCenter.default.post(name: .yankSyncedSettingsChanged, object: nil)
    }

    /// The count limit is no longer chosen, so a choice also publishes the largest limit older builds understand.
    func setKeepFor(_ value: KeepFor) {
        let limitChanged = syncedHistoryLimit.choose(.unlimited)
        let windowChanged = syncedHistoryLimit.chooseRetentionMinutes(value.minutes)
        guard limitChanged || windowChanged else { return }
        NotificationCenter.default.post(name: .yankSyncedSettingsChanged, object: nil)
    }

    func setRetentionMinutes(_ value: Int) {
        guard syncedHistoryLimit.chooseRetentionMinutes(value) else { return }
        NotificationCenter.default.post(name: .yankSyncedSettingsChanged, object: nil)
    }

    /// A history-limit change adopted from another device. Stays silent on
    /// `.yankSyncedSettingsChanged` so the value is not echoed back where it came from.
    func adoptHistoryLimit(_ settings: SyncedSettings) {
        syncedHistoryLimit.adopt(settings)
    }

    func setCaptureMethod(_ method: IOSCaptureMethod, confirmed: Bool) {
        if confirmed {
            confirmedCaptureMethods.insert(method)
        } else {
            confirmedCaptureMethods.remove(method)
        }
        if confirmedCaptureMethods.count == IOSCaptureMethod.allCases.count {
            captureSetupCompleted = true
        }
    }

    func completeCaptureSetup() {
        captureSetupCompleted = true
    }

    /// A decided privacy mode is active only after the App Group defaults accept it.
    /// Without shared defaults, remaining undecided keeps every foreground pasteboard
    /// boundary disabled rather than relying on an in-memory choice that cannot persist.
    @discardableResult
    func setForegroundCaptureMode(_ mode: IOSForegroundCaptureMode) -> Bool {
        switch mode {
        case .undecided:
            foregroundCaptureMode = .undecided
            guard let defaults else { return true }
            defaults.removeObject(forKey: Self.foregroundCaptureModeKey)
            guard defaults.object(forKey: Self.foregroundCaptureModeKey) == nil else {
                return false
            }
            return true
        case .automatic, .explicitOnly:
            guard let defaults else {
                foregroundCaptureMode = .undecided
                return false
            }
            defaults.set(mode.rawValue, forKey: Self.foregroundCaptureModeKey)
            guard defaults.string(forKey: Self.foregroundCaptureModeKey) == mode.rawValue else {
                defaults.removeObject(forKey: Self.foregroundCaptureModeKey)
                foregroundCaptureMode = .undecided
                return false
            }
            foregroundCaptureMode = mode
            return true
        }
    }

    /// A successful capture is stronger evidence than setup copy, so preserve it as confirmed.
    /// The keyboard remains user-confirmed because iOS exposes no supported way to identify Yank
    /// among the enabled third-party keyboards.
    func recordSuccessfulCaptureMethods(from sources: Set<String>) {
        var updatedMethods = confirmedCaptureMethods
        for source in sources {
            if source == Self.shareCaptureSource {
                updatedMethods.insert(.shareSheet)
            } else if Self.shortcutCaptureSources.contains(source) {
                updatedMethods.insert(.shortcut)
            }
        }
        if updatedMethods != confirmedCaptureMethods {
            confirmedCaptureMethods = updatedMethods
        }
        if !sources.isEmpty && !captureSetupCompleted {
            captureSetupCompleted = true
        }
    }

    var theme: AppTheme { AppTheme.from(id: themeID) }
}
