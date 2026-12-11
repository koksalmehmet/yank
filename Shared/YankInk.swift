// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CryptoKit
import Foundation

/// Shared light and dark colours keep the AppKit and UIKit palettes aligned.
enum YankInk {
    private static let byteRadix = 256

    static let ink = 0x14110F
    static let sand = 0xF2EEE6
    static let midnight = 0x040444
    static let tangerine = 0xFF9B42
    static let sandDark = 0xE7E1D5
    static let surface = (light: sand, dark: 0x1B1815)
    static let raised = (light: 0xFFFFFF, dark: 0x26221E)
    static let secondary = (light: 0x625B52, dark: 0xA89F93)
    static let controlBorder = (light: 0x847F75, dark: 0x6E675E)
    static let tint = (light: 0xFFEBD9, dark: 0x4D3824)
    static let keyboard = (light: sandDark, dark: 0x2B2722)
    static let danger = (light: 0xA42B18, dark: 0xFF6B5A)
    static let lateTint = 0xFFE1D8
    static let success = (light: 0x25704A, dark: 0x48BB78)
    static let successFill = (light: 0x2C7A52, dark: 0x48BB78)
    static let onSuccess = (light: 0xFFFFFF, dark: 0x1A1916)

    /// Tag text uses `.primary` for legibility regardless of the digest-selected colour.
    static let tagPalette: [(light: Int, dark: Int)] = [
        (light: 0x6B8CC7, dark: 0x8FAEDB),
        (light: 0x669E80, dark: 0x86C0A0),
        (light: 0xCC8C4D, dark: 0xDBA46B),
        (light: 0xBD7885, dark: 0xD296A2),
        (light: 0x8C7DB3, dark: 0xA89DD0),
        (light: 0x6B999E, dark: 0x8AB8BD)
    ]

    /// Use a stable digest because Swift's `hashValue` changes between launches.
    static func tagPaletteIndex(for tag: String) -> Int {
        let digest = SHA256.hash(data: Data(tag.utf8))
        return digest.reduce(0) { remainder, byte in
            (remainder * byteRadix + Int(byte)) % tagPalette.count
        }
    }
}
