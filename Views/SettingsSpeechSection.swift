// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The Voice group of the General page: dictation by holding the Yank key, the speech model and language,
/// the words to spell right, the words to swap, how each app's text reads, and whether phones may type here.
struct SettingsSpeechSection: View {
    let settings: SettingsManager
    let speech: SpeechLibrary?

    @State private var replacements: [WordReplacement] = []
    @State private var loaded = false
    @State private var confirmRemoval: SpeechCatalogueEntry?

    private static let shortFieldWidth: CGFloat = 110

    var body: some View {
        Group {
            YankSettingsToggle(.dictateOnHold, isOn: saved(\.dictateOnHold, in: settings))
            if settings.launcherAI.speechProvider != nil {
                YankSettingsToggle(.speechProvider, isOn: Binding(
                    get: { settings.launcherAI.useProviderForSpeech },
                    set: { settings.launcherAI.useProviderForSpeech = $0 }
                ))
                if settings.launcherAI.useProviderForSpeech {
                    note("Dictation, meetings and voice memos send audio to your configured provider.")
                }
            }
            if let speech {
                modelRow(speech)
                if case let .failed(message)? = speech.chosen.flatMap({ speech.activity[$0.id] }) {
                    note(message, color: .yankDanger)
                }
                languageRow(speech)
                speakerRow(speech)
            }
            SettingsVocabularyEditor(settings: settings)
            ForEach(replacements.indices, id: \.self) { index in
                replacementRow(index)
            }
            YankSettingsRow(.speechSwaps) {
                Button("Add") { replacements.append(WordReplacement(from: "", to: "")) }
                    .accessibilityLabel("Add a word to swap")
            }
            SettingsAppStyles(settings: settings)
            YankSettingsToggle(.phonesType, isOn: saved(\.phonesMayType, in: settings))
        }
        .onAppear(perform: load)
        .onDisappear(perform: saveReplacements)
    }

    private func modelRow(_ speech: SpeechLibrary) -> some View {
        YankSettingsRow(.speechModel) {
            HStack(spacing: Space.md) {
                Picker("Speech model", selection: Binding(
                    get: { speech.chosen?.id ?? "" },
                    set: { settings.setSpeechModel($0) }
                )) {
                    ForEach(speech.choices) { Text("\($0.name) · \(Self.size($0.bytes))").tag($0.id) }
                }
                .labelsHidden()
                .fixedSize()
                if let entry = speech.chosen {
                    downloadControls(entry, speech)
                }
            }
        }
    }

    @ViewBuilder
    private func downloadControls(_ entry: SpeechCatalogueEntry, _ speech: SpeechLibrary) -> some View {
        if case let .downloading(fraction)? = speech.activity[entry.id] {
            ProgressView(value: fraction)
                .frame(width: Self.shortFieldWidth)
                .accessibilityLabel("Downloading \(entry.name)")
                .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
            Button("Cancel") { speech.cancel(entry) }
        } else if speech.isInstalled(entry) {
            Button("Remove…", role: .destructive) { confirmRemoval = entry }
                .accessibilityLabel("Remove \(entry.name)")
                .alert("Remove \(entry.name)?", isPresented: Binding(
                    get: { confirmRemoval == entry },
                    set: { if !$0 { confirmRemoval = nil } }
                )) {
                    Button("Cancel", role: .cancel) {}
                    Button("Remove", role: .destructive) { speech.remove(entry) }
                } message: {
                    Text("Dictation stops until you download a model again.")
                }
        } else {
            Button("Download") { speech.download(entry) }
        }
    }

    private func languageRow(_ speech: SpeechLibrary) -> some View {
        YankSettingsRow(.speechLanguage) {
            Picker("Speech language", selection: Binding(
                get: { speech.language ?? SpeechLibrary.automaticLanguage },
                set: { settings.setSpeechLanguage($0) }
            )) {
                Text("Automatic").tag(SpeechLibrary.automaticLanguage)
                ForEach(speech.languageChoices, id: \.code) { Text($0.name).tag($0.code) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    @ViewBuilder
    private func speakerRow(_ speech: SpeechLibrary) -> some View {
        if let entry = speech.speakerEntry {
            YankSettingsRow(.speechSpeakers) {
                HStack(spacing: Space.md) {
                    Text("\(entry.name) · \(Self.size(entry.bytes))")
                        .foregroundStyle(.secondary)
                    downloadControls(entry, speech)
                }
            }
        }
    }

    private func replacementRow(_ index: Int) -> some View {
        YankSettingsRow("speech.replacement.\(index)", title: "Swap") {
            HStack(spacing: Space.sm) {
                TextField("Say", text: replacementBinding(index, \.from))
                    .frame(width: Self.shortFieldWidth)
                Text("for").foregroundStyle(.secondary)
                TextField("Write", text: replacementBinding(index, \.to))
                    .frame(width: Self.shortFieldWidth)
                Button {
                    replacements.remove(at: index)
                    saveReplacements()
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove this swap")
            }
            .textFieldStyle(.roundedBorder)
            .onSubmit(saveReplacements)
        }
    }

    private func replacementBinding(_ index: Int, _ field: WritableKeyPath<WordReplacement, String>) -> Binding<String> {
        Binding(
            get: { replacements.indices.contains(index) ? replacements[index][keyPath: field] : "" },
            set: { if replacements.indices.contains(index) { replacements[index][keyPath: field] = $0 } }
        )
    }

    private func note(_ text: String, color: Color = .secondary) -> some View {
        Text(text)
            .font(.yankBody(TypeScale.control))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.lg)
            .padding(.bottom, Space.md)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        replacements = settings.wordReplacements
    }

    private func saveReplacements() {
        settings.setWordReplacements(replacements.filter { !$0.from.isEmpty && !$0.to.isEmpty })
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
