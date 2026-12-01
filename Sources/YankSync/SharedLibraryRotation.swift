// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct CompletedLibraryRotation {
    let summary: SyncLibrarySummary
    let record: LibraryMembership
    let notice: String?
}

extension SyncAccountCoordinator {
    public func rotateSharedLibrary(libraryID: Data, expectedEpoch: UInt64, expectedPosition: UInt64,
                                    removeMember: String?, name: String, members: [SyncLibraryMember],
                                    snippets: [(id: Data, json: Data)],
                                    onIssue: @Sendable (SyncLibraryIssue) -> Void = { _ in }) async throws(SyncAccountError)
        -> (outcome: SyncLibraryRotateOutcome, newKey: Data, notice: String?) {
        try await rotateSharedLibrary(libraryID: libraryID, expectedEpoch: expectedEpoch,
                                      expectedPosition: expectedPosition, removeMembers: Set([removeMember].compactMap { $0 }),
                                      name: name, members: members, snippets: snippets, onIssue: onIssue)
    }

    public func rotateSharedLibrary(libraryID: Data, expectedEpoch: UInt64, expectedPosition: UInt64,
                                    removeMembers: Set<String>, name _: String, members: [SyncLibraryMember],
                                    snippets: [(id: Data, json: Data)],
                                    onIssue: @Sendable (SyncLibraryIssue) -> Void = { _ in }) async throws(SyncAccountError)
        -> (outcome: SyncLibraryRotateOutcome, newKey: Data, notice: String?) {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        let summary = try await requireOpenLibrary(libraryID: libraryID, access: access)
        let opened = try await openSharedLibrary(summary, libraryID: libraryID, access: access, recover: false)
        guard summary.owner == access.keys.accountHeader else { throw .http(.forbidden) }
        guard expectedEpoch == opened.epoch, expectedPosition == opened.position,
              Set(members.map(\.accountId)) == Set(summary.members.map(\.accountId)) else {
            return (.conflict(epoch: opened.epoch, position: opened.position), opened.key, nil)
        }
        let loaded = try await loadLibraryRecord(libraryID: libraryID, access: access)
        guard loaded.membership.checkpoint == LibraryCheckpoint(epoch: opened.epoch, r: Wire.base64URL(opened.r)) else {
            throw .libraryConflict
        }
        let completed: CompletedLibraryRotation?
        if loaded.membership.pending != nil {
            completed = try await resumeLibraryRotation(libraryID: libraryID, summary: summary, loaded: loaded, access: access)
        } else {
            completed = try await submitNewLibraryRotation(libraryID: libraryID, summary: summary, loaded: loaded,
                                                           removeMembers: removeMembers, snippets: snippets, access: access,
                                                           onIssue: onIssue)
        }
        guard let completed, let key = Wire.readBase64URL(completed.record.key, count: Wire.keySize) else {
            return (.conflict(epoch: opened.epoch, position: opened.position), opened.key, nil)
        }
        return (.rotated(summary: completed.summary), key, completed.notice)
    }

    func verifyLibraryInvites(_ members: [SyncLibraryMember], loaded: inout LoadedLibraryRecord,
                              libraryID: Data, access: SyncAccountAccess,
                              beforeRotation: Bool = false) throws(SyncAccountError) {
        let now = clock()
        let record = loaded.membership
        guard let r = record.checkpoint.bytes else { throw .libraryUnverified }
        var invites = record.invites ?? [:]
        var pins = record.pins ?? [:]
        var tombstones = record.tombstones ?? []
        for member in members where member.accountId != record.owner && !tombstones.contains(member.accountId) {
            guard pins[member.accountId] == nil, let accountID = Wire.readHexID(member.accountId),
                  let raw = member.record, let bytes = Wire.readBase64URL(raw),
                  (try? InboxKeyRecord.parse(bytes)) != nil, let tag = member.tag,
                  let tagBytes = Wire.readBase64URL(tag, count: Wire.keySize) else { continue }
            let candidateIDs = member.inviteId.map { [$0] } ?? invites.keys.sorted()
            for id in candidateIDs {
                guard let inviteID = Wire.readHexID(id), var invite = invites[id],
                      invite.r == record.r, invite.epoch == record.epoch, invite.expiresAt > now,
                      invite.retired != true, invite.conflict != true,
                      let secret = Wire.readBase64URL(invite.s, count: Wire.keySize) else { continue }
                let expected: Data
                let hash: String
                do {
                    expected = try sync.libraryPinTag(secret: secret, server: access.client.address.text,
                                                      libraryID: libraryID, inviteID: inviteID, epoch: record.epoch,
                                                      accountID: accountID, record: bytes, r: r)
                    hash = Wire.base64URL(try sync.crypto.sha256(bytes))
                } catch { throw .crypto(error) }
                guard expected.count == Wire.keySize,
                      zip(tagBytes, expected).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else { continue }
                let proof = LibraryMembership.Proof(accountId: member.accountId, record: raw, tag: tag)
                if let previous = invite.proof {
                    if previous != proof {
                        tombstones.formUnion([previous.accountId, proof.accountId])
                        invite.proof = nil
                        invite.conflict = true
                    }
                } else {
                    invite.proof = proof
                    pins[member.accountId] = hash
                }
                invites[id] = invite
                break
            }
        }
        for id in invites.keys {
            if let invite = invites[id], invite.expiresAt <= now || beforeRotation {
                invites[id]?.retired = true
            }
        }
        for id in tombstones { pins.removeValue(forKey: id) }
        loaded.membership.invites = invites.isEmpty ? nil : invites
        loaded.membership.pins = pins.isEmpty ? nil : pins
        loaded.membership.tombstones = tombstones.isEmpty ? nil : tombstones
    }

    func submitNewLibraryRotation(libraryID: Data, summary: SyncLibrarySummary, loaded: LoadedLibraryRecord,
                                  removeMembers: Set<String>, snippets: [(id: Data, json: Data)],
                                  access: SyncAccountAccess, onIssue: @Sendable (SyncLibraryIssue) -> Void)
        async throws(SyncAccountError) -> CompletedLibraryRotation? {
        var next = loaded
        let record = next.membership
        guard record.pending == nil, record.epoch < UInt64.max, let parent = record.checkpoint.bytes else {
            throw .libraryConflict
        }
        let members = try libraryMemberMap(summary.members, owner: record.owner)
        guard removeMembers.isSubset(of: Set(members.keys)), !removeMembers.contains(record.owner) else {
            throw .crypto(.invalidPayload)
        }
        try verifyLibraryInvites(summary.members, loaded: &next, libraryID: libraryID, access: access, beforeRotation: true)
        var removed = removeMembers.union((next.membership.tombstones ?? []).intersection(members.keys))
        var pins: [String: String] = [:]
        var changes: [String] = []
        for id in members.keys.sorted() where id != record.owner && !removed.contains(id) {
            guard let member = members[id], let hash = next.membership.pins?[id],
                  let publicKey = try pinnedMemberPublicKey(member, expectedHash: hash),
                  (try? sync.crypto.x25519SharedSecret(privateKey: access.keys.inboxKey, publicKey: publicKey)) != nil else {
                removed.insert(id)
                let notice = "\(id) changed keys; invite them again."
                changes.append(notice)
                onIssue(SyncLibraryIssue(libraryID: summary.id, recordID: id, detail: notice))
                continue
            }
            pins[id] = hash
        }
        let epoch = record.epoch + 1
        do throws(SyncError) {
            let key = try sync.makeLibraryKey()
            let nonce = try sync.makeLibraryKey()
            let hashes = pins.compactMapValues { Wire.readBase64URL($0, count: Wire.keySize) }
            let r = try sync.libraryRotationID(libraryID: libraryID, epoch: epoch, parentR: parent, nonce: nonce,
                                               owner: record.owner, pins: hashes)
            guard r != parent else { throw .invalidPayload }
            next.membership.pending = .init(r: Wire.base64URL(r), parentR: record.r, epoch: epoch,
                                            key: Wire.base64URL(key), nonce: Wire.base64URL(nonce), pins: pins,
                                            removed: removed.isEmpty ? nil : removed, activate: false)
        } catch { throw .crypto(error) }
        next = try await writeLibraryRecord(next, libraryID: libraryID, access: access)
        let notice = changes.isEmpty ? nil : changes.joined(separator: " ")
        return try await postPendingLibraryRotation(libraryID: libraryID, summary: summary, loaded: next,
                                                    snippets: snippets, access: access, notice: notice)
    }

    func resumeLibraryRotation(libraryID: Data, summary: SyncLibrarySummary, loaded: LoadedLibraryRecord,
                               access: SyncAccountAccess) async throws(SyncAccountError) -> CompletedLibraryRotation? {
        guard let pending = loaded.membership.pending, let r = pending.checkpoint.bytes else { throw .libraryConflict }
        let summaryCheckpoint = try libraryCheckpoint(epoch: summary.epoch, r: summary.r,
                                                       libraryID: libraryID, record: loaded.membership)
        if pending.activate {
            return try await completeLibraryActivation(libraryID: libraryID, summary: summary, loaded: loaded,
                                                       access: access)
        }
        let committed = try await performServerCall(access) {
            try await access.client.libraryRotation(access.keys, libraryID: libraryID, r: r)
        }
        if let committed {
            guard committed.epoch == pending.epoch, committed.r == pending.r,
                  committed.parentR == pending.parentR else { throw .libraryUnverified }
            let outcome: SyncLibrarySummary
            if summaryCheckpoint == pending.checkpoint {
                outcome = summary
            } else {
                outcome = try await performServerCall(access) { try await access.client.getLibrary(access.keys, id: libraryID) }
            }
            return try await decideLibraryActivation(libraryID: libraryID, outcome: outcome, loaded: loaded,
                                                     access: access)
        }

        let current = try await requireOpenLibrary(libraryID: libraryID, access: access)
        guard current.id == Wire.hex(libraryID), current.format == YankSync.libraryFormat,
              current.owner == loaded.membership.owner else { throw .libraryUnverified }
        let expected = Set(pending.pins.keys).union(pending.removed ?? []).union([loaded.membership.owner])
        let actual = Set(try libraryMemberMap(current.members, owner: loaded.membership.owner).keys)
        if actual != expected {
            try await abandonLibraryRotation(loaded, libraryID: libraryID, access: access)
            return nil
        }
        let currentCheckpoint = try libraryCheckpoint(epoch: current.epoch, r: current.r,
                                                       libraryID: libraryID, record: loaded.membership)
        guard currentCheckpoint == loaded.membership.checkpoint else { throw .libraryActivationPending }
        let snippets = try await libraryRotationSnapshot(libraryID: libraryID, summary: current,
                                                        record: loaded.membership, access: access)
        return try await postPendingLibraryRotation(libraryID: libraryID, summary: current, loaded: loaded,
                                                    snippets: snippets, access: access)
    }

    private func postPendingLibraryRotation(libraryID: Data, summary: SyncLibrarySummary, loaded: LoadedLibraryRecord,
                                            snippets: [(id: Data, json: Data)], access: SyncAccountAccess,
                                            notice: String? = nil) async throws(SyncAccountError) -> CompletedLibraryRotation? {
        let record = loaded.membership
        guard let pending = record.pending, !pending.activate,
              let r = pending.checkpoint.bytes, let parent = record.checkpoint.bytes,
              let key = Wire.readBase64URL(pending.key, count: Wire.keySize) else { throw .libraryConflict }
        let members = try libraryMemberMap(summary.members, owner: record.owner)
        let recipients = try libraryRecipients(members: members, pins: pending.pins, record: record,
                                               access: access, allowDeparted: false)
        let meta: SealedSyncRecord
        var boxes: [String: SyncLibraryKeyBox] = [:]
        var sealed: [(id: Data, sealed: SealedSyncRecord)] = []
        let name = try openedLibrary(summary, libraryID: libraryID, record: record).name
        do throws(SyncError) {
            meta = try sync.sealLibraryMeta(name: name, libraryID: libraryID, epoch: pending.epoch, key: key)
            for (id, publicKey) in recipients {
                guard let memberID = Wire.readHexID(id) else { throw .invalidPayload }
                let context = SyncLibraryBoxContext(server: access.client.address.text, libraryID: libraryID,
                                                    epoch: pending.epoch, r: r, parentR: parent, memberAccountID: memberID)
                let box = try sync.sealLibraryKeyBox(libraryKey: key, context: context,
                                                      ownerInboxPrivateKey: access.keys.inboxKey, memberInboxPublicKey: publicKey)
                if id == record.owner {
                    guard try sync.openLibraryKeyBox(box, context: context, ownerInboxPublicKey: publicKey,
                                                     inboxPrivateKey: access.keys.inboxKey) == key else { throw .invalidPublicKey }
                }
                boxes[id] = box
            }
            for item in snippets {
                let ciphertext = try sync.sealLibrarySnippet(item.json, libraryID: libraryID, epoch: pending.epoch,
                                                            snippetID: item.id, key: key)
                sealed.append((id: item.id, sealed: ciphertext))
            }
        } catch { throw .crypto(error) }
        let keyBoxes = boxes
        let sealedSnippets = sealed
        let outcome = try await performServerCall(access) {
            try await access.client.rotateLibrary(access.keys, libraryID: libraryID, expectedEpoch: record.epoch,
                                                  expectedPosition: summary.position, expectedMembers: members.keys.sorted(),
                                                  removeMembers: pending.removed ?? [], r: r, parentR: parent, meta: meta,
                                                  keyBoxes: keyBoxes, snippets: sealedSnippets)
        }
        switch outcome {
        case .conflict:
            try await abandonLibraryRotation(loaded, libraryID: libraryID, access: access)
            return nil
        case .rotated(let outcome):
            return try await decideLibraryActivation(libraryID: libraryID, outcome: outcome, loaded: loaded,
                                                     access: access, notice: notice)
        }
    }

    private func abandonLibraryRotation(_ loaded: LoadedLibraryRecord, libraryID: Data,
                                        access: SyncAccountAccess) async throws(SyncAccountError) {
        var next = loaded
        guard let pending = next.membership.pending, !pending.activate else { throw .libraryConflict }
        guard journal.libraryRecords?[access.libraryAccount]?[libraryID]?.committedR != pending.r else {
            throw .libraryUnverified
        }
        next.membership.abandoned = (next.membership.abandoned ?? []).union([pending.r])
        next.membership.pending = nil
        try await writeLibraryRecord(next, libraryID: libraryID, access: access)
    }

    private func decideLibraryActivation(libraryID: Data, outcome: SyncLibrarySummary, loaded: LoadedLibraryRecord,
                                         access: SyncAccountAccess, notice: String? = nil)
        async throws(SyncAccountError) -> CompletedLibraryRotation {
        guard !outcome.isClosed else { throw .http(.libraryClosed) }
        var next = loaded
        guard let pending = loaded.membership.pending, !(loaded.membership.abandoned ?? []).contains(pending.r) else {
            throw .libraryConflict
        }
        try validateLibraryCommit(outcome, pending: pending, record: loaded.membership,
                                  libraryID: libraryID, access: access)
        try rememberCommittedLibraryRotation(pending.r, libraryID: libraryID, access: access)
        if !pending.activate {
            if !(loaded.membership.tombstones ?? []).isDisjoint(with: pending.pins.keys) {
                try pauseLibrary(libraryID: libraryID, access: access)
                throw .libraryHistoryConflict
            }
            next.membership.pending?.activate = true
            let tombstones = (next.membership.tombstones ?? []).union(pending.removed ?? [])
            next.membership.tombstones = tombstones.isEmpty ? nil : tombstones
            for id in tombstones { next.membership.pins?.removeValue(forKey: id) }
            if next.membership.pins?.isEmpty == true { next.membership.pins = nil }
            next = try await writeLibraryRecord(next, libraryID: libraryID, access: access)
        }
        return try await completeLibraryActivation(libraryID: libraryID, summary: outcome, loaded: next,
                                                   access: access, notice: notice)
    }

    private func completeLibraryActivation(libraryID: Data, summary: SyncLibrarySummary, loaded: LoadedLibraryRecord,
                                           access: SyncAccountAccess, notice: String? = nil)
        async throws(SyncAccountError) -> CompletedLibraryRotation {
        guard !summary.isClosed else { throw .http(.libraryClosed) }
        var next = loaded
        let record = loaded.membership
        guard let pending = record.pending, pending.activate, !(record.abandoned ?? []).contains(pending.r),
              let key = Wire.readBase64URL(pending.key, count: Wire.keySize),
              let r = pending.checkpoint.bytes, let parent = record.checkpoint.bytes else { throw .libraryConflict }
        let members = try libraryMemberMap(summary.members, owner: record.owner)
        let recipients = try libraryRecipients(members: members, pins: pending.pins, record: record,
                                               access: access, allowDeparted: true)
        try await postLibraryActivations(libraryID: libraryID, epoch: pending.epoch, r: r, parent: parent,
                                        recipients: recipients, access: access)
        let outcome: SyncLibrarySummary
        if summary.epoch == pending.epoch, summary.r == pending.r {
            outcome = summary
        } else {
            outcome = try await performServerCall(access) { try await access.client.getLibrary(access.keys, id: libraryID) }
        }
        try validateLibraryCommit(outcome, pending: pending, record: record, libraryID: libraryID, access: access)
        next.membership.finalize(pending.checkpoint, key: key, pins: pending.pins)
        if outcome.isClosed {
            try saveLocalLibrary(next.membership, libraryID: libraryID, access: access)
        } else {
            try await writeLibraryRecord(next, libraryID: libraryID, access: access)
        }
        return CompletedLibraryRotation(summary: outcome, record: next.membership, notice: notice)
    }

    func resumeFinalizedActivation(libraryID: Data, summary: SyncLibrarySummary, record: LibraryMembership,
                                   history: VerifiedLibraryHistory, access: SyncAccountAccess) async throws(SyncAccountError) {
        guard let rotation = history.boxes.keys.first(where: { $0.checkpoint == record.checkpoint }),
              !history.activations.contains(rotation),
              let r = rotation.checkpoint.bytes, let parent = Wire.readBase64URL(rotation.parentR, count: Wire.keySize),
              history.boxes[rotation].map(Wire.base64URL) == record.key else { return }
        let committed = try await performServerCall(access) {
            try await access.client.libraryRotation(access.keys, libraryID: libraryID, r: r)
        }
        guard committed?.epoch == record.epoch, committed?.r == record.r, committed?.parentR == rotation.parentR,
              let salt = Wire.readBase64URL(summary.metaSalt, count: Wire.keySize),
              let ciphertext = Wire.readBase64URL(summary.metaCiphertext) else { throw .libraryUnverified }
        let sealed = SealedSyncRecord(writeSalt: salt, ciphertext: ciphertext)
        let result = try await performServerCall(access) {
            try await access.client.rotateLibrary(access.keys, libraryID: libraryID, expectedEpoch: record.epoch - 1,
                                                  expectedPosition: summary.position, expectedMembers: [record.owner],
                                                  removeMembers: [], r: r, parentR: parent, meta: sealed,
                                                  keyBoxes: [:], snippets: [])
        }
        guard case .rotated(let original) = result, original.id == summary.id, original.format == YankSync.libraryFormat,
              original.epoch == record.epoch, original.r == record.r, original.owner == record.owner else {
            throw .libraryUnverified
        }
        guard !original.isClosed else { throw .http(.libraryClosed) }
        let members = try libraryMemberMap(original.members, owner: record.owner)
        let originalPins = (record.pins ?? [:]).filter { members[$0.key] != nil }
        let recipients = try libraryRecipients(members: members, pins: originalPins, record: record,
                                               access: access, allowDeparted: false)
        try await postLibraryActivations(libraryID: libraryID, epoch: record.epoch, r: r, parent: parent,
                                        recipients: recipients, access: access)
    }

    private func validateLibraryCommit(_ summary: SyncLibrarySummary, pending: LibraryMembership.Pending,
                                       record: LibraryMembership, libraryID: Data, access: SyncAccountAccess)
        throws(SyncAccountError) {
        guard summary.format == YankSync.libraryFormat, summary.id == Wire.hex(libraryID),
              summary.owner == record.owner, summary.epoch == pending.epoch, summary.r == pending.r,
              summary.parentR == nil || summary.parentR == pending.parentR,
              let r = pending.checkpoint.bytes, let parent = record.checkpoint.bytes,
              let owner = Wire.readBase64URL(record.o, count: Wire.keySize) else { throw .libraryUnverified }
        let context = SyncLibraryBoxContext(server: access.client.address.text, libraryID: libraryID, epoch: pending.epoch,
                                            r: r, parentR: parent, memberAccountID: access.keys.accountID)
        guard let box = summary.keyBox, let opened = try? sync.openLibraryKeyBox(
            box, context: context, ownerInboxPublicKey: owner, inboxPrivateKey: access.keys.inboxKey
        ), Wire.base64URL(opened) == pending.key else { throw .libraryUnverified }
    }

    private func postLibraryActivations(libraryID: Data, epoch: UInt64, r: Data, parent: Data,
                                        recipients: [String: Data], access: SyncAccountAccess) async throws(SyncAccountError) {
        var activations: [String: SyncLibraryKeyBox] = [:]
        do throws(SyncError) {
            let prk = try sync.crypto.hkdfExtract(salt: Data("yank-sync/1/library-activation-ephemeral".utf8),
                                                  ikm: access.keys.inboxKey)
            for (id, key) in recipients {
                guard let memberID = Wire.readHexID(id) else { throw .invalidPayload }
                let context = SyncLibraryBoxContext(server: access.client.address.text, libraryID: libraryID, epoch: epoch,
                                                    r: r, parentR: parent, memberAccountID: memberID)
                // Derive the same encapsulation key when another owner device retries this exact message.
                let ephemeral = try sync.crypto.hkdfExpand(prk: prk, info: context.info("library-activate") + key,
                                                           count: Wire.keySize)
                let activation = try sync.sealLibraryActivation(context: context, ownerInboxPrivateKey: access.keys.inboxKey,
                                                                 memberInboxPublicKey: key, ephemeralPrivateKey: ephemeral)
                if memberID == access.keys.accountID {
                    try sync.openLibraryActivation(activation, context: context, ownerInboxPublicKey: key,
                                                   inboxPrivateKey: access.keys.inboxKey)
                }
                activations[id] = activation
            }
        } catch { throw .crypto(error) }
        let submitted = activations
        do {
            try await performServerCall(access) {
                try await access.client.activateLibraryRotation(access.keys, libraryID: libraryID, r: r, activations: submitted)
            }
        } catch .http(.notFound) {
            throw .libraryUnverified
        } catch { throw error }
    }

    private func libraryRecipients(members: [String: SyncLibraryMember], pins: [String: String],
                                   record: LibraryMembership, access: SyncAccountAccess, allowDeparted: Bool)
        throws(SyncAccountError) -> [String: Data] {
        let ownerKey: Data
        do { ownerKey = try sync.crypto.x25519PublicKey(privateKey: access.keys.inboxKey) }
        catch { throw .crypto(error) }
        guard record.owner == access.keys.accountHeader, record.o == Wire.base64URL(ownerKey),
              members[record.owner] != nil else { throw .libraryUnverified }
        var result = [record.owner: ownerKey]
        for (id, hash) in pins {
            if allowDeparted, members[id] == nil { continue }
            guard let member = members[id], let key = try pinnedMemberPublicKey(member, expectedHash: hash) else {
                throw .missingLibraryMemberKey(id)
            }
            result[id] = key
        }
        return result
    }

    private func pinnedMemberPublicKey(_ member: SyncLibraryMember, expectedHash: String) throws(SyncAccountError) -> Data? {
        guard let encoded = member.record, let record = Wire.readBase64URL(encoded),
              let parsed = try? InboxKeyRecord.parse(record) else { return nil }
        do {
            guard Wire.base64URL(try sync.crypto.sha256(record)) == expectedHash else { return nil }
            return parsed.x25519PublicKey
        } catch { throw .crypto(error) }
    }

    private func libraryMemberMap(_ members: [SyncLibraryMember], owner: String) throws(SyncAccountError)
        -> [String: SyncLibraryMember] {
        var result: [String: SyncLibraryMember] = [:]
        for member in members {
            guard Wire.readHexID(member.accountId) != nil,
                  result.updateValue(member, forKey: member.accountId) == nil else { throw .libraryUnverified }
        }
        guard result[owner] != nil else { throw .libraryUnverified }
        return result
    }

    func libraryRotationSnapshot(libraryID: Data, summary: SyncLibrarySummary, record: LibraryMembership,
                                 access: SyncAccountAccess) async throws(SyncAccountError) -> [(id: Data, json: Data)] {
        guard let key = Wire.readBase64URL(record.key, count: Wire.keySize) else { throw .libraryUnverified }
        var after: UInt64 = 0
        var snippets: [(id: Data, json: Data)] = []
        var seen: Set<Data> = []
        while true {
            let cursor = after
            let page = try await performServerCall(access) {
                try await access.client.libraryChanges(access.keys, libraryID: libraryID, after: cursor)
            }
            try checkLibraryPage(page, expected: record.checkpoint)
            guard page.position == summary.position, page.next <= page.position else { throw .libraryConflict }
            for snippet in page.snippets {
                guard snippet.epoch == record.epoch, snippet.position > after, snippet.position <= page.next,
                      let id = Wire.readHexID(snippet.id), seen.insert(id).inserted,
                      let salt = Wire.readBase64URL(snippet.salt, count: Wire.keySize),
                      let ciphertext = Wire.readBase64URL(snippet.ciphertext) else { throw .libraryUnverified }
                do {
                    let json = try sync.openLibrarySnippet(SealedSyncRecord(writeSalt: salt, ciphertext: ciphertext),
                                                           libraryID: libraryID, epoch: record.epoch, snippetID: id, key: key)
                    snippets.append((id: id, json: json))
                } catch { throw .crypto(error) }
                after = snippet.position
            }
            guard !page.more else {
                guard page.next == after, after > cursor else { throw .libraryUnverified }
                continue
            }
            return snippets
        }
    }
}
