// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherLibraryDraft {
    enum Kind: Equatable {
        case text
        case link
        case alias(LauncherCommand.ID)

        var symbol: String {
            switch self {
            case .text: ClipKind.note.glyph
            case .link: "link"
            case .alias: "tag"
            }
        }
    }

    enum Field: String, Hashable {
        case name = "Name"
        case keyword = "Keyword"
        case text = "Text"
        case link = "Link"
        case alias = "Alias"
    }

    let kind: Kind
    let id: UUID
    let isNew: Bool
    /// A clip being saved already has its text, so only its name and keyword are asked for.
    let showsContent: Bool
    var name = ""
    var keyword = ""
    var content: String
    var group: String?
    var libraryID: UUID?
    var libraryName: String?
    var focusedField: Field

    init(kind: Kind, content: String = "", libraryID: UUID? = nil, libraryName: String? = nil) {
        self.kind = kind
        id = UUID()
        isNew = true
        showsContent = content.isEmpty || kind == .link
        self.content = content
        self.libraryID = libraryID
        self.libraryName = libraryName
        focusedField = .name
    }

    init(_ item: SavedItem, libraryID: UUID? = nil, libraryName: String? = nil) {
        kind = item.kind == .link ? .link : .text
        id = item.id
        isNew = false
        showsContent = true
        name = item.name
        keyword = item.keyword ?? ""
        content = item.content
        group = item.group
        self.libraryID = libraryID
        self.libraryName = libraryName
        focusedField = .keyword
    }

    var fields: [Field] {
        switch kind {
        case .text: showsContent ? [.name, .keyword, .text] : [.name, .keyword]
        case .link: [.name, .keyword, .link]
        case .alias: [.alias]
        }
    }

    var title: String {
        switch kind {
        case .text: isNew ? "Save clip" : "Edit saved item"
        case .link: isNew ? "Save link" : "Edit saved item"
        case .alias: "Set alias"
        }
    }

    var hasRequiredFields: Bool {
        if case .alias = kind { return true }
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !content.allSatisfy(\.isWhitespace)
    }

    func validate(in library: LauncherLibrary) throws(LauncherLibraryError) {
        if case .alias = kind { return }
        var scratch = library
        if kind == .text, libraryID != nil {
            try scratch.saveSnippet(id: id, name: name, keyword: keyword, text: content, group: group, now: .now)
        } else {
            try save(in: &scratch, now: .now)
        }
    }

    /// Saves the item and returns its identifier, which changes when the content turns from text into a link or back.
    @discardableResult
    func save(in library: inout LauncherLibrary, now: Date) throws(LauncherLibraryError) -> UUID {
        try library.saveItem(id: id, name: name, keyword: keyword, content: content, group: group, now: now)
    }
}
