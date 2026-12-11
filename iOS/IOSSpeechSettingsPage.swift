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

    /// The language to tell the engine for the model with this id: the chosen one only when that model speaks it,
    /// and the one language of a model that speaks only one. A model the person added from Files is not in the
    /// list, so it gets the chosen language as it is.
    static func languageHint(_ setting: String?, forModel id: String) -> String? {
        let chosen = languageHint(setting)
        guard let entry = IOSSpeechModels.store.catalogue?.entry(id) else { return chosen }
        return entry.languageHint(chosen: chosen)
    }
}

/// The download in progress on the speech page: one at a time, with the bytes so far.
@MainActor @Observable
final class IOSSpeechDownloads {
    private(set) var activeID: String?
    private(set) var receivedBytes: Int64 = 0
    private(set) var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    func start(_ entry: SpeechCatalogueEntry, store: SpeechModelStore,
               finished: @escaping @MainActor (SpeechModel) -> Void) {
        guard activeID == nil else { return }
        activeID = entry.id
        receivedBytes = 0
        problem = nil
        task = Task { [weak self] in
            do throws(SpeechModelError) {
                let model = try await store.download(entry) { bytes in
                    Task { @MainActor in self?.receivedBytes = bytes }
                }
                finished(model)
            } catch {
                if error != .cancelled { self?.problem = error.message }
            }
            self?.activeID = nil
            self?.task = nil
        }
    }

    func cancel() {
        task?.cancel()
    }
}

private struct IOSSpeechProviderSection: View {
    @Bindable var settings: IOSSpeechProviderSettings
    @State private var address = ""
    @State private var model = ""
    @State private var key = ""
    @State private var hasSavedKey = false
    @State private var problem: String?

    private var isDirty: Bool { address != settings.address || model != settings.model || !key.isEmpty }

    var body: some View {
        Section {
            Toggle("Use my provider for speech", isOn: $settings.enabled)
            if settings.enabled {
                TextField("Provider address", text: $address, prompt: Text("https://example.com/v1"))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Speech model", text: $model, prompt: Text(SpeechProvider.defaultModel))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("API key", text: $key, prompt: Text(hasSavedKey && address == settings.address ? "Key saved" : "Optional"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save provider", action: save).disabled(!isDirty)
                if hasSavedKey, address == settings.address, key.isEmpty {
                    Button("Remove API key", role: .destructive, action: removeKey)
                }
                if let problem { Text(problem).foregroundStyle(Color.yankDanger) }
            }
        } footer: {
            if settings.enabled {
                Text("Dictation, meetings and voice memos send audio to this address.")
            }
        }
        .onChange(of: settings.enabled, initial: true) { _, enabled in
            key = ""
            problem = nil
            if enabled { load() }
        }
        .onDisappear { key = "" }
    }

    private func load() {
        address = settings.address
        model = settings.model
        hasSavedKey = false
        do {
            hasSavedKey = try settings.hasSavedKey()
        } catch {
            problem = "Yank couldn’t read the saved API key."
        }
    }

    private func save() {
        problem = nil
        do {
            try settings.save(address: address, model: model, newKey: key)
            key = ""
            load()
        } catch let failure as IOSSpeechProviderSettings.ConfigurationError {
            problem = failure.errorDescription
        } catch {
            problem = "Yank couldn’t save the API key."
        }
    }

    private func removeKey() {
        problem = nil
        do {
            try settings.removeSavedKey()
            hasSavedKey = false
        } catch {
            problem = "Yank couldn’t remove the API key."
        }
    }
}

/// Where dictation and meetings get their speech model, language and the person's own words. The choices sync
/// to the other devices; the model files stay on this phone.
struct IOSSpeechSettingsPage: View {
    @Bindable var settings: IOSSettings
    @State private var models: [SpeechModel] = []
    @State private var importing = false
    @State private var adding = false
    @State private var problem: String?
    @State private var downloads = IOSSpeechDownloads()

    private static let languages: [(code: String, name: String)] = [
        (IOSSpeechSettings.automaticLanguage, "Automatic"), ("en", "English"), ("tr", "Turkish"), ("de", "German"), ("fr", "French"),
        ("es", "Spanish"), ("it", "Italian"), ("nl", "Dutch"), ("pt", "Portuguese")
    ]

    private var transcribers: [SpeechModel] { models.filter(\.transcribes) }

    private var downloadable: [SpeechCatalogueEntry] {
        let have = Set(models.map(\.id))
        return (IOSSpeechModels.store.catalogue?.phoneModels ?? []).filter { !have.contains($0.id) }
    }

    private var chosenModel: String {
        let saved = settings.syncedFields.speechModel
        return transcribers.first { $0.id == saved }?.id ?? transcribers.first?.id ?? ""
    }

    var body: some View {
        Form {
            IOSSpeechProviderSection(settings: IOSSpeechProviderSettings.shared)
            Section {
                if models.isEmpty {
                    Text("No speech model yet.").foregroundStyle(.secondary)
                }
                ForEach(models) { model in
                    LabeledContent(name(of: model)) {
                        Text(ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file))
                    }
                }
                .onDelete(perform: remove)
                if adding {
                    ProgressView("Adding the model…")
                } else {
                    Button("Add model file…") { importing = true }
                }
            } header: {
                Text("Speech models")
            }
            if !downloadable.isEmpty {
                Section {
                    ForEach(downloadable) { downloadRow($0) }
                } header: {
                    Text("Download a model")
                } footer: {
                    Text("Models come from Hugging Face and are checked before Yank uses them.")
                }
            }
            if transcribers.count > 1 {
                Section {
                    Picker("Dictation model", selection: Binding(get: { chosenModel }, set: chooseModel)) {
                        ForEach(transcribers) { Text(name(of: $0)).tag($0.id) }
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
            if let problem = problem ?? downloads.problem {
                Section { Text(problem).foregroundStyle(Color.yankDanger) }
            }
        }
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        .task { models = IOSSpeechModels.store.installed() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): add(url)
            case .failure: problem = "Yank couldn’t open that file."
            }
        }
    }

    private func name(of model: SpeechModel) -> String {
        IOSSpeechModels.store.catalogue?.entry(model.id)?.name ?? model.fileName
    }

    private func detail(of entry: SpeechCatalogueEntry) -> String {
        let size = ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)
        switch entry.languages {
        case .multilingual: return "Many languages, \(size)"
        case .only(let codes) where codes.count == 1:
            let language = codes[0].isEmpty ? nil : Locale.current.localizedString(forLanguageCode: codes[0])
            return "\(language ?? codes[0]) only, \(size)"
        case .only(let codes): return "\(codes.count) languages, \(size)"
        }
    }

    private func downloadRow(_ entry: SpeechCatalogueEntry) -> some View {
        let active = downloads.activeID == entry.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                    Text(detail(of: entry)).font(.yank(.footnote)).foregroundStyle(.secondary)
                }
                Spacer()
                if active {
                    Button("Cancel", role: .cancel) { downloads.cancel() }
                        .buttonStyle(.borderless)
                } else {
                    Button("Download") { download(entry) }
                        .buttonStyle(.borderless)
                        .disabled(downloads.activeID != nil)
                        .accessibilityLabel("Download \(entry.name), \(detail(of: entry))")
                }
            }
            if active {
                ProgressView(value: Double(downloads.receivedBytes), total: Double(entry.bytes))
                    .accessibilityLabel("Downloading \(entry.name)")
            }
        }
    }

    private func download(_ entry: SpeechCatalogueEntry) {
        problem = nil
        downloads.start(entry, store: IOSSpeechModels.store) { added in
            models = IOSSpeechModels.store.installed()
            if added.transcribes, settings.syncedFields.speechModel == nil { chooseModel(added.id) }
        }
    }

    /// Copies the model in away from the main thread, as it can be hundreds of megabytes.
    private func add(_ url: URL) {
        problem = nil
        adding = true
        Task {
            let store = IOSSpeechModels.store
            let result = await Task.detached { () -> Result<SpeechModel, SpeechModelError> in
                do throws(SpeechModelError) {
                    return .success(try store.add(from: url))
                } catch {
                    return .failure(error)
                }
            }.value
            adding = false
            switch result {
            case .success(let added):
                models = store.installed()
                if added.transcribes, settings.syncedFields.speechModel == nil { chooseModel(added.id) }
            case .failure(let error):
                problem = error.message
            }
        }
    }

    private func remove(at offsets: IndexSet) {
        for index in offsets { IOSSpeechModels.store.remove(models[index]) }
        models = IOSSpeechModels.store.installed()
    }

    private func chooseModel(_ id: String) {
        choose { (fields, now) throws(SyncedSettingFieldsError) in try fields.setSpeechModel(id, now: now) }
    }

    private func chooseLanguage(_ code: String) {
        choose { (fields, now) throws(SyncedSettingFieldsError) in try fields.setSpeechLanguage(code, now: now) }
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
                            Text(spellings.joined(separator: ", ")).font(.yank(.footnote)).foregroundStyle(.secondary)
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
            try settings.chooseFields { (fields, now) throws(SyncedSettingFieldsError) in try fields.setVocabulary(next, now: now) }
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
            try settings.chooseFields { (fields, now) throws(SyncedSettingFieldsError) in try fields.setReplacements(next, now: now) }
            problem = nil
            return true
        } catch {
            problem = "Yank couldn’t keep that replacement."
            return false
        }
    }
}
