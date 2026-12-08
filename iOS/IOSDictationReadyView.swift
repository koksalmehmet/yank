// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// Shown when the keyboard opens Yank to turn dictation on: says whether the microphone is on, and where to go
/// next.
struct IOSDictationReadyView: View {
    var session: IOSDictationSession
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
}
