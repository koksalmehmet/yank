// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// One on-device enrichment pass over a clip's text. Enrichment produces topic tags only.
/// `title` is kept for source compatibility with the 1.0 API. Yank ignores it.
public struct ClipEnrichment: Sendable, Equatable {
    /// Suggested topic tags.
    public var tags: [String]
    /// Legacy title field kept for source compatibility; Yank ignores it.
    public var title: String?
    /// Creates an enrichment result.
    public init(tags: [String] = [], title: String? = nil) {
        self.tags = tags
        self.title = title
    }
}

/// Produces on-device suggestions for a clip's text. Implemented by the Foundation Models
/// enricher on macOS 26+; the protocol stays here (no framework import) so the pipeline and
/// tests don't depend on a platform-only framework.
public protocol ClipEnricher: Sendable {
    /// Returns the suggestions for `text`.
    func enrich(_ text: String) async -> ClipEnrichment
}

/// Pure gating policy for background enrichment, extracted so the privacy/correctness rules
/// (opt-in, text-only, skip-truncated, skip-already-enriched, length thresholds) are tested
/// headlessly rather than living inside the `@MainActor` service wiring.
public enum ClipEnrichmentPolicy {
    /// Shortest text worth tagging at all.
    public static let minTextLength = 6
    /// Legacy 1.0 title threshold kept for source compatibility. Yank does not call it.
    public static let titleMinLength = 200

    /// Whether a freshly captured clip should be enriched now.
    public static func shouldEnrich(_ item: ClipboardItem, enabled: Bool) -> Bool {
        enabled
            && item.type == .text
            && !item.isTruncated
            && item.aiEnrichedAt == nil
            && (item.textContent?.count ?? 0) >= minTextLength
    }

    /// Legacy 1.0 title policy kept for source compatibility. Yank does not call it.
    public static func shouldGenerateTitle(textCount: Int) -> Bool {
        textCount >= titleMinLength
    }
}

/// Pure cleanup for raw tag output: normalise to the tag idiom, drop noise and anything the
/// user already tagged, dedupe, and cap. Shared by the enricher and tested headlessly.
public enum AITagCleaner {
    /// Normalises `raw` into tags, skipping those under two characters, already in `existing` or repeated, and returns at most `limit`.
    public static func clean(_ raw: [String], existing: [String] = [], limit: Int = 3) -> [String] {
        let taken = Set(existing.map { $0.lowercased() })
        var seen = Set<String>()
        var out: [String] = []
        for candidate in raw {
            let tag = TagNormalization.normalize(candidate)
            guard tag.count >= 2, !taken.contains(tag), seen.insert(tag).inserted else { continue }
            out.append(tag)
            if out.count == limit { break }
        }
        return out
    }
}

/// Legacy 1.0 title cleanup kept for source compatibility. Yank does not call it.
public enum AITitleCleaner {
    /// Legacy title cleanup: collapses `raw` to one line capped at `limit` characters, or returns nil when it is missing or under four characters.
    public static func clean(_ raw: String?, limit: Int = 80) -> String? {
        guard let raw else { return nil }
        let oneLine = raw
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard oneLine.count >= 4 else { return nil }
        return String(oneLine.prefix(limit))
    }
}
