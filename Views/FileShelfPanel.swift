// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Carbon.HIToolbox
import QuickLookThumbnailing
import QuickLookUI
import SwiftUI

private enum FileShelfLayout {
    static let width: CGFloat = 260
    static let rowHeight: CGFloat = 68
    static let thumbnailSide: CGFloat = 56
    static let visibleRows = 5
    static let slide: CGFloat = 8
    static let gap: CGFloat = 6
    static let footerHeight: CGFloat = 32
    static let dropScale: CGFloat = 0.9
    static let dropBounce = 0.34
    static let openingKey = "shelfOpening"
    static let previewSize = NSSize(width: 440, height: 360)
}

@MainActor
@Observable
final class FileShelfPanel {
    let shelf: FileShelf
    private(set) var selectedID: UUID?
    private let panel: LauncherPanel
    private let eventMonitor = PanelEventMonitor()
    private let hud = YankActionHUD()
    private var preview: (panel: LauncherPanel, view: QLPreviewView)?
    private var anchor: NSRect?

    init(shelf: FileShelf) {
        self.shelf = shelf
        panel = LauncherPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              accessibilityTitle: "Yank Shelf")
        panel.becomesKeyOnlyIfNeeded = false
        let host = NSHostingView(rootView: FileShelfView(controller: self))
        host.safeAreaRegions = []
        host.sizingOptions = []
        host.wantsLayer = true
        panel.contentView = host
    }

    isolated deinit { dismiss() }

    @discardableResult
    func show(at anchor: NSRect?, takeFocus: Bool) -> Bool {
        self.anchor = anchor
        if selectedID == nil { selectedID = shelf.items.first?.id }
        let opening = !panel.isVisible
        if opening || takeFocus {
            YankActionHUD.dismissActive()
            PasteController.cancelPendingPaste()
        }
        reposition()
        if opening {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            animateOpening()
            eventMonitor.start(for: panel) { [weak self] event in
                self?.handle(event) == true
            } dismiss: { [weak self] in
                guard let self, !hud.contains(NSApp.currentEvent?.window) else { return }
                dismiss()
            }
        }
        if takeFocus { panel.makeKeyAndOrderFront(nil) }
        return true
    }

    func dismiss() {
        hud.dismiss()
        closePreview()
        eventMonitor.stop()
        panel.orderOut(nil)
        stopOpeningAnimation()
    }

    func stopOpeningAnimation() { panel.contentView?.layer?.removeAnimation(forKey: FileShelfLayout.openingKey) }

    func select(_ item: FileShelfItem) {
        guard selectedID != item.id else { return }
        selectedID = item.id
        preview?.panel.title = item.name
        preview?.view.previewItem = item.url as NSURL
    }

    func remove(_ id: UUID? = nil) {
        let index = shelf.items.firstIndex { $0.id == id }
        let count = shelf.remove(id) { [weak self] in
            guard let self, panel.isVisible else { return }
            if selectedID == nil { selectedID = shelf.items.first?.id }
            reposition()
            hud.show(.init(message: "Could not update the shelf"), on: panel.screen)
        }
        guard count > 0 else { return }
        if id == nil || selectedID == id {
            closePreview()
            if shelf.items.isEmpty {
                selectedID = nil
            } else {
                select(shelf.items[min(index ?? 0, shelf.items.count - 1)])
            }
        }
        if panel.isVisible { reposition() }
        hud.show(.init(message: count == 1 ? "Removed 1 item" : "Removed \(count) items", undo: { [weak self] in
            guard let self, shelf.undoRemoval() else { return false }
            if selectedID == nil { selectedID = shelf.items.first?.id }
            if panel.isVisible { reposition() }
            return true
        }), on: panel.screen, holdTime: .seconds(PendingDeletePolicy.undoWindowSeconds))
    }

    func reveal(_ item: FileShelfItem) {
        guard FileManager.default.fileExists(atPath: item.url.path) else {
            hud.show(.init(message: "Could not find this file"), on: panel.screen)
            return
        }
        dismiss()
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func togglePreview(for item: FileShelfItem) {
        if preview != nil, selectedID == item.id {
            closePreview()
            panel.makeKeyAndOrderFront(nil)
            return
        }
        guard FileManager.default.fileExists(atPath: item.url.path) else {
            hud.show(.init(message: "Could not find this file"), on: panel.screen)
            return
        }
        select(item)
        guard preview == nil, let visible = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let gap = FileShelfLayout.gap
        let availableWidth = max(panel.frame.minX - visible.minX, visible.maxX - panel.frame.maxX) - gap
        let width = min(FileShelfLayout.previewSize.width, max(availableWidth, FileShelfLayout.width))
        let height = min(FileShelfLayout.previewSize.height, visible.height)
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = LauncherPanel(contentRect: frame, styleMask: [.titled, .nonactivatingPanel],
                                   accessibilityTitle: "Quick Look")
        window.title = item.name
        guard let view = QLPreviewView(frame: frame, style: .normal) else {
            hud.show(.init(message: "Could not open Quick Look"), on: panel.screen)
            return
        }
        view.autoresizingMask = [.width, .height]
        view.previewItem = item.url as NSURL
        window.contentView = view
        let right = panel.frame.maxX + gap
        let left = panel.frame.minX - width - gap
        let x = right + width <= visible.maxX ? right : max(visible.minX, left)
        window.setFrameTopLeftPoint(NSPoint(x: x, y: min(visible.maxY, max(visible.minY + window.frame.height, panel.frame.maxY))))
        preview = (window, view)
        panel.addChildWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
    }

    private func closePreview() {
        guard let preview else { return }
        self.preview = nil
        panel.removeChildWindow(preview.panel)
        preview.panel.orderOut(nil)
        preview.view.close()
    }

    private func reposition() {
        let pointer = NSEvent.mouseLocation
        let point = anchor.map { NSPoint(x: $0.midX, y: $0.midY) } ?? pointer
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let width = FileShelfLayout.width
        let rows = max(1, min(shelf.items.count, FileShelfLayout.visibleRows))
        let height = min(visible.height,
                         CGFloat(rows) * FileShelfLayout.rowHeight + FileShelfLayout.footerHeight + Hairline.width)
        let x = min(max(visible.minX, (anchor?.midX ?? visible.midX) - width / 2), visible.maxX - width)
        let top = min(visible.maxY, anchor?.minY ?? visible.maxY) - FileShelfLayout.gap
        panel.setFrame(NSRect(x: x, y: max(visible.minY, top - height), width: width, height: height), display: true)
    }

    private func animateOpening() {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduceMotion, let layer = panel.contentView?.layer {
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = layer.isGeometryFlipped ? -FileShelfLayout.slide : FileShelfLayout.slide
            slide.toValue = 0
            slide.duration = LauncherLayout.openingDuration
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(slide, forKey: FileShelfLayout.openingKey)
        }
        YankPanelMotion.fade(panel, to: 1, duration: reduceMotion ? MotionDuration.instant : LauncherLayout.openingDuration)
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, panel.isKeyWindow || preview?.panel.isKeyWindow == true else { return false }
        let key = Int(event.keyCode)
        if key == kVK_Escape {
            if preview != nil {
                closePreview()
                panel.makeKeyAndOrderFront(nil)
            } else {
                dismiss()
            }
            return true
        }
        guard let index = shelf.items.firstIndex(where: { $0.id == selectedID }) else { return false }
        let item = shelf.items[index]
        let modifiers = event.modifierFlags.intersection([.control, .option, .shift, .command])
        if key == kVK_ANSI_R, modifiers == .command {
            reveal(item)
        } else if modifiers.isEmpty {
            switch key {
            case kVK_Space: togglePreview(for: item)
            case kVK_Delete, kVK_ForwardDelete: remove(item.id)
            case kVK_UpArrow: select(shelf.items[max(0, index - 1)])
            case kVK_DownArrow: select(shelf.items[min(shelf.items.count - 1, index + 1)])
            default: return false
            }
        } else {
            return false
        }
        return true
    }
}

private struct FileShelfView: View {
    weak var controller: FileShelfPanel?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Shelf").font(.system(size: TypeScale.body, weight: .semibold))
                Spacer()
                Button("Clear") { controller?.remove() }
                    .buttonStyle(.plain)
                    .font(.system(size: TypeScale.control))
                    .frame(minHeight: ControlTarget.compact)
                    .disabled(controller?.shelf.items.isEmpty != false)
            }
            .padding(.horizontal, Space.lg)
            .frame(height: FileShelfLayout.footerHeight)
            LauncherRule()
            if controller?.shelf.items.isEmpty != false {
                Text("Drop files on the Yank menu bar icon to keep them here.")
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.lg)
            } else {
                items
            }
        }
        .modifier(YankPanelMaterial(radius: Radius.lg, material: .popover))
        .tint(AppTheme.active.foreground)
    }

    private var items: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(controller?.shelf.items ?? []) { item in
                        FileShelfRow(item: item, controller: controller)
                            .id(item.id)
                    }
                }
                .padding(.horizontal, Space.sm)
            }
            .onChange(of: controller?.selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onChange(of: controller?.shelf.newestDropID) { _, id in
                if let id { proxy.scrollTo(id, anchor: .top) }
            }
        }
    }
}

private struct FileShelfRow: View {
    let item: FileShelfItem
    weak var controller: FileShelfPanel?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var thumbnail: NSImage?
    @State private var fallback: NSImage?
    @State private var hovered = false
    @State private var entering = false

    private var selected: Bool { controller?.selectedID == item.id }
    private var image: NSImage { thumbnail ?? fallback ?? NSImage() }

    var body: some View {
        HStack(spacing: Space.md) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: FileShelfLayout.thumbnailSide, height: FileShelfLayout.thumbnailSide)
                .accessibilityHidden(true)
            Text(item.name)
                .font(.system(size: TypeScale.body))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            Color.clear.frame(width: ControlTarget.compact, height: ControlTarget.compact)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Space.sm)
        .frame(height: FileShelfLayout.rowHeight)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(AppTheme.active.foreground.opacity(LauncherLayout.selectionOpacity))
                    .padding(.vertical, Space.xxs)
            }
        }
        .overlay {
            FileShelfDragHandle(item: item, thumbnail: image) {
                controller?.select(item)
            } preview: {
                controller?.togglePreview(for: item)
            } reveal: {
                controller?.reveal(item)
            } remove: {
                controller?.remove(item.id)
            }
            .accessibilityHidden(true)
        }
        .overlay(alignment: .trailing) {
            Button {
                controller?.remove(item.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: TypeScale.caption, weight: .semibold))
                    .frame(width: ControlTarget.compact, height: ControlTarget.compact)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Remove \(item.name) from Shelf")
            .opacity(hovered || selected ? 1 : 0)
            .allowsHitTesting(hovered || selected)
            .disabled(!hovered && !selected)
            .accessibilityHidden(!hovered && !selected)
            .padding(.trailing, Space.sm)
        }
        .onHover { hovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { controller?.select(item) }
        .accessibilityAction(named: "Quick Look") { controller?.togglePreview(for: item) }
        .accessibilityAction(named: "Reveal in Finder") { controller?.reveal(item) }
        .accessibilityAction(named: "Remove from Shelf") { controller?.remove(item.id) }
        .scaleEffect(entering ? FileShelfLayout.dropScale : 1)
        .offset(y: entering ? -FileShelfLayout.slide : 0)
        .task {
            guard controller?.shelf.takeDropAnimation(for: item.id) == true, !reduceMotion else { return }
            entering = true
            await Task.yield()
            withAnimation(.spring(duration: MotionDuration.present, bounce: FileShelfLayout.dropBounce)) {
                entering = false
            }
        }
        .task(id: displayScale) { await loadThumbnail() }
    }

    private func loadThumbnail() async {
        fallback = NSWorkspace.shared.icon(forFile: item.url.path)
        let side = FileShelfLayout.thumbnailSide
        let request = QLThumbnailGenerator.Request(fileAt: item.url, size: CGSize(width: side, height: side),
                                                   scale: displayScale, representationTypes: .thumbnail)
        do {
            let result = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            if !Task.isCancelled { thumbnail = result.nsImage }
        } catch {
            if !Task.isCancelled { Log.app.debug("Quick Look thumbnail unavailable for a shelf item.") }
        }
    }
}
