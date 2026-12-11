// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// A Saved note: plain text, kept as you type. A new note is only kept once it has something in it.
struct IOSSavedNoteEditor: View {
    let store: IOSSavedStore
    /// Made once for a new note, so every save writes the same record even when the parent rebuilds this view.
    @State private var noteID: UUID
    @State private var text: String
    @State private var saveError: String?
    @State private var autosave: Task<Void, Never>?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    private static let autosaveDelay: Duration = .milliseconds(600)

    /// Pass nil for a new note.
    init(store: IOSSavedStore, noteID: UUID?) {
        self.store = store
        _noteID = State(initialValue: noteID ?? UUID())
        _text = State(initialValue: noteID.flatMap { store.record(id: $0)?.text } ?? "")
    }

    var body: some View {
        TextEditor(text: $text)
            .font(.yank(.body))
            .focused($focused)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, Space.lg)
            .background(Color.yankSurface)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let saveError {
                    Text(saveError)
                        .font(.yank(.footnote))
                        .foregroundStyle(Color.yankDanger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.xl)
                        .background(.bar)
                }
            }
            .navigationTitle("Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        persist()
                        dismiss()
                    }
                }
            }
            .onAppear { focused = true }
            .onChange(of: text) { _, value in
                let limited = Self.limited(value)
                if limited != value {
                    text = limited
                    return
                }
                autosave?.cancel()
                autosave = Task {
                    do { try await Task.sleep(for: Self.autosaveDelay) } catch { return }
                    persist()
                }
            }
            .onDisappear { persist() }
    }

    /// The text cut to what a note may hold, between characters.
    private static func limited(_ value: String) -> String {
        guard value.utf8.count > SavedRecord.maxNoteBytes else { return value }
        var cut = value
        while cut.utf8.count > SavedRecord.maxNoteBytes { cut.removeLast() }
        return cut
    }

    private func persist() {
        autosave?.cancel()
        do {
            if let existing = store.record(id: noteID) {
                guard existing.text != text else { return }
                try store.update(id: noteID) { record, now in record.setText(text, now: now) }
            } else if !text.allSatisfy(\.isWhitespace) {
                try store.save(.note(id: noteID, text: text, now: IOSSavedStore.now(),
                                     deviceOrigin: DeviceIdentity.current, deviceName: IOSDeviceWords.name))
            }
            saveError = nil
        } catch {
            clipStoreLog.error("Could not save a note.")
            saveError = "Yank couldn’t save the note."
        }
    }
}
