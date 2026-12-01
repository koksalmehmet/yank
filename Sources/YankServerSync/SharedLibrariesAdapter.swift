// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation
#if canImport(Darwin)
import os
#endif
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

public extension Notification.Name {
    static let yankSharedLibrariesChanged = Notification.Name("yankSharedLibrariesChanged")
}

public struct SharedSnippetLibrary: Equatable, Codable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var key: Data
    public var epoch: UInt64
    public var owner: String
    public var members: [SyncLibraryMember]
    public var allSnippets: [LauncherSnippet]
    public var snippetPositions: [UUID: UInt64]
    public var bookmark: UInt64
    public var serverPosition: UInt64
    public var dirtySnippetIDs: Set<UUID>
    public var isDeleted: Bool
    public var updatedAt: Date
    public var closed: Bool
    public var closesAt: Date?
    public var syncsWithAccount: Bool

    public var isLocalCopy: Bool {
        !syncsWithAccount && closed && key.isEmpty && !isDeleted
    }

    public var liveSnippets: [LauncherSnippet] {
        allSnippets.filter { !$0.isDeleted }
    }

    public var idHex: String {
        id.syncBytes.map { String(format: "%02x", $0) }.joined()
    }

    public init(id: UUID, name: String, key: Data, epoch: UInt64, owner: String,
                members: [SyncLibraryMember] = [], allSnippets: [LauncherSnippet] = [],
                snippetPositions: [UUID: UInt64] = [:], bookmark: UInt64 = 0,
                serverPosition: UInt64 = 0, dirtySnippetIDs: Set<UUID> = [],
                isDeleted: Bool = false, updatedAt: Date = Date(),
                closed: Bool = false, closesAt: Date? = nil, syncsWithAccount: Bool = true) {
        self.id = id
        self.name = name
        self.key = key
        self.epoch = epoch
        self.owner = owner
        self.members = members
        self.allSnippets = allSnippets
        self.snippetPositions = snippetPositions
        self.bookmark = bookmark
        self.serverPosition = serverPosition
        self.dirtySnippetIDs = dirtySnippetIDs
        self.isDeleted = isDeleted
        self.updatedAt = updatedAt
        self.closed = closed
        self.closesAt = closesAt
        self.syncsWithAccount = syncsWithAccount
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, key, epoch, owner, members, allSnippets, snippetPositions
        case bookmark, serverPosition, dirtySnippetIDs, isDeleted, updatedAt
        case closed, closesAt, syncsWithAccount
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        key = try values.decode(Data.self, forKey: .key)
        epoch = try values.decode(UInt64.self, forKey: .epoch)
        owner = try values.decode(String.self, forKey: .owner)
        members = try values.decode([SyncLibraryMember].self, forKey: .members)
        allSnippets = try values.decode([LauncherSnippet].self, forKey: .allSnippets)
        snippetPositions = try values.decode([UUID: UInt64].self, forKey: .snippetPositions)
        bookmark = try values.decode(UInt64.self, forKey: .bookmark)
        serverPosition = try values.decode(UInt64.self, forKey: .serverPosition)
        dirtySnippetIDs = try values.decode(Set<UUID>.self, forKey: .dirtySnippetIDs)
        isDeleted = try values.decode(Bool.self, forKey: .isDeleted)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        closed = try values.decodeIfPresent(Bool.self, forKey: .closed) ?? false
        closesAt = try values.decodeIfPresent(Date.self, forKey: .closesAt)
        syncsWithAccount = try values.decodeIfPresent(Bool.self, forKey: .syncsWithAccount) ?? true
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(key, forKey: .key)
        try values.encode(epoch, forKey: .epoch)
        try values.encode(owner, forKey: .owner)
        try values.encode(members, forKey: .members)
        try values.encode(allSnippets, forKey: .allSnippets)
        try values.encode(snippetPositions, forKey: .snippetPositions)
        try values.encode(bookmark, forKey: .bookmark)
        try values.encode(serverPosition, forKey: .serverPosition)
        try values.encode(dirtySnippetIDs, forKey: .dirtySnippetIDs)
        try values.encode(isDeleted, forKey: .isDeleted)
        try values.encode(updatedAt, forKey: .updatedAt)
        try values.encode(closed, forKey: .closed)
        try values.encodeIfPresent(closesAt, forKey: .closesAt)
        try values.encode(syncsWithAccount, forKey: .syncsWithAccount)
    }
}

@MainActor
@Observable
public final class SharedLibraryStore {
    private let file: URL
    public private(set) var allLibraries: [SharedSnippetLibrary] = []

    public var libraries: [SharedSnippetLibrary] {
        allLibraries
            .filter { !$0.isDeleted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public init(directory: URL) {
        self.file = directory.appendingPathComponent("SharedLibraries.json")
        load()
    }

    public func library(id: UUID) -> SharedSnippetLibrary? {
        allLibraries.first { $0.id == id && !$0.isDeleted }
    }

    @discardableResult
    public func upsert(_ library: SharedSnippetLibrary, notifySync: Bool = true) -> Bool {
        var candidate = allLibraries
        if let idx = candidate.firstIndex(where: { $0.id == library.id }) {
            guard !candidate[idx].isLocalCopy else { return false }
            candidate[idx] = library
        } else {
            candidate.append(library)
        }
        return commit(candidate, notifySync: notifySync)
    }

    @discardableResult
    public func markDeleted(id: UUID, now: Date = Date()) -> Bool {
        guard let idx = allLibraries.firstIndex(where: { $0.id == id }) else { return true }
        guard !allLibraries[idx].isLocalCopy else { return false }
        var candidate = allLibraries
        candidate[idx].isDeleted = true
        candidate[idx].key = Data()
        candidate[idx].allSnippets = []
        candidate[idx].members = []
        candidate[idx].snippetPositions = [:]
        candidate[idx].dirtySnippetIDs = []
        candidate[idx].bookmark = 0
        candidate[idx].serverPosition = 0
        candidate[idx].updatedAt = max(now, candidate[idx].updatedAt.addingTimeInterval(0.001))
        return commit(candidate, notifySync: true)
    }

    @discardableResult
    public func markClosed(id: UUID, closesAt: Date?) -> Bool {
        guard let idx = allLibraries.firstIndex(where: { $0.id == id && !$0.isDeleted && !$0.isLocalCopy }) else {
            return true
        }
        if allLibraries[idx].closed, closesAt == nil || allLibraries[idx].closesAt == closesAt { return true }
        var candidate = allLibraries
        candidate[idx].closed = true
        if let closesAt { candidate[idx].closesAt = closesAt }
        return commit(candidate, notifySync: false)
    }

    /// Removes a saved copy from this device.
    public func removeLocalCopy(id: UUID) -> Bool {
        guard let idx = allLibraries.firstIndex(where: { $0.id == id }) else { return true }
        guard allLibraries[idx].isLocalCopy else { return false }
        var candidate = allLibraries
        candidate.remove(at: idx)
        return commitLocalCopies(candidate)
    }

    func keepLocalCopies() -> Bool {
        let candidate = allLibraries.compactMap { library -> SharedSnippetLibrary? in
            guard !library.isDeleted else { return nil }
            if library.isLocalCopy { return library }
            let snippets = library.liveSnippets
            guard !snippets.isEmpty else { return nil }
            // A later invite can restore the server membership alongside this snapshot.
            return SharedSnippetLibrary(
                id: UUID(), name: library.name, key: Data(), epoch: 0, owner: "",
                allSnippets: snippets, updatedAt: library.updatedAt, closed: true, syncsWithAccount: false
            )
        }
        guard candidate != allLibraries else { return true }
        return commitLocalCopies(candidate)
    }

    @discardableResult
    public func applyRemoteSummary(
        id: UUID, name: String, key: Data, epoch: UInt64, owner: String,
        members: [SyncLibraryMember], serverPosition: UInt64,
        closed: Bool? = nil, closesAt: Date? = nil, now: Date = Date()
    ) -> (library: SharedSnippetLibrary, epochOrKeyChanged: Bool, saved: Bool) {
        var candidate = allLibraries
        if let idx = candidate.firstIndex(where: { $0.id == id }) {
            var current = candidate[idx]
            guard !current.isLocalCopy else { return (current, false, false) }
            let wasDeleted = current.isDeleted
            let epochChanged = current.epoch != epoch
            let keyChanged = current.key != key
            let nameChanged = current.name != name
            let ownerChanged = current.owner != owner
            let membersChanged = current.members != members
            let closure = Self.resolvedClosure(closed: current.closed, closesAt: current.closesAt,
                                               incomingClosed: closed, incomingClosesAt: closesAt)
            let closureChanged = current.closed != closure.closed || current.closesAt != closure.closesAt
            let attachmentChanged = !current.syncsWithAccount
            if attachmentChanged {
                current.allSnippets = []
                current.dirtySnippetIDs = []
            }
            if wasDeleted || epochChanged || keyChanged || attachmentChanged {
                current.key = key
                current.epoch = epoch
                current.bookmark = 0
                current.snippetPositions = [:]
                current.serverPosition = serverPosition
                current.updatedAt = max(now, current.updatedAt.addingTimeInterval(0.001))
            } else {
                current.serverPosition = max(current.serverPosition, serverPosition)
                if nameChanged || ownerChanged {
                    current.updatedAt = max(now, current.updatedAt.addingTimeInterval(0.001))
                }
            }
            current.name = name
            current.owner = owner
            current.members = members
            current.isDeleted = false
            current.closed = closure.closed
            current.closesAt = closure.closesAt
            current.syncsWithAccount = true
            let metadataChanged = wasDeleted || epochChanged || keyChanged || nameChanged || ownerChanged
                || membersChanged || closureChanged || attachmentChanged
            let positionChanged = candidate[idx].serverPosition != current.serverPosition
            if metadataChanged || positionChanged {
                candidate[idx] = current
                let saved = commit(candidate, notifySync: metadataChanged)
                return (saved ? current : allLibraries[idx], epochChanged || keyChanged || wasDeleted, saved)
            }
            return (current, false, true)
        } else {
            let closure = Self.resolvedClosure(closed: false, closesAt: nil,
                                               incomingClosed: closed, incomingClosesAt: closesAt)
            let created = SharedSnippetLibrary(
                id: id, name: name, key: key, epoch: epoch, owner: owner,
                members: members, serverPosition: serverPosition, updatedAt: now,
                closed: closure.closed, closesAt: closure.closesAt
            )
            candidate.append(created)
            let saved = commit(candidate, notifySync: true)
            return (created, true, saved)
        }
    }

    public func applyPulledPage(
        libraryID: UUID, expectedEpoch: UInt64, incoming: [LauncherSnippet],
        positions: [UUID: UInt64], serverPosition: UInt64, nextBookmark: UInt64?,
        notifySync: Bool
    ) -> SharedSnippetLibrary? {
        guard let idx = syncedLibraryIndex(id: libraryID, epoch: expectedEpoch) else {
            return nil
        }
        var candidate = allLibraries
        var current = candidate[idx]
        if !incoming.isEmpty {
            let merged = LauncherLibrary.reconcile(
                LauncherLibrary(allSnippets: current.allSnippets),
                LauncherLibrary(allSnippets: incoming)
            )
            current.allSnippets = merged.allSnippets
        }
        for (snippetID, pos) in positions {
            current.snippetPositions[snippetID] = max(current.snippetPositions[snippetID] ?? 0, pos)
        }
        current.serverPosition = max(current.serverPosition, serverPosition)
        if let nextBookmark {
            current.bookmark = max(current.bookmark, nextBookmark)
        }
        candidate[idx] = current
        guard commit(candidate, notifySync: notifySync) else { return nil }
        return current
    }

    public func acknowledgeSnippetPush(
        libraryID: UUID, expectedEpoch: UInt64, snippetID: UUID,
        pushedSnippet: LauncherSnippet, acceptedPosition: UInt64
    ) -> (applied: Bool, stillDirty: Bool) {
        guard let idx = syncedLibraryIndex(id: libraryID, epoch: expectedEpoch) else {
            return (false, false)
        }
        var candidate = allLibraries
        var current = candidate[idx]
        current.snippetPositions[snippetID] = max(current.snippetPositions[snippetID] ?? 0, acceptedPosition)
        current.serverPosition = max(current.serverPosition, acceptedPosition)
        let stillDirty: Bool
        if let live = current.allSnippets.first(where: { $0.id == snippetID }), live == pushedSnippet {
            current.dirtySnippetIDs.remove(snippetID)
            stillDirty = false
        } else {
            stillDirty = current.dirtySnippetIDs.contains(snippetID)
        }
        candidate[idx] = current
        let saved = commit(candidate, notifySync: false)
        return (saved, stillDirty)
    }

    public func reconcileConflictSnippet(
        libraryID: UUID, expectedEpoch: UInt64,
        remoteSnippet: LauncherSnippet, remotePosition: UInt64
    ) -> LauncherSnippet? {
        guard let idx = syncedLibraryIndex(id: libraryID, epoch: expectedEpoch) else {
            return nil
        }
        var candidate = allLibraries
        var current = candidate[idx]
        let merged = LauncherLibrary.reconcile(
            LauncherLibrary(allSnippets: current.allSnippets),
            LauncherLibrary(allSnippets: [remoteSnippet])
        )
        current.allSnippets = merged.allSnippets
        current.snippetPositions[remoteSnippet.id] = max(current.snippetPositions[remoteSnippet.id] ?? 0, remotePosition)
        current.serverPosition = max(current.serverPosition, remotePosition)
        candidate[idx] = current
        guard commit(candidate, notifySync: true) else { return nil }
        return current.allSnippets.first(where: { $0.id == remoteSnippet.id })
    }

    public func removeMissingDirtySnippet(libraryID: UUID, expectedEpoch: UInt64, snippetID: UUID) {
        guard let idx = syncedLibraryIndex(id: libraryID, epoch: expectedEpoch) else {
            return
        }
        guard !allLibraries[idx].allSnippets.contains(where: { $0.id == snippetID }),
              allLibraries[idx].dirtySnippetIDs.contains(snippetID) else { return }
        var candidate = allLibraries
        candidate[idx].dirtySnippetIDs.remove(snippetID)
        _ = commit(candidate, notifySync: false)
    }

    @discardableResult
    public func applyRotationResult(
        libraryID: UUID, expectedEpoch: UInt64, newKey: Data,
        summary: SyncLibrarySummary, rotatedSnippets: [UUID: LauncherSnippet] = [:],
        now: Date = Date()
    ) -> Bool {
        guard let idx = syncedLibraryIndex(id: libraryID, epoch: expectedEpoch) else {
            return false
        }
        var candidate = allLibraries
        var current = candidate[idx]
        current.key = newKey
        current.epoch = summary.epoch
        current.owner = summary.owner
        current.members = summary.members
        current.serverPosition = summary.position
        current.bookmark = 0
        current.snippetPositions = [:]
        for (snippetID, rotated) in rotatedSnippets {
            if let live = current.allSnippets.first(where: { $0.id == snippetID }), live == rotated {
                current.dirtySnippetIDs.remove(snippetID)
            }
        }
        if let closed = summary.closed {
            current.closed = closed
            current.closesAt = closed ? (summary.closureDate ?? current.closesAt) : nil
        }
        current.syncsWithAccount = true
        current.updatedAt = max(now, current.updatedAt.addingTimeInterval(0.001))
        candidate[idx] = current
        return commit(candidate, notifySync: true)
    }

    public func saveSnippet(in libraryID: UUID, id: UUID, name: String, keyword: String?,
                            text: String, now: Date = Date()) -> Bool {
        guard let idx = allLibraries.firstIndex(where: {
            $0.id == libraryID && !$0.isDeleted && !$0.closed && $0.syncsWithAccount
        }) else {
            return false
        }
        var candidate = allLibraries
        var temp = LauncherLibrary(allSnippets: candidate[idx].allSnippets)
        do {
            try temp.saveSnippet(id: id, name: name, keyword: keyword, text: text, now: now)
        } catch {
            Self.logError("Could not save shared snippet \(id.uuidString) in library \(libraryID.uuidString): \(error)")
            return false
        }
        candidate[idx].allSnippets = temp.allSnippets
        candidate[idx].dirtySnippetIDs.insert(id)
        return commit(candidate, notifySync: true)
    }

    public func deleteSnippet(in libraryID: UUID, id: UUID, now: Date = Date()) -> Bool {
        guard let idx = allLibraries.firstIndex(where: {
            $0.id == libraryID && !$0.isDeleted && !$0.closed && $0.syncsWithAccount
        }) else {
            return false
        }
        var candidate = allLibraries
        var temp = LauncherLibrary(allSnippets: candidate[idx].allSnippets)
        guard temp.deleteSnippet(id, now: now) != nil else { return false }
        candidate[idx].allSnippets = temp.allSnippets
        candidate[idx].dirtySnippetIDs.insert(id)
        return commit(candidate, notifySync: true)
    }

    public func clearAll() {
        allLibraries = []
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                Self.logError("Could not remove shared libraries store at \(file.lastPathComponent): \(error)")
            }
        }
        NotificationCenter.default.post(name: .yankSharedLibrariesChanged, object: self)
    }

    @discardableResult
    public func applyRemoteMembership(_ entries: [SharedSnippetLibrary]) -> Bool {
        var candidate = allLibraries
        var changed = false
        for remote in entries {
            if let idx = candidate.firstIndex(where: { $0.id == remote.id }) {
                let local = candidate[idx]
                guard !local.isLocalCopy else { continue }
                if remote.updatedAt > local.updatedAt || (remote.updatedAt == local.updatedAt && remote.isDeleted && !local.isDeleted) {
                    candidate[idx].syncsWithAccount = true
                    if remote.isDeleted {
                        candidate[idx].isDeleted = true
                        candidate[idx].key = Data()
                        candidate[idx].allSnippets = []
                        candidate[idx].members = []
                        candidate[idx].snippetPositions = [:]
                        candidate[idx].dirtySnippetIDs = []
                        candidate[idx].updatedAt = remote.updatedAt
                    } else {
                        candidate[idx].name = remote.name
                        candidate[idx].owner = remote.owner
                        if remote.epoch >= local.epoch && remote.key.count == 32 {
                            if remote.epoch > local.epoch {
                                candidate[idx].bookmark = 0
                                candidate[idx].snippetPositions = [:]
                            }
                            candidate[idx].key = remote.key
                            candidate[idx].epoch = remote.epoch
                        }
                        candidate[idx].isDeleted = false
                        candidate[idx].updatedAt = remote.updatedAt
                    }
                    changed = true
                } else if !remote.isDeleted && !local.syncsWithAccount {
                    candidate[idx].syncsWithAccount = true
                    changed = true
                }
            } else {
                candidate.append(remote)
                changed = true
            }
        }
        if changed {
            return commit(candidate, notifySync: true)
        }
        return true
    }

    private func syncedLibraryIndex(id: UUID, epoch: UInt64) -> Int? {
        allLibraries.firstIndex { $0.id == id && $0.epoch == epoch && !$0.isDeleted && $0.syncsWithAccount }
    }

    private static func resolvedClosure(closed: Bool, closesAt: Date?, incomingClosed: Bool?,
                                       incomingClosesAt: Date?) -> (closed: Bool, closesAt: Date?) {
        guard let incomingClosed else { return (closed, closesAt) }
        if incomingClosed { return (true, incomingClosesAt ?? closesAt) }
        return (false, nil)
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let data = try Data(contentsOf: file)
            allLibraries = try JSONDecoder().decode([SharedSnippetLibrary].self, from: data)
        } catch {
            Self.logError("Could not load shared libraries store: \(error)")
        }
    }

    private func commit(_ candidate: [SharedSnippetLibrary], notifySync: Bool) -> Bool {
        guard persist(candidate) else { return false }
        allLibraries = candidate
        if notifySync {
            NotificationCenter.default.post(name: .yankSharedLibrariesChanged, object: self)
        }
        return true
    }

    private func commitLocalCopies(_ candidate: [SharedSnippetLibrary]) -> Bool {
        guard commit(candidate, notifySync: false) else { return false }
        NotificationCenter.default.post(name: .yankSharedLibrariesChanged, object: nil)
        return true
    }

    private func persist(_ libraries: [SharedSnippetLibrary]) -> Bool {
        let dir = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(libraries)
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            Self.logError("Could not save shared libraries store: \(error)")
            return false
        }
    }

    #if canImport(Darwin)
    private static let log = Logger(subsystem: "com.thepatientzero.yank", category: "serverSync")
    #endif

    private static func logError(_ message: String) {
        #if canImport(Darwin)
        log.error("\(message, privacy: .public)")
        #else
        fputs("YankServerSync: \(message)\n", stderr)
        #endif
    }
}

public enum SharedLibrarySnippetCodec {
    private struct SnippetWire: Codable {
        let v: Int
        let createdAt: ItemTime
        let name: WireField<String>
        let keyword: WireField<String?>
        let text: WireField<String>
        let deleted: WireField<Bool>
    }

    public static func encode(_ snippet: LauncherSnippet) throws(SyncError) -> Data {
        let wire = try SnippetWire(
            v: 1,
            createdAt: ItemTime(snippet.createdAt),
            name: WireField(snippet.nameField),
            keyword: WireField(snippet.keywordField),
            text: WireField(snippet.textField),
            deleted: WireField(snippet.deletion)
        )
        return try encodeItem(wire)
    }

    public static func decode(_ data: Data, id: Data) throws(SyncError) -> LauncherSnippet {
        let wire = try decodeItem(SnippetWire.self, data)
        guard wire.v == 1 else { throw .invalidRecord }
        let uuid = try UUID(syncBytes: id)
        return LauncherSnippet(
            id: uuid,
            createdAt: wire.createdAt.date,
            nameField: wire.name.local,
            keywordField: wire.keyword.local,
            textField: wire.text.local,
            deletion: wire.deleted.local
        )
    }
}

@MainActor
public final class SharedLibrariesAdapter: SyncCollectionAdapter {
    public nonisolated let collection: RecordCollection = .libraries
    private let store: SharedLibraryStore
    private let metadata: SyncMetadata

    private struct MembershipWire: Codable {
        let v: Int
        let name: String
        let key: String
        let epoch: UInt64
        let owner: String
        let deleted: Bool
        let updatedAt: ItemTime
    }

    public init(store: SharedLibraryStore, metadataDirectory: URL) throws(SyncError) {
        self.store = store
        self.metadata = try SyncMetadata(directory: metadataDirectory, collection: .libraries)
    }

    public func localItems() throws(SyncError) -> [SyncLocalItem] {
        try store.allLibraries.filter { $0.syncsWithAccount && !$0.closed }.map { lib throws(SyncError) in
            try makeLocalItem(lib)
        }
    }

    public func localItem(id: Data) throws(SyncError) -> SyncLocalItem? {
        let uuid = try UUID(syncBytes: id)
        guard let lib = store.allLibraries.first(where: { $0.id == uuid && $0.syncsWithAccount && !$0.closed }) else {
            return nil
        }
        return try makeLocalItem(lib)
    }

    public func releaseAfterAccountSuccession() async throws(SyncError) {
        guard store.keepLocalCopies() else { throw .inputOutput }
    }

    public func relinquishWrites(for id: Data) async throws(SyncError) {
        let uuid = try UUID(syncBytes: id)
        guard store.markClosed(id: uuid, closesAt: nil) else { throw .inputOutput }
    }

    public func newestChange(in item: SyncIncomingItem) throws(SyncError) -> Date {
        try decodeItem(MembershipWire.self, item.json).updatedAt.date
    }

    public func merge(_ items: [SyncIncomingItem]) throws(SyncError) -> SyncMergeResult {
        var decoded: [SharedSnippetLibrary] = []
        for item in items {
            guard item.files.isEmpty else { throw .invalidFileDescriptor }
            let wire = try decodeItem(MembershipWire.self, item.json)
            guard wire.v == 1 else { throw .invalidRecord }
            let uuid = try UUID(syncBytes: item.id)
            let keyData: Data
            if wire.deleted {
                keyData = Data()
            } else {
                guard let decodedKey = Self.decodeBase64URL(wire.key), decodedKey.count == Self.libraryKeySize else {
                    throw .invalidRecord
                }
                keyData = decodedKey
            }
            decoded.append(SharedSnippetLibrary(
                id: uuid, name: wire.name, key: keyData, epoch: wire.epoch,
                owner: wire.owner, isDeleted: wire.deleted, updatedAt: wire.updatedAt.date
            ))
        }
        guard store.applyRemoteMembership(decoded) else {
            throw .inputOutput
        }
        let affected = Set(items.map(\.id))
        let result = try store.allLibraries
            .filter { $0.syncsWithAccount && affected.contains($0.id.syncBytes) }
            .map { lib throws(SyncError) in try makeLocalItem(lib) }
        return SyncMergeResult(items: result)
    }

    public func acknowledge(_ item: SyncIncomingItem, at position: UInt64) throws(SyncError) {
        var entries = metadata.entries
        entries[item.id] = .init()
        try metadata.save(entries)
    }

    public func rebase(on items: [SyncIncomingItem], baselines: [Data: SyncRebaseBaseline]) throws(SyncError) {
        guard store.keepLocalCopies() else { throw .inputOutput }
        if !items.isEmpty {
            _ = try merge(items)
        }
    }

    public func hasFile(recordID: Data, name: String, content: SyncFileContent) -> Bool { false }

    public func receiveFile(at file: URL, recordID: Data, name: String, content: SyncFileContent) throws(SyncError) {
        throw .invalidFileDescriptor
    }

    public func fileForUpload(named name: String, in item: SyncLocalItem) throws(SyncError) -> URL {
        throw .invalidFileDescriptor
    }

    private func makeLocalItem(_ lib: SharedSnippetLibrary) throws(SyncError) -> SyncLocalItem {
        let wire = try MembershipWire(
            v: 1,
            name: lib.isDeleted ? "" : lib.name,
            key: lib.isDeleted ? "" : Self.encodeBase64URL(lib.key),
            epoch: lib.epoch,
            owner: lib.owner,
            deleted: lib.isDeleted,
            updatedAt: ItemTime(lib.updatedAt)
        )
        return try SyncLocalItem(id: lib.id.syncBytes, json: try encodeItem(wire), newestChange: lib.updatedAt)
    }

    private static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static let libraryKeySize = 32

    private static func decodeBase64URL(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 { base64.append(String(repeating: "=", count: 4 - remainder)) }
        return Data(base64Encoded: base64)
    }
}
