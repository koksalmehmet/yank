// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct SyncHeadersEditor: View {
    let controller: ServerSyncController
    let address: SyncServerAddress
    let close: () -> Void

    private struct Draft {
        let index: Int?
        var name = ""
        var value = ""
    }

    @State private var headers: [SyncRequestHeader]?
    @State private var draft: Draft?
    @State private var saving = false
    @State private var issue: String?

    private var title: String {
        guard let draft else { return "Headers" }
        return draft.index == nil ? "Add Header" : "Edit Header"
    }

    var body: some View {
        #if os(macOS)
        SyncSheet(title: title) {
            form
                .frame(height: 340)
            HStack {
                Spacer()
                if draft != nil { cancelButton }
                primaryButton.buttonStyle(.borderedProminent)
            }
        }
        .task(load)
        #else
        NavigationStack {
            form
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if draft != nil {
                        ToolbarItem(placement: .cancellationAction) { cancelButton }
                    }
                    ToolbarItem(placement: .confirmationAction) { primaryButton }
                }
        }
        .interactiveDismissDisabled(saving)
        .task(load)
        #endif
    }

    private var form: some View {
        Form {
            if let current = draft {
                Section {
                    TextField("Name", text: draftField(\.name))
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    SecureField("Value", text: draftField(\.value))
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .privacySensitive()
                }
                if let index = current.index {
                    Section {
                        Button("Remove", role: .destructive) { removeHeader(at: index) }
                    }
                }
            } else if let headers {
                Section {
                    ForEach(headers.indices, id: \.self) { index in
                        let header = headers[index]
                        LabeledContent {
                            Button("Edit", action: { editHeader(at: index) })
                                .accessibilityLabel("Edit \(header.name)")
                        } label: {
                            Text(header.name)
                                .lineLimit(1)
                        }
                    }
                    if headers.count < SyncRequestHeader.limit {
                        Button("Add Header") { draft = Draft(index: nil) }
                    }
                } footer: {
                    Text("Sent with every request to this server.")
                }
            } else if issue == nil {
                ProgressView()
            }
            if let issue {
                Text(issue)
                    .font(.footnote)
                    .foregroundStyle(Color.yankDanger)
            }
        }
        .formStyle(.grouped)
        .disabled(saving)
    }

    private func draftField(_ field: WritableKeyPath<Draft, String>) -> Binding<String> {
        Binding(get: { draft?[keyPath: field] ?? "" }, set: { draft?[keyPath: field] = $0 })
    }

    private var cancelButton: some View {
        Button("Cancel") {
            draft = nil
            issue = nil
        }
        .keyboardShortcut(.cancelAction)
        .disabled(saving)
    }

    private var primaryButton: some View {
        Button(draft == nil ? "Done" : "Save") {
            if let draft { saveHeader(draft) }
            else { close() }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(saving)
    }

    private func load() async {
        do {
            headers = try await controller.loadRequestHeaders(for: address)
        } catch {
            issue = SyncCopy.secureStorageUnavailable
        }
    }

    private func editHeader(at index: Int) {
        guard let header = headers?[index] else { return }
        draft = Draft(index: index, name: header.name, value: header.value)
    }

    private func saveHeader(_ draft: Draft) {
        guard var headers else { return }
        guard SyncRequestHeader.isValidName(draft.name) else {
            issue = "That header name is invalid or reserved."
            return
        }
        guard let header = try? SyncRequestHeader(name: draft.name, value: draft.value) else {
            issue = "Use up to \(SyncRequestHeader.valueByteLimit) printable ASCII characters for the value."
            return
        }
        let reused = headers.indices.contains { index in
            index != draft.index && headers[index].name.caseInsensitiveCompare(header.name) == .orderedSame
        }
        guard !reused else {
            issue = "Each header name can be used only once."
            return
        }
        if let index = draft.index {
            headers[index] = header
        } else {
            headers.append(header)
        }
        persist(headers)
    }

    private func removeHeader(at index: Int) {
        guard var headers else { return }
        headers.remove(at: index)
        persist(headers)
    }

    private func persist(_ updated: [SyncRequestHeader]) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            if await controller.saveRequestHeaders(updated, for: address) {
                headers = updated
                draft = nil
                issue = nil
            } else {
                issue = "Yank couldn’t save the headers. Try again."
            }
        }
    }
}
