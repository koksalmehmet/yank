// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankSync
#endif

/// A name or word the speech engine should prefer, and spellings it tends to write for it.
public struct SpeechVocabularyEntry: Codable, Equatable, Sendable {
    public var term: String
    public var soundsLike: [String]?

    public init(term: String, soundsLike: [String]? = nil) {
        self.term = term
        self.soundsLike = soundsLike
    }
}

/// A word swap applied to dictated text, whole words, ignoring case in `from`.
public struct WordReplacement: Codable, Equatable, Sendable {
    public var from: String
    public var to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

public enum WritingStyle: String, Codable, CaseIterable, Sendable {
    case formal, casual, concise, verbatim
}

/// How dictated text reads in one app. `app` is a bundle id on macOS and iOS, a lowercase executable name
/// on Windows, a desktop file id on Linux and a package name on Android.
public struct AppStyle: Codable, Equatable, Sendable {
    public var platform: String
    public var app: String
    public var name: String
    public var style: WritingStyle

    public init(platform: String, app: String, name: String, style: WritingStyle) {
        self.platform = platform
        self.app = app
        self.name = name
        self.style = style
    }
}

public struct DigestSetting: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// Time of day in minutes, 0 to 1439, in the device's own time zone.
    public var minutes: Int

    public init(enabled: Bool, minutes: Int) {
        self.enabled = enabled
        self.minutes = minutes
    }

    public static let standard = DigestSetting(enabled: true, minutes: 8 * 60)
}

public enum SyncedSettingFieldsError: Error, Equatable, Sendable {
    /// The value is outside what `docs/SYNC-ITEMS.md` allows for the field.
    case outOfRange
}

/// The settings that sync as fields of their own, beside the retention choice. Each key keeps its value and
/// change time. A reader ignores a value of the wrong type or outside its range, and keeps it for the next
/// write. The rules are `docs/SYNC-ITEMS.md`, "Settings fields beyond retention".
public struct SyncedSettingFields: Equatable, Sendable {
    public enum Key: String, CaseIterable, Sendable {
        case vocabulary, replacements, appStyles, autoClearSeconds, cleanLinks
        case speechModel, speechLanguage, digest
    }

    public static let maxVocabulary = 500
    public static let maxReplacements = 500
    public static let maxAppStyles = 200
    public static let maxAutoClearSeconds = 3_600
    public static let minutesPerDay = 1_440

    private static let termLength = 1...64
    private static let soundsLikeLength = 2...64
    private static let maxSoundsLike = 8
    private static let fromLength = 1...128
    private static let maxTo = 256
    private static let appLength = 1...256
    private static let maxStyleName = 64
    private static let modelLength = 1...64
    private static let maxLanguage = 35

    public private(set) var fields: [String: LauncherField<ItemJSON>]

    /// Keeps only the keys this build knows. Unknown keys stay in the sync record, not here.
    public init(_ fields: [String: LauncherField<ItemJSON>] = [:]) {
        let known = Set(Key.allCases.map(\.rawValue))
        self.fields = fields.filter { known.contains($0.key) }
    }

    public var isEmpty: Bool { fields.isEmpty }

    public func changedAt(_ key: Key) -> Date? { fields[key.rawValue]?.changedAt }

    public var vocabulary: [SpeechVocabularyEntry]? {
        decoded(.vocabulary, as: [SpeechVocabularyEntry].self).flatMap { Self.valid(vocabulary: $0) ? $0 : nil }
    }

    public var replacements: [WordReplacement]? {
        decoded(.replacements, as: [WordReplacement].self).flatMap { Self.valid(replacements: $0) ? $0 : nil }
    }

    /// A style this build cannot read, such as one a newer version added, is skipped here and kept in the field
    /// when this build writes the styles back.
    public var appStyles: [AppStyle]? {
        decodedEntries(.appStyles, as: AppStyle.self).flatMap { Self.valid(appStyles: $0) ? $0 : nil }
    }

    public var autoClearSeconds: Int? {
        decoded(.autoClearSeconds, as: Int.self).flatMap { (0...Self.maxAutoClearSeconds).contains($0) ? $0 : nil }
    }

    public var cleanLinks: Bool? { decoded(.cleanLinks, as: Bool.self) }

    public var speechModel: String? {
        decoded(.speechModel, as: String.self).flatMap { Self.valid(model: $0) ? $0 : nil }
    }

    public var speechLanguage: String? {
        decoded(.speechLanguage, as: String.self).flatMap { Self.valid(language: $0) ? $0 : nil }
    }

    /// The digest choice, or `DigestSetting.standard` when nobody has chosen one.
    public var digest: DigestSetting {
        decoded(.digest, as: DigestSetting.self).flatMap { (0..<Self.minutesPerDay).contains($0.minutes) ? $0 : nil }
            ?? .standard
    }

    // MARK: Changes

    public mutating func setVocabulary(_ value: [SpeechVocabularyEntry], now: Date) throws(SyncedSettingFieldsError) {
        guard Self.valid(vocabulary: value) else { throw .outOfRange }
        try put(.vocabulary, value, now)
    }

    public mutating func setReplacements(_ value: [WordReplacement], now: Date) throws(SyncedSettingFieldsError) {
        guard Self.valid(replacements: value) else { throw .outOfRange }
        try put(.replacements, value, now)
    }

    public mutating func setAppStyles(_ value: [AppStyle], now: Date) throws(SyncedSettingFieldsError) {
        guard Self.valid(appStyles: value) else { throw .outOfRange }
        let unread = unreadEntries(.appStyles, as: AppStyle.self)
        guard value.count + unread.count <= Self.maxAppStyles else { throw .outOfRange }
        try put(.appStyles, value, now, keeping: unread)
    }

    public mutating func setAutoClearSeconds(_ value: Int, now: Date) throws(SyncedSettingFieldsError) {
        guard (0...Self.maxAutoClearSeconds).contains(value) else { throw .outOfRange }
        try put(.autoClearSeconds, value, now)
    }

    public mutating func setCleanLinks(_ value: Bool, now: Date) throws(SyncedSettingFieldsError) {
        try put(.cleanLinks, value, now)
    }

    public mutating func setSpeechModel(_ value: String, now: Date) throws(SyncedSettingFieldsError) {
        guard Self.valid(model: value) else { throw .outOfRange }
        try put(.speechModel, value, now)
    }

    public mutating func setSpeechLanguage(_ value: String, now: Date) throws(SyncedSettingFieldsError) {
        guard Self.valid(language: value) else { throw .outOfRange }
        try put(.speechLanguage, value, now)
    }

    public mutating func setDigest(_ value: DigestSetting, now: Date) throws(SyncedSettingFieldsError) {
        guard (0..<Self.minutesPerDay).contains(value.minutes) else { throw .outOfRange }
        try put(.digest, value, now)
    }

    /// The fields two devices agree on: per key, the larger change time wins and an equal time takes the larger
    /// JSON text. A key only one side has stays.
    public static func reconcile(_ a: Self, _ b: Self) -> Self {
        var merged = a.fields
        for (key, field) in b.fields {
            merged[key] = a.fields[key].map { LauncherField.reconcile($0, field, orderedBy: savedValuePrecedes) } ?? field
        }
        return Self(merged)
    }

    // MARK: Checks

    private static func valid(vocabulary: [SpeechVocabularyEntry]) -> Bool {
        vocabulary.count <= maxVocabulary && vocabulary.allSatisfy { entry in
            termLength.contains(entry.term.scalarCount)
                && (entry.soundsLike ?? []).count <= maxSoundsLike
                && (entry.soundsLike ?? []).allSatisfy { soundsLikeLength.contains($0.scalarCount) }
        }
    }

    private static func valid(replacements: [WordReplacement]) -> Bool {
        replacements.count <= maxReplacements
            && replacements.allSatisfy { fromLength.contains($0.from.scalarCount) && $0.to.scalarCount <= maxTo }
    }

    private static func valid(appStyles: [AppStyle]) -> Bool {
        appStyles.count <= maxAppStyles && appStyles.allSatisfy {
            !$0.platform.isEmpty && appLength.contains($0.app.scalarCount) && $0.name.scalarCount <= maxStyleName
        }
    }

    private static func valid(model: String) -> Bool {
        modelLength.contains(model.scalarCount) && model.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "_" || $0 == "-"
        }
    }

    private static func valid(language: String) -> Bool {
        !language.isEmpty && language.scalarCount <= maxLanguage
    }

    private func decoded<T: Decodable>(_ key: Key, as type: T.Type) -> T? {
        guard let value = fields[key.rawValue]?.value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func decodedEntries<T: Decodable>(_ key: Key, as type: T.Type) -> [T]? {
        guard case .array(let entries)? = fields[key.rawValue]?.value else { return nil }
        return entries.compactMap { Self.decode($0, as: type) }
    }

    /// The entries of an array field that `decodedEntries` skips.
    private func unreadEntries<T: Decodable>(_ key: Key, as type: T.Type) -> [ItemJSON] {
        guard case .array(let entries)? = fields[key.rawValue]?.value else { return [] }
        return entries.filter { Self.decode($0, as: type) == nil }
    }

    private static func decode<T: Decodable>(_ entry: ItemJSON, as type: T.Type) -> T? {
        guard let data = try? JSONEncoder().encode(entry) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Writes `value`. For an array, `extra` are entries kept as they are after the new ones.
    private mutating func put<T: Encodable>(
        _ key: Key, _ value: T, _ now: Date, keeping extra: [ItemJSON] = []
    ) throws(SyncedSettingFieldsError) {
        guard let data = try? JSONEncoder().encode(value),
              var json = try? JSONDecoder().decode(ItemJSON.self, from: data) else { throw .outOfRange }
        if case .array(let entries) = json { json = .array(entries + extra) }
        if var current = fields[key.rawValue] {
            current.update(json, now: now, orderedBy: savedValuePrecedes)
            fields[key.rawValue] = current
        } else {
            fields[key.rawValue] = .init(value: json, changedAt: now)
        }
    }
}

public extension SyncedSettingsStore {
    /// A store that has no fields of its own reports none and drops what it is given.
    var syncedFields: SyncedSettingFields { SyncedSettingFields() }
    func applySyncedFields(_ fields: SyncedSettingFields) {}
}
