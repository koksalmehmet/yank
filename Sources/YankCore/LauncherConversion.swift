// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum LauncherConversion {
    private static let maximumLength = 256
    private static let displayDigits = 6
    private static let fahrenheit = UnitTemperature(
        symbol: UnitTemperature.fahrenheit.symbol,
        converter: UnitConverterLinear(coefficient: 5.0 / 9.0, constant: 273.15 - 32.0 * 5.0 / 9.0)
    )

    public static func result(for query: String, locale: Locale) -> String? {
        guard query.prefix(maximumLength + 1).count <= maximumLength else { return nil }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = text.prefix { $0.isNumber || ".,+-−".contains($0) }
        guard let value = LauncherCalculator.parseNumber(String(number), locale: locale) else { return nil }
        let words = text.dropFirst(number.count).lowercased().split(whereSeparator: \.isWhitespace)
        for index in words.indices.dropFirst().dropLast() where words[index] == "in" || words[index] == "to" {
            guard let source = units[words[..<index].joined(separator: " ")],
                  let target = units[words[(index + 1)...].joined(separator: " ")],
                  type(of: source).baseUnit() == type(of: target).baseUnit() else { continue }

            let input = Measurement(value: NSDecimalNumber(decimal: value).doubleValue, unit: source)
            let result = input.converted(to: target).value
            guard result.isFinite else { return nil }
            let formatted = result.formatted(.number.locale(locale).precision(.significantDigits(1...displayDigits)))
            return "\(formatted) \(target.symbol)"
        }
        return nil
    }

    private static let units: [String: Dimension] = {
        let definitions: [(Dimension, String)] = [
            (UnitLength.millimeters, "mm|millimeter|millimeters|millimetre|millimetres"),
            (UnitLength.centimeters, "cm|centimeter|centimeters|centimetre|centimetres"),
            (UnitLength.meters, "m|meter|meters|metre|metres"),
            (UnitLength.kilometers, "km|kilometer|kilometers|kilometre|kilometres"),
            (UnitLength.inches, "in|inch|inches"),
            (UnitLength.feet, "ft|foot|feet"),
            (UnitLength.yards, "yd|yard|yards"),
            (UnitLength.miles, "mi|mile|miles"),
            (UnitLength.nauticalMiles, "nmi|nautical mile|nautical miles"),
            (UnitMass.milligrams, "mg|milligram|milligrams"),
            (UnitMass.grams, "g|gram|grams"),
            (UnitMass.kilograms, "kg|kilogram|kilograms"),
            (UnitMass.metricTons, "t|tonne|tonnes|metric ton|metric tons"),
            (UnitMass.ounces, "oz|ounce|ounces"),
            (UnitMass.pounds, "lb|lbs|pound|pounds"),
            (UnitMass.stones, "st|stone|stones"),
            (UnitTemperature.celsius, "c|°c|celsius"),
            (fahrenheit, "f|°f|fahrenheit"),
            (UnitTemperature.kelvin, "k|kelvin|kelvins"),
            (UnitVolume.milliliters, "ml|milliliter|milliliters|millilitre|millilitres"),
            (UnitVolume.liters, "l|liter|liters|litre|litres"),
            (UnitVolume.gallons, "gal|gallon|gallons|us gal"),
            (UnitVolume.imperialGallons, "imp gal|imperial gallon|imperial gallons"),
            (UnitVolume.quarts, "qt|quart|quarts"),
            (UnitVolume.pints, "pt|pint|pints"),
            (UnitVolume.cups, "cup|cups"),
            (UnitVolume.fluidOunces, "fl oz|fluid ounce|fluid ounces"),
            (UnitVolume.tablespoons, "tbsp|tablespoon|tablespoons"),
            (UnitVolume.teaspoons, "tsp|teaspoon|teaspoons"),
            (UnitArea.squareCentimeters, "cm2|cm^2|cm²|square centimeter|square centimeters"),
            (UnitArea.squareMeters, "m2|m^2|m²|sq m|square meter|square meters|square metre|square metres"),
            (UnitArea.squareKilometers, "km2|km^2|km²|sq km|square kilometer|square kilometers"),
            (UnitArea.squareInches, "in2|in^2|in²|sq in|square inch|square inches"),
            (UnitArea.squareFeet, "ft2|ft^2|ft²|sq ft|square foot|square feet"),
            (UnitArea.squareMiles, "mi2|mi^2|mi²|sq mi|square mile|square miles"),
            (UnitArea.acres, "ac|acre|acres"),
            (UnitArea.hectares, "ha|hectare|hectares"),
            (UnitSpeed.metersPerSecond, "m/s|meter per second|meters per second|metres per second"),
            (UnitSpeed.kilometersPerHour, "km/h|kph|kmh|kilometers per hour|kilometres per hour"),
            (UnitSpeed.milesPerHour, "mi/h|mph|miles per hour"),
            (UnitSpeed.knots, "kt|kn|knot|knots"),
            (UnitDuration.milliseconds, "ms|millisecond|milliseconds"),
            (UnitDuration.seconds, "s|sec|secs|second|seconds"),
            (UnitDuration.minutes, "min|mins|minute|minutes"),
            (UnitDuration.hours, "h|hr|hrs|hour|hours"),
            (UnitDuration(symbol: "d", converter: UnitConverterLinear(coefficient: 86_400)), "d|day|days"),
            (UnitInformationStorage.bytes, "b|byte|bytes"),
            (UnitInformationStorage.kilobytes, "kb|kilobyte|kilobytes"),
            (UnitInformationStorage.megabytes, "mb|megabyte|megabytes"),
            (UnitInformationStorage.gigabytes, "gb|gigabyte|gigabytes"),
            (UnitInformationStorage.terabytes, "tb|terabyte|terabytes"),
            (UnitInformationStorage.kibibytes, "kib|kibibyte|kibibytes"),
            (UnitInformationStorage.mebibytes, "mib|mebibyte|mebibytes"),
            (UnitInformationStorage.gibibytes, "gib|gibibyte|gibibytes"),
            (UnitInformationStorage.tebibytes, "tib|tebibyte|tebibytes"),
            (UnitInformationStorage.bits, "bit|bits"),
            (UnitInformationStorage.kilobits, "kbit|kilobit|kilobits"),
            (UnitInformationStorage.megabits, "mbit|megabit|megabits"),
            (UnitInformationStorage.gigabits, "gbit|gigabit|gigabits")
        ]
        return Dictionary(uniqueKeysWithValues: definitions.flatMap { unit, names in
            names.split(separator: "|").map { (String($0), unit) }
        })
    }()
}
