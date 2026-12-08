// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The speech rows of the Commands page: dictation by holding the Yank key, the speech model, the words to
/// spell right, the words to swap, and whether phones may type here.
struct SettingsSpeechSection: View {
    let settings: SettingsManager
    let models: SpeechModelStore?

    @State private var vocabulary = ""
    @State private var replacements: [WordReplacement] = []
    @State private var loaded = false
    @State private var confirmRemoval = false

    private static let fieldWidth: CGFloat = 220
    private static let shortFieldWidth: CGFloat = 110

    var body: some View {
        Group {
            YankSettingsToggle("speech.hold", title: "Hold the Yank key to dictate", isOn: saved(\.dictateOnHold, in: settings))
            if let models {
                modelRow(models)
                if case let .failed(message) = models.state(of: settings.speechModel) {
                    note(message, color: .yankDanger)
                }
            }
            YankSettingsRow("speech.vocabulary", title: "Words to spell right") {
                TextField("Words to spell right", text: $vocabulary, prompt: Text("Names, products, terms"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: Self.fieldWidth)
                    .onSubmit(saveVocabulary)
            }
            ForEach(replacements.indices, id: \.self) { index in
                replacementRow(index)
            }
            YankSettingsRow("speech.addReplacement", title: "Words to swap") {
                Button("Add") { replacements.append(WordReplacement(from: "", to: "")) }
                    .accessibilityLabel("Add a word to swap")
            }
            YankSettingsToggle("speech.phones", title: "Let my phones type here", isOn: saved(\.phonesMayType, in: settings))
        }
        .onAppear(perform: load)
        .onDisappear {
            saveVocabulary()
            saveReplacements()
        }
    }

    private func modelRow(_ models: SpeechModelStore) -> some View {
        let model = settings.speechModel
        return YankSettingsRow("speech.model", title: "Speech model") {
            HStack(spacing: Space.md) {
                Picker("Speech model", selection: Binding(get: { model.id }, set: { settings.setSpeechModel($0) })) {
                    ForEach(SpeechModelTable.all) { Text("\($0.title) · \($0.sizeText)").tag($0.id) }
                }
                .labelsHidden()
                .fixedSize()
                switch models.state(of: model) {
                case .missing, .failed:
                    Button("Download") { models.download(model) }
                case let .downloading(fraction):
                    ProgressView(value: fraction)
                        .frame(width: Self.shortFieldWidth)
                        .accessibilityLabel("Downloading \(model.title)")
                        .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
                    Button("Cancel") { models.cancel(model) }
                case .ready:
                    Button("Remove…", role: .destructive) { confirmRemoval = true }
                        .accessibilityLabel("Remove \(model.title)")
                        .alert("Remove \(model.title)?", isPresented: $confirmRemoval) {
                            Button("Cancel", role: .cancel) {}
                            Button("Remove", role: .destructive) { models.remove(model) }
                        } message: {
                            Text("It goes to the Trash. Dictation stops until you download a model again.")
                        }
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
            .font(.system(size: TypeScale.control))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.lg)
            .padding(.bottom, Space.md)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        vocabulary = settings.speechVocabulary.map(\.term).joined(separator: ", ")
        replacements = settings.wordReplacements
    }

    private func saveVocabulary() {
        let terms = vocabulary.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let existing = Dictionary(settings.speechVocabulary.map { ($0.term, $0) }, uniquingKeysWith: { first, _ in first })
        settings.setSpeechVocabulary(terms.map { existing[$0] ?? SpeechVocabularyEntry(term: $0) })
    }

    private func saveReplacements() {
        settings.setWordReplacements(replacements.filter { !$0.from.isEmpty && !$0.to.isEmpty })
    }
}
