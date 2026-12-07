// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

extension LauncherLibraryDraft: Identifiable {}

struct IOSLauncherLibraryEditor: View {
    @State var draft: LauncherLibraryDraft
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
            "\(name) already uses \(draft.keyword.trimmingCharacters(in: .whitespacesAndNewlines))."
        case .keywordHasSpace:
            "A keyword cannot contain a space."
        case .invalidAddress:
            "Enter a full address, such as https://example.com."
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
            if draft.kind == .snippet {
                validatedField("Optional shortcut keyword") {
                    TextField("Optional shortcut keyword", text: $draft.keyword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    TextField("Text", text: $draft.content, axis: .vertical)
                        .lineLimit(5...12)
                } header: {
                    sectionLabel("Text")
                }
            } else {
                validatedField("Link", help: "Add {query} where the search term should go.") {
                    TextField("Link", text: $draft.content, axis: .vertical)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(1...4)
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
            if draft.kind == .snippet && IOSAppLock.shared.isLocked {
                IOSAppLockOverlay(
                    theme: AppTheme.amber,
                    isAuthenticating: IOSAppLock.shared.isAuthenticating,
                    errorMessage: IOSAppLock.shared.errorMessage
                ) {
                    Task { await IOSAppLock.shared.unlock(reason: "Unlock Yank to edit snippets") }
                }
            }
        }
        .navigationTitle(draft.isNew ? "Save" : "Edit")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    .disabled(!draft.hasRequiredFields || validationError != nil)
            }
        }
    }

    private func validatedField<Field: View>(
        _ title: String, help: String? = nil, @ViewBuilder field: () -> Field
    ) -> some View {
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
            } else if let help {
                Text(help)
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
            saveError = "This \(draft.kind == .snippet ? "snippet" : "quicklink") was deleted."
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
