// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreText
import Foundation

enum LauncherEmojiCatalog {
    private static let catalog = Task.detached(priority: .userInitiated) { build() }

    static func load() async -> [LauncherEmoji] {
        await catalog.value
    }

    private static func build() -> [LauncherEmoji] {
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 0, nil)
        let characters = CTFontCopyCharacterSet(font)
        var catalog: [LauncherEmoji] = []
        for value in 0...0x10FFFF {
            guard let scalar = Unicode.Scalar(value), !scalar.isASCII,
                  CFCharacterSetIsLongCharacterMember(characters, scalar.value),
                  scalar.properties.isEmoji, !scalar.properties.isEmojiModifier,
                  let name = name(of: scalar) else { continue }
            let glyph = String(scalar) + (scalar.properties.isEmojiPresentation ? "" : "\u{FE0F}")
            catalog.append(LauncherEmoji(glyph: glyph, name: name.capitalized))
        }
        return catalog
    }

    private static func name(of scalar: Unicode.Scalar) -> String? {
        if let name = scalar.properties.name { return name }
        let name = NSMutableString(string: String(scalar))
        guard CFStringTransform(name as CFMutableString, nil, kCFStringTransformToUnicodeName, false),
              name.hasPrefix("\\N{"), name.hasSuffix("}") else { return nil }
        return String((name as String).dropFirst("\\N{".count).dropLast())
    }
}
