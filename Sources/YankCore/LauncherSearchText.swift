// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherSearchText: Equatable, Sendable {
    let characters: [Character]
    let startsWord: [Bool]

    init(_ text: String) {
        var characters: [Character] = []
        var startsWord: [Bool] = []
        var previous: Character?
        for character in text {
            let isWordStart = Self.isWordStart(character, after: previous)
            // Folding leaves the Turkish dotless "ı" alone, so "isik" would not find "Işık".
            let folded = character == "ı"
                ? "i"
                : String(character).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            // Folding can turn one character into several, such as "ß" into "ss".
            for (offset, foldedCharacter) in folded.enumerated() {
                characters.append(foldedCharacter)
                startsWord.append(isWordStart && offset == 0)
            }
            previous = character
        }
        self.characters = characters
        self.startsWord = startsWord
    }

    private static func isWordStart(_ character: Character, after previous: Character?) -> Bool {
        guard character.isLetter || character.isNumber else { return false }
        guard let previous else { return true }
        guard previous.isLetter || previous.isNumber else { return true }
        return previous.isLowercase && character.isUppercase
    }
}
