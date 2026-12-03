// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct LauncherSnippet: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    public private(set) var createdAt: Date
    public private(set) var nameField: LauncherField<String>
    public private(set) var keywordField: LauncherField<String?>
    public private(set) var textField: LauncherField<String>
    public private(set) var deletion: LauncherField<Bool>

    private enum CodingKeys: String, CodingKey {
        case id, createdAt
        case nameField = "name"
        case keywordField = "keyword"
        case textField = "text"
        case deletion = "deleted"
    }

    public var name: String { nameField.value }
    public var keyword: String? { keywordField.value }
    public var text: String { textField.value }
    public var isDeleted: Bool { deletion.value }

    init(id: UUID, name: String, keyword: String?, text: String, now: Date) {
        self.id = id
        createdAt = now
        nameField = .init(value: name, changedAt: now)
        keywordField = .init(value: keyword, changedAt: now)
        textField = .init(value: text, changedAt: now)
        deletion = .init(value: false, changedAt: now)
    }

    public init(id: UUID, createdAt: Date, nameField: LauncherField<String>, keywordField: LauncherField<String?>, textField: LauncherField<String>,
                deletion: LauncherField<Bool>) {
        self.id = id
        self.createdAt = createdAt
        self.nameField = nameField
        self.keywordField = keywordField
        self.textField = textField
        self.deletion = deletion
    }

    mutating func update(name: String, keyword: String?, text: String, now: Date) {
        nameField.update(name, now: now, orderedBy: launcherTextPrecedes)
        keywordField.update(keyword, now: now, orderedBy: launcherKeywordPrecedes)
        textField.update(text, now: now, orderedBy: launcherTextPrecedes)
    }

    mutating func delete(now: Date) {
        deletion = .init(value: true, changedAt: now)
        nameField.value = ""
        keywordField.value = nil
        textField.value = ""
    }

    mutating func restore(_ original: Self, now: Date) {
        nameField = original.nameField
        keywordField = original.keywordField
        textField = original.textField
        deletion = .init(value: false, changedAt: now)
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.createdAt == b.createdAt && a.deletion == b.deletion
            && a.nameField.matches(b.nameField, orderedBy: launcherTextPrecedes)
            && a.keywordField.matches(b.keywordField, orderedBy: launcherKeywordPrecedes)
            && a.textField.matches(b.textField, orderedBy: launcherTextPrecedes)
    }

    public static func reconcile(_ a: Self, _ b: Self) -> Self {
        precondition(a.id == b.id)
        let deletion = LauncherField.reconcile(a.deletion, b.deletion, orderedBy: launcherDeletionPrecedes)
        var merged = deletion == a.deletion ? a : b
        merged.createdAt = min(a.createdAt, b.createdAt)
        // A delete or undo starts a new generation because tombstones cannot retain earlier values.
        if a.deletion == b.deletion {
            merged.nameField = .reconcile(a.nameField, b.nameField, orderedBy: launcherTextPrecedes)
            merged.keywordField = .reconcile(a.keywordField, b.keywordField, orderedBy: launcherKeywordPrecedes)
            merged.textField = .reconcile(a.textField, b.textField, orderedBy: launcherTextPrecedes)
        }
        return merged
    }

    var previewLine: String {
        var preview = ""
        for line in text.split(whereSeparator: \.isNewline) {
            guard !line.allSatisfy(\.isWhitespace) else { continue }
            let words = line.split { $0 == " " || $0 == "\t" }
            if !preview.isEmpty {
                preview += preview.hasSuffix(",") ? " " : ", "
            }
            preview += words.joined(separator: " ")
        }
        return preview
    }
}
