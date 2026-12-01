// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncLibraryMember: Codable, Equatable, Identifiable, Sendable {
    public var id: String { accountId }
    public let accountId: String
    public let joinedAt: Int64
    public let inviteId: String?
    public let record: String?
    public let tag: String?

    public init(accountId: String, joinedAt: Int64, inviteId: String? = nil, record: String? = nil,
                tag: String? = nil) {
        self.accountId = accountId
        self.joinedAt = joinedAt
        self.inviteId = inviteId
        self.record = record
        self.tag = tag
    }
}

public struct SyncLibraryKeyBox: Codable, Equatable, Sendable {
    public let enc: String
    public let ciphertext: String

    public init(enc: String, ciphertext: String) {
        self.enc = enc
        self.ciphertext = ciphertext
    }

    func bytes() throws(SyncError) -> Data {
        guard let enc = Wire.readBase64URL(enc, count: Wire.keySize),
              let ciphertext = Wire.readBase64URL(ciphertext) else { throw .invalidPayload }
        return enc + ciphertext
    }
}

public struct SyncLibraryRotation: Decodable, Equatable, Sendable {
    public let epoch: UInt64
    public let r: String
    public let parentR: String
}

public struct SyncLibraryHistoryEntry: Decodable, Equatable, Sendable {
    public enum Kind: String, Decodable, Sendable { case box, activation }

    public let kind: Kind
    public let epoch: UInt64
    public let r: String
    public let parentR: String?
    public let enc: String
    public let ciphertext: String

    var box: SyncLibraryKeyBox { SyncLibraryKeyBox(enc: enc, ciphertext: ciphertext) }
}

public struct SyncLibrarySummary: Decodable, Equatable, Sendable {
    public let id: String
    public let format: UInt8
    public let owner: String
    public let epoch: UInt64
    public let position: UInt64
    public let metaSalt: String
    public let metaCiphertext: String
    public let members: [SyncLibraryMember]
    public let r: String?
    public let parentR: String?
    public let keyBox: SyncLibraryKeyBox?
    public let activation: SyncLibraryKeyBox?
    public let rekeyRequired: Bool?
    public let closed: Bool?
    public let closesAt: Int64?

    public var needsRekey: Bool { rekeyRequired ?? false }
    public var isClosed: Bool { closed == true }
    public var closureDate: Date? {
        closesAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

public struct SyncLibraryInvite: Decodable, Equatable, Sendable {
    public let id: String
    public let r: String
    public let expiresAt: UInt64
    public let epoch: UInt64
}

public struct SyncLibraryInvitePreview: Decodable, Equatable, Sendable {
    public let libraryId: String
    public let format: UInt8
    public let owner: String
    public let r: String
    public let epoch: UInt64
    public let metaSalt: String
    public let metaCiphertext: String
    public let expiresAt: UInt64
}

public enum SyncLibraryInviteOutcome: Sendable {
    case created(SyncLibraryInvite)
    case conflict(epoch: UInt64, position: UInt64)
}

public enum SyncLibraryAcceptOutcome: Sendable {
    case accepted(SyncLibrarySummary)
    case conflict(epoch: UInt64, position: UInt64)
}

public struct SyncLibrarySnippetRecord: Decodable, Equatable, Sendable {
    public let id: String
    public let position: UInt64
    public let epoch: UInt64
    public let salt: String
    public let ciphertext: String
}

public struct SyncLibraryChangesPage: Decodable, Equatable, Sendable {
    public let epoch: UInt64
    public let position: UInt64
    public let metaSalt: String
    public let metaCiphertext: String
    public let r: String?
    public let parentR: String?
    public let keyBox: SyncLibraryKeyBox?
    public let activation: SyncLibraryKeyBox?
    public let snippets: [SyncLibrarySnippetRecord]
    public let next: UInt64
    public let more: Bool
}

public enum SyncLibrarySnippetPutOutcome: Sendable {
    case accepted(position: UInt64, epoch: UInt64)
    case conflict(epoch: UInt64, snippet: SyncLibrarySnippetRecord?)
    case rekeyRequired
}

public enum SyncLibraryRotateOutcome: Sendable {
    case rotated(summary: SyncLibrarySummary)
    case conflict(epoch: UInt64, position: UInt64)
}

public struct SyncOpenedLibrary: Sendable {
    public let id: Data
    public let idHex: String
    public let name: String
    public let key: Data
    public let r: Data
    public let epoch: UInt64
    public let position: UInt64
    public let owner: String
    public let members: [SyncLibraryMember]
    public let rekeyRequired: Bool
    public let notice: String?
    public let closed: Bool?
    public let closesAt: Date?

    public init(id: Data, idHex: String, name: String, key: Data, r: Data, epoch: UInt64, position: UInt64,
                owner: String, members: [SyncLibraryMember], rekeyRequired: Bool,
                notice: String? = nil, closed: Bool? = nil, closesAt: Date? = nil) {
        self.id = id
        self.idHex = idHex
        self.name = name
        self.key = key
        self.r = r
        self.epoch = epoch
        self.position = position
        self.owner = owner
        self.members = members
        self.rekeyRequired = rekeyRequired
        self.notice = notice
        self.closed = closed
        self.closesAt = closesAt
    }

    public var isClosed: Bool { closed == true }
}

public struct SyncFetchedSharedLibraries: Sendable {
    public let authorizedIDs: Set<String>
    public let opened: [SyncOpenedLibrary]
    public let failed: [SyncLibraryIssue]
    public let unopenedClosedLibraries: [String: Date?]
}

public struct SyncOpenedLibrarySnippet: Sendable {
    public let id: Data
    public let position: UInt64
    public let epoch: UInt64
    public let json: Data
}

public struct SyncPulledLibraryChanges: Sendable {
    public let epoch: UInt64
    public let position: UInt64
    public let snippets: [SyncOpenedLibrarySnippet]
    public let next: UInt64
    public let more: Bool
    public let updatedKey: Data?
    public let failedCount: Int
}

public struct SyncLibraryIssue: Equatable, Sendable {
    public let libraryID: String
    public let recordID: String?
    public let detail: String

    public init(libraryID: String, recordID: String? = nil, detail: String) {
        self.libraryID = libraryID
        self.recordID = recordID
        self.detail = detail
    }
}

public enum SyncLibraryPushResult: Sendable {
    case accepted(position: UInt64, epoch: UInt64)
    case conflict(epoch: UInt64, remote: SyncOpenedLibrarySnippet?)
    case rekeyRequired
}

public extension SyncServerClient {
    func createLibrary(_ account: AccountKeys, id: Data, meta: SealedSyncRecord) async throws(SyncHTTPError) -> SyncLibrarySummary {
        guard id.count == Wire.idSize, meta.writeSalt.count == Wire.keySize, meta.ciphertext.first == YankSync.libraryFormat else {
            throw .invalidRequest
        }
        let body = try encodeValue(CreateLibraryBody(
            id: Wire.hex(id), format: YankSync.libraryFormat, metaSalt: Wire.base64URL(meta.writeSalt),
            metaCiphertext: Wire.base64URL(meta.ciphertext)
        ))
        return try decodeValue(SyncLibrarySummary.self, await send("POST", "/v1/libraries", account: account,
                                                                   body: body, expecting: [201]))
    }

    func listLibraries(_ account: AccountKeys) async throws(SyncHTTPError) -> [SyncLibrarySummary] {
        try decodeValue(LibraryListBody.self, await send("GET", "/v1/libraries", account: account,
                                                         expecting: [200])).libraries
    }

    func getLibrary(_ account: AccountKeys, id: Data) async throws(SyncHTTPError) -> SyncLibrarySummary {
        guard id.count == Wire.idSize else { throw .invalidRequest }
        return try decodeValue(SyncLibrarySummary.self, await send("GET", "/v1/libraries/" + Wire.hex(id),
                                                                   account: account, expecting: [200]))
    }

    func deleteLibrary(_ account: AccountKeys, id: Data) async throws(SyncHTTPError) {
        guard id.count == Wire.idSize else { throw .invalidRequest }
        _ = try await send("DELETE", "/v1/libraries/" + Wire.hex(id), account: account, expecting: [204])
    }

    func createLibraryInvite(_ account: AccountKeys, libraryID: Data, expectedEpoch: UInt64,
                             r: Data, expiresAt: UInt64) async throws(SyncHTTPError) -> SyncLibraryInviteOutcome {
        guard libraryID.count == Wire.idSize, expectedEpoch > 0, r.count == Wire.keySize, expiresAt > 0 else { throw .invalidRequest }
        let body = try encodeValue(CreateInviteBody(expiresAt: expiresAt, expectedEpoch: expectedEpoch, r: Wire.base64URL(r)))
        let response = try await sendRaw("POST", "/v1/libraries/\(Wire.hex(libraryID))/invites",
                                         account: account, body: body)
        if response.status == 412 {
            let conflict = try decodeValue(RotateConflictBody.self, response.body)
            return .conflict(epoch: conflict.epoch, position: conflict.position)
        }
        if response.status == 409, syncErrorCode(response.body) == "rotation" {
            throw .conflict(current: nil)
        }
        try checkResponse(response, expecting: [201])
        return .created(try decodeValue(SyncLibraryInvite.self, response.body))
    }

    func previewLibraryInvite(_ account: AccountKeys, inviteID: String) async throws(SyncHTTPError) -> SyncLibraryInvitePreview {
        guard Wire.readHexID(inviteID) != nil else { throw .invalidRequest }
        return try decodeValue(SyncLibraryInvitePreview.self, await send(
            "GET", "/v1/libraries/invites/\(inviteID)", account: account, expecting: [200]
        ))
    }

    func acceptLibraryInvite(_ account: AccountKeys, inviteID: String,
                             expectedEpoch: UInt64, record: Data, tag: Data) async throws(SyncHTTPError) -> SyncLibraryAcceptOutcome {
        guard Wire.readHexID(inviteID) != nil, expectedEpoch > 0, tag.count == Wire.keySize,
              (try? InboxKeyRecord.parse(record)) != nil else { throw .invalidRequest }
        let body = try encodeValue(AcceptInviteBody(expectedEpoch: expectedEpoch,
                                                    record: Wire.base64URL(record), tag: Wire.base64URL(tag)))
        let response = try await sendRaw("POST", "/v1/libraries/invites/\(inviteID)/accept",
                                         account: account, body: body)
        if response.status == 412 {
            let conflict = try decodeValue(RotateConflictBody.self, response.body)
            return .conflict(epoch: conflict.epoch, position: conflict.position)
        }
        try checkResponse(response, expecting: [200])
        return .accepted(try decodeValue(SyncLibrarySummary.self, response.body))
    }

    func leaveLibrary(_ account: AccountKeys, libraryID: Data) async throws(SyncHTTPError) {
        guard libraryID.count == Wire.idSize else { throw .invalidRequest }
        _ = try await send(
            "DELETE", "/v1/libraries/\(Wire.hex(libraryID))/members/\(account.accountHeader)",
            account: account, expecting: [204]
        )
    }

    func rotateLibrary(_ account: AccountKeys, libraryID: Data, expectedEpoch: UInt64, expectedPosition: UInt64,
                       expectedMembers: [String], removeMembers: Set<String>, r: Data, parentR: Data,
                       meta: SealedSyncRecord,
                       keyBoxes: [String: SyncLibraryKeyBox],
                       snippets: [(id: Data, sealed: SealedSyncRecord)]) async throws(SyncHTTPError) -> SyncLibraryRotateOutcome {
        guard libraryID.count == Wire.idSize, !expectedMembers.isEmpty, expectedEpoch > 0,
              expectedEpoch < UInt64.max, r.count == Wire.keySize, parentR.count == Wire.keySize,
              r != parentR else { throw .invalidRequest }
        let body = try encodeValue(RotateLibraryBody(
            expectedEpoch: expectedEpoch,
            expectedPosition: expectedPosition,
            expectedMembers: expectedMembers,
            removeMembers: removeMembers.sorted(),
            r: Wire.base64URL(r), parentR: Wire.base64URL(parentR), epoch: expectedEpoch + 1,
            metaSalt: Wire.base64URL(meta.writeSalt),
            metaCiphertext: Wire.base64URL(meta.ciphertext),
            keyBoxes: keyBoxes,
            snippets: snippets.map {
                RotateSnippetItem(id: Wire.hex($0.id), salt: Wire.base64URL($0.sealed.writeSalt),
                                  ciphertext: Wire.base64URL($0.sealed.ciphertext))
            }
        ))
        let response = try await sendRaw("POST", "/v1/libraries/\(Wire.hex(libraryID))/rotate",
                                         account: account, body: body)
        if response.status == 412 {
            let conflict = try decodeValue(RotateConflictBody.self, response.body)
            return .conflict(epoch: conflict.epoch, position: conflict.position)
        }
        if response.status == 409, (try? decodeValue(LibraryErrorBody.self, response.body))?.error == "rotation" {
            return .conflict(epoch: expectedEpoch, position: expectedPosition)
        }
        try checkResponse(response, expecting: [200])
        return .rotated(summary: try decodeValue(SyncLibrarySummary.self, response.body))
    }

    func libraryRotation(_ account: AccountKeys, libraryID: Data, r: Data) async throws(SyncHTTPError) -> SyncLibraryRotation? {
        guard libraryID.count == Wire.idSize, r.count == Wire.keySize else { throw .invalidRequest }
        do {
            return try decodeValue(SyncLibraryRotation.self, await send(
                "GET", "/v1/libraries/\(Wire.hex(libraryID))/rotations/\(Wire.hex(r))",
                account: account, expecting: [200]
            ))
        } catch .notFound {
            return nil
        } catch { throw error }
    }

    func libraryHistory(_ account: AccountKeys, libraryID: Data) async throws(SyncHTTPError) -> [SyncLibraryHistoryEntry] {
        guard libraryID.count == Wire.idSize else { throw .invalidRequest }
        return try decodeValue(LibraryHistoryBody.self, await send(
            "GET", "/v1/libraries/\(Wire.hex(libraryID))/history", account: account, expecting: [200]
        )).entries
    }

    func activateLibraryRotation(_ account: AccountKeys, libraryID: Data, r: Data,
                                 activations: [String: SyncLibraryKeyBox]) async throws(SyncHTTPError) {
        guard libraryID.count == Wire.idSize, r.count == Wire.keySize, !activations.isEmpty else {
            throw .invalidRequest
        }
        let body = try encodeValue(LibraryActivationsBody(r: Wire.base64URL(r), activations: activations))
        _ = try await send("POST", "/v1/libraries/\(Wire.hex(libraryID))/activations",
                           account: account, body: body, expecting: [204])
    }

    func getInboxKey(_ account: AccountKeys) async throws(SyncHTTPError) -> Data {
        let response = try decodeValue(LibraryInboxKeyBody.self, await send(
            "GET", "/v1/inbox/key", account: account, expecting: [200]
        ))
        guard let record = Wire.readBase64URL(response.record), (try? InboxKeyRecord.parse(record)) != nil else {
            throw .invalidResponse
        }
        return record
    }

    func libraryChanges(_ account: AccountKeys, libraryID: Data, after: UInt64,
                        limit: Int? = nil) async throws(SyncHTTPError) -> SyncLibraryChangesPage {
        guard libraryID.count == Wire.idSize else { throw .invalidRequest }
        var query = [URLQueryItem(name: "after", value: String(after))]
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        return try decodeValue(SyncLibraryChangesPage.self, await send(
            "GET", "/v1/libraries/\(Wire.hex(libraryID))/changes", account: account, query: query, expecting: [200]
        ))
    }

    func putLibrarySnippet(_ account: AccountKeys, libraryID: Data, snippetID: Data, epoch: UInt64,
                           record: SealedSyncRecord,
                           basedOn position: UInt64?) async throws(SyncHTTPError) -> SyncLibrarySnippetPutOutcome {
        guard libraryID.count == Wire.idSize, snippetID.count == Wire.idSize,
              record.writeSalt.count == Wire.keySize, epoch > 0, position != 0 else { throw .invalidRequest }
        var headers = [
            "Content-Type": "application/octet-stream",
            "Yank-Salt": Wire.base64URL(record.writeSalt),
            "Yank-Epoch": String(epoch)
        ]
        if let position { headers["If-Match"] = positionTag(position) }
        else { headers["If-None-Match"] = "*" }
        let response = try await sendRaw("PUT", "/v1/libraries/\(Wire.hex(libraryID))/snippets/\(Wire.hex(snippetID))",
                                         account: account, headers: headers, body: record.ciphertext)
        if response.status == 412 {
            let conflict = try decodeValue(SnippetConflictBody.self, response.body)
            return .conflict(epoch: conflict.epoch, snippet: conflict.snippet)
        }
        do throws(SyncHTTPError) {
            try checkResponse(response, expecting: [200])
        } catch .rekeyRequired {
            return .rekeyRequired
        }
        let accepted = try decodeValue(SnippetAcceptedBody.self, response.body)
        return .accepted(position: accepted.position, epoch: accepted.epoch)
    }
}

private struct CreateLibraryBody: Encodable {
    let id: String
    let format: UInt8
    let metaSalt: String
    let metaCiphertext: String
}

private struct LibraryListBody: Decodable {
    let libraries: [SyncLibrarySummary]
}

private struct CreateInviteBody: Encodable {
    let expiresAt: UInt64
    let expectedEpoch: UInt64
    let r: String
}

private struct AcceptInviteBody: Encodable {
    let expectedEpoch: UInt64
    let record: String
    let tag: String
}

private struct LibraryInboxKeyBody: Decodable { let record: String }
private struct LibraryErrorBody: Decodable { let error: String }
private struct LibraryHistoryBody: Decodable { let entries: [SyncLibraryHistoryEntry] }

private struct LibraryActivationsBody: Encodable {
    let r: String
    let activations: [String: SyncLibraryKeyBox]
}

private struct RotateSnippetItem: Encodable {
    let id: String
    let salt: String
    let ciphertext: String
}

private struct RotateLibraryBody: Encodable {
    let expectedEpoch: UInt64
    let expectedPosition: UInt64
    let expectedMembers: [String]
    let removeMembers: [String]
    let r: String
    let parentR: String
    let epoch: UInt64
    let metaSalt: String
    let metaCiphertext: String
    let keyBoxes: [String: SyncLibraryKeyBox]
    let snippets: [RotateSnippetItem]
}

private struct RotateConflictBody: Decodable {
    let epoch: UInt64
    let position: UInt64
}

private struct SnippetAcceptedBody: Decodable {
    let position: UInt64
    let epoch: UInt64
}

private struct SnippetConflictBody: Decodable {
    let epoch: UInt64
    let snippet: SyncLibrarySnippetRecord?
}

public extension SyncAccountCoordinator {
    func accountIDHex() -> String? {
        journal.active.map { Wire.hex($0.id) }
    }

    func listInboxTokens() async throws(SyncAccountError) -> [SyncInboxToken] {
        let access = try await activeAccess()
        try await requireWritable(access)
        return try await performServerCall(access) {
            try await access.client.listInboxTokens(access.keys)
        }
    }

    func createInboxToken(name: String, kind: SyncInboxTokenKind) async throws(SyncAccountError) -> SyncIssuedInboxToken {
        let access = try await activeAccess()
        try await requireWritable(access)
        let registeredRecord: Data?
        if kind == .webhook || kind == .agent {
            let record: Data
            do { record = try sync.inboxKeyRecord(access.keys) }
            catch { throw .crypto(error) }
            do {
                try await performServerCall(access) {
                    try await access.client.putInboxKey(access.keys, record: record)
                }
                registeredRecord = (try? InboxKeyRecord.parse(record))?.hasXWing == true ? record : nil
            } catch SyncAccountError.http(.inboxKeyDowngrade) {
                registeredRecord = nil
            } catch { throw error }
        } else {
            registeredRecord = nil
        }
        let created = try await performServerCall(access) {
            try await access.client.createInboxToken(access.keys, name: name, kind: kind)
        }
        let sendKey: String?
        do {
            if let registeredRecord {
                sendKey = try YankSync.makeSendKeyV2(
                    server: access.client.address,
                    accountID: access.keys.accountID,
                    token: created.token,
                    name: name,
                    kind: kind,
                    inboxRecord: registeredRecord
                )
            } else if kind == .webhook || kind == .agent {
                sendKey = try YankSync.makeSendKey(
                    server: access.client.address,
                    accountID: access.keys.accountID,
                    token: created.token,
                    name: name,
                    kind: kind,
                    inboxPublicKey: try sync.crypto.x25519PublicKey(privateKey: access.keys.inboxKey)
                )
            } else {
                sendKey = nil
            }
        } catch {
            throw .crypto(error)
        }
        return SyncIssuedInboxToken(
            id: created.id,
            name: name,
            kind: kind,
            token: created.token,
            sendKey: sendKey
        )
    }

    func deleteInboxToken(id: String) async throws(SyncAccountError) {
        let access = try await activeAccess()
        try await requireWritable(access)
        try await performServerCall(access) {
            try await access.client.deleteInboxToken(access.keys, id: id)
        }
    }

    func pullSharedLibraryChanges(
        libraryID: Data, key: Data, epoch: UInt64, after: UInt64,
        onIssue: @Sendable (SyncLibraryIssue) -> Void = { _ in }
    ) async throws(SyncAccountError) -> SyncPulledLibraryChanges {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        let summary = try await performServerCall(access) {
            try await access.client.getLibrary(access.keys, id: libraryID)
        }
        let library = try await openSharedLibrary(summary, libraryID: libraryID, access: access, recover: false)
        let expected = LibraryCheckpoint(epoch: library.epoch, r: Wire.base64URL(library.r))
        let page = try await performServerCall(access) {
            try await access.client.libraryChanges(access.keys, libraryID: libraryID, after: after)
        }
        try checkLibraryPage(page, expected: expected)
        let activeKey = library.key
        let activeEpoch = library.epoch
        let updatedKey = activeEpoch != epoch || activeKey != key ? activeKey : nil
        let libraryIDHex = Wire.hex(libraryID)
        var opened: [SyncOpenedLibrarySnippet] = []
        var failedCount = 0
        for item in page.snippets {
            guard item.epoch == activeEpoch else {
                failedCount += 1
                onIssue(SyncLibraryIssue(libraryID: libraryIDHex, recordID: item.id, detail: "snippet epoch mismatch"))
                continue
            }
            guard let snippetID = Wire.readHexID(item.id),
                  let salt = Wire.readBase64URL(item.salt, count: Wire.keySize),
                  let ciphertext = Wire.readBase64URL(item.ciphertext) else {
                failedCount += 1
                onIssue(SyncLibraryIssue(libraryID: libraryIDHex, recordID: item.id, detail: "invalid snippet envelope"))
                continue
            }
            do {
                let plain = try sync.openLibrarySnippet(
                    SealedSyncRecord(writeSalt: salt, ciphertext: ciphertext),
                    libraryID: libraryID, epoch: item.epoch, snippetID: snippetID, key: activeKey
                )
                opened.append(SyncOpenedLibrarySnippet(id: snippetID, position: item.position,
                                                       epoch: item.epoch, json: plain))
            } catch {
                failedCount += 1
                onIssue(SyncLibraryIssue(libraryID: libraryIDHex, recordID: item.id, detail: String(describing: error)))
            }
        }
        return SyncPulledLibraryChanges(epoch: page.epoch, position: page.position,
                                        snippets: opened, next: page.next, more: page.more,
                                        updatedKey: updatedKey, failedCount: failedCount)
    }

    func pushSharedLibrarySnippet(
        libraryID: Data, key: Data, epoch: UInt64, snippetID: Data, json: Data,
        basedOn position: UInt64?,
        onIssue: @Sendable (SyncLibraryIssue) -> Void = { _ in }
    ) async throws(SyncAccountError) -> SyncLibraryPushResult {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        let summary = try await requireOpenLibrary(libraryID: libraryID, access: access)
        let opened = try await openSharedLibrary(summary, libraryID: libraryID, access: access, recover: false)
        guard opened.epoch == epoch, opened.key == key else {
            return .conflict(epoch: opened.epoch, remote: nil)
        }
        guard !opened.rekeyRequired else { return .rekeyRequired }
        let sealed: SealedSyncRecord
        do {
            sealed = try sync.sealLibrarySnippet(json, libraryID: libraryID, epoch: epoch,
                                                 snippetID: snippetID, key: key)
        } catch {
            throw .crypto(error)
        }
        let outcome = try await performServerCall(access) {
            try await access.client.putLibrarySnippet(access.keys, libraryID: libraryID, snippetID: snippetID,
                                                      epoch: epoch, record: sealed, basedOn: position)
        }
        switch outcome {
        case .accepted(let pos, let ep):
            return .accepted(position: pos, epoch: ep)
        case .conflict(let remoteEpoch, let remoteRecord):
            var opened: SyncOpenedLibrarySnippet?
            if let remoteRecord, remoteRecord.epoch == epoch {
                let libraryIDHex = Wire.hex(libraryID)
                guard let rID = Wire.readHexID(remoteRecord.id),
                      let salt = Wire.readBase64URL(remoteRecord.salt, count: Wire.keySize),
                      let ct = Wire.readBase64URL(remoteRecord.ciphertext) else {
                    onIssue(SyncLibraryIssue(libraryID: libraryIDHex, recordID: remoteRecord.id,
                                             detail: "invalid conflict snippet envelope"))
                    return .conflict(epoch: remoteEpoch, remote: nil)
                }
                do {
                    let plain = try sync.openLibrarySnippet(
                        SealedSyncRecord(writeSalt: salt, ciphertext: ct),
                        libraryID: libraryID, epoch: remoteRecord.epoch, snippetID: rID, key: key
                    )
                    opened = SyncOpenedLibrarySnippet(id: rID, position: remoteRecord.position,
                                                      epoch: remoteRecord.epoch, json: plain)
                } catch {
                    onIssue(SyncLibraryIssue(libraryID: libraryIDHex, recordID: remoteRecord.id,
                                             detail: String(describing: error)))
                }
            }
            return .conflict(epoch: remoteEpoch, remote: opened)
        case .rekeyRequired:
            return .rekeyRequired
        }
    }

    internal func performServerCall<T>(_ access: SyncAccountAccess,
                                      _ call: () async throws -> T) async throws(SyncAccountError) -> T {
        do {
            return try await call()
        } catch let error as SyncHTTPError {
            let retirement: SyncAccountRetirement
            switch error {
            case .moved(let successor): retirement = .moved(successor: successor)
            case .accountUnknown: retirement = .unknown
            default: throw .http(error)
            }
            do { try await access.state.markRetired(retirement) }
            catch { throw .state(error) }
            throw .needsPairingAgain(retirement)
        } catch {
            throw .wrap(error)
        }
    }

    static func isSharedLibraryInviteURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "yank" && url.host?.lowercased() == "library"
    }

}
