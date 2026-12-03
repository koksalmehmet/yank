// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import NaturalLanguage

struct LauncherPickedColour {
    enum Format: String, CaseIterable {
        case rgb, hsl, swiftUI, css

        var action: LauncherCommand.Action {
            let name: String
            switch self {
            case .rgb: name = "RGB"
            case .hsl: name = "HSL"
            case .swiftUI: name = "SwiftUI Color(...)"
            case .css: name = "CSS rgb()"
            }
            return .init(id: "colour." + rawValue, title: "Copy as " + name)
        }
    }

    private let red: Int
    private let green: Int
    private let blue: Int

    init?(_ rgba: RGBA) {
        guard rgba.red.isFinite, rgba.green.isFinite, rgba.blue.isFinite else { return nil }
        red = Self.channel(rgba.red)
        green = Self.channel(rgba.green)
        blue = Self.channel(rgba.blue)
    }

    var hex: String { String(format: "#%02X%02X%02X", red, green, blue) }
    var swatch: RGBA { .init(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255, opacity: 1) }

    func text(for format: Format?) -> String? {
        switch format {
        case nil: hex
        case .rgb: "\(red), \(green), \(blue)"
        case .hsl: LauncherDeveloperHelper.colorResults(hex)?.first { $0.helper == .hsl }?.value
        case .swiftUI: "Color(red: \(red) / 255.0, green: \(green) / 255.0, blue: \(blue) / 255.0)"
        case .css: "rgb(\(red), \(green), \(blue))"
        }
    }

    private static func channel(_ value: Double) -> Int {
        Int((min(1, max(0, value)) * 255).rounded())
    }
}

struct LauncherTranslationRequest: Identifiable, Sendable {
    enum Input: Sendable {
        case text(String)
        case clip(ClipboardItem)
    }

    static func target(for text: String?, chosen: String?, preferred: [String]) -> Locale.Language {
        var candidates: [Locale.Language] = []
        for identifier in [chosen].compactMap({ $0 }) + preferred {
            let language = Locale.Language(identifier: identifier)
            if !candidates.contains(where: { $0.languageCode == language.languageCode }) { candidates.append(language) }
        }
        guard let first = candidates.first else { return Locale.current.language }
        guard let text, let source = NLLanguageRecognizer.dominantLanguage(for: text) else { return first }
        let sourceCode = Locale.Language(identifier: source.rawValue).languageCode
        return candidates.first { $0.languageCode != sourceCode } ?? first
    }

    let id = UUID()
    let input: Input
    let target: Locale.Language
    let sourceApp: String?
    let sourceBundleID: String?

    init(input: Input, target: Locale.Language, sourceApp: String? = nil, sourceBundleID: String? = nil) {
        self.input = input
        self.target = target
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
    }
}

enum LauncherTranslationResult {
    case working
    case ready(String)
    case failed(String)
}
