// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum CaretLauncherInput {
    static let trigger: Character = ";"
    static let resultLimit = 3
    static func allowsTrigger(after preceding: String?) -> Bool {
        guard let preceding else { return false }
        guard let last = preceding.last else { return true }
        if last == "'" || last == "\"" {
            guard let beforeQuote = preceding.dropLast().last else { return true }
            return isOpeningBoundary(beforeQuote)
        }
        return isOpeningBoundary(last)
    }

    private static func isOpeningBoundary(_ character: Character) -> Bool {
        character.isWhitespace || character.unicodeScalars.contains {
            $0.properties.generalCategory == .openPunctuation || $0.properties.generalCategory == .initialPunctuation
        }
    }

    static func matchesTypedText(_ typed: String, actual: String) -> Bool {
        actual.utf16.elementsEqual(typed.utf16)
    }

    static func range(for typedText: String, startingAt start: Int, withCaretAt caret: Int) -> NSRange? {
        guard start >= 0, caret >= start, caret - start == typedText.utf16.count else { return nil }
        return NSRange(location: start, length: caret - start)
    }
}

struct CaretLauncherTimeouts {
    static let timeoutLimit = 3
    static let timeoutWindow: Duration = .seconds(10)
    private var timeouts: [ContinuousClock.Instant] = []

    mutating func shouldRetry(at now: ContinuousClock.Instant) -> Bool {
        timeouts.removeAll { now - $0 >= Self.timeoutWindow }
        timeouts.append(now)
        return timeouts.count < Self.timeoutLimit
    }
}
