// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum LauncherCalculator {
    private static let parsingLocale = Locale(identifier: "en_US_POSIX")
    private static let maximumExpressionLength = 256
    private static let maximumSignificantDigits = 38
    private static let maximumFractionDigits = 165

    public static func evaluate(_ text: String, locale: Locale) -> Decimal? {
        guard var parser = parser(for: text, locale: locale) else { return nil }
        return parser.evaluate()
    }

    static func parseNumber(_ text: String, locale: Locale) -> Decimal? {
        guard var parser = parser(for: text, locale: locale) else { return nil }
        return parser.signedNumber()
    }

    private static func parser(for text: String, locale: Locale) -> Parser? {
        let characters = Array(text.prefix(maximumExpressionLength + 1))
        guard characters.count <= maximumExpressionLength else { return nil }
        return Parser(characters: characters[...], decimalMark: locale.decimalSeparator ?? ".")
    }

    public static func format(_ value: Decimal, locale: Locale) -> String {
        Decimal.FormatStyle(locale: locale)
            .precision(.fractionLength(0...maximumFractionDigits))
            .format(value)
    }

    private enum Operation {
        case add, subtract, multiply, divide, remainder, power

        init?(_ character: Character?) {
            switch character {
            case "+": self = .add
            case "-", "−": self = .subtract
            case "*", "×": self = .multiply
            case "/", "÷": self = .divide
            case "%": self = .remainder
            case "^": self = .power
            default: return nil
            }
        }

        var precedence: Int {
            switch self {
            case .add, .subtract: 1
            case .multiply, .divide, .remainder: 2
            case .power: 3
            }
        }

        func apply(to left: Decimal, and right: Decimal) -> Decimal? {
            var left = left
            var right = right
            var result = Decimal()
            let error: Decimal.CalculationError
            switch self {
            case .add: error = NSDecimalAdd(&result, &left, &right, .plain)
            case .subtract: error = NSDecimalSubtract(&result, &left, &right, .plain)
            case .multiply: error = NSDecimalMultiply(&result, &left, &right, .plain)
            case .divide: error = NSDecimalDivide(&result, &left, &right, .plain)
            case .remainder:
                guard var quotient = Operation.divide.apply(to: left, and: right) else { return nil }
                var whole = Decimal()
                NSDecimalRound(&whole, &quotient, 0, quotient < 0 ? .up : .down)
                guard let product = Operation.multiply.apply(to: whole, and: right) else { return nil }
                return Operation.subtract.apply(to: left, and: product)
            case .power:
                guard let exponent = Int32(NSDecimalNumber(decimal: right).stringValue) else { return nil }
                if exponent < 0 {
                    guard let inverse = Operation.divide.apply(to: 1, and: left) else { return nil }
                    left = inverse
                }
                error = NSDecimalPower(&result, &left, Int(exponent.magnitude), .plain)
            }
            guard error == .noError || error == .lossOfPrecision, !result.isNaN else { return nil }
            return result
        }
    }

    private struct Parser {
        var characters: ArraySlice<Character>
        let decimalMark: String
        private var performedOperation = false
        private var operandIsPercent = false

        init(characters: ArraySlice<Character>, decimalMark: String) {
            self.characters = characters
            self.decimalMark = decimalMark
        }

        mutating func evaluate() -> Decimal? {
            guard let value = expression(), next == nil, performedOperation else { return nil }
            return value
        }

        mutating func signedNumber() -> Decimal? {
            let negative = consume("-") || consume("−")
            if !negative { _ = consume("+") }
            guard let value = number(), next == nil else { return nil }
            return negative ? -value : value
        }

        private mutating func expression(minimumPrecedence: Int = 0) -> Decimal? {
            guard var left = operand() else { return nil }
            while let operation = Operation(next), operation.precedence >= minimumPrecedence {
                characters.removeFirst()
                let rightPrecedence = operation.precedence + (operation == .power ? 0 : 1)
                guard var right = expression(minimumPrecedence: rightPrecedence) else { return nil }
                if operandIsPercent, operation == .add || operation == .subtract {
                    guard let share = Operation.multiply.apply(to: left, and: right) else { return nil }
                    right = share
                }
                guard let result = operation.apply(to: left, and: right) else { return nil }
                left = result
                performedOperation = true
                operandIsPercent = false
            }
            return left
        }

        private mutating func operand() -> Decimal? {
            operandIsPercent = false
            if consume("-") || consume("−") {
                return expression(minimumPrecedence: Operation.power.precedence).map { -$0 }
            }
            var value: Decimal
            if consume("(") {
                guard let inner = expression(), consume(")") else { return nil }
                value = inner
            } else {
                guard let number = number() else { return nil }
                value = number
            }
            while next == "%", !Self.startsRemainderOperand(characters.dropFirst().first { !$0.isWhitespace }) {
                characters.removeFirst()
                guard let percent = Operation.divide.apply(to: value, and: 100) else { return nil }
                value = percent
                performedOperation = true
                operandIsPercent = true
            }
            return value
        }

        private mutating func number() -> Decimal? {
            let whole = takeDigits()
            var fraction = characters.prefix(0)
            if let mark = characters.first, mark == "." || mark == "," {
                characters.removeFirst()
                fraction = takeDigits()
                guard !fraction.isEmpty else { return nil }
                if String(mark) != decimalMark, (1...3).contains(whole.count),
                   let first = whole.first, first != "0", fraction.count == 3 { return nil }
            }
            let digits = whole + fraction
            guard !digits.isEmpty else { return nil }
            let significant = digits.drop(while: { $0 == "0" }).reversed().drop(while: { $0 == "0" })
            guard significant.count <= maximumSignificantDigits else { return nil }
            let literal = String(whole) + (fraction.isEmpty ? "" : "." + String(fraction))
            guard let value = Decimal(string: literal, locale: parsingLocale), !value.isNaN,
                  value != 0 || significant.isEmpty else { return nil }
            return value
        }

        private var next: Character? {
            mutating get {
                characters = characters.drop(while: \.isWhitespace)
                return characters.first
            }
        }

        private mutating func consume(_ character: Character) -> Bool {
            guard next == character else { return false }
            characters.removeFirst()
            return true
        }

        private mutating func takeDigits() -> ArraySlice<Character> {
            let digits = characters.prefix(while: Self.isDigit)
            characters = characters.dropFirst(digits.count)
            return digits
        }

        private static func startsRemainderOperand(_ character: Character?) -> Bool {
            switch character {
            case ".", ",", "(": true
            case let digit?: isDigit(digit)
            case nil: false
            }
        }

        private static func isDigit(_ character: Character) -> Bool {
            character.isASCII && character.isNumber
        }
    }
}
