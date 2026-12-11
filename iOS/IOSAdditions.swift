// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import UniformTypeIdentifiers

/// What the Add menu starts.
enum IOSAddition: Hashable, Identifiable {
    case note
    case page
    case file
    case qrCode
    case meeting
    case typeOnComputer

    var id: Self { self }
}

/// The Add menu: a new note, a page or file for Saved, and a QR code for the history.
struct IOSAddMenu: View {
    @Binding var addition: IOSAddition?
    var canTypeOnComputer = false

    var body: some View {
        Menu {
            Button { addition = .note } label: { Label("New note", systemImage: "note.text") }
            Button { addition = .page } label: { Label("Save page", systemImage: "doc.text") }
            Button { addition = .file } label: { Label("Add file", systemImage: "doc") }
            Button { addition = .meeting } label: { Label("Record a meeting", systemImage: "mic") }
            if canTypeOnComputer {
                Button { addition = .typeOnComputer } label: {
                    Label("Dictate to a computer", systemImage: "desktopcomputer")
                }
            }
            Button { addition = .qrCode } label: { Label("Read QR code", systemImage: "qrcode.viewfinder") }
        } label: {
            Image(systemName: "plus")
                .yankHeaderButton()
        }
        .accessibilityLabel("Add")
    }
}

/// Presents what the Add menu started, and tells the caller how it ended.
@MainActor
struct IOSAdditionsModifier: ViewModifier {
    @Binding var addition: IOSAddition?
    let history: ClipStore
    let saved: IOSSavedStore?
    let meeting: IOSMeetingRecorder?
    let calls: IOSCallWatcher?
    var typingRuntime: IOSAppRuntime? = nil
    let announce: (_ message: String, _ isError: Bool) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: presenting(.note)) {
                if let saved {
                    NavigationStack { IOSSavedNoteEditor(store: saved, noteID: nil) }
                        .presentationDetents([.large])
                }
            }
            .sheet(isPresented: presenting(.page)) {
                if let saved {
                    NavigationStack { IOSSavePageView(store: saved, finished: pageSaved) }
                        .presentationDetents([.medium])
                }
            }
            .fileImporter(isPresented: presenting(.file), allowedContentTypes: [.item]) { result in
                importFile(result)
            }
            .fullScreenCover(isPresented: presenting(.qrCode)) {
                IOSQRCodeReader(read: saveQRCode, close: { addition = nil })
            }
            .sheet(isPresented: presenting(.meeting)) {
                if let meeting {
                    NavigationStack { IOSMeetingStartView(recorder: meeting, started: { addition = nil }) }
                        .presentationDetents([.medium, .large])
                }
            }
            .sheet(isPresented: presenting(.typeOnComputer)) {
                if let typingRuntime {
                    NavigationStack { IOSDictateToComputerView(runtime: typingRuntime) }
                        .presentationDetents([.medium, .large])
                }
            }
            .fullScreenCover(isPresented: Binding(get: { meeting?.phase ?? .idle != .idle }, set: { _ in })) {
                if let meeting { IOSMeetingRecordingView(recorder: meeting) }
            }
            .alert("Record this call?", isPresented: Binding(
                get: { calls?.offer == true && meeting?.phase == .idle },
                set: { if !$0 { calls?.dismissOffer() } }
            )) {
                Button("Record") { addition = .meeting }
                Button("Not now", role: .cancel) {}
            } message: {
                Text("Yank can write the call down as a meeting.")
            }
            .onChange(of: meeting?.finishedID) { _, finished in
                guard finished != nil else { return }
                announce(meeting?.message ?? "Meeting saved", meeting?.message != nil)
            }
    }

    private func presenting(_ kind: IOSAddition) -> Binding<Bool> {
        Binding(
            get: { addition == kind },
            set: { if !$0, addition == kind { addition = nil } }
        )
    }

    private func pageSaved(_ record: SavedRecord) {
        addition = nil
        announce(record.kind == .file ? "File saved" : "Page saved", false)
    }

    private func saveQRCode(_ text: String) {
        addition = nil
        Task {
            if await history.addClip(text: text, source: "QR code") {
                announce("QR code saved", false)
            } else {
                announce("Yank couldn’t save the code.", true)
            }
        }
    }

    private func importFile(_ result: Result<URL, any Error>) {
        addition = nil
        guard let saved else { return }
        Task {
            do {
                let url = try result.get()
                let copy = try await Self.copyForSaving(url)
                let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? ""
                _ = try await saved.addFile(at: copy, fileName: url.lastPathComponent, mimeType: type, origin: "save")
                announce("File saved", false)
            } catch {
                clipStoreLog.error("Could not add a file to Saved.")
                announce("Yank couldn’t save the file.", true)
            }
        }
    }

    /// A private copy of a file the person picked, made while the app may read it, for the store to take over.
    private nonisolated static func copyForSaving(_ url: URL) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
            defer { url.stopAccessingSecurityScopedResource() }
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("Add-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: url, to: copy)
            return copy
        }.value
    }
}

/// Save page: an address to fetch and keep.
struct IOSSavePageView: View {
    let store: IOSSavedStore
    let finished: (SavedRecord) -> Void
    @State private var address = ""
    @State private var saving = false
    @State private var failure: String?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    private var canSave: Bool { IOSPageSaver.normalized(address) != nil && !saving }

    var body: some View {
        Form {
            Section {
                TextField("Web address", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(save)
                PasteButton(payloadType: String.self) { values in
                    if let text = values.first { address = text }
                }
            } footer: {
                if let failure {
                    Text(failure).foregroundStyle(Color.yankDanger)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.yankSurface)
        .navigationTitle("Save page")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                if saving {
                    ProgressView()
                } else {
                    Button("Save", action: save).disabled(!canSave)
                }
            }
        }
        .onAppear { focused = true }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do throws(IOSPageSaveError) {
                finished(try await IOSPageSaver(store: store).save(address: address))
            } catch {
                failure = error.message
            }
        }
    }
}
