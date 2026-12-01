// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum LauncherSearch {
    private static let keywordPenalty = 4
    private static let usagePointsPerDoubling = 8.0
    private static let usagePointsCap = 48

    public static func commands(
        matching query: String,
        in registry: LauncherCommandRegistry,
        usage: LauncherUsage,
        now: Date,
        limit: Int,
        aliases: LauncherAliases = LauncherAliases()
    ) -> [LauncherCommand] {
        commands(matching: query, in: registry, includingProvider: { _ in true },
                 usage: usage, now: now, limit: limit, aliases: aliases)
    }

    static func commands(
        matching query: String,
        in registry: LauncherCommandRegistry,
        includingProvider: (String) -> Bool,
        usage: LauncherUsage,
        now: Date,
        limit: Int,
        aliases: LauncherAliases = LauncherAliases()
    ) -> [LauncherCommand] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = query.filter { !$0.isWhitespace }
        let typed = LauncherSearchText(compact)
        let checksExactKeyword = !typed.characters.isEmpty && trimmed == compact
        let ranked = registry.entries.compactMap { entry -> Ranked? in
            let provider = entry.command.id.provider
            guard includingProvider(provider) else { return nil }
            let exactAlias = entry.command.hasStableIdentity && checksExactKeyword
                && aliases[entry.command.id].map { matchesExactly($0, query: trimmed) } == true
            guard let match = matchScore(typed, in: entry) ?? (exactAlias ? 0 : nil) else { return nil }
            let exactSnippetKeyword = checksExactKeyword
                && (provider == LauncherLibrary.snippetProvider || provider == LauncherLibrary.sharedSnippetProvider)
                && entry.keywords.contains { $0.characters == typed.characters }
            let exactTitle = checksExactKeyword && entry.title.characters == typed.characters
            let weight = usage.weight(of: entry.command.id, at: now)
            return Ranked(
                command: entry.command, exactAlias: exactAlias, exactSnippetKeyword: exactSnippetKeyword,
                exactTitle: exactTitle, score: match + usagePoints(for: weight), weight: weight
            )
        }
        return ranked.sorted(by: isBetter).prefix(max(0, limit)).map(\.command)
    }

    private struct Ranked {
        let command: LauncherCommand
        let exactAlias: Bool
        let exactSnippetKeyword: Bool
        let exactTitle: Bool
        let score: Int
        let weight: Double
    }

    public static func matchesExactly(_ alias: String, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && LauncherSearchText(alias).characters == LauncherSearchText(trimmed).characters
    }

    private static func matchScore(_ typed: LauncherSearchText, in entry: LauncherCommandRegistry.Entry) -> Int? {
        let title = LauncherFuzzyMatcher.score(typed, in: entry.title)
        let keyword = entry.keywords
            .compactMap { LauncherFuzzyMatcher.score(typed, in: $0) }
            .max()
            .map { $0 - keywordPenalty }
        switch (title, keyword) {
        case let (title?, keyword?): return max(title, keyword)
        case let (title?, nil): return title
        case let (nil, keyword?): return keyword
        case (nil, nil): return nil
        }
    }

    private static func usagePoints(for weight: Double) -> Int {
        min(usagePointsCap, Int((log2(1 + weight) * usagePointsPerDoubling).rounded()))
    }

    private static func isBetter(_ left: Ranked, _ right: Ranked) -> Bool {
        if left.exactAlias != right.exactAlias { return left.exactAlias }
        if left.exactSnippetKeyword != right.exactSnippetKeyword { return left.exactSnippetKeyword }
        if left.exactTitle != right.exactTitle { return left.exactTitle }
        if left.score != right.score { return left.score > right.score }
        if left.weight != right.weight { return left.weight > right.weight }
        if left.command.title.count != right.command.title.count {
            return left.command.title.count < right.command.title.count
        }
        if left.command.title != right.command.title { return left.command.title < right.command.title }
        return left.command.id.storageKey < right.command.id.storageKey
    }
}
