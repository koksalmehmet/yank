// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import QuickLook
import SwiftUI

/// Shows a Saved file with Quick Look. The stored file has no extension, so it is shown through a copy that
/// carries the file's own name, which is removed when the preview closes.
struct IOSSavedFilePreview: View {
    let record: SavedRecord
    let store: IOSSavedStore
    @State private var shown: URL?
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let shown {
                if record.kind == .voice {
                    List {
                        if let type = record.voiceFileType { SavedAudioPlayer(file: shown, type: type) }
                        ShareLink(item: shown) { Label("Share audio file", systemImage: "square.and.arrow.up") }
                        if let transcript = record.voiceTranscript { Text(transcript).textSelection(.enabled) }
                    }
                } else {
                    QuickLookView(url: shown)
                }
            } else if failed {
                ContentUnavailableView { Text("Yank couldn’t open this file.") }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(record.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .task { prepare() }
        .onDisappear { discard() }
    }

    private static func safeName(_ name: String?) -> String {
        let last = (name ?? "").split(separator: "/").last.map(String.init) ?? ""
        let trimmed = last.drop { $0 == "." }
        return trimmed.isEmpty ? "File" : String(trimmed)
    }

    private func prepare() {
        guard shown == nil else { return }
        do {
            let source = try store.savedFileForUpload(id: record.id, name: .content)
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("SavedPreview-\(record.id.uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = record.kind == .voice ? record.voiceFileName : record.fileName
            let copy = folder.appendingPathComponent(Self.safeName(name))
            if FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.removeItem(at: copy) }
            try FileManager.default.copyItem(at: source, to: copy)
            shown = copy
        } catch {
            clipStoreLog.error("Could not prepare a Saved file for preview.")
            failed = true
        }
    }

    private func discard() {
        guard let shown else { return }
        do {
            try FileManager.default.removeItem(at: shown.deletingLastPathComponent())
        } catch {
            clipStoreLog.error("Could not remove a Saved file preview copy.")
        }
        self.shown = nil
    }
}

private struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL

        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}
