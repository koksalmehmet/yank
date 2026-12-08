// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The settings that sync as fields of their own (`docs/SYNC-ITEMS.md`, "Settings fields beyond retention").
extension SettingsManager {
    private static let syncedFieldsKey = "syncedSettingFields"

    /// Clear the system clipboard this long after any copy. Zero is off.
    var autoClearSeconds: Int { syncedFields.autoClearSeconds ?? 0 }

    /// Copy links without tracking parameters.
    var cleanLinks: Bool { syncedFields.cleanLinks ?? false }

    var speechVocabulary: [SpeechVocabularyEntry] { syncedFields.vocabulary ?? [] }

    var wordReplacements: [WordReplacement] { syncedFields.replacements ?? [] }

    /// The styles chosen for apps on a Mac.
    var macAppStyles: [AppStyle] { (syncedFields.appStyles ?? []).filter { $0.platform == Self.syncPlatformName } }

    /// How text dictated into the app reads: the style chosen for it on a Mac, or the plain one.
    func writingStyle(forApp bundleID: String?) -> WritingStyle {
        guard let bundleID else { return .casual }
        return macAppStyles.first { $0.app == bundleID }?.style ?? .casual
    }

    private static let syncPlatformName = "macOS"

    static func storedSyncedFields(in defaults: UserDefaults) -> SyncedSettingFields {
        guard let data = defaults.data(forKey: syncedFieldsKey) else { return SyncedSettingFields() }
        do {
            return SyncedSettingFields(try JSONDecoder().decode([String: LauncherField<ItemJSON>].self, from: data))
        } catch {
            Log.app.error("Could not read the saved synced settings: \(error.localizedDescription, privacy: .private)")
            return SyncedSettingFields()
        }
    }

    /// A choice made on this Mac: the field is stamped with the moment and announced to sync.
    func chooseSyncedField(_ change: (inout SyncedSettingFields) throws(SyncedSettingFieldsError) -> Void) {
        var next = syncedFields
        do { try change(&next) } catch {
            Log.app.error("A setting was out of range and was not saved.")
            return
        }
        guard next != syncedFields else { return }
        storeSyncedFields(next)
        NotificationCenter.default.post(name: .yankSyncedSettingsChanged, object: nil)
    }

    /// Fields adopted from another device. Silent on `.yankSyncedSettingsChanged` so they are not echoed back.
    func adoptSyncedFields(_ fields: SyncedSettingFields) {
        guard fields != syncedFields else { return }
        storeSyncedFields(fields)
    }

    private func storeSyncedFields(_ fields: SyncedSettingFields) {
        syncedFields = fields
        do {
            defaults.set(try JSONEncoder().encode(fields.fields), forKey: Self.syncedFieldsKey)
        } catch {
            Log.app.error("Could not save the synced settings: \(error.localizedDescription, privacy: .private)")
        }
        save()
    }

    /// The times "Empty the clipboard after" offers. A value another device chose is offered too, while it is set.
    static let autoClearChoices = [0, 30, 60, 300, 900]

    static func autoClearLabel(_ seconds: Int) -> String {
        switch seconds {
        case 0: "Never"
        case ..<60: "\(seconds) s"
        case 60: "1 min"
        default: seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds) s"
        }
    }

    func setAutoClearSeconds(_ seconds: Int) {
        chooseSyncedField { fields throws(SyncedSettingFieldsError) in
            try fields.setAutoClearSeconds(seconds, now: .now)
        }
    }

    /// Replaces the styles for Mac apps and keeps the styles other platforms chose.
    func setMacAppStyles(_ styles: [AppStyle]) {
        let others = (syncedFields.appStyles ?? []).filter { $0.platform != Self.syncPlatformName }
        chooseSyncedField { fields throws(SyncedSettingFieldsError) in
            try fields.setAppStyles(others + styles, now: .now)
        }
    }

    func setSpeechLanguage(_ language: String) {
        chooseSyncedField { fields throws(SyncedSettingFieldsError) in
            try fields.setSpeechLanguage(language, now: .now)
        }
    }

    func setSpeechModel(_ id: String) {
        chooseSyncedField { fields throws(SyncedSettingFieldsError) in
            try fields.setSpeechModel(id, now: .now)
        }
    }

    func setDigest(_ digest: DigestSetting) {
        chooseSyncedField { fields throws(SyncedSettingFieldsError) in
            try fields.setDigest(digest, now: .now)
        }
    }

    func setSpeechVocabulary(_ entries: [SpeechVocabularyEntry]) {
        chooseSyncedField { fields throws(SyncedSettingFieldsError) in
            try fields.setVocabulary(entries, now: .now)
        }
    }

    func setWordReplacements(_ replacements: [WordReplacement]) {
        chooseSyncedField { fields throws(SyncedSettingFieldsError) in
            try fields.setReplacements(replacements, now: .now)
        }
    }

    func setCleanLinks(_ enabled: Bool) {
        chooseSyncedField { fields throws(SyncedSettingFieldsError) in
            try fields.setCleanLinks(enabled, now: .now)
        }
    }
}
