// SPDX-FileCopyrightText: 2026 Samir Patil and the Buffer contributors
// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only AND MIT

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
            Text("\(count) hidden")
                .font(.system(size: TypeScale.control))
                .foregroundStyle(Color.yankTextTertiarySelected)
                .lineLimit(1)
        }
    }
}

struct LauncherContextPackCard: View {
    private enum Control: Hashable { case copy, paste }

    let document: ContextPackDocument
    let clips: [ClipboardItem]
    let maxHeight: CGFloat
    let modelName: String
    let onHideSecrets: @MainActor @Sendable (Bool) -> Void
    let onRemove: (UUID) -> Void
    let onAddClip: (ClipboardItem) -> Void
    let onAddFiles: () -> Void
    let onCopy: () -> Void
    let onPaste: () -> Void

    @FocusState private var focus: Control?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shown = document.displayed()
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Pack context")
                    .font(.system(size: TypeScale.input, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: Space.md) {
                    Text(shown.sizeLabel)
                    LauncherTokenMeter(input: .local(shown.text, modelName: modelName))
                    LauncherHiddenLabel(count: shown.hidden)
                }
                .font(.system(size: TypeScale.control))
                .foregroundStyle(Color.yankTextTertiarySelected)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)

            LauncherRule()

            ScrollView {
                VStack(alignment: .leading, spacing: Space.sm) {
                    if shown.parts.isEmpty {
                        Text("Nothing to pack yet")
                            .font(.system(size: TypeScale.body))
                            .foregroundStyle(Color.yankTextTertiarySelected)
                    }
                    ForEach(shown.parts) { part in
                        VStack(alignment: .leading, spacing: Space.xs) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(part.heading)
                                    .font(.system(size: TypeScale.body, weight: .semibold))
                                Spacer(minLength: Space.sm)
                                Button("Drop") { onRemove(part.id) }
                                    .buttonStyle(.borderless)
                                    .controlSize(.small)
                            }
                            Text(part.source)
                                .font(.system(size: TypeScale.control))
                                .foregroundStyle(Color.yankTextTertiarySelected)
                                .lineLimit(1)
                            Text(part.body)
                                .font(.system(size: TypeScale.body))
                                .lineLimit(4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, Space.xs)
                    }
                }
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.md)
                .animation(YankMotion.quick(reduceMotion), value: shown.parts.map(\.id))
            }
            .frame(maxHeight: maxHeight)

            LauncherRule()
            HStack(spacing: Space.md) {
                Toggle("Hide secrets", isOn: Binding(get: { document.hideSecrets }, set: { onHideSecrets($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Menu("Add clip") {
                    if clips.isEmpty {
                        Text("No text clips")
                    }
                    ForEach(clips) { clip in
                        Button(clip.previewText) { onAddClip(clip) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Button("Add file", action: onAddFiles)
                Spacer(minLength: 0)
                Button("Paste", action: onPaste)
                    .focused($focus, equals: .paste)
                Button("Copy", action: onCopy)
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.active.color)
                    .foregroundStyle(AppTheme.active.onAccent)
                    .focused($focus, equals: .copy)
                    .disabled(document.parts.isEmpty)
            }
            .controlSize(.small)
            .font(.system(size: TypeScale.control))
            .frame(height: LauncherLayout.footerHeight)
            .padding(.horizontal, Space.xl)
        }
        .defaultFocus($focus, .copy)
    }
}

struct LauncherScreenAskCard: View {
    private enum Control: Hashable { case ask }

    let session: ScreenAskSession
    let maxHeight: CGFloat
    let modelName: String
    let onSelectWindow: @MainActor @Sendable (CGWindowID) -> Void
    let onQuestion: @MainActor @Sendable (String) -> Void
    let onAsk: () -> Void

    @FocusState private var focus: Control?
    @FocusState private var questionFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.sm) {
                Text("Ask about the screen")
                    .font(.system(size: TypeScale.input, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if session.windows.count > 1, let selected = session.selectedWindowID {
                    Picker("Window", selection: Binding(
                        get: { selected },
                        set: { onSelectWindow($0) }
                    )) {
                        ForEach(session.windows) { window in
                            Text(window.title).tag(window.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 220)
                    .disabled(session.phase == .asking || session.phase == .capturing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)
            LauncherRule()
            ScrollView {
                VStack(alignment: .leading, spacing: Space.md) {
                    if let image = session.image {
                        Image(nsImage: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: LauncherLayout.previewHeight)
                            .clipShape(RoundedRectangle(cornerRadius: Radius.md))
                            .accessibilityLabel("Captured window")
                    }
                    if session.phase == .capturing {
                        HStack(spacing: Space.sm) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text("Capturing…")
                        }
                        .font(.system(size: TypeScale.body))
                        .foregroundStyle(.secondary)
                    }
                    if let error = session.error {
                        Text(error)
                            .font(.system(size: TypeScale.body))
                            .foregroundStyle(Color.yankDanger)
                    }
                    TextField("Question", text: Binding(get: { session.question }, set: { onQuestion($0) }), axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: TypeScale.body))
                        .focused($questionFocused)
                        .lineLimit(2...4)
                        .disabled(session.phase == .asking || session.phase == .capturing)
                    if session.phase == .asking {
                        HStack(spacing: Space.sm) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text("Asking…")
                        }
                        .font(.system(size: TypeScale.body))
                        .foregroundStyle(.secondary)
                    }
                    if !session.answer.isEmpty {
                        Text(session.answer)
                            .font(.system(size: TypeScale.body))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: Space.md) {
                        LauncherTokenMeter(input: session.meter ?? .local(session.question, modelName: modelName))
                        LauncherHiddenLabel(count: session.hiddenCount)
                    }
                }
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.md)
            }
            .frame(maxHeight: maxHeight)
            LauncherRule()
            HStack {
                Spacer(minLength: 0)
                Button("Ask", action: onAsk)
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.active.color)
                    .foregroundStyle(AppTheme.active.onAccent)
                    .focused($focus, equals: .ask)
                    .disabled(session.phase == .asking || session.phase == .capturing
                              || session.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || session.image == nil)
            }
            .controlSize(.small)
            .frame(height: LauncherLayout.footerHeight)
            .padding(.horizontal, Space.xl)
        }
        .defaultFocus($focus, .ask)
        .onAppear { questionFocused = session.image != nil }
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

struct ScreenAskSession {
    var image: CGImage?
    var png = Data()
    var selectedWindowID: CGWindowID?
    var windows: [ScreenAskWindowOption] = []
    var question = ""
    var answer = ""
    var error: String?
    var phase: Phase = .capturing
    var hiddenCount = 0
    var meter: LauncherTokenMeterInput?

    enum Phase: Equatable {
        case capturing, ready, asking, answered, failed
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
