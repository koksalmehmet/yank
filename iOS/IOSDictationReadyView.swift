// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// Shown when the keyboard opens Yank to turn dictation on: says whether the microphone is on, and where to go
/// next.
struct IOSDictationReadyView: View {
    var session: IOSDictationSession
    @State private var downloads = IOSSpeechDownloads()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: Space.xxl) {
            Image(systemName: session.phase == .off ? "mic.slash" : "mic.fill")
                .font(.system(size: IOSMetric.emptyIconSize))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if session.phase == .off {
                Text(session.message ?? "Dictation is off.")
                    .multilineTextAlignment(.center)
                if let model = firstModel {
                    let size = ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)
                    if downloads.activeID == model.id {
                        ProgressView(value: Double(downloads.receivedBytes), total: Double(model.bytes))
                        Button("Cancel download", action: downloads.cancel)
                    } else {
                        Button("Download \(size)") {
                            downloads.start(model, store: IOSSpeechModels.store) { _ in
                                Task { await session.warmUp() }
                            }
                        }
                    }
                    if let problem = downloads.problem { Text(problem).foregroundStyle(Color.yankDanger) }
                }
            } else {
                Text("Dictation is on. Go back to what you were typing and tap the mic.")
                    .multilineTextAlignment(.center)
            }
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .padding(Space.xxxl)
        .presentationDetents([.medium])
    }

    private var firstModel: SpeechCatalogueEntry? {
        let store = IOSSpeechModels.store
        guard !store.installed().contains(where: \.transcribes), let catalogue = store.catalogue else { return nil }
        return catalogue.entry(catalogue.defaults.phone)
    }
}
