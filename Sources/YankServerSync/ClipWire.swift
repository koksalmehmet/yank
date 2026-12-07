// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

struct ClipWire: Codable {
    var deletedAt: ItemTime?
    var clip: LiveClip?

    private enum CodingKeys: String, CodingKey, CaseIterable { case deletedAt, clip }

    init(_ item: ClipboardItem, source: ClipSourceStore.Entry?) throws(SyncError) {
        if let deletedAt = item.deletedAt {
            self.deletedAt = try ItemTime(deletedAt)
        } else {
            clip = try LiveClip(item, source: source)
        }
    }

    var newestChange: ItemTime? {
        deletedAt ?? clip?.newestChange
    }

    func versions() throws(SyncError) -> [String: FieldVersion] {
        if let deletedAt { return ["deletedAt": try FieldVersion(deletedAt, at: deletedAt)] }
        guard let clip else { throw .invalidRecord }
        return try clip.versions()
    }

    func item(id: UUID, references: [ClipFile: SyncBlobReference]) throws(SyncError) -> ClipboardItem {
        if let deletedAt {
            guard clip == nil else { throw .invalidRecord }
            return Self.tombstone(id, at: deletedAt.date)
        }
        guard let clip else { throw .invalidRecord }
        return clip.item(id: id, references: references)
    }

    static func tombstone(_ id: UUID, at date: Date) -> ClipboardItem {
        ClipboardItem(id: id, type: .text, timestamp: date, modifiedAt: date, deletedAt: date)
    }

    static func extras(in json: Data) throws(SyncError) -> ItemObject {
        var object = try decodeItem(ItemObject.self, json)
        if case .object(let clip) = object["clip"] {
            object["clip"] = .object(clip.unknown(excluding: LiveClip.keys, nested: LiveClip.nestedKeys))
        }
        object.removeValue(forKey: "deletedAt")
        if object["clip"] == .object([:]) { object.removeValue(forKey: "clip") }
        return object
    }
}

struct LiveClip: Codable {
    let type: ClipboardItemType
    var timestamp: ItemTime
    let sourceApp: String?
    let textContent: String?
    let hasTextFile: Bool
    let hasImageFile: Bool
    let hasRichFile: Bool
    let hasRichContent: Bool
    var isPinned: Bool
    var isBookmarked: Bool
    var tags: [String]
    let ocrText: String?
    let isTruncated: Bool
    let originalSizeBytes: Int?
    let searchIndex: String?
    var aiTags: [String]
    var aiTitle: String?
    var aiEnrichedAt: ItemTime?
    var modifiedAt: ItemTime
    let deviceOrigin: String
    let deviceName: String?
    var annotationClocks: Clocks?
    var source: Source?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case type, timestamp, sourceApp, textContent, hasTextFile, hasImageFile, hasRichFile, hasRichContent
        case isPinned, isBookmarked, tags, ocrText, isTruncated, originalSizeBytes, searchIndex
        case aiTags, aiTitle, aiEnrichedAt, modifiedAt, deviceOrigin, deviceName, annotationClocks, source
    }

    static let keys = Set(CodingKeys.allCases.map(\.rawValue))
    static let nestedKeys = ["annotationClocks": Clocks.keys, "source": Source.keys]

    struct Clocks: Codable {
        var pinnedAt: ItemTime
        var bookmarkedAt: ItemTime
        var tagsAt: ItemTime

        private enum CodingKeys: String, CodingKey, CaseIterable { case pinnedAt, bookmarkedAt, tagsAt }
        static let keys = Set(CodingKeys.allCases.map(\.rawValue))
    }

    struct Source: Codable {
        let address: ClipSource?
        let changedAt: ItemTime

        private enum CodingKeys: String, CodingKey, CaseIterable { case address, changedAt }
        static let keys = Set(CodingKeys.allCases.map(\.rawValue))

        var local: ClipSourceStore.Entry { .init(source: address, changedAt: changedAt.date) }
    }

    init(_ item: ClipboardItem, source: ClipSourceStore.Entry?) throws(SyncError) {
        let references = try ClipFile.references(item)
        type = item.type
        timestamp = try ItemTime(item.timestamp)
        sourceApp = item.sourceApp
        textContent = item.textContent
        hasTextFile = references[.text] != nil
        hasImageFile = references[.image] != nil
        hasRichFile = references[.rich] != nil
        hasRichContent = item.hasRichContent
        isPinned = item.isPinned
        isBookmarked = item.isBookmarked
        tags = item.tags
        ocrText = item.ocrText
        isTruncated = item.isTruncated
        originalSizeBytes = item.originalSizeBytes
        searchIndex = item.searchIndex
        aiTags = item.aiTags
        aiTitle = item.aiTitle
        aiEnrichedAt = try item.aiEnrichedAt.map { date throws(SyncError) in try ItemTime(date) }
        modifiedAt = try ItemTime(item.modifiedAt)
        deviceOrigin = item.deviceOrigin
        deviceName = item.deviceName
        if let clocks = item.annotationClocks {
            annotationClocks = try Clocks(pinnedAt: ItemTime(clocks.pinnedAt),
                                          bookmarkedAt: ItemTime(clocks.bookmarkedAt),
                                          tagsAt: ItemTime(clocks.tagsAt))
        }
        if let source { self.source = try Source(address: source.source, changedAt: ItemTime(source.changedAt)) }
    }

    var files: Set<ClipFile> {
        var files: Set<ClipFile> = []
        if hasTextFile { files.insert(.text) }
        if hasImageFile { files.insert(.image) }
        if hasRichFile { files.insert(.rich) }
        return files
    }

    var newestChange: ItemTime {
        [timestamp, aiEnrichedAt, annotationClocks?.pinnedAt, annotationClocks?.bookmarkedAt,
         annotationClocks?.tagsAt, source?.changedAt].compactMap { $0 }.reduce(modifiedAt, max)
    }

    var effectiveClocks: Clocks {
        annotationClocks ?? Clocks(pinnedAt: modifiedAt, bookmarkedAt: modifiedAt, tagsAt: modifiedAt)
    }

    func item(id: UUID, references: [ClipFile: SyncBlobReference]) -> ClipboardItem {
        ClipboardItem(
            id: id, type: type, timestamp: timestamp.date, sourceApp: sourceApp, textContent: textContent,
            textFilename: references[.text]?.filename, imageFilename: references[.image]?.filename,
            richFilename: references[.rich]?.filename, hasRichContent: hasRichContent, isPinned: isPinned,
            isBookmarked: isBookmarked, tags: tags, ocrText: ocrText, isTruncated: isTruncated,
            originalSizeBytes: originalSizeBytes, searchIndex: searchIndex, aiTags: aiTags, aiTitle: aiTitle,
            aiEnrichedAt: aiEnrichedAt?.date, modifiedAt: modifiedAt.date, deviceOrigin: deviceOrigin,
            annotationClocks: annotationClocks.map {
                AnnotationClocks(pinnedAt: $0.pinnedAt.date, bookmarkedAt: $0.bookmarkedAt.date, tagsAt: $0.tagsAt.date)
            },
            deviceName: deviceName
        )
    }

    func versions() throws(SyncError) -> [String: FieldVersion] {
        let clocks = effectiveClocks
        let capture: ItemObject = [
            "type": .string(type.rawValue), "sourceApp": sourceApp.map(ItemJSON.string) ?? .null,
            "textContent": textContent.map(ItemJSON.string) ?? .null, "hasTextFile": .boolean(hasTextFile),
            "hasImageFile": .boolean(hasImageFile), "hasRichFile": .boolean(hasRichFile),
            "hasRichContent": .boolean(hasRichContent), "ocrText": ocrText.map(ItemJSON.string) ?? .null,
            "isTruncated": .boolean(isTruncated), "originalSizeBytes": originalSizeBytes.map { .integer(Int64($0)) } ?? .null,
            "searchIndex": searchIndex.map(ItemJSON.string) ?? .null, "deviceOrigin": .string(deviceOrigin),
            "deviceName": deviceName.map(ItemJSON.string) ?? .null
        ]
        var result = try ["capture": FieldVersion(capture, at: modifiedAt),
                          "timestamp": FieldVersion(timestamp, at: timestamp),
                          "pin": FieldVersion(isPinned, at: clocks.pinnedAt),
                          "bookmark": FieldVersion(isBookmarked, at: clocks.bookmarkedAt),
                          "tags": FieldVersion(tags, at: clocks.tagsAt)]
        if let aiEnrichedAt {
            let enrichment: ItemObject = ["title": aiTitle.map(ItemJSON.string) ?? .null,
                                          "tags": .array(aiTags.map(ItemJSON.string))]
            result["enrichment"] = try FieldVersion(enrichment, at: aiEnrichedAt)
        }
        if let source { result["source"] = try FieldVersion(source.address, at: source.changedAt) }
        return result
    }
}
