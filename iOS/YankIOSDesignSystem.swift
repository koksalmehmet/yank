// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import UIKit


enum IOSMetric {
    static let bannerRadius: CGFloat = 14
    static let controlRadius: CGFloat = 12
    static let primaryButtonHeight: CGFloat = 50
    static let compactButtonHeight: CGFloat = 36
    static let listIconSize: CGFloat = 22
    static let listRowHeight: CGFloat = 52
    static let toastHeight: CGFloat = 44
    static let sheetRadius: CGFloat = 20
    static let emptyIconSize: CGFloat = 38
    static let unlockIconSize: CGFloat = 52
    static let rowMinHeight: CGFloat = 56
    static let rowPreviewSize: CGFloat = 40
    static let rowPreviewRadius: CGFloat = 9
    static let rowHorizontalPadding: CGFloat = 16
    static let rowContentSpacing: CGFloat = 16
    static let rowSeparatorLeading: CGFloat = rowHorizontalPadding + rowPreviewSize + rowContentSpacing
    static let wordmarkLargeSize: CGFloat = 34
    static let copiedCapsuleHeight: CGFloat = 36
}

enum IOSType {
    /// Clip content (list rows, detail). Used as the base for `@ScaledMetric` so it
    /// still grows with the user's preferred text size; +2 over the 17pt system body.
    static let readingBody: CGFloat = 19
    static let wordmark: CGFloat = 18
}

extension Font {
    /// Bind fonts to Dynamic Type styles so they scale with the user's preferred size.
    static func yank(_ style: Font.TextStyle, weight: Font.Weight = .regular) -> Font {
        .system(style).weight(weight)
    }
}

extension Color {
    static func yankDynamic(light: Int, dark: Int) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(yankRGB: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    static let yankSurface = yankDynamic(light: YankInk.surface.light, dark: YankInk.surface.dark)
    static let yankRaised = yankDynamic(light: YankInk.raised.light, dark: YankInk.raised.dark)
    static let yankHairline = yankDynamic(light: YankInk.hairline.light, dark: YankInk.hairline.dark)
    /// Yank amber: the one accent, for the primary action only.
    static let yankAmber = Color(red: 242 / 255, green: 169 / 255, blue: 0)
    static let yankAmberInk = Color(red: 31 / 255, green: 22 / 255, blue: 0)
    static let yankQuietFill = Color.primary.opacity(0.04)
    static let yankSubtleFill = Color.primary.opacity(0.06)
    static let yankPlaceholderFill = Color.secondary.opacity(0.12)
    /// Hairline on top of media/swatch content where the normal separator is too quiet.
    static let yankSubtleBorder = Color.primary.opacity(0.15)
    /// Strong neutral ring for selected swatches that must read on arbitrary accent fills.
    static let yankStrongSwatchBorder = Color.primary.opacity(0.85)
    static let yankMultiSelect = Color.primary.opacity(0.12)
    static let yankMultiSelectBorder = Color.primary.opacity(0.28)

    static let yankBookmark = yankDynamic(light: YankInk.bookmark.light, dark: YankInk.bookmark.dark)
    /// Bookmark as a swipe-action fill (white glyph on gold) — darker than the on-paper
    /// glyph so white clears AA (5.38:1) rather than the 1.5:1 the lighter glyph gold gives.
    static let yankBookmarkFill = yankDynamic(light: YankInk.bookmarkFill.light, dark: YankInk.bookmarkFill.dark)
    /// Use `yankTextTertiarySelected` on a selection fill to preserve text contrast.
    static let yankTextTertiary = yankDynamic(light: YankInk.textTertiary.light, dark: YankInk.textTertiary.dark)
    /// Tertiary text on a selection or highlight fill — keeps small labels AA-legible on the tint.
    static let yankTextTertiarySelected = yankDynamic(
        light: YankInk.textTertiarySelected.light, dark: YankInk.textTertiarySelected.dark)
    /// Use solid ink for monospaced previews and long excerpts to preserve contrast in dark mode.
    static let yankCodeText = yankDynamic(light: YankInk.codeText.light, dark: YankInk.codeText.dark)
    static let yankDanger = yankDynamic(light: YankInk.danger.light, dark: YankInk.danger.dark)
    static let yankOversize = yankDynamic(light: YankInk.oversize.light, dark: YankInk.oversize.dark)
    static let yankSuccess = yankDynamic(light: YankInk.success.light, dark: YankInk.success.dark)
    static let yankSuccessFill = yankDynamic(light: YankInk.successFill.light, dark: YankInk.successFill.dark)
    static let yankOnSuccess = yankDynamic(light: YankInk.onSuccess.light, dark: YankInk.onSuccess.dark)
}

// MARK: - Motion

enum IOSMotion {
    static let cardScale: CGFloat = 0.992

    private static func quartOut(duration: Double) -> Animation {
        let c = MotionCurve.quartOut
        return .timingCurve(c.x1, c.y1, c.x2, c.y2, duration: duration)
    }

    private static func expoOut(duration: Double) -> Animation {
        let c = MotionCurve.expoOut
        return .timingCurve(c.x1, c.y1, c.x2, c.y2, duration: duration)
    }

    static func quick(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : quartOut(duration: MotionDuration.quick)
    }

    static func state(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : quartOut(duration: MotionDuration.state)
    }

    static func present(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : expoOut(duration: MotionDuration.present)
    }

    static func spring(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84)
    }

    static func snappy(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.82)
    }

    @MainActor
    private static let selectionGenerator: UISelectionFeedbackGenerator = {
        let g = UISelectionFeedbackGenerator()
        g.prepare()
        return g
    }()

    @MainActor
    private static let lightImpactGenerator: UIImpactFeedbackGenerator = {
        let g = UIImpactFeedbackGenerator(style: .light)
        g.prepare()
        return g
    }()

    @MainActor
    static func lightImpact(enabled: Bool = true) {
        guard enabled else { return }
        lightImpactGenerator.impactOccurred()
        lightImpactGenerator.prepare()
    }

    @MainActor
    static func selectionFeedback(enabled: Bool = true) {
        guard enabled else { return }
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }

    @MainActor
    static func successFeedback(enabled: Bool = true) {
        guard enabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    @MainActor
    static func warningFeedback(enabled: Bool = true) {
        guard enabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
}

private extension UIColor {
    convenience init(yankRGB rgb: Int) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}
