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

    @State private var styles: [AppStyle] = []
    @State private var loaded = false

    var body: some View {
        Group {
            ForEach(styles.indices, id: \.self) { index in
                YankSettingsRow("speech.appStyle.\(styles[index].app)", title: styles[index].name) {
                    HStack(spacing: Space.sm) {
                        Picker(styles[index].name, selection: styleBinding(index)) {
                            ForEach(WritingStyle.allCases, id: \.self) { Text(Self.titles[$0] ?? $0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button {
                            styles.remove(at: index)
                            save()
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove the style for \(styles[index].name)")
                    }
                }
            }
            YankSettingsRow("speech.appStyles", title: "Writing style for an app") {
                Menu("Add an app") {
                    ForEach(openApps) { app in
                        Button(app.name) {
                            styles.append(AppStyle(platform: Self.platform, app: app.id, name: app.name, style: .casual))
                            save()
                        }
                    }
                }
                .fixedSize()
                .disabled(openApps.isEmpty)
            }
        }
        .onAppear(perform: load)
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

    private func styleBinding(_ index: Int) -> Binding<WritingStyle> {
        Binding(
            get: { styles.indices.contains(index) ? styles[index].style : .casual },
            set: {
                guard styles.indices.contains(index) else { return }
                styles[index].style = $0
                save()
            }
        )
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        styles = settings.macAppStyles
    }

    private func save() {
        settings.setMacAppStyles(styles)
    }
}
