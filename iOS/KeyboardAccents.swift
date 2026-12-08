// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The letters a held key offers, as the system keyboards do and as Hex's accent picker does (Hex, MIT, see
/// NOTICE): the key's own letter first, then its variants. The language of the field picks the table.
enum KeyboardAccents {
    private static let english: [String: [String]] = [
        "a": ["a", "à", "á", "â", "ä", "æ", "ã", "å", "ā"], "c": ["c", "ç", "ć", "č"],
        "e": ["e", "è", "é", "ê", "ë", "ē", "ė", "ę"], "i": ["i", "î", "ï", "í", "ī", "į", "ì"],
        "l": ["l", "ł"], "n": ["n", "ñ", "ń"], "o": ["o", "ô", "ö", "ò", "ó", "œ", "ø", "ō", "õ"],
        "s": ["s", "ß", "ś", "š"], "u": ["u", "û", "ü", "ù", "ú", "ū"], "y": ["y", "ÿ"],
        "z": ["z", "ž", "ź", "ż"]
    ]
    private static let turkish: [String: [String]] = [
        "c": ["c", "ç"], "g": ["g", "ğ"], "i": ["i", "ı"], "o": ["o", "ö"], "s": ["s", "ş"], "u": ["u", "ü"]
    ]
    private static let german: [String: [String]] = [
        "a": ["a", "ä"], "o": ["o", "ö"], "u": ["u", "ü"], "s": ["s", "ß"]
    ]
    private static let french: [String: [String]] = [
        "a": ["a", "à", "â", "æ"], "c": ["c", "ç"], "e": ["e", "é", "è", "ê", "ë"], "i": ["i", "î", "ï"],
        "o": ["o", "ô", "œ"], "u": ["u", "ù", "û", "ü"], "y": ["y", "ÿ"]
    ]
    private static let spanish: [String: [String]] = [
        "a": ["a", "á"], "e": ["e", "é"], "i": ["i", "í"], "n": ["n", "ñ"], "o": ["o", "ó"], "u": ["u", "ú", "ü"]
    ]
    private static let marks: [String: [String]] = [
        "0": ["0", "°"], "-": ["-", "–", "—", "•"], "/": ["/", "\\"], "$": ["$", "₩", "£", "¢", "€", "¥", "₽"],
        "\"": ["\"", "”", "“", "„", "»", "«"], ".": [".", "…"], "?": ["?", "¿"], "!": ["!", "¡"],
        "'": ["'", "’", "‘", "`"], "&": ["&", "§"], "%": ["%", "‰"], "=": ["=", "≠", "≈"]
    ]

    /// The options for a held key, its own letter first. Empty when it offers none.
    static func options(for key: String, uppercase: Bool, language: String?) -> [String] {
        let base = key.lowercased()
        let code = language.map { String($0.prefix(2)) }
        let table: [String: [String]] = switch code {
        case "tr": turkish
        case "de": german
        case "fr": french
        case "es": spanish
        default: english
        }
        guard let list = table[base] ?? marks[base], list.count > 1 else { return [] }
        guard uppercase else { return list }
        let locale = code == "tr" ? Locale(identifier: "tr") : nil
        return list.map { $0.uppercased(with: locale) }
    }
}
