// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct LauncherFileMatch {
    let url: URL
    let lastUsed: Date?

    public init(url: URL, lastUsed: Date?) {
        self.url = url
        self.lastUsed = lastUsed
    }

    public static func rankedURLs(from matches: [Self], limit: Int) -> [URL] {
        guard limit > 0 else { return [] }
        var urls: [URL] = []
        var seen = Set<URL>()
        for match in matches.sorted(by: comesBefore) where seen.insert(match.url).inserted {
            urls.append(match.url)
            if urls.count == limit { break }
        }
        return urls
    }

    private static func comesBefore(_ lhs: Self, _ rhs: Self) -> Bool {
        switch (lhs.lastUsed, rhs.lastUsed) {
        case let (left?, right?) where left != right: return left > right
        case (_?, nil): return true
        case (nil, _?): return false
        default:
            let nameOrder = lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent)
            return nameOrder == .orderedSame ? lhs.url.path < rhs.url.path : nameOrder == .orderedAscending
        }
    }
}
