// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct SettingsUpdatesRow: View {
    @State private var state = UpdateService.shared.state

    var body: some View {
        let presentation = state.menuPresentation
        let notes = UpdateService.shared.settingsReleaseNotes
        let releases = URL(string: "https://github.com/koksalmehmet/yank/releases")
        Group {
            YankSettingsRow(.updates, title: "Updates") {
                if presentation.isWorking { ProgressView().controlSize(.small) }
                Button(presentation.title) {
                    if let action = presentation.action {
                        UpdateService.shared.handleMenuAction(action)
                    }
                }
                .disabled(presentation.action == nil)
                .accessibilityHint(presentation.accessibilityHint)
            }
            if case .idle = state {
                EmptyView()
            } else {
                detail(state.statusText)
            }
            if let url = notes.url ?? releases {
                YankSettingsRow(.releaseNotes) {
                    Link("Open", destination: url).accessibilityLabel("Open Release Notes")
                }
            }
            if let text = notes.text { detail(text) }
        }
        .onAppear { state = UpdateService.shared.state }
        .onReceive(NotificationCenter.default.publisher(for: .yankUpdateStateChanged)) { _ in
            state = UpdateService.shared.state
        }
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(.system(size: TypeScale.control))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
