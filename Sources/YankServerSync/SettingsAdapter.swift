// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

#if os(Windows)
@MainActor
public protocol DurableSyncedSettingsStore: SyncedSettingsStore {
    func applySyncedSettingsDurably(_ settings: SyncedSettings) throws
}
#endif

@MainActor
public final class SettingsAdapter: SyncCollectionAdapter {
    public nonisolated let collection: RecordCollection = .settings
    private static let id = Data(repeating: 0, count: 16)
    private let store: any SyncedSettingsStore
    private let defaults: SyncedSettings
    private let metadata: SyncMetadata

    public init(store: any SyncedSettingsStore, defaultHistoryLimit: HistoryLimit,
                defaultRetentionMinutes: Int = 0, metadataDirectory: URL) throws(SyncError) {
        self.store = store
        defaults = SyncedSettings(historyLimit: defaultHistoryLimit, retentionMinutes: defaultRetentionMinutes,
                                  updatedAt: .distantPast)
        metadata = try SyncMetadata(directory: metadataDirectory, collection: .settings)
    }

    public func localItems() throws(SyncError) -> [SyncLocalItem] {
        let entries = metadata.entries[Self.id]
        let remote = entries?.extras
        let local = try store.syncedSettings.flatMap { settings throws(SyncError) in
            settings.wasChosen ? try SettingsWire(settings) : nil
        }
        var base: ItemObject?
        var newest = Date.distantPast
        if let remote {
            let json = try encodeItem(remote)
            let incumbent = try decodeItem(SettingsWire.self, json)
            if local.map({ $0.updatedAt <= incumbent.updatedAt || $0.updatedAt == entries?.keptAt }) ?? true {
                base = remote
                newest = incumbent.updatedAt.date
            }
        }
        if base == nil, let local {
            var known = try decodeItem(ItemObject.self, encodeItem(local))
            if local.retentionMinutes == nil {
                known["retentionMinutes"] = remote?["retentionMinutes"]
                known["retentionDays"] = remote?["retentionDays"]
            }
            let extras = remote?.unknown(excluding: SettingsWire.keys) ?? [:]
            base = known.addingUnknown(extras)
            newest = local.updatedAt.date
        }
        let merged = SyncedSettingFields.reconcile(parseFields(in: remote ?? [:]), store.syncedFields)
        var item: ItemObject
        if let base {
            item = base
        } else if !merged.isEmpty {
            item = Self.noOpinion
        } else {
            return []
        }
        for (key, field) in merged.fields {
            item[key] = .object(["value": field.value,
                                 "changedAt": .integer(try ItemTime(field.changedAt).milliseconds)])
            newest = max(newest, field.changedAt)
        }
        return [try SyncLocalItem(id: Self.id, json: encodeItem(item), newestChange: newest)]
    }

    /// The record of a device that has chosen a settings field but never the retention: the largest history
    /// limit older readers know, no retention keys and the time 0, which every reader takes as no opinion.
    private static let noOpinion: ItemObject = [
        "historyLimit": .integer(Int64(HistoryLimit.unlimited.rawValue)),
        "updatedAt": .integer(0)
    ]

    public func newestChange(in item: SyncIncomingItem) throws(SyncError) -> Date {
        let fields = try parseFields(in: decodeItem(ItemObject.self, item.json))
        return try fields.fields.values.map(\.changedAt).reduce(decode(item).updatedAt.date, max)
    }

    public func merge(_ items: [SyncIncomingItem]) throws(SyncError) -> SyncMergeResult {
        var entries = metadata.entries
        var adopted: SyncedSettings?
        var adoptedFields: SyncedSettingFields?
        for item in items {
            let remote = try decode(item)
            let current = adopted ?? store.syncedSettings
            let currentTime = try current.map { settings throws(SyncError) in try ItemTime(settings.updatedAt) }
            var local = try current.flatMap { settings throws(SyncError) in
                settings.wasChosen ? try ["updatedAt": SettingsWire(settings).version()] : nil
            } ?? [:]
            if let settings = remote.settings, currentTime.map({ remote.updatedAt > $0 }) ?? true {
                adopted = settings
            }
            let object = try decodeItem(ItemObject.self, item.json)
            let remoteFields = parseFields(in: object)
            let localFields = adoptedFields ?? store.syncedFields
            let settled = SyncedSettingFields.reconcile(localFields, remoteFields)
            if settled != localFields { adoptedFields = settled }
            local.merge(try versions(of: localFields)) { _, field in field }
            var received = ["updatedAt": try remote.version()]
            received.merge(try versions(of: remoteFields)) { _, field in field }
            entries[Self.id, default: .init()].extras = object
            entries[Self.id, default: .init()].receive(received, local: local)
        }
        try metadata.save(entries)
        if let adopted { try apply(adopted) }
        if let adoptedFields { store.applySyncedFields(adoptedFields) }
        return try SyncMergeResult(items: localItems())
    }

    public func acknowledge(_ item: SyncIncomingItem, at position: UInt64) throws(SyncError) {
        var entries = metadata.entries
        let object = try decodeItem(ItemObject.self, item.json)
        var settled = ["updatedAt": try decode(item).version()]
        settled.merge(try versions(of: parseFields(in: object))) { _, field in field }
        entries[Self.id, default: .init()].settle(settled)
        entries[Self.id, default: .init()].extras = object
        try metadata.save(entries)
    }

    public func rebase(on items: [SyncIncomingItem], baselines: [Data: SyncRebaseBaseline]) throws(SyncError) {
        guard items.count <= 1 else { throw .invalidRecord }
        let incoming = items.first
        let remote = try incoming.map { item throws(SyncError) in try decode(item) }
        let current = store.syncedSettings
        let local = try current.flatMap { settings throws(SyncError) in
            settings.wasChosen ? try SettingsWire(settings) : nil
        }
        let entry = metadata.entries[Self.id] ?? .init()
        let hasLocalChange = try local.map { value throws(SyncError) in
            guard value.updatedAt != entry.keptAt else { return false }
            return try entry.localChanges(["updatedAt": value.version()], baseline: baselines[Self.id])
                .contains("updatedAt")
        } ?? false
        var entries = try successorEntry(incoming, remote: remote)
        try rebaseFields(remote: incoming, entry: entry, baselines: baselines)
        if let remote {
            let currentTime = try current.map { settings throws(SyncError) in try ItemTime(settings.updatedAt) }
            if let local, local.updatedAt > remote.updatedAt {
                if !hasLocalChange { entries[Self.id]?.keptAt = local.updatedAt }
            } else if let settings = remote.settings, currentTime.map({ remote.updatedAt > $0 }) ?? true {
                try apply(settings)
            }
        } else if !hasLocalChange {
            try apply(defaults)
        }
        try metadata.save(entries)
    }

    private func apply(_ settings: SyncedSettings) throws(SyncError) {
        #if os(Windows)
        if let durable = store as? any DurableSyncedSettingsStore {
            do { try durable.applySyncedSettingsDurably(settings) }
            catch { throw .inputOutput }
            return
        }
        #endif
        store.applySyncedSettings(settings)
    }

    public func hasFile(recordID: Data, name: String, content: SyncFileContent) -> Bool { false }

    public func receiveFile(at file: URL, recordID: Data, name: String, content: SyncFileContent) throws(SyncError) {
        throw .invalidFileDescriptor
    }

    public func fileForUpload(named name: String, in item: SyncLocalItem) throws(SyncError) -> URL {
        throw .invalidFileDescriptor
    }

    private func decode(_ item: SyncIncomingItem) throws(SyncError) -> SettingsWire {
        guard item.id == Self.id, item.files.isEmpty else { throw .invalidRecord }
        return try decodeItem(SettingsWire.self, item.json)
    }

    private func successorEntry(_ incoming: SyncIncomingItem?, remote: SettingsWire?)
        throws(SyncError) -> [Data: SyncMetadata.Entry] {
        guard let incoming, let remote else { return [:] }
        let object = try decodeItem(ItemObject.self, incoming.json)
        var settled = ["updatedAt": try remote.version()]
        settled.merge(try versions(of: parseFields(in: object))) { _, field in field }
        return [Self.id: .init(settled: settled, extras: object)]
    }

    /// After the account's records were replaced, the server's fields stand, except the ones changed here that
    /// the server has not seen and that are not older than its copy.
    private func rebaseFields(remote incoming: SyncIncomingItem?, entry: SyncMetadata.Entry,
                              baselines: [Data: SyncRebaseBaseline]) throws(SyncError) {
        let remote = try incoming.map { item throws(SyncError) in
            try parseFields(in: decodeItem(ItemObject.self, item.json))
        } ?? SyncedSettingFields()
        let local = store.syncedFields
        let changes = try entry.localChanges(versions(of: local), baseline: baselines[Self.id])
        var result = remote.fields
        for (key, field) in local.fields where changes.contains(Self.fieldPrefix + key) {
            if let other = result[key], field.changedAt < other.changedAt { continue }
            result[key] = field
        }
        let settled = SyncedSettingFields(result)
        if settled != local { store.applySyncedFields(settled) }
    }

    private static let fieldPrefix = "field."

    /// A field whose change time is not a time cannot be ordered, so it is skipped and the other fields still
    /// sync, as the rule for a value of the wrong type says.
    private func parseFields(in object: ItemObject) -> SyncedSettingFields {
        var result: [String: LauncherField<ItemJSON>] = [:]
        for key in SyncedSettingFields.Key.allCases.map(\.rawValue) {
            guard case .object(let body)? = object[key], let clock = body["changedAt"] else { continue }
            let time: ItemTime
            do { time = try decodeItem(ItemTime.self, encodeItem(clock)) } catch { continue }
            result[key] = .init(value: body["value"] ?? .null, changedAt: time.date)
        }
        return SyncedSettingFields(result)
    }

    private func versions(of fields: SyncedSettingFields) throws(SyncError) -> [String: FieldVersion] {
        var result: [String: FieldVersion] = [:]
        for (key, field) in fields.fields {
            result[Self.fieldPrefix + key] = try FieldVersion(field.value, at: ItemTime(field.changedAt))
        }
        return result
    }
}

private struct SettingsWire: Codable {
    let historyLimit: Int
    let retentionMinutes: Int?
    let retentionDays: Int?
    let updatedAt: ItemTime

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case historyLimit, retentionMinutes, retentionDays, updatedAt
    }

    static let keys = Set(CodingKeys.allCases.map(\.rawValue))

    init(_ settings: SyncedSettings) throws(SyncError) {
        historyLimit = settings.historyLimit.rawValue
        retentionMinutes = settings.retentionMinutes
        retentionDays = retentionMinutes.flatMap { Self.legacyDays($0) }
        updatedAt = try ItemTime(settings.updatedAt)
    }

    var settings: SyncedSettings? {
        guard updatedAt.milliseconds > 0, let limit = HistoryLimit(rawValue: historyLimit) else { return nil }
        let retention: Int?
        if let days = retentionDays, days >= 0, days <= Int.max / SyncedSettings.minutesPerDay {
            if let minutes = retentionMinutes, Self.legacyDays(minutes) == days {
                retention = minutes
            } else {
                retention = days * SyncedSettings.minutesPerDay
            }
        } else {
            retention = nil
        }
        return SyncedSettings(historyLimit: limit, retentionMinutes: retention, updatedAt: updatedAt.date)
    }

    func version() throws(SyncError) -> FieldVersion { try FieldVersion(self, at: updatedAt) }

    private static func legacyDays(_ minutes: Int) -> Int? {
        guard minutes >= 0, minutes <= Int.max - SyncedSettings.minutesPerDay else { return nil }
        return SyncedSettings.legacyDays(forMinutes: minutes)
    }
}
