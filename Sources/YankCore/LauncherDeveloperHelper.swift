// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum LauncherDeveloperHelper: String, CaseIterable, Sendable {
    case uuid, base64, base64d, url, urld, md5, sha1, sha256, timestamp, now, isoDate, lorem, hex, rgb, hsl, jwt

    public struct Result: Equatable, Sendable {
        public let helper: LauncherDeveloperHelper
        let title: String
        let subtitle: String
        public let value: String

        init(_ helper: LauncherDeveloperHelper, _ value: String, subtitle: String, title: String? = nil) {
            self.helper = helper
            self.value = value
            self.subtitle = subtitle
            self.title = title ?? value.split(whereSeparator: \.isNewline).first.map(String.init) ?? value
        }

        public var command: LauncherCommand {
            LauncherCommand(id: helper.commandID,
                            title: title, subtitle: subtitle, keywords: [], defaultAction: .copy, otherActions: [])
        }
    }

    public var commandID: LauncherCommand.ID { .init(provider: "developer", name: rawValue) }

    private struct AliasRequest {
        let helper: LauncherDeveloperHelper
        let input: String

        init?(query: String, aliases: LauncherAliases) {
            let query = query.drop(while: \.isWhitespace)
            let aliasEnd = query.firstIndex(where: \.isWhitespace) ?? query.endIndex
            let firstWord = String(query[..<aliasEnd])
            guard let helper = LauncherDeveloperHelper.allCases.first(where: { helper in
                guard let alias = aliases[helper.commandID] else { return false }
                return LauncherSearch.matchesExactly(alias, query: firstWord)
            }) else { return nil }
            let suffix = query[aliasEnd...]
            if suffix.allSatisfy(\.isWhitespace) {
                input = ""
            } else {
                guard helper.acceptsAliasInput, suffix.first == " " else { return nil }
                input = String(suffix.dropFirst())
            }
            self.helper = helper
        }
    }

    private var acceptsAliasInput: Bool {
        switch self {
        case .uuid, .base64d, .timestamp, .isoDate, .lorem, .hex, .rgb, .hsl: true
        case .base64, .url, .urld, .md5, .sha1, .sha256, .jwt, .now: false
        }
    }

    public func inputPrefix(alias: String) -> String {
        (acceptsAliasInput ? alias : rawValue) + " "
    }

    public enum QueryResults: Equatable {
        case ordinary([Result])
        case aliasResult(Result)
        case aliasPrompt(LauncherDeveloperHelper)
    }

    public static func queryResults(
        for query: String, aliases: LauncherAliases?, locale: Locale, now: Date
    ) -> QueryResults {
        if let aliases, let request = AliasRequest(query: query, aliases: aliases) {
            if let result = request.helper.aliasedResults(for: request.input, locale: locale, now: now).first {
                return .aliasResult(result)
            }
            if request.input.allSatisfy(\.isWhitespace) { return .aliasPrompt(request.helper) }
        }
        return .ordinary(results(for: query, locale: locale, now: now))
    }

    func aliasedResults(for input: String, locale: Locale, now: Date) -> [Result] {
        let query: String
        switch self {
        case .timestamp, .isoDate, .hex, .rgb, .hsl:
            query = input
        default:
            query = input.isEmpty ? rawValue : rawValue + " " + input
        }
        return Self.results(for: query, locale: locale, now: now).filter { $0.helper == self }
    }

    private static let maximumCount = 100
    private static let paragraph = "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat. Duis aute irure dolor in reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla pariatur. Excepteur sint occaecat cupidatat non proident, sunt in culpa qui officia deserunt mollit anim id est laborum."

    static func results(
        for query: String, locale: Locale = .current, timeZone: TimeZone = .current,
        now: Date = .now, makeUUID: () -> UUID = UUID.init
    ) -> [Result] {
        let input = query.drop(while: \.isWhitespace)
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "uuid" { return [.init(.uuid, makeUUID().uuidString, subtitle: "UUID")] }
        if trimmed == "now" {
            return [.init(.now, unixSeconds(now), subtitle: "Unix Time (seconds)")]
        }
        if let date = dateResult(trimmed, locale: locale, timeZone: timeZone) { return [date] }
        if let colors = colorResults(trimmed) { return colors }

        guard let space = input.firstIndex(where: { $0 == " " || $0 == "\t" }),
              let helper = Self(rawValue: String(input[..<space])) else { return [] }
        let argument = String(input[input.index(after: space)...])
        guard !argument.allSatisfy(\.isWhitespace),
              let result = helper.result(for: argument, makeUUID: makeUUID) else { return [] }
        return [result]
    }

    public static func isJWTInput(_ query: String) -> Bool {
        let input = query.drop(while: \.isWhitespace)
        let keyword = Self.jwt.rawValue
        return input.hasPrefix(keyword) && input.dropFirst(keyword.count).first?.isWhitespace == true
    }

    public var letsSearchResultsLead: Bool {
        switch self {
        case .base64, .base64d, .url, .urld, .md5, .sha1, .sha256: true
        default: false
        }
    }

    private func result(for argument: String, makeUUID: () -> UUID) -> Result? {
        let token = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .uuid, .lorem:
            guard token.wholeMatch(of: #/[0-9]+/#) != nil,
                  let count = Int(token), (1...Self.maximumCount).contains(count) else { return nil }
            if self == .uuid {
                let value = (0..<count).map { _ in makeUUID().uuidString }.joined(separator: "\n")
                return .init(.uuid, value, subtitle: count == 1 ? "UUID" : "\(count) UUIDs")
            }
            let value = repeatElement(Self.paragraph, count: count).joined(separator: "\n\n")
            return .init(.lorem, value, subtitle: count == 1 ? "Lorem Ipsum (1 paragraph)" : "Lorem Ipsum (\(count) paragraphs)",
                         title: "Lorem ipsum dolor sit amet…")
        case .base64:
            return .init(.base64, Data(argument.utf8).base64EncodedString(), subtitle: "Base64 Encoded")
        case .base64d:
            guard let value = Self.decodeBase64(token) else { return nil }
            return .init(.base64d, value, subtitle: "Base64 Decoded")
        case .url:
            return LauncherQuicklink.encodeQuery(argument).map { .init(.url, $0, subtitle: "URL Encoded") }
        case .urld:
            return argument.removingPercentEncoding.map { .init(.urld, $0, subtitle: "URL Decoded") }
        case .md5, .sha1, .sha256:
            guard let digest = LauncherDigest.hash(argument, using: self) else { return nil }
            let label = self == .md5 ? "MD5" : self == .sha1 ? "SHA-1" : "SHA-256"
            return .init(self, digest, subtitle: label)
        case .jwt:
            return Self.jwtResult(token)
        case .timestamp, .now, .isoDate, .hex, .rgb, .hsl:
            return nil
        }
    }

    private static func decodeBase64(_ token: String) -> String? {
        guard !token.isEmpty, token.utf8.count % 4 != 1 else { return nil }
        let padded = token + String(repeating: "=", count: (4 - token.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: padded) else { return nil }
        let canonical = data.base64EncodedString()
        guard token == canonical || token == canonical.trimmingCharacters(in: CharacterSet(charactersIn: "="))
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func jwtResult(_ token: String) -> Result? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ $0.wholeMatch(of: #/[A-Za-z0-9_-]*/#) != nil }),
              let header = decodeJWTObject(parts[0]), let payload = decodeJWTObject(parts[1])
        else { return nil }
        let value = "{\n  \"header\": \(header),\n  \"payload\": \(payload)\n}"
        return .init(.jwt, value, subtitle: "Not verified", title: "JWT Header and Payload")
    }

    private static func decodeJWTObject(_ part: Substring) -> String? {
        let base64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let decoded = decodeBase64(base64), let json = OrderedJSON.pretty(decoded, requiringObject: true) else {
            return nil
        }
        return json.replacingOccurrences(of: "\n", with: "\n  ")
    }
}

extension LauncherDeveloperHelper {
    private static func dateResult(_ text: String, locale: Locale, timeZone: TimeZone) -> Result? {
        if text.wholeMatch(of: #/[0-9]{10}(?:[0-9]{3})?/#) != nil, let timestamp = Int64(text) {
            let isMilliseconds = text.utf8.count == 13
            let date = Date(timeIntervalSince1970: Double(timestamp) / (isMilliseconds ? 1_000 : 1))
            let local = DateFormatter()
            local.locale = locale
            local.timeZone = timeZone
            local.dateStyle = .medium
            local.timeStyle = .medium
            let iso = ISO8601DateFormatter()
            if isMilliseconds { iso.formatOptions.insert(.withFractionalSeconds) }
            return .init(.timestamp, iso.string(from: date), subtitle: "Local Date and Time",
                         title: local.string(from: date))
        }

        guard let match = text.wholeMatch(of: #/([0-9]{4})-([0-9]{2})-([0-9]{2})(?:T((?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9])(?:\.([0-9]{1,9}))?(Z|[+-](?:[01][0-9]|2[0-3]):?[0-5][0-9]))?/#),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3),
              year > 0, DateComponents(year: year, month: month, day: day).isValidDate(in: Calendar(identifier: .gregorian))
        else { return nil }
        let formatter = ISO8601DateFormatter()
        let whole = "\(match.1)-\(match.2)-\(match.3)T\(match.4 ?? "00:00:00")\(match.6 ?? "Z")"
        guard let date = formatter.date(from: whole) else { return nil }
        let fraction = match.5.flatMap { Decimal(string: "0.\($0)", locale: Locale(identifier: "en_US_POSIX")) } ?? 0
        let seconds = Decimal(Int64(date.timeIntervalSince1970)) + fraction
        return .init(.isoDate, NSDecimalNumber(decimal: seconds).stringValue, subtitle: "Unix Time (seconds)")
    }

    private static func unixSeconds(_ date: Date) -> String {
        String(Int64(date.timeIntervalSince1970.rounded(.down)))
    }
}
