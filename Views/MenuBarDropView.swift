// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

/// Sits over the menu bar icon and takes dropped files, which become clips. Clicks pass through to the icon.
@MainActor
final class MenuBarDropView: NSView {
    private let onDrop: @MainActor ([URL]) -> Bool

    init(button: NSStatusBarButton, onDrop: @escaping @MainActor ([URL]) -> Bool) {
        self.onDrop = onDrop
        super.init(frame: button.bounds)
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
        registerForDraggedTypes([.fileURL])
        button.addSubview(self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func mouseDown(with event: NSEvent) { superview?.mouseDown(with: event) }
    override func rightMouseDown(with event: NSEvent) { superview?.rightMouseDown(with: event) }
    override func rightMouseUp(with event: NSEvent) { superview?.rightMouseUp(with: event) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.copy), !fileURLs(in: sender).isEmpty else { return [] }
        (superview as? NSStatusBarButton)?.highlight(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { unhighlight() }
    override func draggingEnded(_ sender: any NSDraggingInfo) { unhighlight() }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        unhighlight()
        let urls = fileURLs(in: sender)
        return !urls.isEmpty && onDrop(urls)
    }

    private func unhighlight() { (superview as? NSStatusBarButton)?.highlight(false) }

    private func fileURLs(in sender: any NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }
}
