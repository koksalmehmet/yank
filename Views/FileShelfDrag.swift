// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class FileShelfDropView: NSView {
    private static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.gif.identifier),
        .init(UTType.heic.identifier), .init(UTType.webP.identifier), .init(UTType.image.identifier)
    ]
    private static let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    private static let bounceScale = 1.12
    private static let glowOpacity: Float = 0.65
    private static let glowKey = "shelfGlow"
    private static let bounceKey = "shelfBounce"

    private let shelf: FileShelf
    private let onHover: @MainActor (Bool) -> Void
    private let onDrop: @MainActor (Bool) -> Void
    private let glow = CALayer()

    init(button: NSStatusBarButton, shelf: FileShelf, onHover: @escaping @MainActor (Bool) -> Void,
         onDrop: @escaping @MainActor (Bool) -> Void) {
        self.shelf = shelf
        self.onHover = onHover
        self.onDrop = onDrop
        super.init(frame: button.bounds)
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
        wantsLayer = true
        let amber = NSColor(AppTheme.amber.color)
        glow.cornerRadius = Radius.md
        glow.backgroundColor = amber.withAlphaComponent(0.26).cgColor
        glow.shadowColor = amber.cgColor
        glow.shadowOpacity = 0.65
        glow.shadowRadius = Space.xs
        glow.shadowOffset = .zero
        glow.opacity = 0
        layer?.addSublayer(glow)
        button.addSubview(self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func setEnabled(_ enabled: Bool) {
        isHidden = !enabled
        if enabled {
            registerForDraggedTypes([.fileURL, .string] + Self.imageTypes + Self.promiseTypes)
        } else {
            unregisterDraggedTypes()
            setGlow(false)
        }
    }

    override func mouseDown(with event: NSEvent) { superview?.mouseDown(with: event) }
    override func rightMouseDown(with event: NSEvent) { superview?.rightMouseDown(with: event) }
    override func rightMouseUp(with event: NSEvent) { superview?.rightMouseUp(with: event) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isHidden, !(sender.draggingSource is FileShelfDragSource),
              sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        setGlow(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { setGlow(false) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { setGlow(false) }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        setGlow(false)
        guard !isHidden, !(sender.draggingSource is FileShelfDragSource), let storage = shelf.storage else {
            if !isHidden { onDrop(false) }
            return false
        }
        let pasteboard = sender.draggingPasteboard
        var items: [FileShelfItem] = []
        var material: [(data: Data, name: String)] = []
        var promises: [NSFilePromiseReceiver] = []
        for item in pasteboard.pasteboardItems ?? [] {
            if let value = item.string(forType: .fileURL), let url = URL(string: value), url.isFileURL {
                items.append(FileShelfItem(url: url.standardizedFileURL))
            } else if let type = item.types.first(where: Self.promiseTypes.contains),
                      let value = item.propertyList(forType: type),
                      let promise = NSFilePromiseReceiver(pasteboardPropertyList: value, ofType: type) {
                promises.append(promise)
            } else if let type = item.types.first(where: { UTType($0.rawValue)?.conforms(to: .image) == true }),
                      let ext = UTType(type.rawValue)?.preferredFilenameExtension, let data = item.data(forType: type) {
                material.append((data, "Image.\(ext)"))
            } else if let string = item.string(forType: .string), !string.isEmpty {
                material.append((Data(string.utf8), "Text.txt"))
            }
        }

        if items.isEmpty && material.isEmpty && promises.isEmpty {
            promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        }
        let receivesPromises = !promises.isEmpty && receive(promises, using: storage)
        guard !material.isEmpty else {
            let savedItems = !items.isEmpty && shelf.insert(items)
            if savedItems || !receivesPromises { onDrop(savedItems) }
            return savedItems || receivesPromises
        }
        let fileItems = items
        let payloads = material
        Task { [weak self] in
            let additions = await Task.detached(priority: .userInitiated) {
                fileItems + payloads.compactMap { payload in
                    do {
                        return try storage.write(payload.data, named: payload.name)
                    } catch {
                        Log.app.error("Could not save dropped shelf content.")
                        return nil
                    }
                }
            }.value
            guard let self else { storage.removeOwned(additions); return }
            onDrop(shelf.insert(additions))
        }
        return true
    }

    private func receive(_ promises: [NSFilePromiseReceiver], using storage: FileShelfStorage) -> Bool {
        let incoming: FileShelfIncomingDirectory
        do {
            incoming = try FileShelfIncomingDirectory(storage: storage)
        } catch {
            Log.app.error("Could not prepare to receive files for the shelf.")
            return false
        }
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        for promise in promises {
            promise.receivePromisedFiles(atDestination: incoming.url, options: [:], operationQueue: queue) {
                [weak self, incoming] url, failure in
                do {
                    if let failure { throw failure }
                    let item = try incoming.copy(url)
                    Task { @MainActor in
                        guard let self else { storage.removeOwned([item]); return }
                        self.onDrop(self.shelf.insert([item]))
                    }
                } catch {
                    Log.app.error("Could not receive a promised shelf file.")
                    Task { @MainActor in self?.onDrop(false) }
                }
            }
        }
        return true
    }

    func stopGlowAnimation() {
        glow.removeAnimation(forKey: Self.glowKey)
        glow.removeAnimation(forKey: Self.bounceKey)
    }

    private func setGlow(_ highlighted: Bool) {
        guard (glow.opacity > 0) != highlighted, let button = superview as? NSStatusBarButton else { return }
        let glyph = button.cell?.imageRect(forBounds: button.bounds) ?? button.bounds
        let rect = convert(glyph, from: button).insetBy(dx: -Space.xxs, dy: .zero)
        let targetOpacity: Float = highlighted ? Self.glowOpacity : 0
        let priorOpacity = glow.presentation()?.opacity ?? glow.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.frame = rect
        glow.opacity = targetOpacity
        CATransaction.commit()
        onHover(highlighted)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = priorOpacity
        fade.toValue = targetOpacity
        fade.duration = MotionDuration.quick
        glow.add(fade, forKey: Self.glowKey)
        if highlighted {
            let bounce = CAKeyframeAnimation(keyPath: "transform.scale")
            bounce.values = [1, Self.bounceScale, 1]
            bounce.duration = MotionDuration.present
            glow.add(bounce, forKey: Self.bounceKey)
        }
    }
}

private final class FileShelfIncomingDirectory: Sendable {
    let url: URL
    private let storage: FileShelfStorage

    init(storage: FileShelfStorage) throws {
        self.storage = storage
        url = try storage.stagingDirectory()
    }

    func copy(_ source: URL) throws -> FileShelfItem { try storage.copy(source) }

    deinit { storage.cleanUp(url) }
}

struct FileShelfDragHandle: NSViewRepresentable {
    let item: FileShelfItem
    let thumbnail: NSImage
    let select: @MainActor () -> Void
    let preview: @MainActor () -> Void
    let reveal: @MainActor () -> Void
    let remove: @MainActor () -> Void

    func makeNSView(context: Context) -> FileShelfDragHandleView { FileShelfDragHandleView() }

    func updateNSView(_ view: FileShelfDragHandleView, context: Context) {
        view.handle = self
    }
}

final class FileShelfDragHandleView: NSView {
    private static let dragThreshold: CGFloat = 4
    private static let dragImageSize = NSSize(width: 56, height: 56)
    var handle: FileShelfDragHandle?
    private var downPoint: NSPoint?
    private var dragSource: FileShelfDragSource?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        handle?.select()
        if event.clickCount > 1 { handle?.preview() }
        downPoint = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let handle, let downPoint else { return }
        let point = event.locationInWindow
        guard hypot(downPoint.x - point.x, downPoint.y - point.y) >= Self.dragThreshold else { return }
        self.downPoint = nil
        let source = FileShelfDragSource(item: handle.item, remove: handle.remove)
        dragSource = source
        let item = NSDraggingItem(pasteboardWriter: source.writer())
        let center = convert(point, from: nil)
        let size = Self.dragImageSize
        let frame = NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                           width: size.width, height: size.height)
        item.setDraggingFrame(frame, contents: handle.thumbnail)
        beginDraggingSession(with: [item], event: event, source: source).animatesToStartingPositionsOnCancelOrFail = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        handle?.select()
        let menu = NSMenu()
        for (title, action) in [("Quick Look", #selector(previewShelfItem)),
                                ("Reveal in Finder", #selector(revealInFinder)),
                                ("Remove from Shelf", #selector(removeFromShelf))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    @objc private func previewShelfItem() { handle?.preview() }
    @objc private func revealInFinder() { handle?.reveal() }
    @objc private func removeFromShelf() { handle?.remove() }
}

@MainActor
private final class FileShelfDragSource: NSObject, NSDraggingSource {
    private let item: FileShelfItem
    private let remove: @MainActor () -> Void
    private var removesOnCompletion = false
    private var delivered = false

    init(item: FileShelfItem, remove: @escaping @MainActor () -> Void) {
        self.item = item
        self.remove = remove
    }

    func writer() -> any NSPasteboardWriting {
        var isDirectory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: item.url.path, isDirectory: &isDirectory)
        let type = isDirectory.boolValue ? UTType.folder : UTType(filenameExtension: item.url.pathExtension)
        let payload = item.isOwned && !isDirectory.boolValue
            ? type.flatMap { FileShelfDragPayload(url: item.url, type: $0) } : nil
        let didDeliver: @MainActor @Sendable () -> Void = { [self] in
            delivered = true
            removeIfDelivered()
        }
        let promise = FileShelfFilePromise(url: item.url, contents: payload?.data, onWrite: didDeliver)
        let identifier = type?.conforms(to: .data) == true ? type?.identifier : nil
        let fileType = isDirectory.boolValue ? UTType.folder.identifier : identifier ?? UTType.data.identifier
        let provider = FileShelfPromiseProvider(fileType: fileType, delegate: promise)
        if !item.isOwned { provider.externalURL = item.url }
        provider.payload = payload
        provider.onNativeRead = didDeliver
        provider.userInfo = promise
        return provider
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard !operation.isEmpty, NSEvent.modifierFlags.contains(.option) else { return }
        removesOnCompletion = true
        removeIfDelivered()
    }

    private func removeIfDelivered() {
        guard removesOnCompletion, !item.isOwned || delivered else { return }
        removesOnCompletion = false
        remove()
    }
}

private enum FileShelfDragPayload {
    case text(String, Data)
    case image(NSPasteboard.PasteboardType, Data)

    init?(url: URL, type: UTType) {
        let isImage = type.conforms(to: .image)
        guard isImage || type.conforms(to: .plainText) else { return nil }
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if isImage {
                self = .image(.init(type.identifier), data)
            } else if let text = String(data: data, encoding: .utf8) {
                self = .text(text, data)
            } else {
                return nil
            }
        } catch {
            Log.app.warning("Could not prepare native drag content for a shelf file.")
            return nil
        }
    }

    var data: Data {
        switch self {
        case let .text(_, data), let .image(_, data): data
        }
    }

    var types: [NSPasteboard.PasteboardType] {
        switch self {
        case .text: [.string]
        case let .image(type, _): type == .tiff ? [.tiff] : [type, .tiff]
        }
    }

    func propertyList(for type: NSPasteboard.PasteboardType) -> Any? {
        switch self {
        case let .text(text, _): text
        case let .image(sourceType, data):
            type == sourceType ? data : NSImage(data: data)?.tiffRepresentation
        }
    }
}

private final class FileShelfPromiseProvider: NSFilePromiseProvider {
    var externalURL: URL?
    var payload: FileShelfDragPayload?
    var onNativeRead: (@MainActor @Sendable () -> Void)?

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        let types = super.writableTypes(for: pasteboard)
        if externalURL != nil { return types + [.fileURL] }
        return types + (payload?.types ?? [])
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == .fileURL { return externalURL?.absoluteString }
        if let payload, payload.types.contains(type), let value = payload.propertyList(for: type) {
            if let onNativeRead { Task { @MainActor in onNativeRead() } }
            return value
        }
        return super.pasteboardPropertyList(forType: type)
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        if payload?.types.contains(type) == true { return .promised }
        return super.writingOptions(forType: type, pasteboard: pasteboard)
    }
}

private final class FileShelfFilePromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    private let url: URL
    private let contents: Data?
    private let onWrite: @MainActor @Sendable () -> Void
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(url: URL, contents: Data?, onWrite: @escaping @MainActor @Sendable () -> Void) {
        self.url = url
        self.contents = contents
        self.onWrite = onWrite
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        url.lastPathComponent
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider, writePromiseTo destination: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        do {
            if let contents {
                try contents.write(to: destination, options: .withoutOverwriting)
            } else {
                try FileManager.default.copyItem(at: url, to: destination)
            }
            completionHandler(nil)
            Task { @MainActor in onWrite() }
        } catch {
            Log.app.error("Could not transfer a shelf file.")
            completionHandler(error)
        }
    }
}
