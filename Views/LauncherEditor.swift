// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct LauncherEditor: View {
    @Binding var draft: LauncherLibraryDraft
    let validationError: LauncherLibraryError?
    let aliasError: String?
    let canWrite: Bool
    let saveFailed: Bool
    var availableLibraries: [(id: UUID, name: String)] = []

    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: LauncherLibraryDraft.Field?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.lg) {
                LauncherGlyph(name: draft.kind.symbol, isSelected: false, size: LauncherLayout.kindSymbolSize)
                    .accessibilityHidden(true)
                Text(draft.title)
                    .font(.system(size: TypeScale.stat, weight: .medium))
                    .accessibilityAddTraits(.isHeader)
                if draft.kind == .text, !draft.isNew, let libraryName = draft.libraryName {
                    Text(libraryName)
                        .font(.system(size: TypeScale.caption, weight: .medium))
                        .foregroundStyle(Color.yankTextTertiary)
                        .padding(.horizontal, Space.sm)
                        .padding(.vertical, Space.xxs)
                        .background(Color.yankSubtleFill, in: Capsule())
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.xxl)
            .frame(height: LauncherLayout.searchHeight)

            VStack(alignment: .leading, spacing: Space.lg) {
                switch draft.kind {
                case .alias:
                    singleLine(.alias, text: $draft.content)
                    Spacer(minLength: 0)
                case .text:
                    if draft.isNew && !availableLibraries.isEmpty {
                        VStack(alignment: .leading, spacing: Space.sm) {
                            Text("Library")
                                .font(.system(size: TypeScale.caption))
                                .foregroundStyle(Color.yankTextTertiary)
                                .accessibilityHidden(true)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: Space.sm) {
                                    libraryOptionButton(title: "Personal", id: nil)
                                    ForEach(availableLibraries, id: \.id) { lib in
                                        libraryOptionButton(title: lib.name, id: lib.id)
                                    }
                                }
                            }
                            .accessibilityLabel("Library")
                        }
                    }
                    singleLine(.name, text: $draft.name)
                    singleLine(.keyword, text: $draft.keyword, width: LauncherLayout.keywordFieldWidth,
                               help: keywordHelp)
                    if draft.showsContent {
                        field(.text) {
                            TextEditor(text: $draft.content)
                                .font(.system(size: TypeScale.input))
                                .foregroundStyle(Color.yankCodeText)
                                .lineSpacing(LauncherLayout.fullTextLineSpacing)
                                .scrollContentBackground(.hidden)
                                .padding(Space.md)
                                .focused($focused, equals: .text)
                                .accessibilityLabel("Text")
                                .background { fieldBackground(.text) }
                            fieldDetail("{date}, {time}, {date:FORMAT}, {clipboard}, {cursor} · {{ and }} for braces")
                        }
                    } else {
                        Spacer(minLength: 0)
                    }
                case .link:
                    singleLine(.name, text: $draft.name)
                    singleLine(.keyword, text: $draft.keyword, width: LauncherLayout.keywordFieldWidth,
                               help: keywordHelp)
                    singleLine(.link, text: $draft.content, help: "{query} takes what you type after Tab.")
                    Spacer(minLength: 0)
                }
                if saveFailed || !canWrite {
                    Text(saveStatus)
                        .font(.system(size: TypeScale.caption))
                        .foregroundStyle(Color.yankDanger)
                }
            }
            .padding(.horizontal, Space.xxl)
            .padding(.top, Space.xs)
            .padding(.bottom, Space.xl)
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
        .task {
            // The search line gives up focus in the same update; taking it here first loses to that.
            await Task.yield()
            focused = draft.focusedField
        }
        .onChange(of: draft.focusedField) { _, field in focused = field }
        .onChange(of: focused) { _, field in
            if let field { draft.focusedField = field }
        }
    }

    private func libraryOptionButton(title: String, id: UUID?) -> some View {
        let isSelected = draft.libraryID == id
        let shape = RoundedRectangle(cornerRadius: Radius.md)
        return Button {
            draft.libraryID = id
            draft.libraryName = id.flatMap { target in availableLibraries.first { $0.id == target }?.name }
        } label: {
            Text(title)
                .font(.system(size: TypeScale.caption, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? AppTheme.active.foreground : Color.secondary)
                .padding(.horizontal, Space.md)
                .padding(.vertical, Space.xs)
                .background(
                    isSelected ? AppTheme.active.selectionFill : Color.yankSubtleFill,
                    in: shape
                )
                .overlay {
                    shape.strokeBorder(
                        isSelected ? AppTheme.active.foreground : Color.clear,
                        lineWidth: 1
                    )
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func singleLine(
        _ field: LauncherLibraryDraft.Field, text: Binding<String>, width: CGFloat? = nil, help: String? = nil
    ) -> some View {
        let message = error(for: field)
        return self.field(field) {
            TextField(field.rawValue, text: text, prompt: Text(""))
                .textFieldStyle(.plain)
                .font(.system(size: TypeScale.input))
                .padding(.horizontal, Space.lg)
                .frame(width: width, height: LauncherLayout.editorFieldHeight)
                .focused($focused, equals: field)
                .accessibilityLabel(field.rawValue)
                .background { fieldBackground(field) }

            if let detail = message ?? help {
                fieldDetail(detail, isError: message != nil)
            }
        }
    }

    private var keywordHelp: String? {
        let keyword = draft.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return nil }
        let typed = keyword.hasPrefix(";") ? keyword : ";" + keyword
        return draft.kind == .link ? "Type \(typed) in the panel to open it." : "Type \(typed) in any app to paste it."
    }

    private var saveStatus: String {
        if case .alias = draft.kind {
            return saveFailed ? "Could not save the alias." : "Aliases are unavailable."
        }
        return saveFailed ? "Could not save the launcher library." : "The launcher library is unavailable."
    }

    private func fieldDetail(_ detail: String, isError: Bool = false) -> some View {
        Text(detail)
            .font(.system(size: TypeScale.caption))
            .foregroundStyle(isError ? Color.yankDanger : Color.yankTextTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func field<FieldContent: View>(
        _ field: LauncherLibraryDraft.Field, @ViewBuilder content: () -> FieldContent
    ) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(field.rawValue)
                .font(.system(size: TypeScale.caption))
                .foregroundStyle(Color.yankTextTertiary)
                .accessibilityHidden(true)
            content()
        }
    }

    private func fieldBackground(_ field: LauncherLibraryDraft.Field) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.lg)
        let isInvalid = error(for: field) != nil
        let hasFocus = focused == field
        let edge = Color.primary.opacity(contrast == .increased ? 1 : 0.58)
        let ring = isInvalid ? Color.yankDanger : (hasFocus ? AppTheme.active.foreground : edge)
        return shape.fill(Color.yankRaised.opacity(0.72))
            .overlay {
                shape.strokeBorder(ring, lineWidth: isInvalid || hasFocus ? Stroke.focusRing : 1)
            }
    }

    private func error(for field: LauncherLibraryDraft.Field) -> String? {
        if field == .alias { return aliasError }
        return switch (field, validationError) {
        case let (.keyword, .keywordInUse(name)):
            "\(name) already uses \(draft.keyword.trimmingCharacters(in: .whitespacesAndNewlines))."
        case (.keyword, .keywordHasSpace):
            "A keyword cannot contain a space."
        case (.link, .invalidAddress):
            "Enter a full address, such as https://example.com."
        default:
            nil
        }
    }
}
