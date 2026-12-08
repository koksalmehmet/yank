// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import UniformTypeIdentifiers

enum IOSSpeechSettings {
    /// The value of the language setting that lets the engine decide.
    static let automaticLanguage = "auto"

    /// The language to tell the engine, or nil to let it decide.
    static func languageHint(_ setting: String?) -> String? {
        setting == automaticLanguage ? nil : setting
    }
}

/// Where dictation and meetings get their speech model, language and the person's own words. The choices sync
/// to the other devices; the model files stay on this phone.
struct IOSSpeechSettingsPage: View {
    @Bindable var settings: IOSSettings
    @State private var models: [SpeechModel] = []
    @State private var importing = false
    @State private var problem: String?

    private static let languages: [(code: String, name: String)] = [
        (IOSSpeechSettings.automaticLanguage, "Automatic"), ("en", "English"), ("tr", "Turkish"), ("de", "German"), ("fr", "French"),
        ("es", "Spanish"), ("it", "Italian"), ("nl", "Dutch"), ("pt", "Portuguese")
    ]

    private var transcribers: [SpeechModel] { models.filter(\.transcribes) }

    private var chosenModel: String {
        let saved = settings.syncedFields.speechModel
        return transcribers.first { $0.id == saved }?.id ?? transcribers.first?.id ?? ""
    }

    var body: some View {
        Form {
            Section {
                if models.isEmpty {
                    Text("No speech model yet.").foregroundStyle(.secondary)
                }
                ForEach(models) { model in
                    LabeledContent(model.fileName) {
                        Text(ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file))
                    }
                }
                .onDelete(perform: remove)
                Button("Add model file…") { importing = true }
            } header: {
                Text("Speech models")
            }
            if transcribers.count > 1 {
                Section {
                    Picker("Dictation model", selection: Binding(get: { chosenModel }, set: chooseModel)) {
                        ForEach(transcribers) { Text($0.fileName).tag($0.id) }
                    }
                }
            }
            Section {
                Picker("Language", selection: Binding(
                    get: { settings.syncedFields.speechLanguage ?? IOSSpeechSettings.automaticLanguage }, set: chooseLanguage
                )) {
                    ForEach(Self.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
                NavigationLink("Vocabulary") { IOSVocabularyEditor(settings: settings) }
                NavigationLink("Replacements") { IOSReplacementsEditor(settings: settings) }
            }
            if let problem {
                Section { Text(problem).foregroundStyle(Color.yankDanger) }
            }
        }
        .navigationTitle("Speech")
        .navigationBarTitleDisplayMode(.inline)
        .task { models = IOSSpeechModels.store.installed() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): add(url)
            case .failure: problem = "Yank couldn’t open that file."
            }
        }
    }

    private func add(_ url: URL) {
        problem = nil
        do throws(SpeechModelError) {
            let added = try IOSSpeechModels.store.add(from: url)
            models = IOSSpeechModels.store.installed()
            if added.transcribes, settings.syncedFields.speechModel == nil { chooseModel(added.id) }
        } catch {
            problem = error.message
        }
    }

    private func remove(at offsets: IndexSet) {
        for index in offsets { IOSSpeechModels.store.remove(models[index]) }
        models = IOSSpeechModels.store.installed()
    }

    private func chooseModel(_ id: String) {
        choose { try $0.setSpeechModel(id, now: $1) }
    }

    private func chooseLanguage(_ code: String) {
        choose { try $0.setSpeechLanguage(code, now: $1) }
    }

    private func choose(_ change: (inout SyncedSettingFields, Date) throws(SyncedSettingFieldsError) -> Void) {
        do {
            try settings.chooseFields(change)
            problem = nil
        } catch {
            problem = "Yank couldn’t keep that choice."
        }
    }
}

/// The names and words the speech engine should prefer, each with spellings it tends to write instead.
private struct IOSVocabularyEditor: View {
    @Bindable var settings: IOSSettings
    @State private var term = ""
    @State private var soundsLike = ""
    @State private var problem: String?

    private var entries: [SpeechVocabularyEntry] { settings.syncedFields.vocabulary ?? [] }

    var body: some View {
        Form {
            Section {
                TextField("Word or name", text: $term)
                TextField("Sounds like (separate with commas)", text: $soundsLike)
                Button("Add", action: add).disabled(term.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Section {
                ForEach(entries.indices, id: \.self) { index in
                    VStack(alignment: .leading) {
                        Text(entries[index].term)
                        if let spellings = entries[index].soundsLike, !spellings.isEmpty {
                            Text(spellings.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete(perform: remove)
            }
            if let problem { Section { Text(problem).foregroundStyle(Color.yankDanger) } }
        }
        .navigationTitle("Vocabulary")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add() {
        let spellings = soundsLike.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let entry = SpeechVocabularyEntry(term: term.trimmingCharacters(in: .whitespaces),
                                          soundsLike: spellings.isEmpty ? nil : spellings)
        if save(entries + [entry]) {
            term = ""
            soundsLike = ""
        }
    }

    private func remove(at offsets: IndexSet) {
        var next = entries
        next.remove(atOffsets: offsets)
        save(next)
    }

    @discardableResult
    private func save(_ next: [SpeechVocabularyEntry]) -> Bool {
        do {
            try settings.chooseFields { try $0.setVocabulary(next, now: $1) }
            problem = nil
            return true
        } catch {
            problem = "Yank couldn’t keep that word."
            return false
        }
    }
}

/// Words swapped in dictated text, whole words, ignoring case.
private struct IOSReplacementsEditor: View {
    @Bindable var settings: IOSSettings
    @State private var from = ""
    @State private var replacement = ""
    @State private var problem: String?

    private var entries: [WordReplacement] { settings.syncedFields.replacements ?? [] }

    var body: some View {
        Form {
            Section {
                TextField("Replace", text: $from)
                TextField("With", text: $replacement)
                Button("Add", action: add).disabled(from.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Section {
                ForEach(entries.indices, id: \.self) { index in
                    LabeledContent(entries[index].from, value: entries[index].to)
                }
                .onDelete(perform: remove)
            }
            if let problem { Section { Text(problem).foregroundStyle(Color.yankDanger) } }
        }
        .navigationTitle("Replacements")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add() {
        let entry = WordReplacement(from: from.trimmingCharacters(in: .whitespaces), to: replacement)
        if save(entries + [entry]) {
            from = ""
            replacement = ""
        }
    }

    private func remove(at offsets: IndexSet) {
        var next = entries
        next.remove(atOffsets: offsets)
        save(next)
    }

    @discardableResult
    private func save(_ next: [WordReplacement]) -> Bool {
        do {
            try settings.chooseFields { try $0.setReplacements(next, now: $1) }
            problem = nil
            return true
        } catch {
            problem = "Yank couldn’t keep that replacement."
            return false
        }
    }
}
