// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
#if SWIFT_PACKAGE
import YankSync
#endif

typealias ItemObject = [String: ItemJSON]

extension Dictionary where Key == String, Value == ItemJSON {
    func unknown(excluding known: Set<String>, nested: [String: Set<String>] = [:]) -> Self {
        var result = filter { !known.contains($0.key) }
        for (key, keys) in nested {
            guard case .object(let object) = self[key] else { continue }
            let extras = object.filter { !keys.contains($0.key) }
            if !extras.isEmpty { result[key] = .object(extras) }
        }
        return result
    }

    func addingUnknown(_ extras: Self) -> Self {
        merging(extras) { value, extra in
            if case .object(let object) = value, case .object(let additions) = extra {
                return .object(object.addingUnknown(additions))
            }
            return value
        }
    }
}

func decodeItem<T: Decodable>(_ type: T.Type, _ data: Data) throws(SyncError) -> T {
    do { return try JSONDecoder().decode(type, from: data) }
    catch { throw .invalidRecord }
}

func encodeItem<T: Encodable>(_ value: T) throws(SyncError) -> Data {
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    } catch { throw .invalidRecord }
}

struct ItemTime: Codable, Comparable, Sendable {
    let milliseconds: Int64

    init(_ date: Date) throws(SyncError) {
        guard let milliseconds = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded()) else {
            throw .invalidRecord
        }
        self.milliseconds = milliseconds
    }

    var date: Date { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) }

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        milliseconds = try value.decode(Int64.self)
        guard (try? Self(date).milliseconds) == milliseconds else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Time cannot round-trip.")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(milliseconds)
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.milliseconds < rhs.milliseconds }
}

extension UUID {
    var syncBytes: Data {
        var value = uuid
        return withUnsafeBytes(of: &value) { Data($0) }
    }

    init(syncBytes: Data) throws(SyncError) {
        guard syncBytes.count == MemoryLayout<uuid_t>.size else { throw .invalidRecord }
        var value: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        _ = withUnsafeMutableBytes(of: &value) { syncBytes.copyBytes(to: $0) }
        self.init(uuid: value)
    }
}

struct FieldVersion: Codable, Equatable {
    var time: ItemTime
    let fingerprint: Data

    init<T: Encodable>(_ value: T, at time: ItemTime) throws(SyncError) {
        self.time = time
        #if os(Windows)
        fingerprint = try WindowsHash.digest(encodeItem(value), using: .sha256)
        #else
        fingerprint = Data(SHA256.hash(data: try encodeItem(value)))
        #endif
    }
}
