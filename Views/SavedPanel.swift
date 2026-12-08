// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

/// Opens Saved items: a note, a page or a meeting in a panel in the middle of the screen, a file in its own app.
@MainActor
final class SavedPanelPresenter {
    private static let topShare: CGFloat = 0.64

    private let library: SavedLibrary
    private let settings: LauncherAISettings
    private let hud = YankActionHUD()
    private var panel: LauncherPanel?
    private var model: SavedReaderModel?
    private let speech: ReadAloud

    init(library: SavedLibrary, settings: LauncherAISettings, speech: ReadAloud) {
        self.library = library
        self.settings = settings
        self.speech = speech
    }

    func open(_ record: SavedRecord) {
        if record.kind == .file {
            openFile(record)
        } else {
            show(record)
        }
    }

    /// A new empty note. It is kept once something is typed.
    func newNote() {
        show(SavedRecord.note(text: "", now: Date(), deviceName: ThisMac.name))
    }

    func close() {
        model?.stop()
        model = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func openFile(_ record: SavedRecord) {
        do {
            let copy = try library.openableCopy(of: record)
            if SavedLibrary.runsWhenOpened(copy) {
                NSWorkspace.shared.activateFileViewerSelecting([copy])
                return
            }
            guard NSWorkspace.shared.open(copy) else {
                hud.show(.init(message: "Could not open this file"), on: nil)
                return
            }
        } catch {
            hud.show(.init(message: "This file is not on this Mac yet"), on: nil)
        }
    }

    private func show(_ record: SavedRecord) {
        close()
        let model = SavedReaderModel(record: record, library: library, settings: settings, speech: speech)
        let view = SavedReaderView(
            model: model, groups: library.groups,
            openOriginal: { [weak self] in self?.openOriginal(model.record) },
            delete: { [weak self] in self?.delete(model.record) },
            close: { [weak self] in self?.close() }
        )
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        let pointer = NSEvent.mouseLocation
        guard let frame = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame else {
            return
        }
        let origin = NSPoint(x: frame.midX - size.width / 2, y: frame.minY + frame.height * Self.topShare - size.height)
        let panel = LauncherPanel(contentRect: NSRect(origin: origin, size: size),
                                  styleMask: [.borderless, .nonactivatingPanel], accessibilityTitle: model.title)
        panel.installContent(hosting)
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
        self.model = model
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
