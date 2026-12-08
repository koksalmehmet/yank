// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation

/// What Settings and the speech features know about the speech models on this Mac: the list, which are
/// downloaded, the downloads under way, and the model and language the person chose. The engine and the model
/// files are the shared `SpeechEngine` and `SpeechModelStore`.
@MainActor
@Observable
final class SpeechLibrary {
    enum Activity: Equatable {
        case downloading(Double)
        case failed(String)
    }

    /// The value of the `speechLanguage` setting that leaves the choice to the model.
    static let automaticLanguage = "auto"

    private static let commonLanguages = [
        "ar", "bg", "ca", "cs", "da", "de", "el", "en", "es", "fi", "fr", "he", "hi", "hr", "hu", "id", "it", "ja",
        "ko", "nl", "no", "pl", "pt", "ro", "ru", "sk", "sv", "tr", "uk", "vi", "zh"
    ]

    let engine: SpeechEngine
    let catalogue: SpeechCatalogue?
    private(set) var installed: [SpeechModel] = []
    private(set) var activity: [String: Activity] = [:]
    private let store: SpeechModelStore
    private let settings: SettingsManager
    @ObservationIgnored private var downloads: [String: Task<Void, Never>] = [:]

    init(directory: URL, settings: SettingsManager) {
        let catalogue: SpeechCatalogue?
        do {
            catalogue = try SpeechCatalogue.bundled()
        } catch {
            Log.app.error("The list of speech models could not be read.")
            catalogue = nil
        }
        self.catalogue = catalogue
        self.settings = settings
        let store = SpeechModelStore(directory: directory, catalogue: catalogue)
        self.store = store
        engine = SpeechEngine(store: store)
        installed = store.installed()
    }

    /// The speech-to-text models this Mac offers.
    var choices: [SpeechCatalogueEntry] {
        (catalogue?.desktopModels ?? []).filter { !$0.separatesSpeakers }
    }

    /// The model that tells speakers apart, which meetings use when it is downloaded.
    var speakerEntry: SpeechCatalogueEntry? {
        catalogue?.defaults.diarize.flatMap { catalogue?.entry($0) }
    }

    /// The speech model in use: the one chosen on any device and offered here, or the default.
    var chosen: SpeechCatalogueEntry? {
        let fallback = catalogue?.entry(catalogue?.defaults.desktop ?? "")
        guard let id = settings.syncedFields.speechModel, let entry = choices.first(where: { $0.id == id }) else {
            return fallback
        }
        return entry
    }

    /// The languages to pick from for the chosen model: its own list, or the common ones for a model that knows
    /// them all. Each is a language code with its name.
    var languageChoices: [(code: String, name: String)] {
        let codes: [String]
        switch chosen?.languages {
        case let .only(list): codes = list
        case .multilingual, nil: codes = Self.commonLanguages
        }
        return codes.map { (code: $0, name: Locale.current.localizedString(forLanguageCode: $0) ?? $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The language to write in, or `nil` to let the model decide.
    var language: String? {
        settings.syncedFields.speechLanguage.flatMap { $0 == Self.automaticLanguage ? nil : $0 }
    }

    /// The language to give the engine for the model with this id: the chosen one only when that model speaks it, and
    /// the one language of a model that speaks only one.
    func languageHint(forModel id: String) -> String? {
        guard let entry = catalogue?.entry(id) else { return language }
        return entry.languageHint(chosen: language)
    }

    func isInstalled(_ entry: SpeechCatalogueEntry) -> Bool {
        installed.contains { $0.id == entry.id }
    }

    /// Whether dictation can run: the chosen model is on this Mac.
    var isReady: Bool {
        chosen.map(isInstalled) ?? false
    }

    var speakerModelID: String? {
        speakerEntry.flatMap { isInstalled($0) ? $0.id : nil }
    }

    func refresh() {
        installed = store.installed()
    }

    func download(_ entry: SpeechCatalogueEntry) {
        guard downloads[entry.id] == nil else { return }
        activity[entry.id] = .downloading(0)
        downloads[entry.id] = Task { [weak self] in
            guard let self else { return }
            let store = store
            do throws(SpeechModelError) {
                _ = try await store.download(entry) { received in
                    Task { @MainActor in self.setProgress(Double(received) / Double(max(entry.bytes, 1)), for: entry) }
                }
                activity[entry.id] = nil
            } catch {
                if error == .cancelled {
                    activity[entry.id] = nil
                } else {
                    activity[entry.id] = .failed(error.message)
                }
            }
            downloads[entry.id] = nil
            refresh()
        }
    }

    func cancel(_ entry: SpeechCatalogueEntry) {
        downloads[entry.id]?.cancel()
    }

    /// Deletes the model's file.
    func remove(_ entry: SpeechCatalogueEntry) {
        guard let model = installed.first(where: { $0.id == entry.id }) else { return }
        store.remove(model)
        Task { await engine.unload() }
        refresh()
    }

    private func setProgress(_ fraction: Double, for entry: SpeechCatalogueEntry) {
        if case .downloading = activity[entry.id] { activity[entry.id] = .downloading(min(fraction, 1)) }
    }
}
