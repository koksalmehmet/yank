// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import Translation

@available(macOS 15.0, *)
struct LauncherTranslationTask: View {
    let model: LauncherModel
    let request: LauncherTranslationRequest
    let onTranslated: @MainActor @Sendable () -> Void

    var body: some View {
        Color.clear.translationTask(.init(source: nil, target: request.target),
                                    action: Self.translate(request, using: model, onTranslated: onTranslated))
    }

    private nonisolated static func translate(
        _ request: LauncherTranslationRequest, using model: LauncherModel,
        onTranslated: @escaping @MainActor @Sendable () -> Void
    ) -> (TranslationSession) async -> Void {
        { session in
            guard let text = await model.textForTranslation(request), !Task.isCancelled else { return }
            do {
                let result = try await session.translate(text)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if model.finishTranslation(request, with: .ready(result.targetText)) { onTranslated() }
                }
            } catch is CancellationError {
                _ = await model.finishTranslation(request, with: .failed("Translation cancelled"))
            } catch {
                guard !Task.isCancelled else { return }
                Log.app.warning("Could not translate text: \(error.localizedDescription, privacy: .private)")
                _ = await model.finishTranslation(request, with: .failed("Could not translate text"))
            }
        }
    }
}

@available(macOS 15.0, *)
struct LauncherTranslationLanguageRow: View {
    let settings: SettingsManager
    @State private var languages: [LanguageOption] = []

    private struct LanguageOption: Identifiable {
        let id: String
        let name: String
    }

    var body: some View {
        YankSettingsRow(.translateTo) {
            Picker(LauncherSetting.translateTo.name, selection: Binding(
                get: { settings.translationLanguage }, set: { settings.setTranslationLanguage($0) }
            )) {
                Text("To your language").tag(String?.none)
                if let saved = settings.translationLanguage, !languages.contains(where: { $0.id == saved }) {
                    Text("To \(languageName(saved))").tag(Optional(saved))
                }
                ForEach(languages) { language in
                    Text("To \(language.name)").tag(Optional(language.id))
                }
            }
            .labelsHidden()
            .fixedSize()
            .task {
                let supported = await Self.supportedLanguages()
                let identifiers = Set(supported.map { $0.minimalIdentifier })
                languages = identifiers.map { LanguageOption(id: $0, name: languageName($0)) }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
    }

    private nonisolated static func supportedLanguages() async -> [Locale.Language] {
        await LanguageAvailability().supportedLanguages
    }

    private func languageName(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }
}
