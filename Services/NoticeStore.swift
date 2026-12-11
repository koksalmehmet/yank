// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation

/// The `notices` collection on this Mac: short messages between the person's own devices. A notice never
/// changes; an expired one is deleted for good, by whichever device finds it first.
@MainActor
@Observable
final class NoticeStore: OpenedNoticeStore {
    private struct StoredEntry: Codable {
        let id: UUID
        let deletedAt: Date?
        let typeName: String?
        let from: String?
        let to: String?
        let createdAt: Date?
        let expires: Date?
        let title: String?
        let body: String?
        let text: String?
        let detail: ItemJSON?
        let unknown: [String: ItemJSON]?

        init(_ entry: NoticeEntry) {
            switch entry {
            case .deleted(let id, let at):
                self.init(id: id, deletedAt: at, notice: nil)
            case .live(let notice):
                self.init(id: notice.id, deletedAt: nil, notice: notice)
            }
        }

        private init(id: UUID, deletedAt: Date?, notice: Notice?) {
            self.id = id
            self.deletedAt = deletedAt
            typeName = notice?.typeName
            from = notice?.from
            to = notice?.to
            createdAt = notice?.createdAt
            expires = notice?.expires
            title = notice?.title
            body = notice?.body
            text = notice?.text
            detail = notice?.detail
            unknown = notice?.unknown
        }

        var entry: NoticeEntry? {
            if let deletedAt { return .deleted(id: id, at: deletedAt) }
            guard let typeName, let from, let createdAt, let expires else { return nil }
            return .live(Notice(id: id, typeName: typeName, from: from, to: to, createdAt: createdAt,
                                expires: expires, title: title, body: body, text: text, detail: detail,
                                unknown: unknown ?? [:]))
        }
    }

    private struct StoredFile: Codable {
        let entries: [StoredEntry]
        let openingKeys: [UUID: Data]?
    }

    private static let filename = "notices.json"

    private let directory: URL
    private(set) var noticesForSync: [NoticeEntry] = []
    private(set) var isReady = false
    @ObservationIgnored private var openingKeys: [UUID: Data] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    func loadIfNeeded() throws {
        guard !isReady else { return }
        let file = directory.appendingPathComponent(Self.filename)
        if FileManager.default.fileExists(atPath: file.path) {
            let stored = try JSONDecoder().decode(StoredFile.self, from: Data(contentsOf: file))
            noticesForSync = stored.entries.compactMap(\.entry)
            openingKeys = stored.openingKeys ?? [:]
        }
        isReady = true
    }

    func replaceNoticesForSync(_ entries: [NoticeEntry]) throws {
        try replaceOpenedNotices(entries, openingKeys: [:])
    }

    func replaceOpenedNotices(_ entries: [NoticeEntry], openingKeys added: [UUID: Data]) throws {
        try loadIfNeeded()
        let previous = Dictionary(noticesForSync.map { ($0.id, $0) }, uniquingKeysWith: { _, incoming in incoming })
        let latest = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { _, incoming in incoming })
        var nextKeys: [UUID: Data] = [:]
        for entry in entries {
            guard case .live(let notice) = entry, notice.kind == .typedText else { continue }
            nextKeys[entry.id] = added[entry.id] ?? (previous[entry.id] == entry ? openingKeys[entry.id] : nil)
        }
        guard previous != latest || nextKeys != openingKeys else { return }
        try write(entries, openingKeys: nextKeys)
        noticesForSync = entries
        NotificationCenter.default.post(name: .yankNoticesReplaced, object: self)
    }

    func openingKeyID(for notice: Notice) -> Data? {
        openingKeys[notice.id]
    }

    /// Deletes one notice for good, as a computer does once it has typed the text it carried.
    func delete(id: UUID, now: Date) throws {
        try loadIfNeeded()
        let next = noticesForSync.map { $0.id == id ? NoticeEntry.deleted(id: id, at: now) : $0 }
        guard next != noticesForSync else { return }
        var nextKeys = openingKeys
        nextKeys.removeValue(forKey: id)
        try write(next, openingKeys: nextKeys)
        noticesForSync = next
        NotificationCenter.default.post(name: .yankNoticesChanged, object: self)
    }

    /// Writes a notice for the other devices and tells the sync.
    func add(_ notice: Notice) throws {
        try loadIfNeeded()
        let next = noticesForSync + [.live(notice)]
        try write(next, openingKeys: openingKeys)
        noticesForSync = next
        NotificationCenter.default.post(name: .yankNoticesChanged, object: self)
    }

    /// Deletes for good every notice that has expired, as every device does when it finds one.
    func deleteExpired(now: Date) throws {
        try loadIfNeeded()
        var changed = false
        let next = noticesForSync.map { entry -> NoticeEntry in
            guard case .live(let notice) = entry, notice.isExpired(at: now) else { return entry }
            changed = true
            return .deleted(id: notice.id, at: now)
        }
        guard changed else { return }
        let liveIDs = Set(next.compactMap { entry -> UUID? in
            guard case .live = entry else { return nil }
            return entry.id
        })
        try write(next, openingKeys: openingKeys.filter { liveIDs.contains($0.key) })
        noticesForSync = next
        NotificationCenter.default.post(name: .yankNoticesChanged, object: self)
    }

    private func write(_ entries: [NoticeEntry], openingKeys: [UUID: Data]) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var excluded = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try excluded.setResourceValues(attributes)
        let file = directory.appendingPathComponent(Self.filename)
        try JSONEncoder().encode(StoredFile(entries: entries.map(StoredEntry.init), openingKeys: openingKeys))
            .write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        self.openingKeys = openingKeys
    }
}
