// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// The shift state machine, the capitalisation rule and the double-space period are adapted from Hex's full
// keyboard (https://github.com/anomalyco/hex, MIT, see NOTICE).

import UIKit

enum KeyboardLayer: Equatable {
    case letters
    case numbers
    case symbols
}

enum ShiftState: Equatable {
    case off
    /// The next letter is a capital, then shift turns off.
    case on
    case locked
}

/// Shift as a plain state machine. A quick second tap locks capitals; a tap on a lock lifts it.
struct ShiftStateMachine: Equatable {
    static let doubleTapWindow: TimeInterval = 0.35

    private(set) var state: ShiftState = .off
    private var lastTap: TimeInterval?
    /// Capitalisation turned shift on, not a press.
    private var isAutomatic = false

    var isUppercase: Bool { state != .off }

    mutating func tap(now: TimeInterval) {
        isAutomatic = false
        if state == .locked {
            state = .off
            lastTap = nil
        } else if let last = lastTap, now - last < Self.doubleTapWindow {
            state = .locked
            lastTap = nil
        } else {
            state = state == .off ? .on : .off
            lastTap = now
        }
    }

    /// Call after a character key was typed.
    mutating func didType() {
        if state == .on {
            state = .off
            isAutomatic = false
        }
        lastTap = nil
    }

    /// Capitals at the start of a sentence. Leaves a lock and a shift the person pressed alone.
    mutating func refreshAutoCapitalization(_ shouldCapitalize: Bool) {
        guard state != .locked else { return }
        if shouldCapitalize {
            guard state == .off else { return }
            state = .on
            isAutomatic = true
        } else if isAutomatic {
            state = .off
            isAutomatic = false
        }
    }
}

enum AutoCapitalization {
    private static let sentenceEnders: Set<Character> = [".", "!", "?"]
    private static let closers: Set<Character> = ["\"", "'", ")", "]", "\u{201D}", "\u{2019}"]

    static func shouldCapitalize(_ type: UITextAutocapitalizationType, before: String?, hasText: Bool) -> Bool {
        switch type {
        case .none:
            return false
        case .allCharacters:
            return true
        case .words, .sentences:
            break
        @unknown default:
            break
        }
        guard let before else { return !hasText }
        guard let last = before.last else { return true }
        if last.isNewline { return true }
        guard last.isWhitespace else { return false }
        if type == .words { return true }
        var trimmed = Substring(before)
        while let character = trimmed.last, character.isWhitespace, !character.isNewline {
            trimmed = trimmed.dropLast()
        }
        guard let lastWritten = trimmed.last else { return true }
        if lastWritten.isNewline { return true }
        while let character = trimmed.last, closers.contains(character) {
            trimmed = trimmed.dropLast()
        }
        guard let ender = trimmed.last else { return false }
        return sentenceEnders.contains(ender)
    }

    /// Whether a second space in a row after a word turns into a period and a space.
    static func replacesDoubleSpace(before: String?, lastSpaceAt: TimeInterval?, now: TimeInterval) -> Bool {
        let window: TimeInterval = 0.35
        guard let before, let lastSpaceAt, now - lastSpaceAt <= window, now >= lastSpaceAt, before.last == " ",
              let previous = before.dropLast().last else { return false }
        return previous.isLetter || previous.isNumber || closers.contains(previous)
    }
}

/// What the keyboard does with the text around the cursor: typing, spacing, capitals, suggestions and fixing a
/// word when a space or a mark follows it. Everything runs on the phone with the system's spelling data.
@MainActor
final class KeyboardTypingEngine {
    private static let maxSuggestions = 3
    private static let maxEditDistance = 2
    private static let minCorrectedLength = 3
    private static let wordCharacters: (Character) -> Bool = { $0.isLetter || $0 == "'" || $0 == "\u{2019}" }

    private struct Correction {
        let original: String
        let replacement: String
        let separator: String
    }

    private let proxy: () -> any UITextDocumentProxy
    private let checker = UITextChecker()
    private var lastSpaceAt: TimeInterval?
    private var correction: Correction?
    /// The word a swipe just wrote, then the other words it might have been, while they are still on screen.
    private var swipeOptions: [String]?

    private(set) var shift = ShiftStateMachine()

    init(proxy: @escaping () -> any UITextDocumentProxy) {
        self.proxy = proxy
    }

    private var language: String {
        let code = Locale.current.language.languageCode?.identifier ?? "en"
        return UITextChecker.availableLanguages.contains { $0.hasPrefix(code) } ? code : "en"
    }

    /// Whether this field wants its words fixed and capitalised.
    private var correctsWords: Bool {
        let proxy = proxy()
        guard proxy.isSecureTextEntry != true, proxy.autocorrectionType != UITextAutocorrectionType.no else {
            return false
        }
        switch proxy.keyboardType {
        case .URL?, .emailAddress?, .webSearch?, .twitter?: return false
        default: return true
        }
    }

    // MARK: Shift

    func tapShift(now: TimeInterval) {
        shift.tap(now: now)
    }

    func refreshCapitalization() {
        let proxy = proxy()
        let hasText = proxy.hasText
        shift.refreshAutoCapitalization(
            correctsWords && AutoCapitalization.shouldCapitalize(
                proxy.autocapitalizationType ?? .sentences, before: proxy.documentContextBeforeInput, hasText: hasText
            )
        )
    }

    // MARK: Typing

    func type(_ text: String, now: TimeInterval) {
        swipeOptions = nil
        if text.count == 1, let character = text.first, !Self.wordCharacters(character) {
            fixWord(followedBy: text)
        } else {
            correction = nil
        }
        proxy().insertText(text)
        lastSpaceAt = nil
        shift.didType()
        refreshCapitalization()
    }

    func space(now: TimeInterval) {
        swipeOptions = nil
        let proxy = proxy()
        if correctsWords, AutoCapitalization.replacesDoubleSpace(
            before: proxy.documentContextBeforeInput, lastSpaceAt: lastSpaceAt, now: now
        ) {
            proxy.deleteBackward()
            proxy.insertText(". ")
            lastSpaceAt = nil
        } else {
            fixWord(followedBy: " ")
            proxy.insertText(" ")
            lastSpaceAt = now
        }
        refreshCapitalization()
    }

    func returnKey() {
        swipeOptions = nil
        fixWord(followedBy: "\n")
        proxy().insertText("\n")
        lastSpaceAt = nil
        refreshCapitalization()
    }

    func deleteBackward() {
        swipeOptions = nil
        let proxy = proxy()
        if let correction, proxy.documentContextBeforeInput?.hasSuffix(correction.replacement + correction.separator) == true {
            for _ in 0..<(correction.replacement.count + correction.separator.count) { proxy.deleteBackward() }
            proxy.insertText(correction.original)
            self.correction = nil
        } else {
            proxy.deleteBackward()
            correction = nil
        }
        lastSpaceAt = nil
        refreshCapitalization()
    }

    /// Puts dictated or suggested text in, with a space before it when the words around it need one.
    func insertPhrase(_ text: String) {
        swipeOptions = nil
        let proxy = proxy()
        if let last = proxy.documentContextBeforeInput?.last, !last.isWhitespace, !"([{\"'".contains(last) {
            proxy.insertText(" ")
        }
        proxy.insertText(text)
        correction = nil
        lastSpaceAt = nil
        shift.didType()
        refreshCapitalization()
    }

    // MARK: Swipe

    /// Whether a swipe across the keys may type here: not in a password field.
    var allowsSwipe: Bool {
        proxy().isSecureTextEntry != true
    }

    /// Words that start with `prefix`, most common first, and the prefix itself when it is a word.
    func completions(for prefix: String) -> [String] {
        let range = NSRange(location: 0, length: prefix.utf16.count)
        var words = checker.completions(forPartialWordRange: range, in: prefix, language: language) ?? []
        let missed = checker.rangeOfMisspelledWord(in: prefix, range: range, startingAt: 0, wrap: false, language: language)
        if missed.location == NSNotFound { words.insert(prefix, at: 0) }
        return words
    }

    /// Types the best word a swipe read, with a space after it. The other words stay on offer in the suggestions.
    func insertSwiped(_ words: [String]) {
        guard !words.isEmpty else { return }
        let proxy = proxy()
        let options = words.map { shift.isUppercase ? $0.prefix(1).uppercased() + $0.dropFirst() : $0 }
        if let last = proxy.documentContextBeforeInput?.last, !last.isWhitespace, !"([{\"'".contains(last) {
            proxy.insertText(" ")
        }
        proxy.insertText(options[0] + " ")
        correction = nil
        lastSpaceAt = nil
        shift.didType()
        refreshCapitalization()
        swipeOptions = options
    }

    // MARK: Words

    private func currentWord() -> String? {
        guard let before = proxy().documentContextBeforeInput else { return nil }
        let word = String(before.reversed().prefix(while: Self.wordCharacters).reversed())
        return word.isEmpty ? nil : word
    }

    /// Words to offer for the one being typed, most likely first.
    func suggestions() -> [String] {
        if let options = swipeOptions, let word = options.first,
           proxy().documentContextBeforeInput?.hasSuffix(word + " ") == true {
            return options
        }
        guard correctsWords, let word = currentWord() else { return [] }
        let range = NSRange(location: 0, length: word.utf16.count)
        var found: [String] = []
        let missed = checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: language)
        if missed.location != NSNotFound {
            found += checker.guesses(forWordRange: range, in: word, language: language) ?? []
        }
        found += checker.completions(forPartialWordRange: range, in: word, language: language) ?? []
        var seen: Set<String> = []
        let matched = found.map { match(case: word, to: $0) }.filter { seen.insert($0.lowercased()).inserted }
        return Array(matched.prefix(Self.maxSuggestions))
    }

    /// Replaces the word being typed with a suggestion and a space.
    func apply(suggestion: String) {
        let proxy = proxy()
        if let options = swipeOptions, let word = options.first,
           proxy.documentContextBeforeInput?.hasSuffix(word + " ") == true {
            for _ in 0..<(word.count + 1) { proxy.deleteBackward() }
            proxy.insertText(suggestion + " ")
            swipeOptions = [suggestion] + options.filter { $0 != suggestion }
            return
        }
        if let word = currentWord() {
            for _ in 0..<word.count { proxy.deleteBackward() }
        }
        proxy.insertText(suggestion + " ")
        correction = nil
        lastSpaceAt = nil
        shift.didType()
        refreshCapitalization()
    }

    /// Changes a misspelled word that was just typed to the closest real one, as the person types the mark or space
    /// that ends it. A backspace right after puts back what was typed.
    private func fixWord(followedBy separator: String) {
        correction = nil
        guard correctsWords, let word = currentWord(), word.count >= Self.minCorrectedLength,
              word.dropFirst().allSatisfy({ !$0.isUppercase }), word.allSatisfy({ !$0.isNumber }) else { return }
        let range = NSRange(location: 0, length: word.utf16.count)
        let missed = checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: language)
        guard missed.location != NSNotFound, missed.length == range.length,
              let guess = checker.guesses(forWordRange: range, in: word, language: language)?.first,
              Self.isNear(guess, word) else { return }
        let replacement = match(case: word, to: guess)
        let proxy = proxy()
        for _ in 0..<word.count { proxy.deleteBackward() }
        proxy.insertText(replacement)
        correction = Correction(original: word, replacement: replacement, separator: separator)
    }

    private func match(case word: String, to candidate: String) -> String {
        guard let first = word.first, first.isUppercase else { return candidate }
        return candidate.prefix(1).uppercased() + candidate.dropFirst()
    }

    /// A guess is only used when it is a small change: the same first letter, no spaces, a couple of letters off.
    private static func isNear(_ guess: String, _ word: String) -> Bool {
        let a = Array(guess.lowercased())
        let b = Array(word.lowercased())
        guard a.first == b.first, !guess.contains(" "), a != b, abs(a.count - b.count) <= maxEditDistance else {
            return false
        }
        var previous = Array(0...b.count)
        for (i, left) in a.enumerated() {
            var row = [i + 1]
            for (j, right) in b.enumerated() {
                row.append(min(previous[j + 1] + 1, row[j] + 1, previous[j] + (left == right ? 0 : 1)))
            }
            previous = row
        }
        return previous[b.count] <= maxEditDistance
    }
}
