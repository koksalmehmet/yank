// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The title and readable text of an HTML page: the article when the page marks one, else the main part, else
/// the body, with scripts, menus and forms left out. Paragraphs are separated by a blank line. The text is
/// content to read; nothing in it is ever treated as an instruction.
enum IOSReadableText {
    struct Page {
        let title: String
        let text: String
    }

    private static let dropped = [
        "script", "style", "noscript", "svg", "template", "nav", "header", "footer", "aside", "form", "iframe",
        "button", "select", "dialog"
    ]
    private static let containers = ["article", "main", "body"]
    private static let paragraphEnds = "p|h[1-6]|li|blockquote|pre|tr|figcaption|section|div|ul|ol|table"
    private static let entities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "mdash": "—", "ndash": "–",
        "hellip": "…", "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“", "copy": "©", "middot": "·",
        "bull": "•", "laquo": "«", "raquo": "»"
    ]

    static func extract(from html: String) -> Page {
        let title = pageTitle(in: html)
        var body = replace("<!--.*?-->", in: html, with: "")
        for tag in dropped {
            body = replace("<\(tag)\\b[^>]*>.*?</\(tag)\\s*>", in: body, with: "")
        }
        body = bestContainer(in: body)
        body = replace("<br\\s*/?>", in: body, with: "\n")
        body = replace("</(?:\(paragraphEnds))\\s*>", in: body, with: "\n\n")
        body = replace("<[^>]*>", in: body, with: "")
        let paragraphs = decode(body).components(separatedBy: "\n\n").compactMap { block -> String? in
            let lines = block.split(whereSeparator: \.isNewline).map { collapseSpaces(String($0)) }.filter { !$0.isEmpty }
            return lines.isEmpty ? nil : lines.joined(separator: " ")
        }
        return Page(title: title, text: paragraphs.joined(separator: "\n\n"))
    }

    private static func pageTitle(in html: String) -> String {
        let candidates = [
            "<meta[^>]+property=[\"']og:title[\"'][^>]*content=[\"']([^\"']*)[\"']",
            "<title[^>]*>(.*?)</title>"
        ]
        for pattern in candidates {
            if let found = firstMatch(pattern, in: html) {
                let title = collapseSpaces(decode(found))
                if !title.isEmpty { return title.prefix(scalars: 256) }
            }
        }
        return ""
    }

    private static func bestContainer(in html: String) -> String {
        for tag in containers {
            let matches = allMatches("<\(tag)\\b[^>]*>(.*?)</\(tag)\\s*>", in: html)
            if let longest = matches.max(by: { $0.count < $1.count }), longest.count > 200 { return longest }
        }
        return html
    }

    private static func collapseSpaces(_ value: String) -> String {
        replace("[ \\t\\u{00A0}]+", in: value, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decode(_ value: String) -> String {
        guard value.contains("&"), let expression = try? NSRegularExpression(pattern: "&(#x?[0-9A-Fa-f]+|[A-Za-z]+);")
        else { return value }
        let source = value as NSString
        var result = ""
        var cursor = 0
        for match in expression.matches(in: value, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let name = source.substring(with: match.range(at: 1))
            result += replacement(forEntity: name) ?? source.substring(with: match.range)
            cursor = match.range.location + match.range.length
        }
        return result + source.substring(from: cursor)
    }

    private static func replacement(forEntity name: String) -> String? {
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let hex = digits.hasPrefix("x") || digits.hasPrefix("X")
            guard let code = UInt32(hex ? digits.dropFirst() : digits, radix: hex ? 16 : 10),
                  let scalar = Unicode.Scalar(code) else { return nil }
            return String(Character(scalar))
        }
        return entities[name.lowercased()]
    }

    private static func replace(_ pattern: String, in value: String, with template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
        else { return value }
        return expression.stringByReplacingMatches(
            in: value, range: NSRange(location: 0, length: (value as NSString).length), withTemplate: template
        )
    }

    private static func firstMatch(_ pattern: String, in value: String) -> String? {
        allMatches(pattern, in: value).first
    }

    private static func allMatches(_ pattern: String, in value: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
        else { return [] }
        let source = value as NSString
        return expression.matches(in: value, range: NSRange(location: 0, length: source.length)).compactMap {
            $0.numberOfRanges > 1 ? source.substring(with: $0.range(at: 1)) : nil
        }
    }
}
