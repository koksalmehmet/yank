// SPDX-FileCopyrightText: 2026 Samir Patil and the Buffer contributors
// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only AND MIT

import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class FloatingNoteController: NSWindowController, NSTextViewDelegate {
    private static let saveDelay: Duration = .milliseconds(350)
    private static let frameName = "Yank Floating Note"
    private let file: LauncherUsageFile?
    private let editor: FloatingNoteTextView
    private var pendingSave: Task<Void, Never>?
    private var hasUnsavedChanges = false

    convenience init(file: LauncherUsageFile) throws {
        self.init(text: try file.loadNote(), file: file)
    }

    init(text: String, file: LauncherUsageFile? = nil) {
        self.file = file
        let size = YankPanelTokens.compactToastPanelSize
        let frame = NSRect(origin: .zero, size: size)
        let scroll = NSScrollView(frame: frame.insetBy(dx: Space.xl, dy: Space.xl))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.autoresizingMask = [.width, .height]
        let editor = FloatingNoteTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        self.editor = editor
        let panel = LauncherPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], accessibilityTitle: "Note"
        )
        super.init(window: panel)
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: size.width / 2, height: size.height / 2)

        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.size = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: Space.md, height: Space.md)
        editor.string = text
        editor.font = .systemFont(ofSize: TypeScale.input)
        editor.textColor = NSColor.yankDynamic(light: YankInk.codeText.light, dark: YankInk.codeText.dark)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = LauncherLayout.fullTextLineSpacing
        editor.defaultParagraphStyle = paragraph
        editor.textStorage?.addAttribute(.paragraphStyle, value: paragraph,
                                         range: NSRange(location: 0, length: text.utf16.count))
        editor.insertionPointColor = NSColor(AppTheme.active.foreground)
        editor.setAccessibilityLabel("Note")
        editor.delegate = self
        styleFirstLine()

        scroll.documentView = editor
        let background = FloatingNoteBackgroundHost(rootView: FloatingNoteBackground())
        background.safeAreaRegions = []
        background.frame = frame
        background.autoresizingMask = [.width, .height]
        let content = NSView(frame: frame)
        content.addSubview(background)
        content.addSubview(scroll)
        panel.installContent(content)
        panel.initialFirstResponder = editor
        if file == nil || !panel.setFrameUsingName(Self.frameName) { panel.center() }
        if file != nil { panel.setFrameAutosaveName(Self.frameName) }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func showWindow(_ sender: Any?) {
        window?.orderFrontRegardless()
    }

    override func close() {
        save()
        window?.orderOut(nil)
    }

    func run(_ argument: LauncherPrefix.Argument) {
        switch argument {
        case .prompt:
            if window?.isVisible == true {
                window?.orderOut(nil)
                return
            }
        case let .text(text):
            let current = editor.string
            let separator = current.isEmpty || current.last?.isNewline == true ? "" : "\n"
            let range = NSRange(location: current.utf16.count, length: 0)
            let addition = separator + text
            if editor.shouldChangeText(in: range, replacementString: addition) {
                editor.replaceCharacters(in: range, with: addition)
                editor.didChangeText()
                editor.scrollRangeToVisible(NSRange(location: range.location + addition.utf16.count, length: 0))
            }
        }
        showWindow(nil)
    }

    private func styleFirstLine() {
        guard let storage = editor.textStorage else { return }
        let text = storage.string as NSString
        let firstLine = text.lineRange(for: NSRange(location: 0, length: 0))
        storage.beginEditing()
        storage.addAttribute(.font, value: NSFont.systemFont(ofSize: TypeScale.input),
                             range: NSRange(location: 0, length: text.length))
        storage.addAttribute(.font, value: NSFont.systemFont(ofSize: TypeScale.input, weight: .medium), range: firstLine)
        storage.endEditing()
    }

    func textDidChange(_ notification: Notification) {
        styleFirstLine()
        guard file != nil else { return }
        hasUnsavedChanges = true
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    private func save() {
        pendingSave?.cancel()
        pendingSave = nil
        guard hasUnsavedChanges, let file else { return }
        do {
            try file.saveNote(editor.string)
            hasUnsavedChanges = false
        } catch {
            Log.app.warning("Could not save the floating note.")
        }
    }
}

private final class FloatingNoteTextView: NSTextView {
    private static let transient = NSPasteboard.PasteboardType(ConcealedPasteboardType.transient)

    override var needsPanelToBecomeKey: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.writablePasteboardTypes + [Self.transient]
    }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == Self.transient { return pasteboard.setData(Data(), forType: type) }
        return super.writeSelection(to: pasteboard, type: type)
    }

    override func keyDown(with event: NSEvent) {
        if Int(event.keyCode) == kVK_Escape, !hasMarkedText() {
            window?.orderOut(nil)
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class FloatingNoteBackgroundHost: NSHostingView<FloatingNoteBackground> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct FloatingNoteBackground: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        YankWindowBackground()
            .overlay(AppTheme.active.selectionFill)
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: Radius.launcherWindow)
                        .strokeBorder(Color.yankTextTertiary, lineWidth: Hairline.width)
                }
            }
    }
}
