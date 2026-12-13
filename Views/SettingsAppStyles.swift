// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

/// How dictated text reads in each app: formal, casual, concise, or exactly as said. An app is added from the
/// ones that are open, and the choice is shared with the person's other devices.
struct SettingsAppStyles: View {
    let settings: SettingsManager

    private static let platform = "macOS"
    private struct OpenApp: Identifiable {
        let id: String
        let name: String
    }

    private static let titles: [WritingStyle: String] = [
        .formal: "Formal", .casual: "Casual", .concise: "Concise", .verbatim: "Word for word"
    ]

    private var styles: [AppStyle] { settings.macAppStyles }

    var body: some View {
        Group {
            ForEach(styles, id: \.app) { entry in
                YankSettingsRow("speech.appStyle.\(entry.app)", title: entry.name) {
                    HStack(spacing: Space.sm) {
                        Picker(entry.name, selection: styleBinding(entry)) {
                            ForEach(WritingStyle.allCases, id: \.self) { Text(Self.titles[$0] ?? $0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button {
                            settings.setMacAppStyles(styles.filter { $0.app != entry.app })
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove the style for \(entry.name)")
                    }
                }
            }
            YankSettingsRow(.appStyles) {
                Menu("Add an app") {
                    ForEach(openApps) { app in
                        Button(app.name) {
                            let entry = AppStyle(platform: Self.platform, app: app.id, name: app.name, style: .casual)
                            guard !styles.contains(where: { $0.app == app.id }) else { return }
                            settings.setMacAppStyles(styles + [entry])
                        }
                    }
                }
                .fixedSize()
                .disabled(openApps.isEmpty)
            }
        }
    }

    /// The apps that are open and have no style yet.
    private var openApps: [OpenApp] {
        let taken = Set(styles.map(\.app))
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> OpenApp? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, !taken.contains(id),
                  id != Bundle.main.bundleIdentifier, let name = app.localizedName else { return nil }
            return OpenApp(id: id, name: name)
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func styleBinding(_ entry: AppStyle) -> Binding<WritingStyle> {
        Binding(
            get: { styles.first { $0.app == entry.app }?.style ?? entry.style },
            set: { value in
                var updated = styles
                guard let index = updated.firstIndex(where: { $0.app == entry.app }) else { return }
                updated[index].style = value
                settings.setMacAppStyles(updated)
            }
        )
    }
}
