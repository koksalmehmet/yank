// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The readable text of a web page. The page is untrusted: it is read as text and never run.
nonisolated enum PageText {
    struct Page: Sendable {
        let title: String
        /// The article as plain text, cut to the size a Saved page keeps. Empty when the page has none.
        let text: String
    }

    enum Failure: Error {
        case notAWebAddress, unreachable, tooLarge
    }

    private static let maxDownloadBytes = 6 * 1_024 * 1_024
    private static let timeout: TimeInterval = 20
    private static let dropped = ["script", "style", "noscript", "template", "svg", "head", "nav", "footer", "form", "aside"]
    private static let breaks = ["p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "section", "article"]
    private static let entities = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "mdash": "—", "ndash": "–",
        "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”"
    ]

    /// Fetches the address and reads its title and text.
    static func fetch(_ address: String) async throws(Failure) -> Page {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false else { throw .notAWebAddress }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        var data = Data()
        do {
            let (stream, response) = try await URLSession(configuration: configuration).bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw Failure.unreachable
            }
            for try await byte in stream {
                data.append(byte)
                guard data.count <= maxDownloadBytes else { throw Failure.tooLarge }
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw .unreachable
        }
        return parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ html: String) -> Page {
        let bytes = Array(html.utf8)
        let title = decode(String(decoding: inner(of: "title", in: bytes) ?? [], as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let kept = withoutDroppedElements(bytes)
        let body = inner(of: "article", in: kept) ?? inner(of: "main", in: kept) ?? kept
        let lines = decode(String(decoding: plainText(of: body), as: UTF8.self))
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        var text = ""
        var blank = false
        for line in lines {
            if line.isEmpty {
                blank = !text.isEmpty
            } else {
                text += (blank ? "\n\n" : (text.isEmpty ? "" : "\n")) + line
                blank = false
            }
        }
        return Page(title: title, text: cut(text, toBytes: SavedRecord.maxPageTextBytes))
    }

    // MARK: Reading tags
    //
    // The page is read once from left to right. Nothing here searches backwards or tries a pattern again at
    // every start, so a page of unclosed tags costs no more than a page of closed ones.

    private static let lessThan = UInt8(ascii: "<")
    private static let greaterThan = UInt8(ascii: ">")
    private static let slash = UInt8(ascii: "/")
    private static let exclamation = UInt8(ascii: "!")
    private static let question = UInt8(ascii: "?")
    private static let commentStart = Array("<!--".utf8)
    private static let commentEnd = Array("-->".utf8)

    private struct Tag {
        let name: String
        let isClosing: Bool
        /// The index just after the closing ">".
        let end: Int
    }

    /// Finds the ">" that ends tags, remembering the last one it found so tags in a row cost one pass in all.
    private struct TagReader {
        let bytes: [UInt8]
        private var nextGreaterThan = -1
        private var searchedFrom = 0
        /// From this index on, the page has no ">" left.
        private var noneFrom: Int?

        init(_ bytes: [UInt8]) {
            self.bytes = bytes
        }

        /// The tag that starts at `start`, which holds "<". Nil when it is not a tag or has no ">".
        mutating func tag(at start: Int) -> Tag? {
            var index = start + 1
            let isClosing = index < bytes.count && bytes[index] == PageText.slash
            if isClosing { index += 1 }
            let nameStart = index
            while index < bytes.count, PageText.isNameByte(bytes[index]) { index += 1 }
            guard index > nameStart, PageText.isLetter(bytes[nameStart]) else { return nil }
            guard let close = greaterThan(from: index) else { return nil }
            let name = String(decoding: bytes[nameStart..<index].map(PageText.lowercased), as: UTF8.self)
            return Tag(name: name, isClosing: isClosing, end: close + 1)
        }

        /// The first closing tag called `name` at or after `from`, as the index just after its ">".
        mutating func closingTag(named name: String, from: Int) -> Int? {
            var index = from
            while index < bytes.count {
                guard let open = bytes[index...].firstIndex(of: PageText.lessThan) else { return nil }
                if let tag = tag(at: open), tag.isClosing, tag.name == name { return tag.end }
                index = open + 1
            }
            return nil
        }

        /// The index just after the end of a comment that starts at `start`, or the end of the page.
        func commentEnd(from start: Int) -> Int {
            var index = start + PageText.commentStart.count
            while index + PageText.commentEnd.count <= bytes.count {
                if bytes[index..<index + PageText.commentEnd.count].elementsEqual(PageText.commentEnd) {
                    return index + PageText.commentEnd.count
                }
                index += 1
            }
            return bytes.count
        }

        /// The index just after a "<!DOCTYPE ...>" or "<?xml ...?>" that starts at `start`. Nil when there is none.
        mutating func declarationEnd(at start: Int) -> Int? {
            guard start + 1 < bytes.count,
                  bytes[start + 1] == PageText.exclamation || bytes[start + 1] == PageText.question,
                  let close = greaterThan(from: start + 2) else { return nil }
            return close + 1
        }

        func startsComment(at start: Int) -> Bool {
            start + PageText.commentStart.count <= bytes.count
                && bytes[start..<start + PageText.commentStart.count].elementsEqual(PageText.commentStart)
        }

        private mutating func greaterThan(from index: Int) -> Int? {
            if let noneFrom, index >= noneFrom { return nil }
            if nextGreaterThan >= index, searchedFrom <= index { return nextGreaterThan }
            guard let found = bytes[index...].firstIndex(of: PageText.greaterThan) else {
                noneFrom = min(noneFrom ?? index, index)
                return nil
            }
            nextGreaterThan = found
            searchedFrom = index
            return found
        }
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(lowercased(byte))
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        isLetter(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
    }

    /// What lies between the first `<name>` and the first `</name>` after it.
    private static func inner(of name: String, in bytes: [UInt8]) -> [UInt8]? {
        var reader = TagReader(bytes)
        var index = 0
        while index < bytes.count {
            guard let open = bytes[index...].firstIndex(of: lessThan) else { return nil }
            if let tag = reader.tag(at: open), !tag.isClosing, tag.name == name {
                guard let end = reader.closingTag(named: name, from: tag.end) else { return nil }
                let closeStart = bytes[tag.end..<end].lastIndex(of: lessThan) ?? end
                return Array(bytes[tag.end..<closeStart])
            }
            index = open + 1
        }
        return nil
    }

    /// The page with each element in `dropped` replaced by a space. An element with no closing tag stays.
    private static func withoutDroppedElements(_ bytes: [UInt8]) -> [UInt8] {
        var reader = TagReader(bytes)
        var kept: [UInt8] = []
        kept.reserveCapacity(bytes.count)
        var index = 0
        var mayClose = Set(dropped)
        while index < bytes.count {
            guard let open = bytes[index...].firstIndex(of: lessThan) else { break }
            kept += bytes[index..<open]
            guard let tag = reader.tag(at: open) else {
                kept.append(lessThan)
                index = open + 1
                continue
            }
            if !tag.isClosing, mayClose.contains(tag.name) {
                if let end = reader.closingTag(named: tag.name, from: tag.end) {
                    kept.append(UInt8(ascii: " "))
                    index = end
                    continue
                }
                mayClose.remove(tag.name)
            }
            kept += bytes[open..<tag.end]
            index = tag.end
        }
        if index < bytes.count { kept += bytes[index...] }
        return kept
    }

    /// The text of the page: tags and comments removed, and a line break where a block of text starts or ends.
    private static func plainText(of bytes: [UInt8]) -> [UInt8] {
        var reader = TagReader(bytes)
        var text: [UInt8] = []
        text.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            guard let open = bytes[index...].firstIndex(of: lessThan) else { break }
            text += bytes[index..<open]
            if reader.startsComment(at: open) {
                index = reader.commentEnd(from: open)
            } else if let end = reader.declarationEnd(at: open) {
                index = end
            } else if let tag = reader.tag(at: open) {
                if breaks.contains(tag.name) { text.append(UInt8(ascii: "\n")) }
                index = tag.end
            } else {
                text.append(lessThan)
                index = open + 1
            }
        }
        if index < bytes.count { text += bytes[index...] }
        return text
    }

    private static func cut(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var cut = text
        while cut.utf8.count > limit { cut.removeLast(max(1, (cut.utf8.count - limit) / 4)) }
        return cut
    }

    private static func decode(_ text: String) -> String {
        guard text.contains("&"),
              let regex = try? NSRegularExpression(pattern: "&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);") else { return text }
        var result = ""
        var last = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text) else { continue }
            result += text[last..<whole.lowerBound]
            let key = String(text[name])
            if key.hasPrefix("#x"), let value = UInt32(key.dropFirst(2), radix: 16), let scalar = Unicode.Scalar(value) {
                result.unicodeScalars.append(scalar)
            } else if key.hasPrefix("#"), let value = UInt32(key.dropFirst()), let scalar = Unicode.Scalar(value) {
                result.unicodeScalars.append(scalar)
            } else {
                result += entities[key] ?? String(text[whole])
            }
            last = whole.upperBound
        }
        return result + text[last...]
    }
}
