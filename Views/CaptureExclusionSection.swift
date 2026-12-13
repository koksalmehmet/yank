// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct CaptureExclusionSection: View {
    var settings: SettingsManager = .shared
    @Environment(\.dismiss) private var dismiss

    private var excluded: [String] {
        settings.excludedBundleIDs.sorted {
            Self.appName(for: $0).localizedCaseInsensitiveCompare(Self.appName(for: $1)) == .orderedAscending
        }
    }

    private var addableSuggestions: [AppExclusionSuggestion] {
        suggestedExclusions.filter {
            isInstalled($0.bundleID) && !settings.excludedBundleIDs.contains($0.bundleID)
        }
    }

    var body: some View {
        ScrollView {
            if excluded.isEmpty {
                HStack(spacing: Space.sm) {
                    Image(systemName: "hand.raised").foregroundColor(.yankTextTertiary)
                        .accessibilityHidden(true)
                    Text("No apps excluded.").foregroundColor(.secondary)
                }
                .font(.system(size: TypeScale.caption))
                .padding(.vertical, Space.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(excluded, id: \.self) { bundleID in
                        excludedRow(bundleID)
                    }
                }
            }
        }
        HStack {
            addMenu
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(YankButtonStyle(role: .primary))
                .keyboardShortcut(.defaultAction)
        }
    }

    private func excludedRow(_ bundleID: String) -> some View {
        HStack(spacing: Space.md) {
            Text(Self.appName(for: bundleID)).font(.system(size: TypeScale.body)).lineLimit(1)
            Spacer(minLength: Space.sm)
            Button {
                settings.setExclusion(bundleID: bundleID, enabled: false)
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Stop excluding \(Self.appName(for: bundleID))")
        }
        .padding(.vertical, Space.xs)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.yankHairline).frame(height: Hairline.width)
        }
        .help(bundleID)
    }

    private var addMenu: some View {
        Menu {
            ForEach(addableSuggestions) { suggestion in
                Button(suggestion.name) {
                    settings.setExclusion(bundleID: suggestion.bundleID, enabled: true)
                }
            }
            if !addableSuggestions.isEmpty { Divider() }
            Button("Browse…", action: addApp)
        } label: {
            Label("Add App…", systemImage: "plus")
                .font(.system(size: TypeScale.control, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .controlSize(.large)
        .fixedSize()
    }

    private func isInstalled(_ bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    static func appName(for bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return suggestedExclusions.first { $0.bundleID == bundleID }?.name ?? bundleID
        }
        return FileManager.default.displayName(atPath: url.path)
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK,
              let url = panel.url,
              let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
        settings.setExclusion(bundleID: bundleID, enabled: true)
    }
}
