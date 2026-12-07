// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncServerAddress: Equatable, Sendable {
    /// The canonical form, which always names the port. It is what the protocol binds, signs and keys by.
    public let text: String
    /// The same address as a person writes it in a link: the scheme's default port (443, or 80 for http) is left out.
    public let link: String
    public var bytes: Data { Data(text.utf8) }

    public init(_ input: String) throws(SyncError) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = trimmed.range(of: "://") else { throw .invalidAddress }
        let scheme = trimmed[..<separator.lowerBound].lowercased()
        guard scheme == "https" || scheme == "http" else { throw .invalidAddress }
        var authority = trimmed[separator.upperBound...]
        if authority.last == "/" { authority = authority.dropLast() }
        guard !authority.isEmpty,
              authority.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !authority.contains(where: { "/?#@%\\".contains($0) })
        else { throw .invalidAddress }

        let host: String
        let loopback: Bool
        let portText: Substring
        if authority.first == "[" {
            guard let end = authority.firstIndex(of: "]") else { throw .invalidAddress }
            let literal = authority.dropFirst().prefix(upTo: end)
            guard let groups = Self.ipv6(literal) else { throw .invalidAddress }
            host = "[\(Self.formatIPv6(groups))]"
            loopback = groups == [0, 0, 0, 0, 0, 0, 0, 1]
            portText = authority[authority.index(after: end)...]
        } else {
            let parts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawHost = parts.first, let parsed = URL(string: "https://\(rawHost)") else {
                throw .invalidAddress
            }
            host = parsed.absoluteString.dropFirst("https://".count).lowercased()
            guard Self.isDNSHost(host) else { throw .invalidAddress }
            loopback = host == "localhost" || Self.ipv4(host[...])?.first == 127
            portText = authority.dropFirst(rawHost.count)
        }

        let port: UInt16
        if portText.isEmpty {
            port = scheme == "https" ? 443 : 80
        } else {
            let digits = portText.dropFirst()
            guard portText.first == ":", !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = UInt16(digits), value > 0
            else { throw .invalidAddress }
            port = value
        }
        guard scheme == "https" || loopback else { throw .invalidAddress }
        let canonical = "\(scheme)://\(host):\(port)"
        text = canonical
        link = port == (scheme == "https" ? 443 : 80) ? "\(scheme)://\(host)" : canonical
    }

    private static func isDNSHost(_ host: String) -> Bool {
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        return (1...253).contains(name.utf8.count) &&
            name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                    label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            }
    }

    private static func ipv4(_ host: Substring) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let values = parts.compactMap { part -> UInt8? in
            guard let value = UInt8(part), String(value) == part else { return nil }
            return value
        }
        return parts.count == 4 && values.count == 4 ? values : nil
    }

    private static func ipv6(_ literal: Substring) -> [UInt16]? {
        guard !literal.isEmpty else { return nil }
        let halves = literal.components(separatedBy: "::")
        guard halves.count <= 2, let first = halves.first, let last = halves.last else { return nil }
        guard let left = ipv6Groups(first, trailingIPv4: halves.count == 1) else { return nil }
        if halves.count == 1 { return left.count == 8 ? left : nil }
        guard let right = ipv6Groups(last, trailingIPv4: true), left.count + right.count < 8 else { return nil }
        return left + Array(repeating: 0, count: 8 - left.count - right.count) + right
    }

    private static func ipv6Groups(_ half: String, trailingIPv4: Bool) -> [UInt16]? {
        if half.isEmpty { return [] }
        let parts = half.split(separator: ":", omittingEmptySubsequences: false)
        var groups: [UInt16] = []
        for (index, part) in parts.enumerated() {
            if trailingIPv4, index == parts.count - 1, let ipv4 = ipv4(part) {
                let octets = ipv4.map(UInt16.init)
                groups.append((octets[0] << 8) | octets[1])
                groups.append((octets[2] << 8) | octets[3])
            } else {
                guard (1...4).contains(part.utf8.count),
                      part.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                      let group = UInt16(part, radix: 16)
                else { return nil }
                groups.append(group)
            }
        }
        return groups
    }

    private static func formatIPv6(_ groups: [UInt16]) -> String {
        var bestStart = -1
        var bestLength = 0
        var runStart = -1
        var runLength = 0
        for (index, group) in groups.enumerated() {
            if group == 0 {
                if runStart == -1 { runStart = index }
                runLength += 1
                if runLength > bestLength {
                    bestStart = runStart
                    bestLength = runLength
                }
            } else {
                runStart = -1
                runLength = 0
            }
        }
        if bestLength < 2 {
            return groups.map { String($0, radix: 16) }.joined(separator: ":")
        }
        let left = groups[..<bestStart].map { String($0, radix: 16) }.joined(separator: ":")
        let right = groups[(bestStart + bestLength)...].map { String($0, radix: 16) }.joined(separator: ":")
        return "\(left)::\(right)"
    }
}
