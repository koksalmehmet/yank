// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct LauncherQuicklink: Equatable, Codable, Sendable, Identifiable {
    static let queryPlaceholder = "{query}"
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    public let id: UUID
    public private(set) var createdAt: Date
    public private(set) var nameField: LauncherField<String>
    public private(set) var addressField: LauncherField<String>
    public private(set) var deletion: LauncherField<Bool>

    private enum CodingKeys: String, CodingKey {
        case id, createdAt
        case nameField = "name"
        case addressField = "address"
        case deletion = "deleted"
    }

    public var name: String { nameField.value }
    var address: String { addressField.value }
    var isDeleted: Bool { deletion.value }

    init(id: UUID, name: String, address: String, now: Date) {
        self.id = id
        createdAt = now
        nameField = .init(value: name, changedAt: now)
        addressField = .init(value: address, changedAt: now)
        deletion = .init(value: false, changedAt: now)
    }

    public init(id: UUID, createdAt: Date, nameField: LauncherField<String>, addressField: LauncherField<String>,
                deletion: LauncherField<Bool>) {
        self.id = id
        self.createdAt = createdAt
        self.nameField = nameField
        self.addressField = addressField
        self.deletion = deletion
    }

    mutating func update(name: String, address: String, now: Date) {
        nameField.update(name, now: now, orderedBy: launcherTextPrecedes)
        addressField.update(address, now: now, orderedBy: launcherTextPrecedes)
    }

    mutating func delete(now: Date) {
        deletion = .init(value: true, changedAt: now)
        nameField.value = ""
        addressField.value = ""
    }

    mutating func restore(_ original: Self, now: Date) {
        nameField = original.nameField
        addressField = original.addressField
        deletion = .init(value: false, changedAt: now)
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.createdAt == b.createdAt && a.deletion == b.deletion
            && a.nameField.matches(b.nameField, orderedBy: launcherTextPrecedes)
            && a.addressField.matches(b.addressField, orderedBy: launcherTextPrecedes)
    }

    public static func reconcile(_ a: Self, _ b: Self) -> Self {
        precondition(a.id == b.id)
        let deletion = LauncherField.reconcile(a.deletion, b.deletion, orderedBy: launcherDeletionPrecedes)
        var merged = deletion == a.deletion ? a : b
        merged.createdAt = min(a.createdAt, b.createdAt)
        if a.deletion == b.deletion {
            merged.nameField = .reconcile(a.nameField, b.nameField, orderedBy: launcherTextPrecedes)
            merged.addressField = .reconcile(a.addressField, b.addressField, orderedBy: launcherTextPrecedes)
        }
        return merged
    }

    public var takesQuery: Bool { address.contains(Self.queryPlaceholder) }

    public func url(query: String?) -> URL? {
        Self.url(address: address, query: query)
    }

    static func encodeQuery(_ text: String) -> String? {
        text.addingPercentEncoding(withAllowedCharacters: unreserved)
    }

    static func url(address: String, query: String?) -> URL? {
        let resolved: String
        if address.contains(Self.queryPlaceholder) {
            guard let query, !query.allSatisfy(\.isWhitespace),
                  let encoded = encodeQuery(query)
            else { return nil }
            resolved = address.replacingOccurrences(of: Self.queryPlaceholder, with: encoded)
        } else {
            resolved = address
        }

        guard let url = URL(string: resolved), let scheme = url.scheme, !scheme.isEmpty else { return nil }
        return url
    }
}
