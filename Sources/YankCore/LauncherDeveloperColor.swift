// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension LauncherDeveloperHelper {
    static func colorResults(_ text: String) -> [Result]? {
        let input = text.lowercased()
        let source: Self
        if input.wholeMatch(of: #/#(?:[0-9a-f]{3}|[0-9a-f]{6})/#) != nil {
            source = .hex
        } else if let rgb = input.wholeMatch(of: #/rgb\([ \t]*([0-9]{1,3})[ \t]*,[ \t]*([0-9]{1,3})[ \t]*,[ \t]*([0-9]{1,3})[ \t]*\)/#),
                  [rgb.1, rgb.2, rgb.3].allSatisfy({ Int($0).map { $0 <= 255 } ?? false }) {
            source = .rgb
        } else if let hsl = input.wholeMatch(of: #/hsl\([ \t]*([+-]?[0-9]+(?:\.[0-9]+)?)[ \t]*,[ \t]*([0-9]+(?:\.[0-9]+)?)%[ \t]*,[ \t]*([0-9]+(?:\.[0-9]+)?)%[ \t]*\)/#),
                  let hue = Double(hsl.1), hue.isFinite,
                  let saturation = Double(hsl.2), saturation <= 100,
                  let lightness = Double(hsl.3), lightness <= 100 {
            let normalized = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
            let (red, green, blue) = ContentClassifier.hslToRGB(h: normalized, s: saturation / 100, l: lightness / 100)
            return formattedColors(.init(red: red, green: green, blue: blue, opacity: 1), excluding: .hsl)
        } else {
            return nil
        }
        return ContentClassifier.cssColor(input).map { formattedColors($0.rgba, excluding: source) }
    }

    private static func formattedColors(_ color: RGBA, excluding source: Self) -> [Result] {
        let channels = [color.red, color.green, color.blue].map { Int(($0 * 255).rounded()) }
        let hex = "#" + channels.map { String(format: "%02X", $0) }.joined()
        let rgb = "rgb(" + channels.map(String.init).joined(separator: ", ") + ")"
        return [
            .init(.hex, hex, subtitle: "Hex Colour"),
            .init(.rgb, rgb, subtitle: "RGB Colour"),
            .init(.hsl, hslString(color), subtitle: "HSL Colour")
        ].filter { $0.helper != source }
    }

    private static func hslString(_ color: RGBA) -> String {
        let highest = max(color.red, color.green, color.blue)
        let lowest = min(color.red, color.green, color.blue)
        let lightness = (highest + lowest) / 2
        let delta = highest - lowest
        guard delta > 0 else { return "hsl(0, 0%, \(colorNumber(lightness * 100))%)" }
        let saturation = delta / (1 - abs(2 * lightness - 1))
        let sector: Double
        if highest == color.red {
            sector = (color.green - color.blue) / delta
        } else if highest == color.green {
            sector = (color.blue - color.red) / delta + 2
        } else {
            sector = (color.red - color.green) / delta + 4
        }
        let hue = ((sector * 60 + 360) * 100).rounded().truncatingRemainder(dividingBy: 36_000) / 100
        return "hsl(\(colorNumber(hue)), \(colorNumber(saturation * 100))%, \(colorNumber(lightness * 100))%)"
    }

    private static func colorNumber(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        if let integer = Int(exactly: rounded) { return String(integer) }
        return String(rounded)
    }
}
