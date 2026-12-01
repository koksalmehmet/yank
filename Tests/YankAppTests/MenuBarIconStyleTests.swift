// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI
import Testing
@testable import Yank

@Suite("Menu bar icon style")
@MainActor
struct MenuBarIconStyleTests {
    @Test func savedStyleDefaultsToColor() {
        #expect(MenuBarIconStyle.initialStyle(storedRawValue: nil) == .color)
        #expect(MenuBarIconStyle.initialStyle(storedRawValue: "bogus") == .color)
        #expect(MenuBarIconStyle.initialStyle(storedRawValue: "plain") == .plain)
    }

    @Test func savedValuesStayStable() {
        #expect(MenuBarIconStyle.color.rawValue == "color")
        #expect(MenuBarIconStyle.plain.rawValue == "plain")
    }

    @Test func plainIconWithoutMarksIsASystemTemplate() {
        let image = HubController.glyph(for: state(.plain))

        #expect(image.isTemplate)
        #expect(image.accessibilityDescription == "Yank")
    }

    @Test func attentionKeepsThePlainGlyphAsASystemTemplate() {
        let synced = HubController.glyph(for: state(.plain, syncProblem: true))
        let update = HubController.glyph(for: state(.plain, updateText: "Update available"))

        #expect(synced.isTemplate)
        #expect(update.isTemplate)
        #expect(synced.accessibilityDescription == "Yank, sync problem")
    }

    @Test func pausedIconUsesTheOutlineTemplateInBothStyles() {
        for style in MenuBarIconStyle.allCases {
            let image = HubController.glyph(for: state(style, paused: true))
            #expect(image.isTemplate)
            #expect(image.accessibilityDescription == "Yank, capture paused")
        }
    }

    @Test func readyColorIconIsNotATemplate() {
        #expect(!HubController.glyph(for: state(.color)).isTemplate)
    }

    @Test func bothStylesDrawAVisibleIcon() throws {
        for style in MenuBarIconStyle.allCases {
            let image = HubController.glyph(for: state(style))
            let rep = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            ))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: 36, height: 36))
            NSGraphicsContext.restoreGraphicsState()
            let opaquePixels = (0..<36).flatMap { x in (0..<36).map { y in (x, y) } }
                .filter { (rep.colorAt(x: $0.0, y: $0.1)?.alphaComponent ?? 0) > 0.5 }
            #expect(opaquePixels.count > 100, "The \(style) icon drew almost nothing")
        }
    }

    private func state(
        _ style: MenuBarIconStyle,
        paused: Bool = false,
        updateText: String? = nil,
        syncProblem: Bool = false
    ) -> HubController.IconState {
        HubController.IconState(style: style, paused: paused, updateText: updateText, syncProblem: syncProblem)
    }
}

@Suite("Yank Brand")
@MainActor
struct YankBrandTests {
    @Test("Brand glyph preserves its amber color")
    func brandGlyphPreservesAmberColor() throws {
        let renderer = ImageRenderer(content: YankBrandGlyph(size: 18))
        renderer.scale = 3

        let image = try #require(renderer.nsImage)
        let data = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: data))

        let containsAmberPixel = (0..<bitmap.pixelsHigh).contains { y in
            (0..<bitmap.pixelsWide).contains { x in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return color.alphaComponent > 0.5
                    && color.redComponent > 0.8
                    && color.greenComponent > 0.45
                    && color.greenComponent < 0.9
                    && color.blueComponent < 0.35
            }
        }

        #expect(containsAmberPixel)
    }
}
