// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The form behind Save and Edit: a name and an optional keyword. The text comes from the clip or the item; only
/// an item made from nothing asks for it.
struct SavedDraft: Identifiable {
    let id: UUID
    let isNew: Bool
    var name = ""
    var keyword = ""
    var content: String
    private let group: String?
    private let initialKeyword: String
    /// True when the text comes from the clip being saved, so the form does not ask for it.
    let fromClip: Bool

    init(content: String = "") {
        id = UUID()
        isNew = true
        self.content = content
        fromClip = !content.isEmpty
        group = nil
        initialKeyword = ""
    }

    init(_ item: SavedItem) {
        id = item.id
        isNew = false
        name = item.name
        keyword = item.keyword ?? ""
        initialKeyword = keyword
        content = item.content
        fromClip = false
        group = item.group
    }

    /// The keyword as stored: without the ";" people type in front of it, as on every other platform.
    var storedKeyword: String {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(";") ? String(trimmed.dropFirst()) : trimmed
    }

    var hasRequiredFields: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !content.allSatisfy(\.isWhitespace)
    }

    /// Only a keyword the person changed is checked, so an item that lost a keyword clash can still be edited.
    func validate(in library: LauncherLibrary) throws(LauncherLibraryError) {
        guard storedKeyword != initialKeyword else { return }
        _ = try library.validatedKeyword(storedKeyword, for: id)
    }

    func save(in library: inout LauncherLibrary, now: Date) throws(LauncherLibraryError) {
        try library.saveItem(
            id: isNew ? nil : id, name: name, keyword: storedKeyword, content: content, group: group, now: now
        )
    }
}

struct IOSLauncherLibraryEditor: View {
    @State var draft: SavedDraft
    let store: IOSLauncherLibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var saveError: String?

    private var validationError: LauncherLibraryError? {
        do {
            try draft.validate(in: store.libraryForSync)
            return nil
        } catch {
            return error
        }
    }

    private var validationMessage: String? {
        switch validationError {
        case .keywordInUse(let name):
            "\(name) already uses \(draft.storedKeyword)."
        case .keywordHasSpace:
            "A keyword cannot contain a space."
        default:
            nil
        }
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name)
            } header: {
                sectionLabel("Name")
            }
            validatedField("Keyword") {
                TextField(";addr", text: $draft.keyword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if !draft.fromClip {
                Section {
                    TextField("Text or link", text: $draft.content, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .lineLimit(1...12)
                } header: {
                    sectionLabel("Content")
                }
            }
            if let saveError {
                Text(saveError).foregroundStyle(Color.yankDanger)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.yankSurface)
        .iosAppLockReveal(sequence: IOSAppLock.shared.unlockSequence)
        .overlay {
            if IOSAppLock.shared.isLocked {
                IOSAppLockOverlay(
                    theme: AppTheme.amber,
                    isAuthenticating: IOSAppLock.shared.isAuthenticating,
                    errorMessage: IOSAppLock.shared.errorMessage
                ) {
                    Task { await IOSAppLock.shared.unlock(reason: "Unlock Yank to edit saved items") }
                }
            }
        }
        .navigationTitle(draft.isNew ? "Save clip" : "Edit")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    .disabled(!draft.hasRequiredFields || validationError != nil)
            }
        }
    }

    private func validatedField<Field: View>(_ title: String, @ViewBuilder field: () -> Field) -> some View {
        let errorBackground = validationMessage.map { _ in
            RoundedRectangle(cornerRadius: Radius.md)
                .strokeBorder(Color.yankDanger, lineWidth: Stroke.focusRing)
                .background(.background, in: RoundedRectangle(cornerRadius: Radius.md))
        }
        return Section {
            field().listRowBackground(errorBackground)
        } header: {
            sectionLabel(title)
        } footer: {
            if let validationMessage {
                Text(validationMessage).foregroundStyle(Color.yankDanger)
            }
        }
    }

    private func sectionLabel(_ title: String) -> Text {
        Text(title).foregroundColor(.yankTextTertiary)
    }

    private func save() {
        do {
            var library = store.libraryForSync
            try draft.save(in: &library, now: ItemTime(.now).date)
            try store.replaceLibraryForSync(library)
            dismiss()
        } catch LauncherLibraryError.itemDeleted {
            saveError = "This item was deleted."
        } catch {
            saveError = "Yank couldn’t save your changes."
        }
    }
}

struct IOSQuicklinkQuery: Identifiable {
    let link: LauncherQuicklink
    var text = ""
    var id: UUID { link.id }
}

struct IOSQuicklinkQueryView: View {
    @State var query: IOSQuicklinkQuery
    let open: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool

    var body: some View {
        let url = query.link.url(query: query.text)
        Form {
            Section("Query") {
                TextField("Query", text: $query.text)
                    .focused($editing)
                    .submitLabel(.go)
                    .onSubmit { if let url { submit(url) } }
            }
            if let url {
                Section("Link") {
                    Text(url.absoluteString)
                        .font(.yank(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.yankSurface)
        .navigationTitle(query.link.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Open") { if let url { submit(url) } }
                    .disabled(url == nil)
            }
        }
        .onAppear { editing = true }
    }

    private func submit(_ url: URL) {
        dismiss()
        open(url)
    }
}
