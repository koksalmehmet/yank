// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherRedaction: Sendable, Equatable {
    struct Swap: Sendable, Equatable {
        let placeholder: String
        let original: String
    }

    let swaps: [Swap]

    var count: Int { swaps.count }
    static let identity = Self(swaps: [])

    func restore(_ text: String) -> String {
        guard !swaps.isEmpty else { return text }
        var restored = text
        for swap in swaps.sorted(by: { $0.placeholder.count > $1.placeholder.count }) {
            restored = restored.replacingOccurrences(of: swap.placeholder, with: swap.original)
        }
        return restored
    }
}

struct LauncherOutbound: Sendable {
    let parts: [String]
    let redaction: LauncherRedaction

    var text: String { parts.first ?? "" }
    var hiddenCount: Int { redaction.count }

    func restore(_ text: String) -> String { redaction.restore(text) }

    static func prepare(_ text: String, cloud: Bool, hideSecrets: Bool) -> Self {
        prepare([text], cloud: cloud, hideSecrets: hideSecrets)
    }

    static func prepare(_ parts: [String], cloud: Bool, hideSecrets: Bool) -> Self {
        guard cloud, hideSecrets else { return Self(parts: parts, redaction: .identity) }
        let redacted = LauncherRedactor.redact(parts)
        return Self(parts: redacted.parts, redaction: redacted.redaction)
    }
}

enum LauncherRedactor {
    private static let minimumEntropyLength = 32
    private static let minimumEntropyBits = 3.5
    private static let minimumPasswordLength = 4
    private static let maximumSecretLength = 200
    private static let ibanMinimumLength = 15
    private static let ibanMaximumLength = 34
    private static let cardMinimumDigits = 13
    private static let cardMaximumDigits = 19
    private static let phoneMinimumDigits = 8
    private static let phoneMaximumDigits = 15

    private static let tokenPrefixes: [(prefix: String, kind: String, minimumBody: Int)] = [
        ("github_pat_", "token", 20),
        ("sk-ant-api03-", "api key", 20),
        ("sk-ant-", "api key", 20),
        ("sk-proj-", "api key", 20),
        ("sk_live_", "api key", 16),
        ("sk_test_", "api key", 16),
        ("rk_live_", "api key", 16),
        ("rk_test_", "api key", 16),
        ("pk_live_", "api key", 16),
        ("pk_test_", "api key", 16),
        ("glpat-", "token", 16),
        ("xoxb-", "token", 10),
        ("xoxp-", "token", 10),
        ("xoxa-", "token", 10),
        ("xoxs-", "token", 10),
        ("xoxe-", "token", 10),
        ("xoxr-", "token", 10),
        ("ya29.", "token", 20),
        ("ghp_", "token", 36),
        ("gho_", "token", 36),
        ("ghu_", "token", 36),
        ("ghs_", "token", 36),
        ("ghr_", "token", 36),
        ("AIza", "api key", 35),
        ("AKIA", "api key", 16),
        ("ASIA", "api key", 16),
        ("xai-", "api key", 16),
        ("pplx-", "api key", 16),
        ("hf_", "token", 16),
        ("npm_", "token", 16),
        ("sk-", "api key", 20),
    ]

    private struct Match {
        let range: Range<String.Index>
        let kind: String
        let value: String
        let priority: Int
    }

    static func redact(_ text: String) -> (text: String, redaction: LauncherRedaction) {
        let redacted = redact([text])
        return (redacted.parts.first ?? "", redacted.redaction)
    }

    static func redact(_ parts: [String]) -> (parts: [String], redaction: LauncherRedaction) {
        var swaps: [LauncherRedaction.Swap] = []
        var counts: [String: Int] = [:]
        var seen: [String: String] = [:]
        let redacted = parts.map { part in
            replace(part, swaps: &swaps, counts: &counts, seen: &seen)
        }
        return (redacted, LauncherRedaction(swaps: swaps))
    }

    private static func replace(
        _ text: String, swaps: inout [LauncherRedaction.Swap], counts: inout [String: Int], seen: inout [String: String]
    ) -> String {
        let matches = resolved(find(in: text))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = text.startIndex
        for match in matches {
            result += text[cursor..<match.range.lowerBound]
            result += placeholder(for: match, swaps: &swaps, counts: &counts, seen: &seen)
            cursor = match.range.upperBound
        }
        result += text[cursor...]
        return result
    }

    private static func placeholder(
        for match: Match, swaps: inout [LauncherRedaction.Swap], counts: inout [String: Int], seen: inout [String: String]
    ) -> String {
        let identity = match.kind + "\u{0}" + match.value
        if let existing = seen[identity] { return existing }
        let next = (counts[match.kind] ?? 0) + 1
        counts[match.kind] = next
        let placeholder = "[\(match.kind) \(next)]"
        seen[identity] = placeholder
        swaps.append(.init(placeholder: placeholder, original: match.value))
        return placeholder
    }

    private static func resolved(_ matches: [Match]) -> [Match] {
        let ordered = matches.sorted(by:) { (lhs: Match, rhs: Match) in
            if lhs.range.lowerBound != rhs.range.lowerBound { return lhs.range.lowerBound < rhs.range.lowerBound }
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.range.upperBound > rhs.range.upperBound
        }
        var kept: [Match] = []
        for match in ordered {
            let overlaps = kept.contains { existing in
                match.range.overlaps(existing.range)
            }
            if !overlaps { kept.append(match) }
        }
        return kept.sorted(by:) { (lhs: Match, rhs: Match) in lhs.range.lowerBound < rhs.range.lowerBound }
    }

    private static func find(in text: String) -> [Match] {
        var matches: [Match] = []
        matches += privateKeys(in: text)
        matches += prefixedTokens(in: text)
        matches += passwords(in: text)
        matches += emails(in: text)
        matches += ibans(in: text)
        matches += cards(in: text)
        matches += phones(in: text)
        matches += entropyTokens(in: text)
        return matches
    }

    private static func privateKeys(in text: String) -> [Match] {
        guard let expression = try? NSRegularExpression(
            pattern: "-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\\s\\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"
        ) else { return [] }
        return ranges(of: expression, in: text).map { range in
            Match(range: range, kind: "private key", value: String(text[range]), priority: 0)
        }
    }

    private static func prefixedTokens(in text: String) -> [Match] {
        var matches: [Match] = []
        var index = text.startIndex
        while index < text.endIndex {
            if let webToken = jwt(in: text, at: index) {
                matches.append(webToken)
                index = webToken.range.upperBound
                continue
            }
            if isBoundary(text, at: index), let token = prefixedToken(in: text, at: index) {
                matches.append(token)
                index = token.range.upperBound
                continue
            }
            index = text.index(after: index)
        }
        return matches
    }

    private static func prefixedToken(in text: String, at index: String.Index) -> Match? {
        let rest = text[index...]
        for candidate in tokenPrefixes where rest.hasPrefix(candidate.prefix) {
            let bodyStart = text.index(index, offsetBy: candidate.prefix.count)
            var bodyEnd = bodyStart
            var bodyCount = 0
            while bodyEnd < text.endIndex, isTokenBody(text[bodyEnd]) {
                bodyEnd = text.index(after: bodyEnd)
                bodyCount += 1
            }
            guard bodyCount >= candidate.minimumBody else { continue }
            let range = index..<bodyEnd
            return Match(range: range, kind: candidate.kind, value: String(text[range]), priority: 1)
        }
        return nil
    }

    private static func jwt(in text: String, at index: String.Index) -> Match? {
        guard isBoundary(text, at: index), text[index...].hasPrefix("eyJ") else { return nil }
        var cursor = index
        var segments = 0
        while segments < 3, cursor < text.endIndex {
            var length = 0
            while cursor < text.endIndex, isJWTBody(text[cursor]) {
                cursor = text.index(after: cursor)
                length += 1
            }
            guard length >= 8 else { return nil }
            segments += 1
            if segments < 3 {
                guard cursor < text.endIndex, text[cursor] == "." else { return nil }
                cursor = text.index(after: cursor)
            }
        }
        guard segments == 3 else { return nil }
        let range = index..<cursor
        return Match(range: range, kind: "token", value: String(text[range]), priority: 1)
    }

    private static let unquotedIgnoredSecrets: Set<String> = [
        "null", "true", "false", "none", "undefined"
    ]

    private static func passwords(in text: String) -> [Match] {
        var matches: [Match] = []
        let keyPattern = #"(?:password|passwd|pwd|passphrase|secret(?:[_-]?key)?|api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|bearer[_-]?token|session[_-]?token|client[_-]?secret|private[_-]?key)"#
        let structuredPattern = #"(?i)(?:(["'])\b"# + keyPattern + #"\b\1|\b"# + keyPattern
            + #"\b)\s*[=:]\s*(?:"((?:[^"\\\n]|\\.){1,200})"|'((?:[^'\\\n]|\\.){1,200})'|([^\s,;}"'\]]{4,200}))"#
        if let expression = try? NSRegularExpression(pattern: structuredPattern) {
            for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let quoted = match.range(at: 2).location != NSNotFound || match.range(at: 3).location != NSNotFound
                let group = match.range(at: 2).location != NSNotFound ? 2
                    : (match.range(at: 3).location != NSNotFound ? 3 : 4)
                guard let range = Range(match.range(at: group), in: text) else { continue }
                let value = String(text[range])
                guard value.count >= minimumPasswordLength, value.count <= maximumSecretLength else { continue }
                if !quoted && unquotedIgnoredSecrets.contains(value.lowercased()) { continue }
                matches.append(Match(range: range, kind: "password", value: value, priority: 2))
            }
        }
        if let authExpression = try? NSRegularExpression(
            pattern: #"(?i)\bauthorization\b\s*:\s*(?:bearer|basic|token)\s+([^\s,;}"']{8,200})"#
        ) {
            for match in authExpression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { continue }
                let value = String(text[range])
                guard value.count <= maximumSecretLength else { continue }
                matches.append(Match(range: range, kind: "token", value: value, priority: 2))
            }
        }
        return matches
    }

    private static func emails(in text: String) -> [Match] {
        guard let expression = try? NSRegularExpression(
            pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#
        ) else { return [] }
        return ranges(of: expression, in: text).compactMap { range in
            guard isBoundary(text, at: range.lowerBound),
                  boundaryAfter(text, range.upperBound) else { return nil }
            let value = String(text[range])
            guard value.count <= maximumSecretLength else { return nil }
            return Match(range: range, kind: "email", value: value, priority: 3)
        }
    }

    private static func ibans(in text: String) -> [Match] {
        var matches: [Match] = []
        var index = text.startIndex
        while index < text.endIndex {
            if isBoundary(text, at: index), let match = iban(in: text, at: index) {
                matches.append(match)
                index = match.range.upperBound
            } else {
                index = text.index(after: index)
            }
        }
        return matches
    }

    private static func iban(in text: String, at index: String.Index) -> Match? {
        var cursor = index
        var compact = ""
        var lastWasSpace = false
        var bestEnd: String.Index?
        var prefixUppercase = false
        while cursor < text.endIndex, compact.count < ibanMaximumLength {
            let character = text[cursor]
            if character == " " {
                // Country code and check digits never contain a space.
                guard compact.count >= 4, !lastWasSpace else { break }
                if compact.count >= ibanMinimumLength, ibanChecksum(compact) {
                    bestEnd = cursor
                }
                lastWasSpace = true
                cursor = text.index(after: cursor)
                continue
            }
            guard character.isASCII, character.isLetter || character.isNumber else { break }
            if compact.count < 2 {
                guard character.isLetter else { return nil }
                if compact.isEmpty { prefixUppercase = character.isUppercase }
            } else if compact.count < 4 {
                guard character.isNumber else { return nil }
            } else if bestEnd != nil && prefixUppercase && character.isLowercase {
                break
            }
            compact.append(character)
            lastWasSpace = false
            cursor = text.index(after: cursor)
        }
        if !lastWasSpace, compact.count >= ibanMinimumLength, compact.count <= ibanMaximumLength,
           boundaryAfter(text, cursor), ibanChecksum(compact) {
            bestEnd = cursor
        }
        guard let end = bestEnd else { return nil }
        return Match(range: index..<end, kind: "iban", value: String(text[index..<end]), priority: 4)
    }

    private static func ibanChecksum(_ iban: String) -> Bool {
        let rotated = iban.dropFirst(4) + iban.prefix(4)
        var remainder = 0
        for character in rotated {
            let digits: String
            if let number = character.wholeNumberValue {
                digits = String(number)
            } else if let ascii = character.asciiValue, character.isLetter {
                digits = String(Int(ascii &- (character.isUppercase ? 55 : 87)))
            } else {
                return false
            }
            for digit in digits {
                guard let value = digit.wholeNumberValue else { return false }
                remainder = (remainder * 10 + value) % 97
            }
        }
        return remainder == 1
    }

    private static func cards(in text: String) -> [Match] {
        var matches: [Match] = []
        var index = text.startIndex
        while index < text.endIndex {
            if text[index].isNumber, isBoundary(text, at: index), let match = card(in: text, at: index) {
                matches.append(match)
                index = match.range.upperBound
            } else {
                index = text.index(after: index)
            }
        }
        return matches
    }

    private static func card(in text: String, at index: String.Index) -> Match? {
        var cursor = index
        var digits: [Int] = []
        var lastWasSeparator = false
        var bestEnd: String.Index?
        while cursor < text.endIndex, digits.count < cardMaximumDigits {
            let character = text[cursor]
            if let digit = character.wholeNumberValue, character.isASCII {
                digits.append(digit)
                lastWasSeparator = false
                cursor = text.index(after: cursor)
                continue
            }
            guard character == " " || character == "-", !digits.isEmpty, !lastWasSeparator else { break }
            if digits.count >= cardMinimumDigits, luhn(digits) {
                bestEnd = cursor
            }
            lastWasSeparator = true
            cursor = text.index(after: cursor)
        }
        if !lastWasSeparator, digits.count >= cardMinimumDigits, digits.count <= cardMaximumDigits,
           luhn(digits), boundaryAfter(text, cursor) {
            bestEnd = cursor
        }
        guard let end = bestEnd else { return nil }
        return Match(range: index..<end, kind: "card", value: String(text[index..<end]), priority: 5)
    }

    private static func luhn(_ digits: [Int]) -> Bool {
        var sum = 0
        for (offset, digit) in digits.reversed().enumerated() {
            var value = digit
            if offset.isMultiple(of: 2) == false {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
        }
        return sum.isMultiple(of: 10)
    }

    private static func phones(in text: String) -> [Match] {
        guard let expression = try? NSRegularExpression(
            pattern: #"(?:\+\d{1,3}|00\d{1,3})(?:[\s.\-]?\d){7,14}|\(\d{2,4}\)[\s.\-]?\d{3}[\s.\-]\d{4}|\d{3}[\s.\-]\d{3}[\s.\-]\d{4}"#
        ) else { return [] }
        return ranges(of: expression, in: text).compactMap { range in
            guard isBoundary(text, at: range.lowerBound), boundaryAfter(text, range.upperBound) else { return nil }
            let value = String(text[range])
            let digits = value.filter(\.isNumber)
            guard digits.count >= phoneMinimumDigits, digits.count <= phoneMaximumDigits else { return nil }
            return Match(range: range, kind: "phone", value: value, priority: 6)
        }
    }

    private static func entropyTokens(in text: String) -> [Match] {
        var matches: [Match] = []
        var index = text.startIndex
        while index < text.endIndex {
            if isBoundary(text, at: index), isEntropyBody(text[index]) {
                var end = index
                while end < text.endIndex, isEntropyBody(text[end]) {
                    end = text.index(after: end)
                }
                let value = String(text[index..<end])
                if value.count >= minimumEntropyLength, !isUUID(value), entropy(value) >= minimumEntropyBits,
                   value.contains(where: \.isLetter), value.contains(where: \.isNumber),
                   value.contains(where: \.isUppercase), value.contains(where: \.isLowercase) {
                    matches.append(Match(range: index..<end, kind: "token", value: value, priority: 7))
                }
                index = end
            } else {
                index = text.index(after: index)
            }
        }
        return matches
    }

    private static func entropy(_ text: String) -> Double {
        var counts: [Character: Int] = [:]
        for character in text { counts[character, default: 0] += 1 }
        let length = Double(text.count)
        return -counts.values.reduce(0) { total, count in
            let share = Double(count) / length
            return total + share * log2(share)
        }
    }

    private static func isUUID(_ text: String) -> Bool {
        text.range(
            of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#,
            options: .regularExpression
        ) != nil
    }

    private static func ranges(of expression: NSRegularExpression, in text: String) -> [Range<String.Index>] {
        expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text)
        }
    }

    private static func isBoundary(_ text: String, at index: String.Index) -> Bool {
        guard index > text.startIndex else { return true }
        return closesSecret(text[text.index(before: index)])
    }

    private static func boundaryAfter(_ text: String, _ index: String.Index) -> Bool {
        guard index < text.endIndex else { return true }
        return closesSecret(text[index])
    }

    /// A sentence period ends a secret. Dots inside a token are still part of that token.
    private static func closesSecret(_ character: Character) -> Bool {
        character == "." || !isTokenBody(character)
    }

    private static func isTokenBody(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-" || character == ".")
    }

    private static func isJWTBody(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-")
    }

    private static func isEntropyBody(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-" || character == "+" || character == "/")
    }
}
