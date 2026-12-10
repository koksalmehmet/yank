// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import OSLog
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: UIViewController {
    private let appGroup = AppGroupContainer.live()

    private static let confirmationDuration: Duration = .seconds(4)
    nonisolated static let maxClipsPerShare = 10
    private nonisolated static let log = Logger(subsystem: "com.thepatientzero.yank", category: "share")

    enum ShareError: Error, LocalizedError {
        case storageUnavailable
        case unsupportedContent
        case malformedItem
        case imageTooLarge
        case imageWriteFailed
        case captureQueueFull
        case textTooLarge
        case emptyText
        case fileNotSupported
        case fileTooLarge
        case fileWriteFailed
        case tooManyItems

        var errorDescription: String? {
            switch self {
            case .storageUnavailable:
                return "Yank's shared storage is unavailable. " +
                    "Open Yank to check its status, then try again."
            case .unsupportedContent: return "The shared item isn't text, a link, an image, or a file."
            case .malformedItem: return "The shared item couldn't be read."
            case .imageTooLarge: return "The shared image is too large to save."
            case .imageWriteFailed: return "The shared image couldn't be saved."
            case .captureQueueFull: return "Yank has pending shared items. Open the app, then try again."
            case .textTooLarge: return "The shared text is too large to save."
            case .emptyText: return "There is no text to save."
            case .fileNotSupported: return "Yank can't save a file that is only a shortcut to another place."
            case .fileTooLarge: return "The shared file is too large to save."
            case .fileWriteFailed: return "The shared file couldn't be saved."
            case .tooManyItems:
                return "Yank saves up to \(ShareViewController.maxClipsPerShare) items from one share."
            }
        }

        var summaryLabel: String {
            switch self {
            case .storageUnavailable: "storage unavailable"
            case .unsupportedContent: "not text, a link, an image, or a file"
            case .malformedItem: "couldn't be read"
            case .imageTooLarge: "image too large"
            case .imageWriteFailed: "image couldn't be saved"
            case .captureQueueFull: "because the queue was full"
            case .textTooLarge: "text too large"
            case .emptyText: "no text"
            case .fileNotSupported: "files that are shortcuts aren't saved"
            case .fileTooLarge: "file too large"
            case .fileWriteFailed: "file couldn't be saved"
            case .tooManyItems: "over the share limit"
            }
        }
    }

    /// Read text first to deduplicate before applying the limit. Decode images one at a time to bound memory.
    private enum ShareSlot {
        case text(String)
        /// A web address, which the app fetches and keeps as a Saved page.
        case address(String)
        case image(NSItemProvider)
        case file(NSItemProvider)
        case unreadable(Error)
    }

    private var hostingController: UIHostingController<ShareConfirmationView>?
    private var dismissalContinuation: CheckedContinuation<Void, Never>?
    private var didDismiss = false
    private var automaticDismissal: Task<Void, Never>?
    private let reader = IOSReadAloud()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Task { await run() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        finishDismissal()
    }

    // MARK: - Pipeline
    private func run() async {
        present(.saving)
        guard let appGroup else {
            await finishWithFailure(ShareError.storageUnavailable)
            return
        }

        let slots: [ShareSlot]
        do {
            slots = try await shareSlots()
        } catch {
            await finishWithFailure(error)
            return
        }

        let attempted = slots.prefix(Self.maxClipsPerShare)
        var savedEntries: [IOSSavedInbox.Entry] = []
        var lastExcerpt = ""
        var failures: [(position: Int, error: Error)] = []
        for (index, slot) in attempted.enumerated() {
            let position = index + 1
            // A full queue fails every remaining clip the same way; do not read them to find out.
            if let blocked = failures.first(where: { ($0.error as? ShareError) == .captureQueueFull }) {
                failures.append((position, blocked.error))
                continue
            }
            do {
                let saved = try await save(slot, in: appGroup)
                lastExcerpt = saved.excerpt
                savedEntries.append(saved.entry)
            } catch {
                if !(error is ShareError) { Self.logFailure("Reading a shared item", error) }
                failures.append((position, error))
            }
        }
        let savedCount = savedEntries.count
        let notTried = slots.count > Self.maxClipsPerShare
            ? Array((Self.maxClipsPerShare + 1)...slots.count)
            : []

        if failures.isEmpty, notTried.isEmpty {
            IOSMotion.successFeedback()
            let excerpt = savedCount == 1 ? lastExcerpt : "\(savedCount) items"
            let outcome = ShareConfirmationView.Outcome.saved(excerpt: excerpt)
            let selectedText: String? = if slots.count == 1, case let .text(text)? = slots.first { text } else { nil }
            let onRead: (() -> Void)? = selectedText.map { text in
                { [weak self] in self?.readSelection(text) }
            }
            present(
                outcome,
                onUndo: { [weak self] in self?.undo(savedEntries, in: appGroup) },
                onDone: { [weak self] in self?.finishDismissal() },
                onRead: onRead
            )
            postAccessibilityAnnouncement(for: outcome)
            scheduleAutomaticDismissal()
            await waitForDismissal()
            extensionContext?.completeRequest(returningItems: nil)
        } else if savedCount == 0 {
            await finishWithFailure(failures.first?.error ?? ShareError.tooManyItems)
        } else {
            await finishPartially(
                saved: savedCount,
                total: slots.count,
                reason: skipSummary(failures: failures, notTried: notTried)
            )
        }
    }

    private func save(
        _ slot: ShareSlot,
        in appGroup: AppGroupContainer
    ) async throws -> (entry: IOSSavedInbox.Entry, excerpt: String) {
        switch slot {
        case let .text(text):
            return (try await enqueue(note: text, in: appGroup.savedInbox), excerpt(of: text))
        case let .address(address):
            return (try await enqueue(page: address, in: appGroup.savedInbox), address)
        case let .image(provider):
            let entry = try await enqueue(image: provider, in: appGroup.savedInbox)
            return (entry, entry.fileName ?? "Image")
        case let .file(provider):
            let entry = try await enqueue(file: provider, in: appGroup.savedInbox)
            return (entry, entry.fileName ?? "File")
        case let .unreadable(error):
            throw error
        }
    }

    private func finishWithFailure(_ error: Error) async {
        let outcome = ShareConfirmationView.Outcome.failed(reason: localizedReason(for: error))
        present(outcome, onDone: { [weak self] in self?.finishDismissal() })
        postAccessibilityAnnouncement(for: outcome)
        await waitForDismissal()
        extensionContext?.cancelRequest(withError: error)
    }

    private func finishPartially(saved: Int, total: Int, reason: String) async {
        let outcome = ShareConfirmationView.Outcome.partial(saved: saved, total: total, reason: reason)
        present(outcome, onDone: { [weak self] in self?.finishDismissal() })
        postAccessibilityAnnouncement(for: outcome)
        await waitForDismissal()
        extensionContext?.completeRequest(returningItems: nil)
    }

    /// Closes the sheet by itself unless VoiceOver is reading it, so Undo stays reachable for a few seconds.
    private func scheduleAutomaticDismissal() {
        guard !UIAccessibility.isVoiceOverRunning else { return }
        automaticDismissal = Task { [weak self] in
            try? await Task.sleep(for: Self.confirmationDuration)
            guard !Task.isCancelled else { return }
            self?.finishDismissal()
        }
    }

    /// Takes back what this share queued. The sheet stays only if something could not be removed.
    private func undo(_ entries: [IOSSavedInbox.Entry], in appGroup: AppGroupContainer) {
        automaticDismissal?.cancel()
        var removalFailed = false
        for entry in entries {
            do {
                // An entry that is gone has been imported into Saved already.
                if try !appGroup.savedInbox.remove(entry) { removalFailed = true }
            } catch {
                Self.logFailure("Undoing a share", error)
                removalFailed = true
            }
        }
        guard removalFailed else {
            finishDismissal()
            return
        }
        let outcome = ShareConfirmationView.Outcome.undoFailed
        present(outcome, onDone: { [weak self] in self?.finishDismissal() })
        postAccessibilityAnnouncement(for: outcome)
    }

    private func waitForDismissal() async {
        guard !didDismiss else { return }
        await withCheckedContinuation { dismissalContinuation = $0 }
    }

    private func finishDismissal() {
        reader.stop()
        didDismiss = true
        dismissalContinuation?.resume()
        dismissalContinuation = nil
    }

    private func readSelection(_ text: String) {
        automaticDismissal?.cancel()
        if reader.state == .speaking {
            reader.stop()
        } else {
            reader.play(ReaderText(text).sentences, from: 0) { _ in }
        }
    }

    private func skipSummary(failures: [(position: Int, error: Error)], notTried: [Int]) -> String {
        var counts: [String: Int] = [:]
        for failure in failures {
            let label = (failure.error as? ShareError)?.summaryLabel ?? "couldn't be read"
            counts[label, default: 0] += 1
        }
        if !notTried.isEmpty {
            counts["over the limit of \(Self.maxClipsPerShare)", default: 0] += notTried.count
        }
        let parts = counts.sorted { $0.key < $1.key }.map { label, count in
            "\(count) \(label)"
        }
        let queueFullCount = failures.filter { ($0.error as? ShareError) == .captureQueueFull }.count
        let summary = "Skipped: \(parts.joined(separator: ". "))."
        if queueFullCount > 0 {
            let noun = queueFullCount == 1 ? "item" : "items"
            return "\(summary) Open Yank, then share the skipped \(noun) again."
        }
        return summary
    }

    private func localizedReason(for error: Error) -> String? {
        if let shareError = error as? ShareError { return shareError.errorDescription }
        return (error as NSError).localizedDescription
    }

    private func postAccessibilityAnnouncement(for outcome: ShareConfirmationView.Outcome) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: outcome.accessibilityText)
    }

    // MARK: - Reading the shared items
    private func shareSlots() async throws -> [ShareSlot] {
        let items = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        var seenTexts: Set<Data> = []
        var slots: [ShareSlot] = []
        for item in items {
            for slot in await chooseSlots(for: item) {
                if let text = Self.textValue(of: slot) ?? Self.addressValue(of: slot) {
                    // Byte-for-byte, so two texts that only look alike are both kept.
                    guard seenTexts.insert(Data(text.utf8)).inserted else { continue }
                }
                slots.append(slot)
            }
        }
        guard !slots.isEmpty else { throw ShareError.unsupportedContent }
        return slots
    }

    /// Chooses one kind of content per shared item, a web URL before text before an image, so a page
    /// share that carries preview images saves the page address once. Text that is more than the
    /// URL itself (a selection from a web page) wins over the URL.
    private func chooseSlots(for item: NSExtensionItem) async -> [ShareSlot] {
        let providers = item.attachments ?? []
        let urlProviders = providers.filter(Self.isWebURL)
        let textProviders = providers.filter { !Self.isWebURL($0) && Self.textCarrier(of: $0) != nil }
        let imageProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }

        if !urlProviders.isEmpty, !textProviders.isEmpty {
            let urlSlots = addresses(await loadSlots(of: urlProviders, using: loadURLString))
            let textSlots = await loadSlots(of: textProviders, using: loadTextString)
            let urlStrings = urlSlots.compactMap(Self.addressValue)
            let hasTextBeyondURL = textSlots.compactMap(Self.textValue).contains { text in
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !urlStrings.contains { $0.utf8.elementsEqual(text.utf8) }
            }
            return hasTextBeyondURL ? textSlots : urlSlots
        }
        if !urlProviders.isEmpty { return addresses(await loadSlots(of: urlProviders, using: loadURLString)) }
        if !textProviders.isEmpty { return await loadSlots(of: textProviders, using: loadTextString) }
        if !imageProviders.isEmpty { return imageProviders.map(ShareSlot.image) }
        return providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.data.identifier) }
            .map(ShareSlot.file)
    }

    /// Slots read from a web address provider are addresses, not text.
    private func addresses(_ slots: [ShareSlot]) -> [ShareSlot] {
        slots.map { slot in
            if case let .text(text) = slot { .address(text) } else { slot }
        }
    }

    private func loadSlots(
        of providers: [NSItemProvider],
        using load: @MainActor (NSItemProvider) async throws -> String
    ) async -> [ShareSlot] {
        var slots: [ShareSlot] = []
        for provider in providers {
            do {
                slots.append(.text(try await load(provider)))
            } catch {
                if !(error is ShareError) { Self.logFailure("Reading shared text", error) }
                slots.append(.unreadable(error))
            }
        }
        return slots
    }

    private static func textValue(of slot: ShareSlot) -> String? {
        if case let .text(text) = slot { return text }
        return nil
    }

    private static func addressValue(of slot: ShareSlot) -> String? {
        if case let .address(address) = slot { return address }
        return nil
    }

    private static func isWebURL(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.url.identifier)
            && !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }

    private enum TextCarrier {
        case plainText(identifier: String)
        case richText(identifier: String)
    }

    private static func textCarrier(of provider: NSItemProvider) -> TextCarrier? {
        let types = provider.registeredTypeIdentifiers.compactMap { identifier in
            UTType(identifier).map { (identifier, $0) }
        }
        if let plain = types.first(where: { $0.1.conforms(to: .plainText) }) {
            return .plainText(identifier: plain.0)
        }
        if let rich = types.first(where: { $0.1.conforms(to: .rtf) }) {
            return .richText(identifier: rich.0)
        }
        return nil
    }

    private func loadURLString(from provider: NSItemProvider) async throws -> String {
        try await provider.loadText(forTypeIdentifier: UTType.url.identifier)
    }

    private func loadTextString(from provider: NSItemProvider) async throws -> String {
        switch Self.textCarrier(of: provider) {
        case let .plainText(identifier)?:
            return try await provider.loadText(forTypeIdentifier: identifier)
        case let .richText(identifier)?:
            return try await provider.loadRichTextString(forTypeIdentifier: identifier)
        case nil:
            throw ShareError.unsupportedContent
        }
    }

    private func loadImagePNG(from provider: NSItemProvider) async throws -> Data {
        if let fileURL = try await provider.loadTemporaryImageFileRepresentation(
            forTypeIdentifier: UTType.image.identifier
        ) {
            defer { Self.removeTemporaryImageFile(at: fileURL) }
            return try await Self.downsampledPNGFromFile(at: fileURL)
        }

        let source = try await provider.loadImageSource(forTypeIdentifier: UTType.image.identifier)
        switch source {
        case let .temporaryFile(fileURL):
            defer { Self.removeTemporaryImageFile(at: fileURL) }
            return try await Self.downsampledPNGFromFile(at: fileURL)
        case let .encodedData(data):
            guard ShareImageImportPolicy.acceptsInMemoryPayload(byteCount: data.count) else {
                throw ShareError.imageTooLarge
            }
            return try await Self.downsampledPNGFromData(data)
        case let .downsampledPNG(pngData):
            return try Self.validatedPNGData(pngData)
        }
    }

    private nonisolated static func downsampledPNGFromFile(at url: URL) async throws -> Data {
        let pngData = await Task.detached(priority: .userInitiated) {
            PNGDownsampler.png(fromFileAt: url, maxPixel: ShareImageImportPolicy.maxDownsampledPixel)
        }.value
        return try Self.validatedPNGData(pngData)
    }

    private nonisolated static func downsampledPNGFromData(_ data: Data) async throws -> Data {
        let pngData = await Task.detached(priority: .userInitiated) {
            PNGDownsampler.png(from: data, maxPixel: ShareImageImportPolicy.maxDownsampledPixel)
        }.value
        return try Self.validatedPNGData(pngData)
    }

    fileprivate nonisolated static func downsampledPNG(from image: UIImage, maxPixel: Int) -> Data? {
        let pixelSize = Self.pixelSize(of: image)
        guard pixelSize.width > 0, pixelSize.height > 0 else { return nil }

        let longestEdge = max(pixelSize.width, pixelSize.height)
        let scale = min(1, CGFloat(maxPixel) / longestEdge)
        let targetSize = CGSize(
            width: max(1, (pixelSize.width * scale).rounded()),
            height: max(1, (pixelSize.height * scale).rounded())
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: targetSize, format: format).pngData { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    private nonisolated static func pixelSize(of image: UIImage) -> CGSize {
        if let cgImage = image.cgImage {
            return CGSize(width: cgImage.width, height: cgImage.height)
        }
        if let ciImage = image.ciImage {
            return ciImage.extent.size
        }
        let scale = max(image.scale, 1)
        return CGSize(width: image.size.width * scale, height: image.size.height * scale)
    }

    fileprivate nonisolated static func validatedPNGData(_ data: Data?) throws -> Data {
        guard let data else { throw ShareError.malformedItem }
        guard ShareImageImportPolicy.acceptsInMemoryPayload(byteCount: data.count) else {
            throw ShareError.imageTooLarge
        }
        return data
    }

    private nonisolated static func removeTemporaryImageFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func excerpt(of text: String) -> String {
        ClipboardItem.text(text).excerpt
    }

    private func present(
        _ outcome: ShareConfirmationView.Outcome,
        onUndo: (() -> Void)? = nil,
        onDone: (() -> Void)? = nil,
        onRead: (() -> Void)? = nil
    ) {
        if let previous = hostingController {
            previous.willMove(toParent: nil)
            previous.view.removeFromSuperview()
            previous.removeFromParent()
        }
        let host = UIHostingController(rootView: ShareConfirmationView(
            outcome: outcome, onUndo: onUndo, onDone: onDone, reader: reader, onRead: onRead
        ))
        hostingController = host
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }

    /// Writes the error domain and code only, never the shared content or a file name.
    fileprivate nonisolated static func logFailure(_ context: String, _ error: Error) {
        let nsError = error as NSError
        log.error(
            "\(context, privacy: .public) failed. domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public)"
        )
    }
}

private extension ShareViewController {
    func enqueue(note text: String, in inbox: IOSSavedInbox) async throws -> IOSSavedInbox.Entry {
        do {
            return try await Task.detached(priority: .userInitiated) {
                try inbox.enqueue(note: text)
            }.value
        } catch IOSSavedInbox.Error.full {
            throw ShareError.captureQueueFull
        } catch IOSSavedInbox.Error.emptyNote {
            throw ShareError.emptyText
        } catch IOSSavedInbox.Error.noteTooLarge {
            throw ShareError.textTooLarge
        } catch {
            Self.logFailure("Queueing a shared note", error)
            throw ShareError.storageUnavailable
        }
    }

    func enqueue(page address: String, in inbox: IOSSavedInbox) async throws -> IOSSavedInbox.Entry {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            return try await Task.detached(priority: .userInitiated) {
                try inbox.enqueue(page: trimmed)
            }.value
        } catch IOSSavedInbox.Error.full {
            throw ShareError.captureQueueFull
        } catch IOSSavedInbox.Error.invalidAddress {
            throw ShareError.malformedItem
        } catch {
            Self.logFailure("Queueing a shared page", error)
            throw ShareError.storageUnavailable
        }
    }

    func enqueue(file provider: NSItemProvider, in inbox: IOSSavedInbox) async throws -> IOSSavedInbox.Entry {
        do {
            return try await provider.queueFile(in: inbox)
        } catch IOSSavedInbox.Error.full {
            throw ShareError.captureQueueFull
        } catch IOSSavedInbox.Error.fileTooLarge {
            throw ShareError.fileTooLarge
        } catch let error as ShareError {
            throw error
        } catch {
            Self.logFailure("Queueing a shared file", error)
            throw ShareError.fileWriteFailed
        }
    }

    /// An image is kept as the file it came from. One that has no file behind it, made in memory, is kept as a PNG.
    func enqueue(image provider: NSItemProvider, in inbox: IOSSavedInbox) async throws -> IOSSavedInbox.Entry {
        do {
            return try await provider.queueFile(in: inbox)
        } catch IOSSavedInbox.Error.full {
            throw ShareError.captureQueueFull
        } catch IOSSavedInbox.Error.fileTooLarge {
            throw ShareError.fileTooLarge
        } catch {
            Self.logFailure("Reading a shared image as a file", error)
        }
        let png = try await loadImagePNG(from: provider)
        do {
            return try await Task.detached(priority: .userInitiated) {
                try inbox.enqueue(fileName: "Image.png", mimeType: "image/png") { try png.write(to: $0) }
            }.value
        } catch IOSSavedInbox.Error.full {
            throw ShareError.captureQueueFull
        } catch {
            Self.logFailure("Queueing a shared image", error)
            throw ShareError.imageWriteFailed
        }
    }
}

private enum ProviderImageSource: Sendable {
    case temporaryFile(URL)
    case encodedData(Data)
    case downsampledPNG(Data)
}

private extension NSItemProvider {
    /// Reads a text, web URL or UTF-8 data item. A file URL is refused: its contents are not shared.
    @MainActor func loadText(forTypeIdentifier identifier: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            loadItem(forTypeIdentifier: identifier, options: nil) { value, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                switch value {
                case let text as String:
                    continuation.resume(returning: text)
                case let attributed as NSAttributedString:
                    continuation.resume(returning: attributed.string)
                case let data as Data:
                    if let text = String(data: data, encoding: .utf8) {
                        continuation.resume(returning: text)
                    } else {
                        continuation.resume(throwing: ShareViewController.ShareError.malformedItem)
                    }
                case let url as URL:
                    if url.isFileURL {
                        continuation.resume(throwing: ShareViewController.ShareError.fileNotSupported)
                    } else {
                        continuation.resume(returning: url.absoluteString)
                    }
                default:
                    continuation.resume(throwing: ShareViewController.ShareError.malformedItem)
                }
            }
        }
    }

    /// Copies the shared file into the Saved inbox while the system still keeps it.
    @MainActor func queueFile(in inbox: IOSSavedInbox) async throws -> IOSSavedInbox.Entry {
        try await withCheckedThrowingContinuation { continuation in
            _ = loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { url, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let url else {
                    continuation.resume(throwing: ShareViewController.ShareError.malformedItem)
                    return
                }
                do {
                    let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? ""
                    let entry = try inbox.enqueue(fileName: url.lastPathComponent, mimeType: type) { payload in
                        try FileManager.default.copyItem(at: url, to: payload)
                    }
                    continuation.resume(returning: entry)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @MainActor func loadRichTextString(forTypeIdentifier identifier: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            _ = loadDataRepresentation(forTypeIdentifier: identifier) { data, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let data else {
                    continuation.resume(throwing: ShareViewController.ShareError.malformedItem)
                    return
                }
                guard data.count <= SyncBlobKind.text.maximumBytes else {
                    continuation.resume(throwing: ShareViewController.ShareError.textTooLarge)
                    return
                }
                do {
                    let attributed = try NSAttributedString(
                        data: data,
                        options: [.documentType: NSAttributedString.DocumentType.rtf],
                        documentAttributes: nil
                    )
                    continuation.resume(returning: attributed.string)
                } catch {
                    continuation.resume(throwing: ShareViewController.ShareError.malformedItem)
                }
            }
        }
    }

    @MainActor func loadTemporaryImageFileRepresentation(forTypeIdentifier identifier: String) async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                do {
                    continuation.resume(returning: try Self.copyTemporaryImageFile(at: url))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @MainActor func loadImageSource(forTypeIdentifier identifier: String) async throws -> ProviderImageSource {
        try await withCheckedThrowingContinuation { continuation in
            loadItem(forTypeIdentifier: identifier, options: nil) { value, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                switch value {
                case let url as URL:
                    guard url.isFileURL else {
                        continuation.resume(throwing: ShareViewController.ShareError.malformedItem)
                        return
                    }
                    do {
                        continuation.resume(
                            returning: .temporaryFile(try Self.copyTemporaryImageFile(at: url))
                        )
                    } catch {
                        continuation.resume(throwing: error)
                    }
                case let data as Data:
                    continuation.resume(returning: .encodedData(data))
                case let image as UIImage:
                    guard let data = ShareViewController.downsampledPNG(
                        from: image,
                        maxPixel: ShareImageImportPolicy.maxDownsampledPixel
                    ) else {
                        continuation.resume(throwing: ShareViewController.ShareError.malformedItem)
                        return
                    }
                    continuation.resume(returning: .downsampledPNG(data))
                default:
                    continuation.resume(throwing: ShareViewController.ShareError.malformedItem)
                }
            }
        }
    }

    private nonisolated static func copyTemporaryImageFile(at url: URL) throws -> URL {
        do {
            try ShareImageImportPolicy.validateEncodedSourceFile(at: url)
        } catch ShareImageImportPolicy.SourceFileError.tooLarge {
            throw ShareViewController.ShareError.imageTooLarge
        } catch {
            throw ShareViewController.ShareError.malformedItem
        }

        let pathExtension = url.pathExtension.isEmpty ? "image" : url.pathExtension
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("yank-share-\(UUID().uuidString)", isDirectory: false)
            .appendingPathExtension(pathExtension)
        try FileManager.default.copyItem(at: url, to: destination)
        return destination
    }
}
