// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncRecordEnvelope: Equatable, Sendable {
    public let item: Data
    public let files: [String: SyncFileDescriptor]

    public init(item: Data, files: [String: SyncFileDescriptor]) throws(SyncError) {
        self.item = try Self.canonicalItem(item)
        self.files = files
    }

    public init(bytes: Data) throws(SyncError) {
        do {
            let decoder = JSONDecoder()
            let version = try decoder.decode(Version.self, from: bytes)
            guard version.v == Int(Wire.version) else { throw SyncError.invalidVersion }
            guard let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let item = envelope["item"] as? [String: Any] else { throw SyncError.invalidRecord }
            self.item = try Self.canonicalObject(item)
            files = try decoder.decode(FileTable.self, from: bytes).files
        } catch let error as SyncError {
            throw error
        } catch {
            throw .invalidRecord
        }
    }

    public func encoded() throws(SyncError) -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let fileJSON = try Self.canonicalItem(encoder.encode(files))
            return Data("{\"files\":".utf8) + fileJSON + Data(",\"item\":".utf8)
                + item + Data(",\"v\":\(Wire.version)}".utf8)
        } catch {
            throw .invalidRecord
        }
    }

    static func canonicalItem(_ json: Data) throws(SyncError) -> Data {
        do {
            guard let object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
                throw SyncError.invalidRecord
            }
            return try canonicalObject(object)
        } catch {
            throw .invalidRecord
        }
    }

    private static func canonicalObject(_ object: [String: Any]) throws -> Data {
        var bytes = Data()
        try appendCanonical(object, to: &bytes)
        return bytes
    }

    private static func appendCanonical(_ value: Any, to bytes: inout Data) throws {
        if let object = value as? [String: Any] {
            bytes.append(UInt8(ascii: "{"))
            for (index, field) in object.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }).enumerated() {
                if index > 0 { bytes.append(UInt8(ascii: ",")) }
                try appendCanonical(field.key, to: &bytes)
                bytes.append(UInt8(ascii: ":"))
                try appendCanonical(field.value, to: &bytes)
            }
            bytes.append(UInt8(ascii: "}"))
        } else if let array = value as? [Any] {
            bytes.append(UInt8(ascii: "["))
            for (index, item) in array.enumerated() {
                if index > 0 { bytes.append(UInt8(ascii: ",")) }
                try appendCanonical(item, to: &bytes)
            }
            bytes.append(UInt8(ascii: "]"))
        } else {
            bytes.append(try JSONSerialization.data(withJSONObject: value,
                                                    options: [.fragmentsAllowed, .withoutEscapingSlashes]))
        }
    }

    private struct Version: Decodable { let v: Int }
    private struct FileTable: Decodable { let files: [String: SyncFileDescriptor] }
}
