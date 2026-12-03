// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherLibraryDraft {
    enum Kind: Equatable {
        case snippet
        case quicklink
        case alias(LauncherCommand.ID)

        var symbol: String {
            switch self {
            case .snippet: ClipKind.note.glyph
            case .quicklink: "link"
            case .alias: "tag"
            }
        }

        var fields: [Field] {
            switch self {
            case .snippet: [.name, .keyword, .text]
            case .quicklink: [.name, .link]
            case .alias: [.alias]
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
    private var initialName = ""
    private var initialKeyword = ""
    private var initialContent = ""
    var name = ""
    var keyword = ""
    var content: String
    var libraryID: UUID?
    var libraryName: String?
    var focusedField: Field

    init(kind: Kind, content: String = "", libraryID: UUID? = nil, libraryName: String? = nil) {
        self.kind = kind
        id = UUID()
        isNew = true
        self.content = content
        self.libraryID = libraryID
        self.libraryName = libraryName
        focusedField = kind.fields[0]
    }

    init(_ snippet: LauncherSnippet, keyword: String?, libraryID: UUID? = nil, libraryName: String? = nil) {
        kind = .snippet
        id = snippet.id
        isNew = false
        name = snippet.name
        initialName = name
        initialKeyword = keyword ?? ""
        self.keyword = initialKeyword
        content = snippet.text
        initialContent = content
        self.libraryID = libraryID
        self.libraryName = libraryName
        focusedField = .keyword
    }

    init(_ quicklink: LauncherQuicklink) {
        kind = .quicklink
        id = quicklink.id
        isNew = false
        name = quicklink.name
        initialName = name
        content = quicklink.address
        initialContent = content
        focusedField = .link
    }

    var title: String {
        switch kind {
        case .snippet: isNew ? "New Snippet" : "Edit Snippet"
        case .quicklink: isNew ? "New Quicklink" : "Edit Quicklink"
        case .alias: "Set Alias"
        }
    }

    var hasRequiredFields: Bool {
        if case .alias = kind { return true }
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !content.allSatisfy(\.isWhitespace)
    }

    private var editedKeyword: String? {
        editedValue(keyword, initial: initialKeyword)
    }

    private func editedValue(_ value: String, initial: String) -> String? {
        value.utf8.elementsEqual(initial.utf8) ? nil : value
    }

    func validate(in library: LauncherLibrary) throws(LauncherLibraryError) {
        switch kind {
        case .snippet:
            if let editedKeyword {
                _ = try library.validatedKeyword(editedKeyword, for: id)
            }
        case .quicklink:
            if !content.allSatisfy(\.isWhitespace), LauncherQuicklink.url(address: content, query: "query") == nil {
                throw .invalidAddress
            }
        case .alias: break
        }
    }

    func save(in library: inout LauncherLibrary, now: Date) throws(LauncherLibraryError) {
        let editedName = editedValue(name, initial: initialName)
        let editedContent = editedValue(content, initial: initialContent)
        switch kind {
        case .snippet:
            let current = library.snippets.first { $0.id == id }
            try library.saveSnippet(
                id: id, name: editedName ?? current?.name ?? name, keyword: editedKeyword,
                text: editedContent ?? current?.text ?? content, now: now
            )
        case .quicklink:
            let current = library.quicklinks.first { $0.id == id }
            try library.saveQuicklink(
                id: id, name: editedName ?? current?.name ?? name,
                address: editedContent ?? current?.address ?? content, now: now
            )
        case .alias: break
        }
    }
}
