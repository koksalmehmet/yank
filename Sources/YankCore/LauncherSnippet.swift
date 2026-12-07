// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct LauncherSnippet: Equatable, Codable, Sendable, Identifiable {
    public let id: UUID
    public private(set) var createdAt: Date
    public private(set) var nameField: LauncherField<String>
    public private(set) var keywordField: LauncherField<String?>
    public private(set) var textField: LauncherField<String>
    public private(set) var groupField: LauncherField<String?>
    public private(set) var deletion: LauncherField<Bool>

    private enum CodingKeys: String, CodingKey {
        case id, createdAt
        case nameField = "name"
        case keywordField = "keyword"
        case textField = "text"
        case groupField = "group"
        case deletion = "deleted"
    }

    public var name: String { nameField.value }
    public var keyword: String? { keywordField.value }
    public var text: String { textField.value }
    public var group: String? { groupField.value }
    public var isDeleted: Bool { deletion.value }

    init(id: UUID, name: String, keyword: String?, text: String, group: String? = nil, now: Date) {
        self.id = id
        createdAt = now
        nameField = .init(value: name, changedAt: now)
        keywordField = .init(value: keyword, changedAt: now)
        textField = .init(value: text, changedAt: now)
        groupField = .init(value: group, changedAt: now)
        deletion = .init(value: false, changedAt: now)
    }

    /// Creates a snippet from stored fields. A `nil` group is the field's absence, as in a record
    /// from a build that predates groups: it carries no opinion and takes the creation time.
    public init(id: UUID, createdAt: Date, nameField: LauncherField<String>, keywordField: LauncherField<String?>, textField: LauncherField<String>,
                groupField: LauncherField<String?>? = nil, deletion: LauncherField<Bool>) {
        self.id = id
        self.createdAt = createdAt
        self.nameField = nameField
        self.keywordField = keywordField
        self.textField = textField
        self.groupField = groupField ?? .init(value: nil, changedAt: createdAt)
        self.deletion = deletion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.init(
            id: try container.decode(UUID.self, forKey: .id), createdAt: createdAt,
            nameField: try container.decode(LauncherField<String>.self, forKey: .nameField),
            keywordField: try container.decode(LauncherField<String?>.self, forKey: .keywordField),
            textField: try container.decode(LauncherField<String>.self, forKey: .textField),
            groupField: try container.decodeIfPresent(LauncherField<String?>.self, forKey: .groupField),
            deletion: try container.decode(LauncherField<Bool>.self, forKey: .deletion)
        )
    }

    mutating func update(name: String, keyword: String?, text: String, group: String?, now: Date) {
        nameField.update(name, now: now, orderedBy: launcherTextPrecedes)
        keywordField.update(keyword, now: now, orderedBy: launcherKeywordPrecedes)
        textField.update(text, now: now, orderedBy: launcherTextPrecedes)
        groupField.update(group, now: now, orderedBy: launcherKeywordPrecedes)
    }

    mutating func delete(now: Date) {
        deletion = .init(value: true, changedAt: now)
        nameField.value = ""
        keywordField.value = nil
        textField.value = ""
        groupField.value = nil
    }

    mutating func restore(_ original: Self, now: Date) {
        nameField = original.nameField
        keywordField = original.keywordField
        textField = original.textField
        groupField = original.groupField
        deletion = .init(value: false, changedAt: now)
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.createdAt == b.createdAt && a.deletion == b.deletion
            && a.nameField.matches(b.nameField, orderedBy: launcherTextPrecedes)
            && a.keywordField.matches(b.keywordField, orderedBy: launcherKeywordPrecedes)
            && a.textField.matches(b.textField, orderedBy: launcherTextPrecedes)
            && a.groupField.matches(b.groupField, orderedBy: launcherKeywordPrecedes)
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
            merged.groupField = .reconcile(a.groupField, b.groupField, orderedBy: launcherKeywordPrecedes)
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
