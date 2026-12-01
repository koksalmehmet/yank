// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct LauncherAliases: Codable, Equatable, Sendable {
    enum ValidationError: Error, Equatable {
        case hasSpace
        case inUse(storageKey: String)
    }

    static let currentVersion = 1
    private(set) var version = Self.currentVersion
    private var entries: [String: String] = [:]

    public init() {}

    public var hasSupportedVersion: Bool { version == Self.currentVersion }

    public subscript(id: LauncherCommand.ID) -> String? { entries[id.storageKey] }

    func validated(
        _ value: String, for id: LauncherCommand.ID, activeTargets: Set<String>? = nil
    ) throws(ValidationError) -> String? {
        let alias = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty else { return nil }
        guard !alias.contains(where: \.isWhitespace) else { throw .hasSpace }
        let folded = LauncherSearchText(alias).characters
        if let owner = entries.first(where: {
            $0.key != id.storageKey && (activeTargets?.contains($0.key) ?? true)
                && LauncherSearchText($0.value).characters == folded
        }) {
            throw .inUse(storageKey: owner.key)
        }
        return alias
    }

    mutating func set(
        _ value: String, for id: LauncherCommand.ID, activeTargets: Set<String>? = nil
    ) throws(ValidationError) {
        entries[id.storageKey] = try validated(value, for: id, activeTargets: activeTargets)
    }

    mutating func replaceAliases(withPrefix prefix: String, aliases: [String: String]) -> Bool {
        var next = entries
        for key in entries.keys where key.hasPrefix(prefix) {
            next.removeValue(forKey: key)
        }
        for (name, alias) in aliases where !alias.isEmpty {
            next[prefix + name] = alias
        }
        guard next != entries else { return false }
        entries = next
        return true
    }
}
