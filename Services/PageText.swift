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
        let data: Data
        do {
            let (bytes, response) = try await URLSession(configuration: configuration).data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw Failure.unreachable
            }
            data = bytes
        } catch let failure as Failure {
            throw failure
        } catch {
            throw .unreachable
        }
        guard data.count <= maxDownloadBytes else { throw .tooLarge }
        return parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ html: String) -> Page {
        let title = decode(firstMatch(of: "<title[^>]*>(.*?)</title>", in: html) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var body = html
        for name in dropped {
            body = body.replacingOccurrences(
                of: "(?s)<\(name)\\b[^>]*>.*?</\(name)>", with: " ", options: [.regularExpression, .caseInsensitive]
            )
        }
        if let article = firstMatch(of: "<article\\b[^>]*>(.*?)</article>", in: body)
            ?? firstMatch(of: "<main\\b[^>]*>(.*?)</main>", in: body) {
            body = article
        }
        for name in breaks {
            body = body.replacingOccurrences(of: "</?\(name)\\b[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
        }
        body = body.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let lines = decode(body).split(separator: "\n", omittingEmptySubsequences: false)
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

    private static func cut(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var cut = text
        while cut.utf8.count > limit { cut.removeLast(max(1, (cut.utf8.count - limit) / 4)) }
        return cut
    }

    private static func firstMatch(of pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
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
