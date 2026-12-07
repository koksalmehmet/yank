// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct LauncherTokenMeter: View {
    let input: LauncherTokenMeterInput

    @State private var estimate = LauncherTokenEstimate.local(text: "", model: "")

    var body: some View {
        Text(estimate.label)
            .font(.system(size: TypeScale.control))
            .foregroundStyle(estimate.isNearLimit ? AppTheme.active.foreground : Color.yankTextTertiarySelected)
            .lineLimit(1)
            .accessibilityLabel(estimate.label)
            .task(id: input) {
                let local = LauncherTokenEstimate.local(text: input.text, model: input.modelName)
                estimate = local
                guard let cloud = input.cloudCount else { return }
                do {
                    try await Task.sleep(for: LauncherTokenEstimate.countPause)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                guard let count = await LauncherTokenCounter.count(
                    input.text, model: cloud.model, endpoint: cloud.endpoint, key: cloud.key
                ) else {
                    return
                }
                guard !Task.isCancelled else { return }
                estimate = .confirmed(count, model: cloud.model)
            }
    }
}

struct LauncherHiddenLabel: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count) kept on this Mac")
                .font(.system(size: TypeScale.control))
                .foregroundStyle(Color.yankTextTertiarySelected)
                .lineLimit(1)
        }
    }
}

struct LauncherPromptCard: View {
    private enum Control: Hashable { case save }

    let composer: PromptComposer
    let modelName: String
    let onTitle: @MainActor @Sendable (String) -> Void
    let onBody: @MainActor @Sendable (String) -> Void
    let onField: (String, String) -> Void
    let onSave: () -> Void
    let onSend: () -> Void

    @FocusState private var focus: Control?

    var body: some View {
        VStack(spacing: 0) {
            Text(composer.purpose == .create ? "New prompt" : composer.title)
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.md)
            LauncherRule()
            VStack(alignment: .leading, spacing: Space.md) {
                if composer.purpose == .create {
                    TextField("Title", text: Binding(get: { composer.title }, set: { onTitle($0) }))
                        .textFieldStyle(.roundedBorder)
                    TextField("Prompt", text: Binding(get: { composer.body }, set: { onBody($0) }), axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(3...6)
                }
                ForEach(composer.names, id: \.self) { name in
                    TextField(name, text: Binding(get: { composer.fields[name] ?? "" }, set: { onField(name, $0) }))
                        .textFieldStyle(.roundedBorder)
                }
                if let note = composer.omittedNote {
                    Text(note)
                        .font(.system(size: TypeScale.control))
                        .foregroundStyle(Color.yankTextTertiarySelected)
                }
                if let error = composer.error {
                    Text(error)
                        .font(.system(size: TypeScale.control))
                        .foregroundStyle(Color.yankDanger)
                }
                LauncherTokenMeter(input: .local(composer.meterText, modelName: modelName))
            }
            .font(.system(size: TypeScale.body))
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)
            LauncherRule()
            HStack {
                Spacer(minLength: 0)
                if composer.purpose == .create {
                    Button("Save", action: onSave)
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.active.color)
                        .foregroundStyle(AppTheme.active.onAccent)
                        .focused($focus, equals: .save)
                } else {
                    Button("Send", action: onSend)
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.active.color)
                        .foregroundStyle(AppTheme.active.onAccent)
                        .focused($focus, equals: .save)
                }
            }
            .controlSize(.small)
            .frame(height: LauncherLayout.footerHeight)
            .padding(.horizontal, Space.xl)
        }
        .defaultFocus($focus, .save)
    }
}

struct PromptComposer: Equatable {
    enum Purpose: Equatable {
        case create
        case fill(UUID)
    }

    var purpose: Purpose
    var title: String
    var body: String
    var fields: [String: String]
    var names: [String]
    var error: String?
    var template = ""
    var selection = ""
    var selectionBundleID: String?
    var clipboard = ""
    var clipboardClipID: UUID?
    var app = ""
    var pageURL = ""
    var pageBundleID: String?
    var omittedVariables: [String] = []
    var contextReady = false

    var meterText: String {
        guard case .fill = purpose else { return body }
        let source = template.isEmpty ? body : template
        return LauncherSnippetTemplate(source).expandPrompt(LauncherSnippetTemplate.PromptValues(
            selection: selection, clipboard: clipboard, app: app, url: pageURL, fills: fields
        ))
    }

    var omittedNote: String? {
        Self.omittedSummary(omittedVariables)
    }

    static func omittedSummary(_ variables: [String]) -> String? {
        guard !variables.isEmpty else { return nil }
        let joined = variables.joined(separator: ", ")
        let capitalized = joined.prefix(1).uppercased() + joined.dropFirst()
        return "\(capitalized) omitted (stayed on this Mac)"
    }
}

enum LauncherPromptList {
    static let emptyLimit = 8
    static let provider = "prompts"
}
