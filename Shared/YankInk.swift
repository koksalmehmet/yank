// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CryptoKit
import Foundation

/// Shared light and dark colours keep the AppKit and UIKit palettes aligned.
enum YankInk {
    private static let byteRadix = 256

    // MARK: Neutral "paper" surfaces

    static let surface = (light: 0xF6F2EC, dark: 0x1A1916)
    static let raised = (light: 0xFCF9F4, dark: 0x232220)
    static let hairline = (light: 0xE7E0D5, dark: 0x33302B)

    // MARK: - Semantic colours

    /// Bookmark glyph ink. Light value clears WCAG 2.2 1.4.11 (≥3:1 non-text) on
    /// paper/raised at full opacity — 4.05:1 / 4.3:1 — without relying on `.opacity`.
    static let bookmark = (light: 0x9A6F08, dark: 0xFFCC4D)
    /// Bookmark as a fill behind a white glyph (iOS swipe action): white on `bookmark`'s
    /// #FFCC4D is only 1.5:1, so this uses a darker goldenrod giving 5.38:1. Identical in
    /// both appearances — it's always drawn behind white, so it doesn't need to adapt.
    static let bookmarkFill = (light: 0x8A6400, dark: 0x8A6400)
    /// Use `textTertiarySelected` on selection fills, where this ink falls below 4.5:1.
    static let textTertiary = (light: 0x6E665A, dark: 0x9C948A)
    /// Tertiary text drawn on a selection fill (selected or highlighted row/tile, size
    /// pill). Clears 4.5:1 on every accent selection fill and the neutral multi-select
    /// fill — at least 5.02:1 light and 4.62:1 dark in the worst case.
    static let textTertiarySelected = (light: 0x5C554B, dark: 0xBDB5AB)
    /// Use this solid colour for body-sized previews where layered opacity could undermine contrast.
    static let codeText = (light: 0x4A453E, dark: 0xC4BCB2)
    static let danger = (light: 0xC2371F, dark: 0xFF6B5A)
    /// Success ink clears WCAG AA for small text on the paper and raised surfaces.
    static let success = (light: 0x25704A, dark: 0x48BB78)
    /// Success as a badge fill. Its paired `onSuccess` ink clears WCAG AA for small text:
    /// 5.23:1 in light appearance and 7.25:1 in dark appearance.
    static let successFill = (light: 0x2C7A52, dark: 0x48BB78)
    static let onSuccess = (light: 0xFFFFFF, dark: 0x1A1916)
    /// "Large" badge background; pairs with white text at full opacity (5.02:1 light,
    /// 5.18:1 dark, both clear AA for small text).
    static let oversize = (light: 0xB45309, dark: 0xC2410C)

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
