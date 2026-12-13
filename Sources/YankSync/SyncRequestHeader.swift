// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncRequestHeader: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let limit = 8
    public static let valueByteLimit = 4096

    private static let tokenPunctuation = Set("!#$%&'*+-.^`_|~".utf8)
    private static let reservedNames: Set<String> = [
        "authorization", "dpop", "host", "content-type", "content-length", "content-encoding",
        "transfer-encoding", "connection", "cookie", "keep-alive", "te", "trailer", "upgrade", "expect",
        "origin", "if-match", "if-none-match", "if-range", "range", "yank-local-session", "yank-enrol", "yank-oidc", "yank-salt", "yank-epoch"
    ]

    public let name: String
    public let value: String

    public init(name: String, value: String) throws(SyncError) {
        guard Self.isValidName(name), Self.isValidValue(value) else { throw .invalidPayload }
        self.name = name
        self.value = value
    }

    private enum CodingKeys: String, CodingKey { case name, value }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(name: fields.decode(String.self, forKey: .name), value: fields.decode(String.self, forKey: .value))
    }

    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || tokenPunctuation.contains($0)
        }) else { return false }
        let lowercased = name.lowercased()
        return !reservedNames.contains(lowercased) && !lowercased.hasPrefix("sec-") && !lowercased.hasPrefix("proxy-")
    }

    public static func isValidValue(_ value: String) -> Bool {
        value.utf8.count <= valueByteLimit && value.utf8.allSatisfy { (32...126).contains($0) }
    }

    public var description: String { name }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["name": name]) }
}

public protocol SyncRequestHeaderStore: Sendable {
    func load(for address: SyncServerAddress) async throws(SyncError) -> [SyncRequestHeader]
}
