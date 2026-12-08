// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Moves pinned, bookmarked and tagged clips into Saved. Every device can run it on its own and
/// reaches the same records: a Saved item keeps the clip's identifier, and its field times come
/// from the clip rather than from the time of the run, so a copy made elsewhere merges into it
/// and an edit or a delete made afterwards always wins over the migrated values.
public enum SavedMigration {
    /// The longest text that becomes a Saved item. Longer clips stay protected clips.
    public static let maximumContentBytes = 64 * 1024
    /// The longest name taken from a clip's first line.
    public static let maximumNameLength = 60

    public struct Outcome: Equatable, Sendable {
        /// The library with the new Saved items added.
        public var library: LauncherLibrary
        /// The clips that were saved, now without pin, bookmark and tags. Store these in place of the originals.
        public var releasedClips: [ClipboardItem]
        /// Protected clips that cannot become Saved, such as images and long or file-backed text.
        /// They keep their pin, bookmark and tags and stay out of retention.
        public var keptClips: [UUID]
    }

    public static func migrate(clips: [ClipboardItem], library: LauncherLibrary, now: Date) -> Outcome {
        var snippets = library.allSnippets
        var known = Set(snippets.map(\.id))
        var released: [ClipboardItem] = []
        var kept: [UUID] = []
        for clip in clips where clip.deletedAt == nil && clip.isProtected {
            guard let text = migratableText(clip) else {
                kept.append(clip.id)
                continue
            }
            if known.insert(clip.id).inserted {
                snippets.append(snippet(from: clip, text: text))
            }
            released.append(release(clip, now: now))
        }
        return Outcome(
            library: LauncherLibrary(allSnippets: snippets, allQuicklinks: library.allQuicklinks),
            releasedClips: released,
            keptClips: kept
        )
    }

    private static func migratableText(_ clip: ClipboardItem) -> String? {
        guard clip.type == .text, clip.textFilename == nil, let text = clip.textContent,
              !text.allSatisfy(\.isWhitespace), text.utf8.count <= maximumContentBytes
        else { return nil }
        return text
    }

    private static func snippet(from clip: ClipboardItem, text: String) -> LauncherSnippet {
        let stamp = clip.annotationClocks.map { max($0.pinnedAt, $0.bookmarkedAt, $0.tagsAt) } ?? clip.modifiedAt
        return LauncherSnippet(
            id: clip.id,
            createdAt: clip.timestamp,
            nameField: .init(value: name(for: clip, text: text), changedAt: stamp),
            keywordField: .init(value: nil, changedAt: stamp),
            textField: .init(value: text, changedAt: stamp),
            groupField: .init(value: SavedItem.normalizedGroup(clip.tags.first), changedAt: stamp),
            deletion: .init(value: false, changedAt: stamp)
        )
    }

    private static func name(for clip: ClipboardItem, text: String) -> String {
        let title = clip.aiTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let firstLine = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        let name = title.isEmpty ? firstLine : title
        return name.scalarCount > maximumNameLength ? name.prefix(scalars: maximumNameLength - 1) + "…" : name
    }

    private static func release(_ clip: ClipboardItem, now: Date) -> ClipboardItem {
        var released = clip
        released.isPinned = false
        released.isBookmarked = false
        released.tags = []
        released.annotationClocks = AnnotationClocks(pinnedAt: now, bookmarkedAt: now, tagsAt: now)
        released.modifiedAt = max(clip.modifiedAt, now)
        return released
    }
}
