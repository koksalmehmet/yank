// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LibraryCheckpoint: Codable, Equatable, Hashable, Sendable {
    let epoch: UInt64
    let r: String

    init(epoch: UInt64, r: String) {
        self.epoch = epoch
        self.r = r
    }

    var bytes: Data? { Wire.readBase64URL(r, count: Wire.keySize) }

    func follows(_ parent: Self) -> Bool {
        epoch > 1 && epoch - 1 == parent.epoch && r != parent.r
    }
}

struct LocalLibraryRecord: Codable, Sendable {
    let accepted: LibraryCheckpoint
    let salt: Data
    let ciphertext: Data
    var paused: Bool?
    var committedR: String?
}

struct LibraryMembership: Decodable, Equatable, Sendable {
    let v: UInt8
    var name: String
    let owner: String
    var key: String
    var epoch: UInt64
    var r: String
    let o: String
    private(set) var join: Join?
    var pins: [String: String]?
    var tombstones: Set<String>?
    var abandoned: Set<String>?
    var pending: Pending?
    var invites: [String: Invite]?

    struct Join: Codable, Equatable, Sendable {
        let inviteId: String
        let epoch: UInt64
        let r: String
        let key: String

        func encoded() throws(SyncError) -> Data { try LibraryJSON.encode(self) }
    }

    struct Pending: Decodable, Equatable, Sendable {
        let r: String
        let parentR: String
        let epoch: UInt64
        let key: String
        let nonce: String
        let pins: [String: String]
        let removed: Set<String>?
        var activate: Bool

        var checkpoint: LibraryCheckpoint { LibraryCheckpoint(epoch: epoch, r: r) }

        func encoded() throws(SyncError) -> Data {
            try LibraryJSON.object([
                ("r", LibraryJSON.encode(r)), ("parentR", LibraryJSON.encode(parentR)),
                ("epoch", LibraryJSON.encode(epoch)), ("key", LibraryJSON.encode(key)),
                ("nonce", LibraryJSON.encode(nonce)), ("pins", LibraryJSON.encode(pins)),
                ("removed", removed?.isEmpty == false ? LibraryJSON.encode(removed?.sorted()) : nil),
                ("activate", LibraryJSON.encode(activate))
            ])
        }
    }

    struct Invite: Decodable, Equatable, Sendable {
        let s: String
        let epoch: UInt64
        let r: String
        let expiresAt: UInt64
        var proof: Proof?
        var retired: Bool?
        var conflict: Bool?

        func encoded() throws(SyncError) -> Data {
            try LibraryJSON.object([
                ("s", LibraryJSON.encode(s)), ("epoch", LibraryJSON.encode(epoch)),
                ("r", LibraryJSON.encode(r)), ("expiresAt", LibraryJSON.encode(expiresAt)),
                ("proof", proof?.encoded()),
                ("retired", retired == true ? Data("true".utf8) : nil),
                ("conflict", conflict == true ? Data("true".utf8) : nil)
            ])
        }
    }

    struct Proof: Decodable, Equatable, Sendable {
        let accountId: String
        let record: String
        let tag: String

        func encoded() throws(SyncError) -> Data {
            try LibraryJSON.object([
                ("accountId", LibraryJSON.encode(accountId)), ("record", LibraryJSON.encode(record)),
                ("tag", LibraryJSON.encode(tag))
            ])
        }
    }

    init(name: String, owner: String, key: Data, epoch: UInt64, r: Data, ownerKey: Data, inviteID: String? = nil) {
        self.v = YankSync.libraryFormat
        self.name = name
        self.owner = owner
        self.key = Wire.base64URL(key)
        self.epoch = epoch
        self.r = Wire.base64URL(r)
        self.o = Wire.base64URL(ownerKey)
        if let inviteID {
            self.join = Join(inviteId: inviteID, epoch: epoch, r: self.r, key: self.key)
        }
    }

    var checkpoint: LibraryCheckpoint { LibraryCheckpoint(epoch: epoch, r: r) }

    func isRejoin(after previous: Self) -> Bool {
        guard owner == previous.owner, o == previous.o, let join,
              join.inviteId != previous.join?.inviteId, join.epoch >= previous.epoch else { return false }
        // A new membership must also be newer than the previous join, even at the same accepted epoch.
        return previous.join.map { join.epoch > $0.epoch } ?? true
    }

    func startingAtJoin(_ join: Join) -> Self {
        var start = self
        start.epoch = join.epoch
        start.r = join.r
        start.key = join.key
        return start
    }

    var hasPinConflict: Bool {
        tombstones?.isEmpty == false || invites?.values.contains {
            $0.epoch == epoch && $0.r == r && $0.conflict == true
        } == true
    }

    func encoded() throws(SyncError) -> Data {
        let encodedInvites: Data?
        if let invites, !invites.isEmpty {
            var fields: [(String, Data?)] = []
            for id in invites.keys.sorted() { fields.append((id, try invites[id]?.encoded())) }
            encodedInvites = try LibraryJSON.object(fields)
        } else {
            encodedInvites = nil
        }
        return try LibraryJSON.object([
            ("v", LibraryJSON.encode(v)), ("name", LibraryJSON.encode(name)), ("owner", LibraryJSON.encode(owner)),
            ("key", LibraryJSON.encode(key)), ("epoch", LibraryJSON.encode(epoch)), ("r", LibraryJSON.encode(r)),
            ("o", LibraryJSON.encode(o)), ("pins", pins?.isEmpty == false ? LibraryJSON.encode(pins) : nil),
            ("join", join?.encoded()),
            ("tombstones", tombstones?.isEmpty == false ? LibraryJSON.encode(tombstones?.sorted()) : nil),
            ("abandoned", abandoned?.isEmpty == false ? LibraryJSON.encode(abandoned?.sorted()) : nil),
            ("pending", pending?.encoded()), ("invites", encodedInvites)
        ])
    }

    func validated(libraryID: Data, sync: YankSync) throws(SyncError) -> Self {
        guard v == YankSync.libraryFormat, epoch > 0, !name.isEmpty,
              let ownerID = Wire.readHexID(owner), let ownerKey = Wire.readBase64URL(o, count: Wire.keySize),
              checkpoint.bytes != nil, Wire.readBase64URL(key, count: Wire.keySize) != nil,
              Self.validPins(pins ?? [:], owner: owner),
              Self.validAccounts(tombstones ?? [], owner: owner),
              (abandoned ?? []).allSatisfy({ Wire.readBase64URL($0, count: Wire.keySize) != nil }) else {
            throw .invalidRecord
        }
        if epoch == 1, try sync.libraryGenesis(libraryID: libraryID, ownerID: ownerID,
                                               ownerInboxPublicKey: ownerKey) != checkpoint.bytes {
            throw .invalidRecord
        }
        if let join {
            guard Wire.readHexID(join.inviteId) != nil, join.epoch > 0, join.epoch <= epoch,
                  let joinR = Wire.readBase64URL(join.r, count: Wire.keySize),
                  Wire.readBase64URL(join.key, count: Wire.keySize) != nil,
                  join.epoch != epoch || (join.r == r && join.key == key),
                  !(abandoned ?? []).contains(join.r) else { throw .invalidRecord }
            if join.epoch == 1, try sync.libraryGenesis(libraryID: libraryID, ownerID: ownerID,
                                                        ownerInboxPublicKey: ownerKey) != joinR {
                throw .invalidRecord
            }
        }
        if let pending {
            guard pending.checkpoint.follows(checkpoint), pending.parentR == r,
                  let parent = checkpoint.bytes, let nonce = Wire.readBase64URL(pending.nonce, count: Wire.keySize),
                  Wire.readBase64URL(pending.key, count: Wire.keySize) != nil,
                  Self.validAccounts(pending.removed ?? [], owner: owner),
                  Set(pending.pins.keys).isDisjoint(with: pending.removed ?? []),
                  Self.validPins(pending.pins, owner: owner) else { throw .invalidRecord }
            let hashes = pending.pins.compactMapValues { Wire.readBase64URL($0, count: Wire.keySize) }
            guard try sync.libraryRotationID(libraryID: libraryID, epoch: pending.epoch, parentR: parent,
                                             nonce: nonce, owner: owner, pins: hashes) == pending.checkpoint.bytes else {
                throw .invalidRecord
            }
        }
        for (id, invite) in invites ?? [:] {
            guard Wire.readHexID(id) != nil, invite.epoch > 0, invite.epoch <= epoch,
                  Wire.readBase64URL(invite.r, count: Wire.keySize) != nil,
                  Wire.readBase64URL(invite.s, count: Wire.keySize) != nil,
                  invite.conflict != true || invite.proof == nil else { throw .invalidRecord }
            if let proof = invite.proof {
                guard proof.accountId != owner, Wire.readHexID(proof.accountId) != nil,
                      let record = Wire.readBase64URL(proof.record),
                      Wire.readBase64URL(proof.tag, count: Wire.keySize) != nil else { throw .invalidRecord }
                _ = try InboxKeyRecord.parse(record)
            }
        }
        return self
    }

    func merging(_ other: Self) throws(SyncAccountError) -> Self {
        guard owner == other.owner, o == other.o,
              join == nil || other.join == nil || join == other.join,
              epoch != other.epoch || (r == other.r && key == other.key) else { throw .libraryConflict }
        var result = epoch < other.epoch ? other : self
        result.join = join ?? other.join
        let abandoned = (abandoned ?? []).union(other.abandoned ?? [])
        guard !abandoned.contains(result.r) else { throw .libraryConflict }
        result.abandoned = abandoned.isEmpty ? nil : abandoned

        var live: Pending?
        for var attempt in [pending, other.pending].compactMap({ $0 }) {
            if abandoned.contains(attempt.r) {
                guard !attempt.activate else { throw .libraryConflict }
                continue
            }
            if attempt.parentR != result.r {
                if attempt.activate, attempt.epoch == result.epoch, attempt.r != result.r {
                    throw .libraryConflict
                }
                continue
            }
            if var current = live {
                let activate = current.activate || attempt.activate
                current.activate = activate
                attempt.activate = activate
                guard current == attempt else { throw .libraryConflict }
            }
            live = attempt
        }
        result.pending = live

        var pins = result.pins ?? [:]
        var tombstones = result.tombstones ?? []
        if checkpoint == other.checkpoint {
            tombstones.formUnion(other.tombstones ?? [])
            for (id, hash) in other.pins ?? [:] {
                if let existing = pins[id], existing != hash { tombstones.insert(id) }
                else { pins[id] = hash }
            }
        }
        if let live, live.activate { tombstones.formUnion(live.removed ?? []) }

        var invites: [String: Invite] = [:]
        for (id, var invite) in Array(self.invites ?? [:]) + Array(other.invites ?? [:])
        where invite.epoch >= result.epoch {
            guard invite.r == result.r else { throw .libraryConflict }
            if let current = invites[id] {
                guard current.s == invite.s, current.expiresAt == invite.expiresAt else { throw .libraryConflict }
                if current.retired == true { invite.retired = true }
                let different = current.proof != nil && invite.proof != nil && current.proof != invite.proof
                if different || current.conflict == true || invite.conflict == true {
                    if let proof = current.proof { tombstones.insert(proof.accountId) }
                    if let proof = invite.proof { tombstones.insert(proof.accountId) }
                    invite.conflict = true
                    invite.proof = nil
                } else {
                    invite.proof = invite.proof ?? current.proof
                }
            }
            invites[id] = invite
        }
        for id in tombstones { pins.removeValue(forKey: id) }
        result.pins = pins.isEmpty ? nil : pins
        result.tombstones = tombstones.isEmpty ? nil : tombstones
        result.invites = invites.isEmpty ? nil : invites
        return result
    }

    mutating func finalize(_ checkpoint: LibraryCheckpoint, key: Data, pins: [String: String]?) {
        self.epoch = checkpoint.epoch
        self.r = checkpoint.r
        self.key = Wire.base64URL(key)
        self.pins = pins?.isEmpty == false ? pins : nil
        tombstones = nil
        pending = nil
        invites = invites?.filter { $0.value.epoch >= epoch }
        if invites?.isEmpty == true { invites = nil }
    }

    private static func validPins(_ pins: [String: String], owner: String) -> Bool {
        validAccounts(Set(pins.keys), owner: owner) &&
            pins.values.allSatisfy { Wire.readBase64URL($0, count: Wire.keySize) != nil }
    }

    private static func validAccounts(_ ids: Set<String>, owner: String) -> Bool {
        !ids.contains(owner) && ids.allSatisfy { Wire.readHexID($0) != nil }
    }
}

enum LibraryJSON {
    static func encode(_ value: some Encodable) throws(SyncError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        do { return try encoder.encode(value) }
        catch { throw .invalidRecord }
    }

    static func object(_ fields: [(String, Data?)]) throws(SyncError) -> Data {
        var result = Data("{".utf8)
        var first = true
        for (key, value) in fields {
            guard let value else { continue }
            if !first { result.append(UInt8(ascii: ",")) }
            first = false
            result.append(try encode(key))
            result.append(UInt8(ascii: ":"))
            result.append(value)
        }
        result.append(UInt8(ascii: "}"))
        return result
    }
}
