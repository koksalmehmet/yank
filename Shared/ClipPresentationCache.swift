// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import SwiftUI

final class ClipPresentation: @unchecked Sendable {
    // The cached value is Sendable because its properties are immutable.
    let kind: ClipKind
    let excerpt: String

    init(kind: ClipKind, excerpt: String) {
        self.kind = kind
        self.excerpt = excerpt
    }
}

/// The clip ID identifies immutable content, and NSCache provides thread-safe eviction.
private final class ClipPresentationCacheStorage: @unchecked Sendable {
    private let cache: NSCache<NSUUID, ClipPresentation>

    init() {
        let cache = NSCache<NSUUID, ClipPresentation>()
        cache.countLimit = 2_000
        self.cache = cache
    }

    func presentation(for item: ClipboardItem) -> ClipPresentation {
        // Concurrent cache misses are safe because presentation is a pure function.
        let key = item.id as NSUUID
        if let hit = cache.object(forKey: key) { return hit }
        let made = ClipPresentation(kind: item.computeKind(), excerpt: item.computeExcerpt())
        cache.setObject(made, forKey: key)
        return made
    }
}

enum ClipPresentationCache {
    private static let storage = ClipPresentationCacheStorage()

    static func presentation(for item: ClipboardItem) -> ClipPresentation {
        storage.presentation(for: item)
    }
}
