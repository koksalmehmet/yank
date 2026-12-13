// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The Voice group of the General page: dictation by holding the Yank key, the speech model and language,
/// the words to spell right, the words to swap, how each app's text reads, and whether phones may type here.
struct SettingsSpeechSection: View {
    let settings: SettingsManager
    let speech: SpeechLibrary?

    private struct Swap: Identifiable {
        let id = UUID()
        var value: WordReplacement
    }

    @State private var replacements: [Swap] = []
    @State private var original: [Swap]?
    @State private var confirmRemoval: SpeechCatalogueEntry?

    private static let shortFieldWidth: CGFloat = 110

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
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
            ForEach($replacements) { $swap in
                replacementRow($swap)
            }
            YankSettingsRow(.speechSwaps) {
                Button("Add") { replacements.append(Swap(value: WordReplacement(from: "", to: ""))) }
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
                .lineLimit(1)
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

    private func replacementRow(_ swap: Binding<Swap>) -> some View {
        let id = swap.wrappedValue.id
        return YankSettingsRow("speech.replacement.\(id.uuidString)", title: "Swap") {
            HStack(spacing: Space.sm) {
                TextField("Say", text: swap.value.from)
                    .frame(width: Self.shortFieldWidth)
                Text("for").foregroundStyle(.secondary)
                TextField("Write", text: swap.value.to)
                    .frame(width: Self.shortFieldWidth)
                Button {
                    replacements.removeAll { $0.id == id }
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
        guard original == nil else { return }
        replacements = settings.wordReplacements.map { Swap(value: $0) }
        original = replacements
    }

    private func saveReplacements() {
        guard let original else { return }
        let complete = replacements.compactMap { swap -> Swap? in
            if !swap.value.from.isEmpty && !swap.value.to.isEmpty { return swap }
            return original.first { $0.id == swap.id }
        }
        let updated = complete.map(\.value)
        guard updated != original.map(\.value) else { return }
        settings.setWordReplacements(updated)
        if settings.wordReplacements == updated { self.original = complete }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
