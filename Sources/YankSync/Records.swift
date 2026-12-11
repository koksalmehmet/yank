// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum RecordCollection: String, Sendable {
    case clips, snippets, quicklinks, saved, notices, memory, settings, devices, libraries, account
}

public struct SealedSyncRecord: Codable, Equatable, Sendable {
    public let writeSalt: Data
    public let ciphertext: Data

    public init(writeSalt: Data, ciphertext: Data) {
        self.writeSalt = writeSalt
        self.ciphertext = ciphertext
    }
}

public extension YankSync {
    static let fixedRecordID = Data(count: Wire.idSize)

    func sealRecord(_ json: Data, accountID: Data, dataKey: Data, collection: RecordCollection,
                    recordID: Data) throws(SyncError) -> SealedSyncRecord {
        try sealRecord(json, accountID: accountID, dataKey: dataKey, collection: collection, recordID: recordID,
                       writeSalt: crypto.randomBytes(count: Wire.keySize))
    }

    func openRecord(_ record: SealedSyncRecord, accountID: Data, dataKey: Data, collection: RecordCollection,
                    recordID: Data) throws(SyncError) -> Data {
        try Wire.checkVersion(record.ciphertext)
        let info = try recordInfo(collection: collection, recordID: recordID)
        let aad = try recordAAD(accountID: accountID, collection: collection, recordID: recordID,
                                writeSalt: record.writeSalt)
        let material = try sealingMaterial(key: dataKey, salt: record.writeSalt, info: info)
        let padded = try crypto.gcmOpen(key: material.key, nonce: material.nonce,
                                        ciphertext: Data(record.ciphertext.dropFirst()), aad: aad)
        return try Self.unpadRecord(padded)
    }

    /// Opens a record sealed under any epoch's data key, newest first. A chain of one key behaves as `dataKey`.
    func openRecord(_ record: SealedSyncRecord, accountID: Data, dataKeys: [Data], collection: RecordCollection,
                    recordID: Data) throws(SyncError) -> Data {
        for dataKey in dataKeys {
            do {
                return try openRecord(record, accountID: accountID, dataKey: dataKey, collection: collection,
                                      recordID: recordID)
            } catch SyncError.authenticationFailed { continue } catch { throw error }
        }
        throw .authenticationFailed
    }

    static func padRecord(_ json: Data) throws(SyncError) -> Data {
        guard let length = UInt32(exactly: json.count) else { throw .invalidLength }
        var bytes = Wire.integer(length) + json
        let size = try paddedRecordSize(bytes.count)
        bytes.append(Data(count: size - bytes.count))
        return bytes
    }

    static func unpadRecord(_ padded: Data) throws(SyncError) -> Data {
        let headerSize = MemoryLayout<UInt32>.size
        guard padded.count >= headerSize,
              let length = Int(exactly: Wire.readInteger(padded.prefix(headerSize), as: UInt32.self)),
              length <= padded.count - headerSize,
              try paddedRecordSize(headerSize + length) == padded.count
        else { throw .invalidPadding }
        let body = padded.dropFirst(headerSize)
        guard body.dropFirst(length).allSatisfy({ $0 == 0 }) else { throw .invalidPadding }
        return Data(body.prefix(length))
    }
}

extension YankSync {
    private static func paddedRecordSize(_ unpadded: Int) throws(SyncError) -> Int {
        let smallStep = 256
        let smallLimit = 4096
        let step: Int
        if unpadded <= smallLimit {
            step = smallStep
        } else {
            let exponent = Int.bitWidth - unpadded.leadingZeroBitCount - 1
            step = 1 << (exponent - 3)
        }
        let (size, overflow) = unpadded.addingReportingOverflow((step - unpadded % step) % step)
        guard !overflow else { throw .invalidLength }
        return size
    }

    @_spi(SelfTest) public func recordInfo(collection: RecordCollection, recordID: Data) throws(SyncError) -> Data {
        guard recordID.count == Wire.idSize else { throw .invalidRecord }
        if collection == .settings || collection == .account {
            guard recordID == Self.fixedRecordID else { throw .invalidRecord }
        }
        return try Wire.labeled("record", Data(collection.rawValue.utf8), recordID)
    }

    @_spi(SelfTest) public func recordAAD(accountID: Data, collection: RecordCollection, recordID: Data,
                   writeSalt: Data) throws(SyncError) -> Data {
        guard accountID.count == Wire.idSize, writeSalt.count == Wire.keySize else { throw .invalidRecord }
        return try Wire.labeled("record-aad", Wire.integer(UInt64(Wire.version)), accountID,
                                Data(collection.rawValue.utf8), recordID, writeSalt)
    }

    @_spi(SelfTest) public func sealRecord(_ json: Data, accountID: Data, dataKey: Data, collection: RecordCollection,
                    recordID: Data, writeSalt: Data) throws(SyncError) -> SealedSyncRecord {
        let material = try sealingMaterial(key: dataKey, salt: writeSalt,
                                           info: recordInfo(collection: collection, recordID: recordID))
        let aad = try recordAAD(accountID: accountID, collection: collection, recordID: recordID, writeSalt: writeSalt)
        let sealed = try crypto.gcmSeal(key: material.key, nonce: material.nonce,
                                        plaintext: Self.padRecord(json), aad: aad)
        return SealedSyncRecord(writeSalt: writeSalt, ciphertext: Data([Wire.version]) + sealed)
    }
}
