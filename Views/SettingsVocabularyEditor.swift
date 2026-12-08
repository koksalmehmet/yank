// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The words dictation should spell right. A word can list how the engine tends to write it, so a name that is
/// heard as "kubernetes" is written as "Kubernetes". The list is shared with the person's other devices.
struct SettingsVocabularyEditor: View {
    let settings: SettingsManager

    private struct Draft: Identifiable {
        let id = UUID()
        var term: String
        var soundsLike: String
    }

    @State private var drafts: [Draft] = []
    @State private var loaded = false

    private static let fieldWidth: CGFloat = 150
    private static let separator = ","
    private static let termLimit = 64
    private static let soundsLikeRange = 2...64
    private static let soundsLikeLimit = 8

    var body: some View {
        Group {
            ForEach($drafts) { $draft in
                YankSettingsRow("speech.vocabulary.\(draft.id.uuidString)", title: "Word") {
                    HStack(spacing: Space.sm) {
                        TextField("Word", text: $draft.term, prompt: Text("Name, product, term"))
                            .frame(width: Self.fieldWidth)
                        TextField("Sounds like", text: $draft.soundsLike, prompt: Text("Sounds like, a, b"))
                            .frame(width: Self.fieldWidth)
                        Button {
                            drafts.removeAll { $0.id == draft.id }
                            save()
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(draft.term.isEmpty ? "this word" : draft.term)")
                    }
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                }
            }
            YankSettingsRow("speech.vocabulary", title: "Words to spell right") {
                Button("Add") { drafts.append(Draft(term: "", soundsLike: "")) }
                    .accessibilityLabel("Add a word to spell right")
            }
        }
        .onAppear(perform: load)
        .onDisappear(perform: save)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        drafts = settings.speechVocabulary.map {
            Draft(term: $0.term, soundsLike: ($0.soundsLike ?? []).joined(separator: "\(Self.separator) "))
        }
    }

    private func save() {
        let entries = drafts.compactMap { draft -> SpeechVocabularyEntry? in
            let term = draft.term.trimmingCharacters(in: .whitespaces)
            guard !term.isEmpty else { return nil }
            let spellings = draft.soundsLike.split(separator: Character(Self.separator))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { Self.soundsLikeRange.contains($0.count) }
            return SpeechVocabularyEntry(term: String(term.prefix(Self.termLimit)),
                                         soundsLike: spellings.isEmpty ? nil : Array(spellings.prefix(Self.soundsLikeLimit)))
        }
        settings.setSpeechVocabulary(entries)
    }
}
