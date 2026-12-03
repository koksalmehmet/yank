// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

enum OrderedJSON {
    static func pretty(_ text: String, requiringObject: Bool = false) -> String? {
        var formatter = Formatter(input: Array(text.utf8))
        return formatter.format(requiringObject: requiringObject)
    }

    private struct Formatter {
        private static let maxDepth = 128
        private static let maxOutputBytes = SyncBlobKind.text.maximumBytes
        private static let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        private static let lowercaseHex = UInt8(ascii: "a")...UInt8(ascii: "f")
        private static let uppercaseHex = UInt8(ascii: "A")...UInt8(ascii: "F")
        let input: [UInt8]
        private var index = 0
        private var output: [UInt8] = []

        init(input: [UInt8]) {
            self.input = input
        }

        mutating func format(requiringObject: Bool) -> String? {
            skipWhitespace()
            guard !requiringObject || next == UInt8(ascii: "{") else { return nil }
            guard readValue(depth: 0), next == nil else { return nil }
            return String(decoding: output, as: UTF8.self)
        }

        private var next: UInt8? { input.indices.contains(index) ? input[index] : nil }
        private var isDigit: Bool { next.map { Self.digits.contains($0) } ?? false }

        private mutating func take(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            index += 1
            return true
        }

        private mutating func skipWhitespace() {
            while let next, " \t\r\n".utf8.contains(next) { index += 1 }
        }

        private mutating func readValue(depth: Int) -> Bool {
            let valid: Bool
            switch next {
            case UInt8(ascii: "{"): valid = readContainer(end: UInt8(ascii: "}"), keyed: true, depth: depth)
            case UInt8(ascii: "["): valid = readContainer(end: UInt8(ascii: "]"), keyed: false, depth: depth)
            case UInt8(ascii: "\""): valid = readString()
            case UInt8(ascii: "t"): valid = readLiteral("true")
            case UInt8(ascii: "f"): valid = readLiteral("false")
            case UInt8(ascii: "n"): valid = readLiteral("null")
            default: valid = readNumber()
            }
            skipWhitespace()
            return valid && output.count <= Self.maxOutputBytes
        }

        private mutating func readContainer(end: UInt8, keyed: Bool, depth: Int) -> Bool {
            guard depth < Self.maxDepth else { return false }
            output.append(input[index])
            index += 1
            skipWhitespace()
            if !take(end) {
                repeat {
                    skipWhitespace()
                    indent(depth + 1)
                    if keyed {
                        guard readString() else { return false }
                        skipWhitespace()
                        guard take(UInt8(ascii: ":")) else { return false }
                        output.append(contentsOf: ": ".utf8)
                        skipWhitespace()
                    }
                    guard readValue(depth: depth + 1) else { return false }
                    guard take(UInt8(ascii: ",")) else { break }
                    output.append(UInt8(ascii: ","))
                } while true
                guard take(end) else { return false }
                indent(depth)
            }
            output.append(end)
            return true
        }

        private mutating func indent(_ depth: Int) {
            output.append(UInt8(ascii: "\n"))
            output.append(contentsOf: repeatElement(UInt8(ascii: " "), count: depth * 2))
        }

        private mutating func readString() -> Bool {
            let start = index
            guard take(UInt8(ascii: "\"")) else { return false }
            while let byte = next {
                index += 1
                if byte == UInt8(ascii: "\"") {
                    output.append(contentsOf: input[start..<index])
                    return true
                }
                guard byte >= 32 else { return false }
                if byte == UInt8(ascii: "\\") {
                    if take(UInt8(ascii: "u")) {
                        for _ in 0..<4 {
                            guard let digit = next,
                                  Self.digits.contains(digit) || Self.uppercaseHex.contains(digit)
                                      || Self.lowercaseHex.contains(digit)
                            else { return false }
                            index += 1
                        }
                    } else {
                        guard let escape = next, #""\/bfnrt"#.utf8.contains(escape) else { return false }
                        index += 1
                    }
                }
            }
            return false
        }

        private mutating func readLiteral(_ literal: String) -> Bool {
            guard input[index...].starts(with: literal.utf8) else { return false }
            output.append(contentsOf: literal.utf8)
            index += literal.utf8.count
            return true
        }

        private mutating func readNumber() -> Bool {
            let start = index
            _ = take(UInt8(ascii: "-"))
            if !take(UInt8(ascii: "0")), !readDigits() { return false }
            if take(UInt8(ascii: ".")), !readDigits() { return false }
            if take(UInt8(ascii: "e")) || take(UInt8(ascii: "E")) {
                if !take(UInt8(ascii: "+")) { _ = take(UInt8(ascii: "-")) }
                guard readDigits() else { return false }
            }
            output.append(contentsOf: input[start..<index])
            return true
        }

        private mutating func readDigits() -> Bool {
            guard isDigit else { return false }
            repeat { index += 1 } while isDigit
            return true
        }
    }
}
