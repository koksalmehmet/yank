// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class SavedPanelPresenter {
    private let library: SavedLibrary
    private let settings: LauncherAISettings
    private let hud = YankActionHUD()
    private(set) var model: SavedReaderModel?
    var showsVoiceMemo = false
    private let speech: ReadAloud
    private let speechLibrary: SpeechLibrary
    private let present: @MainActor () -> Void

    init(library: SavedLibrary, settings: LauncherAISettings, speech: ReadAloud, speechLibrary: SpeechLibrary,
         present: @escaping @MainActor () -> Void) {
        self.library = library
        self.settings = settings
        self.speech = speech
        self.speechLibrary = speechLibrary
        self.present = present
    }

    func open(_ record: SavedRecord) {
        if record.kind == .file, record.mimeType != "application/pdf",
           record.fileName?.lowercased().hasSuffix(".pdf") != true {
            openFile(record)
        } else {
            if record.kind != .file || library.store.hasFile(id: record.id, name: .content) { markOpened(record) }
            show(record)
        }
    }

    private func markOpened(_ record: SavedRecord) {
        guard record.opened == nil else { return }
        do {
            try library.store.update(id: record.id) { saved, now in saved.markOpened(now: now) }
        } catch {
            Log.store.error("Could not mark a Saved item as opened.")
        }
    }

    /// A new empty note. It is kept once something is typed.
    func newNote() {
        show(SavedRecord.note(text: "", now: Date(), deviceName: ThisMac.name))
    }

    func voiceRecorder() -> some View {
        SavedVoiceMemo(deviceName: ThisMac.name, transcribe: { [speechLibrary] file in
            guard speechLibrary.isReady, let model = speechLibrary.chosen else { return nil }
            return try await speechLibrary.engine.transcribe(
                fileAt: file, model: model.id, language: speechLibrary.languageHint(forModel: model.id),
                vocabulary: SettingsManager.shared.speechVocabulary
            ).text
        }, save: { [library] file, record in
            try library.store.receiveSavedFile(at: file, id: record.id, name: .content)
            try library.store.save(record)
        })
    }

    func close() {
        model?.stop()
        model = nil
    }

    private func openFile(_ record: SavedRecord) {
        do {
            let copy = try library.openableCopy(of: record)
            if !SavedLibrary.opensDirectly(copy) {
                NSWorkspace.shared.activateFileViewerSelecting([copy])
                markOpened(record)
                return
            }
            guard NSWorkspace.shared.open(copy) else {
                hud.show(.init(message: "Could not open this file"), on: nil)
                return
            }
            markOpened(record)
        } catch {
            hud.show(.init(message: "This file is not on this Mac yet"), on: nil)
        }
    }

    private func show(_ record: SavedRecord) {
        close()
        let model = SavedReaderModel(record: record, library: library, settings: settings, speech: speech)
        self.model = model
        present()
    }

    func reader(for model: SavedReaderModel, height: CGFloat) -> some View {
        SavedReaderView(
            model: model, groups: library.groups, height: height,
            openOriginal: { [weak self] in self?.openOriginal(model.record) },
            exportVoice: { [weak self] in self?.showVoiceFile(model.record) },
            delete: { [weak self] in self?.delete(model.record) },
            close: { [weak self] in self?.close() }
        )
    }

    private func showVoiceFile(_ record: SavedRecord) {
        do {
            let file = try library.openableCopy(of: record)
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } catch {
            hud.show(.init(message: "Could not open this recording"), on: nil)
        }
    }

    private func openOriginal(_ record: SavedRecord) {
        guard let url = record.webAddress, NSWorkspace.shared.open(url) else {
            hud.show(.init(message: "Could not open the original"), on: nil)
            return
        }
    }

    private func delete(_ record: SavedRecord) {
        close()
        do {
            guard let original = try library.store.delete(id: record.id) else { return }
            hud.show(.init(message: "Deleted “\(record.name)”", undo: { [library] in
                do {
                    try library.store.restore(original)
                    return true
                } catch {
                    return false
                }
            }), on: nil)
        } catch {
            hud.show(.init(message: "Could not delete this item"), on: nil)
        }
    }
}
