// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum IOSLauncherLibraryReader {
    static let keyboardMaxBytes = 512 * 1_024

    static func load(from directory: URL, maxBytes: Int? = nil) throws -> LauncherLibrary? {
        let url = directory.appendingPathComponent("library.json")
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if let maxBytes,
               let size = (attributes[.size] as? NSNumber)?.int64Value,
               size > Int64(maxBytes) {
                throw CocoaError(.fileReadTooLarge)
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        let data: Data
        if let maxBytes {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let readLimit = maxBytes + 1
            var buffer = Data()
            while buffer.count < readLimit {
                let chunk = try handle.read(upToCount: readLimit - buffer.count) ?? Data()
                if chunk.isEmpty { break }
                buffer.append(chunk)
            }
            guard buffer.count <= maxBytes else {
                throw CocoaError(.fileReadTooLarge)
            }
            data = buffer
        } else {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        }
        return try JSONDecoder().decode(LauncherLibrary.self, from: data)
    }
}

/// One row of the Saved list: a snippet, a quicklink, or a clip the user pinned or bookmarked.
/// A view over today's three stores until Saved has its own record.
struct SavedEntry: Identifiable, Equatable {
    enum Source: Equatable {
        case snippet
        case quicklink
        case clip
    }

    let id: UUID
    let source: Source
    let name: String
    let keyword: String?

    var isLink: Bool { source == .quicklink }

    /// Snippets and quicklinks in the order they were made, then kept clips, newest first.
    static func entries(library: LauncherLibrary?, clips: [ClipboardItem]) -> [SavedEntry] {
        var made: [(createdAt: Date, entry: SavedEntry)] = []
        for snippet in library?.snippets ?? [] {
            made.append((snippet.createdAt, SavedEntry(
                id: snippet.id, source: .snippet, name: snippet.name, keyword: snippet.keyword)))
        }
        for link in library?.quicklinks ?? [] {
            made.append((link.createdAt, SavedEntry(
                id: link.id, source: .quicklink, name: link.name, keyword: nil)))
        }
        let kept = clips.filter { $0.isPinned || $0.isBookmarked }
            .sorted { $0.timestamp > $1.timestamp }
            .map { SavedEntry(id: $0.id, source: .clip, name: $0.excerpt, keyword: nil) }
        return made.sorted { $0.createdAt < $1.createdAt }.map(\.entry) + kept
    }
}
