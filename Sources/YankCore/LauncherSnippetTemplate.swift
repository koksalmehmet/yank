// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct LauncherSnippetTemplate: Sendable {
    public struct Expansion: Sendable {
        public let text: String
        public let caretOffset: Int
    }

    private enum Part: Equatable, Sendable {
        case literal(String)
        case date
        case time
        case formattedDate(String)
        case clipboard
        case cursor
        case selection
        case app
        case url
        case fillIn(String)

        init(token: String) {
            switch token {
            case "date": self = .date
            case "time": self = .time
            case "clipboard": self = .clipboard
            case "cursor": self = .cursor
            case "selection": self = .selection
            case "app": self = .app
            case "url": self = .url
            case _ where token.hasPrefix("date:") && token.count > "date:".count:
                self = .formattedDate(String(token.dropFirst("date:".count)))
            default:
                if Self.isFillInName(token) {
                    self = .fillIn(token)
                } else {
                    self = .literal("{\(token)}")
                }
            }
        }

        private static func isFillInName(_ token: String) -> Bool {
            guard let first = token.first, first.isLetter else { return false }
            return token.unicodeScalars.allSatisfy { scalar in
                CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-"
            }
        }
    }

    private let parts: [Part]

    public init(_ text: String) {
        let scalars = text.unicodeScalars
        var parts: [Part] = []
        var literal = ""
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            let next = scalars.index(after: index)
            if (scalar == "{" || scalar == "}"), next < scalars.endIndex, scalars[next] == scalar {
                literal.unicodeScalars.append(scalar)
                index = scalars.index(after: next)
            } else if scalar == "{",
                      let end = scalars[next...].firstIndex(where: { $0 == "}" || $0 == "{" }),
                      scalars[end] == "}" {
                if !literal.isEmpty {
                    parts.append(.literal(literal))
                    literal = ""
                }
                parts.append(Part(token: String(scalars[next..<end])))
                index = scalars.index(after: end)
            } else {
                literal.unicodeScalars.append(scalar)
                index = next
            }
        }
        if !literal.isEmpty { parts.append(.literal(literal)) }
        self.parts = parts
    }

    public var usesClipboard: Bool { parts.contains(.clipboard) }

    public var usesSelection: Bool { parts.contains(.selection) }

    public var fillInNames: [String] {
        var names: [String] = []
        for part in parts {
            let name: String
            switch part {
            case let .fillIn(fillIn): name = fillIn
            case .url: name = "url"
            default: continue
            }
            if !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// `selection` and `app` replace {selection} and {app}. `fills` replace the fill-ins, which are the
    /// {name} placeholders and {url}. Without them those stay as typed.
    public func expand(
        clipboard: String, now: Date, locale: Locale, timeZone: TimeZone,
        selection: String? = nil, app: String? = nil, fills: [String: String] = [:]
    ) -> Expansion {
        var output = ""
        var caretIndex: Int?
        for part in parts {
            switch part {
            case let .literal(text): output += text
            case .clipboard: output += clipboard
            case .cursor:
                if caretIndex == nil { caretIndex = output.count }
            case .selection: output += selection ?? "{selection}"
            case .app: output += app ?? "{app}"
            case .url: output += fills["url"] ?? "{url}"
            case let .fillIn(name): output += fills[name] ?? "{\(name)}"
            case .date, .time, .formattedDate:
                output += Self.formatted(part, now: now, locale: locale, timeZone: timeZone)
            }
        }
        return Expansion(text: output, caretOffset: caretIndex.map { output.count - $0 } ?? 0)
    }

    private static func formatted(_ part: Part, now: Date, locale: Locale, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        switch part {
        case .date: formatter.dateStyle = .short
        case .time: formatter.timeStyle = .short
        case let .formattedDate(format): formatter.dateFormat = format
        default: return ""
        }
        return formatter.string(from: now)
    }
}
