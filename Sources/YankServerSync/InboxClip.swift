// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

struct InboxClipMaker: SyncInboxClipMaking {
    private static let pageTextName = "page.txt"
    private static let maxTitleBytes = 256

    /// Where the Saved items this device holds are read, so a page or note that is already saved is not saved twice.
    private let saved: SavedCollectionAdapter?

    init(saved: SavedCollectionAdapter? = nil) {
        self.saved = saved
    }

    func makeClip(_ item: SyncInboxText) async throws(SyncError) -> SyncInboxClip {
        let clips = try await makeClips(item)
        guard let first = clips.first else { throw .invalidPayload }
        return first
    }

    func makeClips(_ item: SyncInboxText) async throws(SyncError) -> [SyncInboxClip] {
        let when = item.receivedAt
        let source = sourceLabel(for: item)
        if let save = item.save { return try await makeSaved(item, as: save).map { [$0] } ?? [] }
        if item.kind != "email" {
            return [try makeTextClip(id: item.id, text: item.text, source: source, when: when)]
        }

        var clips: [SyncInboxClip] = []
        var otherAttachmentNotes: [String] = []
        var attachmentClips: [SyncInboxClip] = []

        for (index, attachment) in item.attachments.enumerated() {
            let clipID = try YankSync.inboxAttachmentID(itemID: item.id, index: index)
            let mime = attachment.mime.lowercased()
            if mime.hasPrefix("image/") {
                let ext = Self.imageExtension(for: mime, fallbackName: attachment.name)
                let uuid = try UUID(syncBytes: clipID)
                let clip = ClipboardItem(
                    id: uuid, type: .image, timestamp: when, sourceApp: source,
                    imageFilename: UUID().uuidString + ext, modifiedAt: when, deviceOrigin: ""
                )
                attachmentClips.append(SyncInboxClip(
                    id: clipID,
                    item: try encodeItem(ClipWire(clip, source: nil)),
                    textFile: nil,
                    imageFile: attachment.data
                ))
            } else if (mime.hasPrefix("text/") || mime == "application/json"),
                      let text = String(data: attachment.data, encoding: .utf8),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                attachmentClips.append(try makeTextClip(id: clipID, text: text, source: source, when: when))
            } else {
                otherAttachmentNotes.append("[Attachment: \(attachment.name) (\(attachment.mime))]")
            }
        }

        var sections: [String] = []
        if let subject = item.title?.trimmingCharacters(in: .whitespacesAndNewlines), !subject.isEmpty {
            sections.append(subject)
        }
        let body = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty {
            sections.append(body)
        }
        if !otherAttachmentNotes.isEmpty {
            sections.append(otherAttachmentNotes.joined(separator: "\n"))
        }

        if !sections.isEmpty {
            clips.append(try makeTextClip(id: item.id, text: sections.joined(separator: "\n\n"), source: source, when: when))
            clips.append(contentsOf: attachmentClips)
        } else if !attachmentClips.isEmpty {
            clips.append(contentsOf: attachmentClips)
        } else {
            throw .invalidPayload
        }
        return clips
    }

    /// A page or a note the browser extension saved, or nil when this device already has it: a page whose address
    /// is saved, or a note with the same text as a live note. A page carries its readable text as one `page.txt`
    /// attachment, kept only when it fits what a Saved page holds. Text and titles are cut by UTF-8 bytes.
    private func makeSaved(_ item: SyncInboxText, as save: String) async throws(SyncError) -> SyncInboxClip? {
        let uuid = try UUID(syncBytes: item.id)
        let existing = await saved?.liveRecords() ?? []
        let record: SavedRecord
        var textFile: Data?
        if save == "page" {
            let address = item.text.lowercased()
            guard address.hasPrefix("https://") || address.hasPrefix("http://") else { throw .invalidPayload }
            if existing.contains(where: { $0.kind == .page && $0.address == item.text }) { return nil }
            let attachment = item.attachments.first { $0.name == Self.pageTextName }
            if let data = attachment?.data, data.count <= SavedRecord.maxPageTextBytes { textFile = data }
            record = SavedRecord.page(id: uuid, address: item.text,
                                      title: Self.cut(item.title ?? "", toBytes: Self.maxTitleBytes),
                                      hasText: textFile != nil, now: item.receivedAt)
        } else {
            let text = Self.cut(item.text, toBytes: SavedRecord.maxNoteBytes)
            if existing.contains(where: { $0.kind == .note && $0.text == text }) { return nil }
            record = SavedRecord.note(id: uuid, text: text, now: item.receivedAt)
        }
        let json = try encodeItem(SavedCollectionAdapter.object(record))
        return SyncInboxClip(id: item.id, item: json, textFile: textFile, collection: .saved)
    }

    /// `text` cut to at most `limit` UTF-8 bytes, at a character boundary.
    private static func cut(_ text: String, toBytes limit: Int) -> String {
        var used = 0
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            used += UTF8.width(scalar)
            if used > limit { break }
            kept.append(scalar)
        }
        return String(kept)
    }

    private func sourceLabel(for item: SyncInboxText) -> String {
        if item.kind == "email" {
            if let sender = item.sender?.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty {
                return "From email · \(sender)"
            }
            return "From email"
        }
        if item.kind == "webhook" || item.kind == "agent" {
            return "From \(item.kind) · \(item.source)"
        }
        return "From \(item.source)"
    }

    private func makeTextClip(id: Data, text: String, source: String, when: Date) throws(SyncError) -> SyncInboxClip {
        let uuid = try UUID(syncBytes: id)
        let plan = TextCapturePlan.make(for: text)
        let clip: ClipboardItem
        let textFile: Data?
        switch plan.storage {
        case .inline(let value):
            clip = ClipboardItem(id: uuid, type: .text, timestamp: when, sourceApp: source, textContent: value,
                                 modifiedAt: when, deviceOrigin: "")
            textFile = nil
        case .fileBacked(let preview, let fullText, let originalSizeBytes, let searchIndex):
            clip = ClipboardItem(id: uuid, type: .text, timestamp: when, sourceApp: source, textContent: preview,
                                 textFilename: UUID().uuidString + ".txt", originalSizeBytes: originalSizeBytes,
                                 searchIndex: searchIndex, modifiedAt: when, deviceOrigin: "")
            textFile = Data(fullText.utf8)
        case .truncated(let preview, let originalSizeBytes):
            clip = ClipboardItem(id: uuid, type: .text, timestamp: when, sourceApp: source, textContent: preview,
                                 isTruncated: true, originalSizeBytes: originalSizeBytes, modifiedAt: when,
                                 deviceOrigin: "")
            textFile = nil
        }
        return SyncInboxClip(id: id, item: try encodeItem(ClipWire(clip, source: nil)), textFile: textFile)
    }

    private static func imageExtension(for mime: String, fallbackName: String) -> String {
        switch mime {
        case "image/png": ".png"
        case "image/jpeg", "image/jpg": ".jpg"
        case "image/gif": ".gif"
        case "image/webp": ".webp"
        default:
            if let dot = fallbackName.lastIndex(of: "."), fallbackName.distance(from: dot, to: fallbackName.endIndex) <= 5 {
                String(fallbackName[dot...]).lowercased()
            } else {
                ".png"
            }
        }
    }
}
