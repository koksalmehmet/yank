// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public extension SyncAccountCoordinator {
    func createSharedLibrary(name: String) async throws(SyncAccountError) -> SyncOpenedLibrary {
        try begin()
        defer { end() }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else { throw .crypto(.invalidPayload) }
        let access = try await activeAccess()
        try await requireWritable(access)
        let id: Data
        let key: Data
        let ownerKey: Data
        let genesis: Data
        let meta: SealedSyncRecord
        do {
            id = try sync.makeLibraryID()
            key = try sync.makeLibraryKey()
            ownerKey = try sync.crypto.x25519PublicKey(privateKey: access.keys.inboxKey)
            genesis = try sync.libraryGenesis(libraryID: id, ownerID: access.keys.accountID, ownerInboxPublicKey: ownerKey)
            meta = try sync.sealLibraryMeta(name: trimmed, libraryID: id, epoch: 1, key: key)
        } catch { throw .crypto(error) }
        let summary = try await performServerCall(access) {
            try await access.client.createLibrary(access.keys, id: id, meta: meta)
        }
        let record = LibraryMembership(name: trimmed, owner: access.keys.accountHeader, key: key, epoch: 1,
                                       r: genesis, ownerKey: ownerKey)
        let opened = try openedLibrary(summary, libraryID: id, record: record)
        try saveLocalLibrary(record, libraryID: id, access: access)
        if !opened.isClosed {
            try await writeLibraryRecord(LoadedLibraryRecord(membership: record, synced: nil, position: nil),
                                         libraryID: id, access: access)
        }
        return opened
    }

    func createSharedLibraryInvite(libraryID: Data, key: Data, expectedEpoch: UInt64,
                                   lifetimeSeconds: UInt64 = 7 * 24 * 60 * 60 - 60) async throws(SyncAccountError) -> String {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        let summary = try await requireOpenLibrary(libraryID: libraryID, access: access)
        let opened = try await openSharedLibrary(summary, libraryID: libraryID, access: access, recover: false)
        var loaded = try await loadLibraryRecord(libraryID: libraryID, access: access)
        let record = loaded.membership
        guard record.owner == access.keys.accountHeader else { throw .http(.forbidden) }
        guard expectedEpoch == opened.epoch, expectedEpoch == record.epoch, opened.key == key,
              !record.hasPinConflict, record.pending == nil,
              let ownerKey = Wire.readBase64URL(record.o, count: Wire.keySize) else { throw .libraryConflict }
        let now = clock()
        let (expiresAt, overflow) = now.addingReportingOverflow(lifetimeSeconds)
        guard !overflow, (1...7 * 24 * 60 * 60).contains(lifetimeSeconds) else { throw .crypto(.invalidLength) }

        let secret: Data
        do { secret = try sync.makeLibraryKey() }
        catch { throw .crypto(error) }
        let outcome: SyncLibraryInviteOutcome
        do {
            outcome = try await performServerCall(access) {
                try await access.client.createLibraryInvite(access.keys, libraryID: libraryID,
                                                            expectedEpoch: expectedEpoch, r: opened.r, expiresAt: expiresAt)
            }
        } catch .http(.conflict) {
            throw .libraryConflict
        } catch { throw error }
        guard case .created(let invite) = outcome, invite.epoch == expectedEpoch,
              invite.r == record.r, let inviteID = Wire.readHexID(invite.id),
              invite.expiresAt > now, invite.expiresAt <= expiresAt,
              record.invites?[invite.id] == nil else { throw .libraryConflict }
        var invites = record.invites ?? [:]
        invites[invite.id] = LibraryMembership.Invite(s: Wire.base64URL(secret), epoch: expectedEpoch,
                                                     r: record.r, expiresAt: invite.expiresAt)
        loaded.membership.invites = invites
        try await writeLibraryRecord(loaded, libraryID: libraryID, access: access)
        do {
            return try SyncLibraryInviteLink(inviteID: inviteID, libraryID: libraryID, epoch: expectedEpoch,
                                             r: opened.r, key: key, secret: secret, ownerInboxPublicKey: ownerKey)
                .text(server: access.client.address.text)
        } catch { throw .crypto(error) }
    }

    func acceptSharedLibraryInvite(link: String) async throws(SyncAccountError) -> SyncOpenedLibrary {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        let parsed: SyncLibraryInviteLink
        do { parsed = try SyncLibraryInviteLink(link, server: access.client.address.text) }
        catch { throw .crypto(error) }
        let inviteID = Wire.hex(parsed.inviteID)
        let preview = try await performServerCall(access) {
            try await access.client.previewLibraryInvite(access.keys, inviteID: inviteID)
        }
        guard preview.libraryId == Wire.hex(parsed.libraryID), preview.format == YankSync.libraryFormat,
              preview.epoch == parsed.epoch, preview.r == Wire.base64URL(parsed.r), preview.expiresAt > clock(),
              let ownerID = Wire.readHexID(preview.owner), ownerID != access.keys.accountID else { throw .libraryConflict }

        let name: String
        let keys: AccountKeys
        do throws(SyncError) {
            if parsed.epoch == 1,
               try sync.libraryGenesis(libraryID: parsed.libraryID, ownerID: ownerID,
                                       ownerInboxPublicKey: parsed.ownerInboxPublicKey) != parsed.r {
                throw .invalidPayload
            }
            name = try openLibraryName(salt: preview.metaSalt, ciphertext: preview.metaCiphertext,
                                       libraryID: parsed.libraryID, epoch: parsed.epoch, key: parsed.key)
            keys = try sync.accountKeys(seed: access.seed)
            guard keys.accountID == access.keys.accountID else { throw .invalidPayload }
        } catch { throw .crypto(error) }

        let record: Data
        do {
            record = try await performServerCall(access) { try await access.client.getInboxKey(access.keys) }
        } catch .http(.notFound) {
            try await performServerCall(access) { try await registerInboxKey(access) }
            record = try await performServerCall(access) { try await access.client.getInboxKey(access.keys) }
        } catch { throw error }
        let tag: Data
        do throws(SyncError) {
            let registered = try InboxKeyRecord.parse(record)
            guard registered.x25519PublicKey == (try sync.crypto.x25519PublicKey(privateKey: keys.inboxKey)) else {
                throw .invalidPublicKey
            }
            if registered.hasXWing, PostQuantum.xwingWorks,
               registered.xwingPublicKey != (try PostQuantum.xwingPublicKey(seed: keys.xwingSeed)) {
                throw .invalidPublicKey
            }
            tag = try sync.libraryPinTag(secret: parsed.secret, server: access.client.address.text,
                                         libraryID: parsed.libraryID, inviteID: parsed.inviteID, epoch: parsed.epoch,
                                         accountID: keys.accountID, record: record, r: parsed.r)
        } catch { throw .crypto(error) }
        let saved = LibraryMembership(name: name, owner: preview.owner, key: parsed.key, epoch: parsed.epoch,
                                      r: parsed.r, ownerKey: parsed.ownerInboxPublicKey, inviteID: inviteID)
        let loaded = try await prepareLibraryJoin(saved, libraryID: parsed.libraryID, access: access)
        let outcome = try await performServerCall(access) {
            try await access.client.acceptLibraryInvite(access.keys, inviteID: inviteID, expectedEpoch: parsed.epoch,
                                                        record: record, tag: tag)
        }
        guard case .accepted(let summary) = outcome, summary.epoch == parsed.epoch,
              summary.r == nil || summary.r == preview.r else { throw .libraryConflict }
        let opened = try openedLibrary(summary, libraryID: parsed.libraryID, record: saved, invite: true)
        if !loaded.rejoining {
            try saveLocalLibrary(saved, libraryID: parsed.libraryID, access: access)
        }
        if !opened.isClosed {
            try await writeLibraryRecord(loaded, libraryID: parsed.libraryID, access: access)
        } else if loaded.rejoining {
            throw .http(.libraryClosed)
        }
        return opened
    }

    func leaveSharedLibrary(libraryID: Data) async throws(SyncAccountError) {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        try await performServerCall(access) {
            try await access.client.leaveLibrary(access.keys, libraryID: libraryID)
        }
        try forgetLocalLibrary(libraryID: libraryID, access: access)
    }

    func deleteSharedLibrary(libraryID: Data) async throws(SyncAccountError) {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        _ = try await requireOpenLibrary(libraryID: libraryID, access: access)
        try await performServerCall(access) {
            try await access.client.deleteLibrary(access.keys, id: libraryID)
        }
        try forgetLocalLibrary(libraryID: libraryID, access: access)
    }

    func fetchSharedLibraries(
        knownKeys _: [String: (key: Data, epoch: UInt64)],
        onIssue: @Sendable (SyncLibraryIssue) -> Void = { _ in }
    ) async throws(SyncAccountError) -> SyncFetchedSharedLibraries {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        let summaries = try await performServerCall(access) { try await access.client.listLibraries(access.keys) }
        let authorizedIDs = Set(summaries.map(\.id))
        var opened: [SyncOpenedLibrary] = []
        var failed: [SyncLibraryIssue] = []
        var unopenedClosedLibraries: [String: Date?] = [:]
        for summary in summaries {
            if summary.isClosed {
                unopenedClosedLibraries.updateValue(summary.closureDate, forKey: summary.id)
            }
            do throws(SyncAccountError) {
                guard let id = Wire.readHexID(summary.id) else { throw .libraryUnverified }
                let library = try await openSharedLibrary(summary, libraryID: id, access: access, recover: true,
                                                          rotateIfNeeded: true, onIssue: onIssue)
                opened.append(library)
                if library.isClosed { unopenedClosedLibraries.removeValue(forKey: library.idHex) }
            } catch .http(.libraryClosed) {
                unopenedClosedLibraries.updateValue(summary.closureDate, forKey: summary.id)
            } catch .libraryActivationPending {
                continue
            } catch .needsPairingAgain(let retirement) {
                throw .needsPairingAgain(retirement)
            } catch .cancelled, .http(.cancelled) {
                throw .cancelled
            } catch {
                switch error {
                case .libraryConflict, .http(.network), .http(.unreachable), .http(.badGateway),
                     .http(.internalServer), .http(.rateLimited), .http(.frozen):
                    throw error
                default:
                    break
                }
                let detail: String
                switch error {
                case .libraryHistoryConflict: detail = "This library has conflicting key updates. Changes are paused."
                case .libraryRollback: detail = "This library returned an older key. Changes are paused."
                default: detail = "Could not unlock this library’s key. Yank will try again."
                }
                let issue = SyncLibraryIssue(libraryID: summary.id, detail: detail)
                failed.append(issue)
                onIssue(issue)
            }
        }
        return SyncFetchedSharedLibraries(authorizedIDs: authorizedIDs, opened: opened, failed: failed,
                                          unopenedClosedLibraries: unopenedClosedLibraries)
    }

    func fetchSharedLibrary(libraryID: Data, knownKey _: Data?, knownEpoch _: UInt64) async throws(SyncAccountError)
        -> SyncOpenedLibrary {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        let summary = try await performServerCall(access) {
            try await access.client.getLibrary(access.keys, id: libraryID)
        }
        return try await openSharedLibrary(summary, libraryID: libraryID, access: access, recover: true)
    }
}

extension SyncAccountCoordinator {
    func requireOpenLibrary(libraryID: Data, access: SyncAccountAccess) async throws(SyncAccountError)
        -> SyncLibrarySummary {
        let summary = try await performServerCall(access) {
            try await access.client.getLibrary(access.keys, id: libraryID)
        }
        guard !summary.isClosed else { throw .http(.libraryClosed) }
        return summary
    }

    func openSharedLibrary(_ summary: SyncLibrarySummary, libraryID: Data, access: SyncAccountAccess,
                           recover: Bool, rotateIfNeeded: Bool = false,
                           onIssue: @Sendable (SyncLibraryIssue) -> Void = { _ in }) async throws(SyncAccountError)
        -> SyncOpenedLibrary {
        guard summary.format == YankSync.libraryFormat, summary.id == Wire.hex(libraryID) else {
            throw .libraryUnverified
        }
        var loaded = try await loadLibraryRecord(libraryID: libraryID, access: access, readOnly: summary.isClosed)
        guard summary.owner == loaded.membership.owner else { throw .libraryUnverified }
        let target = try libraryCheckpoint(epoch: summary.epoch, r: summary.r, libraryID: libraryID, record: loaded.membership)
        guard target.epoch >= loaded.membership.epoch else { throw .libraryRollback }
        let isOwner = summary.owner == access.keys.accountHeader
        let history: VerifiedLibraryHistory
        let walk: [VerifiedLibraryHistory.Rotation]
        do throws(SyncAccountError) {
            history = try await verifiedLibraryHistory(libraryID: libraryID, record: loaded.membership,
                                                       access: access, summary: summary)
            walk = try history.walk(from: loaded.membership)
            if loaded.rejoining, let synced = loaded.synced, synced.epoch > loaded.membership.epoch {
                guard let step = walk.first(where: { $0.checkpoint == synced.checkpoint }),
                      history.boxes[step].map(Wire.base64URL) == synced.key else { throw .libraryUnverified }
            }
            if let last = walk.last, last.checkpoint.epoch > target.epoch { throw .libraryRollback }
            if isOwner, let last = walk.last, last.checkpoint != loaded.membership.pending?.checkpoint {
                throw .libraryHistoryConflict
            }
        } catch .libraryHistoryConflict {
            if !loaded.rejoining { try pauseLibrary(libraryID: libraryID, access: access) }
            throw .libraryHistoryConflict
        }

        if isOwner, recover, !summary.isClosed, loaded.membership.pending != nil {
            if let recovered = try await resumeLibraryRotation(libraryID: libraryID, summary: summary, loaded: loaded,
                                                                access: access) {
                return try openedLibrary(recovered.summary, libraryID: libraryID, record: recovered.record,
                                         notice: recovered.notice)
            }
            let refreshed = try await performServerCall(access) {
                try await access.client.getLibrary(access.keys, id: libraryID)
            }
            return try await openSharedLibrary(refreshed, libraryID: libraryID, access: access, recover: false)
        }

        if !isOwner || summary.isClosed, let last = walk.last, let newKey = history.boxes[last] {
            let pending = loaded.membership.pending
            if isOwner, pending?.key != Wire.base64URL(newKey) { throw .libraryUnverified }
            loaded.membership.finalize(last.checkpoint, key: newKey, pins: isOwner ? pending?.pins : nil)
            if last.checkpoint != target, !loaded.rejoining {
                if summary.isClosed {
                    try saveLocalLibrary(loaded.membership, libraryID: libraryID, access: access)
                } else {
                    loaded = try await writeLibraryRecord(loaded, libraryID: libraryID, access: access)
                }
            }
        }
        guard target == loaded.membership.checkpoint else {
            if target.epoch > loaded.membership.epoch,
               history.boxes.keys.contains(where: { $0.checkpoint == target }) {
                throw .libraryActivationPending
            }
            throw .libraryUnverified
        }

        var notice: String?
        if isOwner, !summary.isClosed {
            if recover, target.epoch > 1 {
                try await resumeFinalizedActivation(libraryID: libraryID, summary: summary, record: loaded.membership,
                                                    history: history, access: access)
            }
            try verifyLibraryInvites(summary.members, loaded: &loaded, libraryID: libraryID, access: access)
        }
        if isOwner, loaded.membership.hasPinConflict {
            notice = "Member keys conflict. Affected members need a new invite."
        }
        let opened = try openedLibrary(summary, libraryID: libraryID, record: loaded.membership, notice: notice)
        if opened.isClosed {
            try saveLocalLibrary(loaded.membership, libraryID: libraryID, access: access, rejoining: loaded.rejoining)
            return opened
        }
        loaded = try await writeLibraryRecord(loaded, libraryID: libraryID, access: access)
        if isOwner, rotateIfNeeded, (summary.needsRekey || loaded.membership.hasPinConflict) {
            let snapshot = try await libraryRotationSnapshot(libraryID: libraryID, summary: summary,
                                                            record: loaded.membership, access: access)
            let result = try await submitNewLibraryRotation(libraryID: libraryID, summary: summary, loaded: loaded,
                                                            removeMembers: [], snippets: snapshot, access: access,
                                                            onIssue: onIssue)
            if let result {
                return try openedLibrary(result.summary, libraryID: libraryID, record: result.record,
                                         notice: notice ?? result.notice)
            }
            throw .libraryConflict
        }
        return opened
    }

    func openedLibrary(_ summary: SyncLibrarySummary, libraryID: Data, record: LibraryMembership,
                       invite: Bool = false, notice: String? = nil) throws(SyncAccountError) -> SyncOpenedLibrary {
        guard summary.id == Wire.hex(libraryID), summary.format == YankSync.libraryFormat,
              summary.owner == record.owner, summary.epoch == record.epoch,
              let r = record.checkpoint.bytes, let key = Wire.readBase64URL(record.key, count: Wire.keySize),
              (invite && summary.r == nil || (record.epoch == 1 ? summary.r == nil : summary.r == record.r)) else {
            throw .libraryUnverified
        }
        let name: String
        do {
            name = try openLibraryName(salt: summary.metaSalt, ciphertext: summary.metaCiphertext,
                                       libraryID: libraryID, epoch: record.epoch, key: key)
        } catch { throw .crypto(error) }
        return SyncOpenedLibrary(id: libraryID, idHex: summary.id, name: name, key: key, r: r, epoch: record.epoch,
                                 position: summary.position, owner: summary.owner, members: summary.members,
                                 rekeyRequired: summary.needsRekey || record.hasPinConflict || record.pending != nil,
                                 notice: notice, closed: summary.closed, closesAt: summary.closureDate)
    }

    private func openLibraryName(salt: String, ciphertext: String, libraryID: Data, epoch: UInt64,
                                 key: Data) throws(SyncError) -> String {
        guard let writeSalt = Wire.readBase64URL(salt, count: Wire.keySize),
              let ciphertext = Wire.readBase64URL(ciphertext) else { throw .invalidPayload }
        return try sync.openLibraryMeta(SealedSyncRecord(writeSalt: writeSalt, ciphertext: ciphertext),
                                        libraryID: libraryID, epoch: epoch, key: key)
    }
}
