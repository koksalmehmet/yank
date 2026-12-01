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
        if let remote {
            let json = try encodeItem(remote)
            let incumbent = try decodeItem(SettingsWire.self, json)
            if local.map({ $0.updatedAt <= incumbent.updatedAt || $0.updatedAt == entries?.keptAt }) ?? true {
                return [try SyncLocalItem(id: Self.id, json: json, newestChange: incumbent.updatedAt.date)]
            }
        }
        guard let local else { return [] }
        var known = try decodeItem(ItemObject.self, encodeItem(local))
        if local.retentionMinutes == nil {
            known["retentionMinutes"] = remote?["retentionMinutes"]
            known["retentionDays"] = remote?["retentionDays"]
        }
        let extras = remote?.unknown(excluding: SettingsWire.keys) ?? [:]
        let json = try encodeItem(known.addingUnknown(extras))
        return [try SyncLocalItem(id: Self.id, json: json, newestChange: local.updatedAt.date)]
    }

    public func newestChange(in item: SyncIncomingItem) throws(SyncError) -> Date {
        try decode(item).updatedAt.date
    }

    public func merge(_ items: [SyncIncomingItem]) throws(SyncError) -> SyncMergeResult {
        var entries = metadata.entries
        var adopted: SyncedSettings?
        for item in items {
            let remote = try decode(item)
            let current = adopted ?? store.syncedSettings
            let currentTime = try current.map { settings throws(SyncError) in try ItemTime(settings.updatedAt) }
            let local = try current.flatMap { settings throws(SyncError) in
                settings.wasChosen ? try ["updatedAt": SettingsWire(settings).version()] : nil
            } ?? [:]
            if let settings = remote.settings, currentTime.map({ remote.updatedAt > $0 }) ?? true {
                adopted = settings
            }
            entries[Self.id, default: .init()].extras = try decodeItem(ItemObject.self, item.json)
            entries[Self.id, default: .init()].receive(["updatedAt": try remote.version()], local: local)
        }
        try metadata.save(entries)
        if let adopted { try apply(adopted) }
        return try SyncMergeResult(items: localItems())
    }

    public func acknowledge(_ item: SyncIncomingItem, at position: UInt64) throws(SyncError) {
        var entries = metadata.entries
        entries[Self.id, default: .init()].settle(["updatedAt": try decode(item).version()])
        entries[Self.id, default: .init()].extras = try decodeItem(ItemObject.self, item.json)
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
        return [Self.id: .init(settled: ["updatedAt": try remote.version()],
                               extras: try decodeItem(ItemObject.self, incoming.json))]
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
        guard let limit = HistoryLimit(rawValue: historyLimit) else { return nil }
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
