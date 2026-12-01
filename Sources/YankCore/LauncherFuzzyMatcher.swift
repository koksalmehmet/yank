// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherFuzzyMatcher {
    private static let matchPoints = 16
    private static let wordStartBonus = 8
    private static let firstCharacterBonus = 8
    private static let consecutiveBonus = 6
    private static let gapPenalty = 1
    private static let unreachable = Int.min / 2
    private static let lowestRealScore = Int.min / 4

    static func score(_ query: LauncherSearchText, in target: LauncherSearchText) -> Int? {
        let typed = query.characters
        let text = target.characters
        guard !typed.isEmpty else { return 0 }
        guard typed.count <= text.count else { return nil }

        var endingAt = [Int](repeating: unreachable, count: text.count)
        var endingBy = [Int](repeating: unreachable, count: text.count)

        for (typedIndex, typedCharacter) in typed.enumerated() {
            var nextEndingAt = [Int](repeating: unreachable, count: text.count)
            var nextEndingBy = [Int](repeating: unreachable, count: text.count)
            for index in typedIndex..<text.count {
                if text[index] == typedCharacter {
                    let points = matchPoints + bonus(at: index, in: target)
                    if typedIndex == 0 {
                        nextEndingAt[index] = points
                    } else {
                        let before = max(endingAt[index - 1] + consecutiveBonus, endingBy[index - 1])
                        if before > lowestRealScore { nextEndingAt[index] = before + points }
                    }
                }
                let carried = index > typedIndex ? nextEndingBy[index - 1] - gapPenalty : unreachable
                nextEndingBy[index] = max(nextEndingAt[index], carried)
            }
            endingAt = nextEndingAt
            endingBy = nextEndingBy
        }

        let best = endingAt.max() ?? unreachable
        return best > lowestRealScore ? best : nil
    }

    private static func bonus(at index: Int, in target: LauncherSearchText) -> Int {
        guard target.startsWord[index] else { return 0 }
        return index == 0 ? wordStartBonus + firstCharacterBonus : wordStartBonus
    }
}
