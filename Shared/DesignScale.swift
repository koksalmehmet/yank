// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreGraphics


// MARK: - Spacing (2pt base grid)

enum Space {
    /// Use this off-grid value for small decorative insets only.
    static let hair: CGFloat = 3
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let sm: CGFloat = 6
    static let md: CGFloat = 8
    static let lg: CGFloat = 12
    static let xl: CGFloat = 16
    static let xxl: CGFloat = 20
    static let xxxl: CGFloat = 24
}

// MARK: - Corner radius

enum Radius {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 6
    static let md: CGFloat = 9
    static let lg: CGFloat = 13
    static let inset: CGFloat = 12
    static let field: CGFloat = 14
    static let card: CGFloat = 18
    static let keyboardBar: CGFloat = 20
    static let identity: CGFloat = 22
    static let block: CGFloat = 28
    static let window = card
    static let launcherWindow = block
}

// MARK: - Icon sizing

enum IconSize {
    static let clipRow: CGFloat = 30
    static let emptyState: CGFloat = 30
    static let launcherRow: CGFloat = 24
    static let launcherGlyph: CGFloat = 20
}

// MARK: - Stroke widths

enum Stroke {
    static let focusRing: CGFloat = 1.5
}

// MARK: - Motion scales

enum MotionScale {
    static let summon: CGFloat = 0.96
}

// MARK: - Control targets

/// Reserve the full interactive area even for small glyphs and chips.
enum ControlTarget {
    /// Dense macOS pointer target; matches WCAG 2.5.8's compact minimum.
    static let compact: CGFloat = 24

    /// iOS/iPadOS touch target; matches Apple's 44pt HIG expectation.
    static let touch: CGFloat = 44

    #if os(iOS)
    static let platformMinimum: CGFloat = touch
    #else
    static let platformMinimum: CGFloat = compact
    #endif
}

// MARK: - Hairline

/// AppKit and UIKit round this width to a device pixel.
enum Hairline {
    static let width: CGFloat = 0.5
}

// MARK: - Motion curves

enum MotionCurve {
    static let expoOut: (x1: Double, y1: Double, x2: Double, y2: Double) = (0.16, 1, 0.3, 1)
    static let quartOut: (x1: Double, y1: Double, x2: Double, y2: Double) = (0.25, 1, 0.5, 1)
}

/// Keep the duration constants available to the app extensions.
enum MotionDuration {
    static let instant = 0.10
    static let quick = 0.14
    static let state = 0.20
    static let present = 0.24
    static let navigation = 0.28
}

enum TypeScale {
    static let caption: CGFloat = 13
    static let body: CGFloat = 16
    static let title: CGFloat = 22
    static let display: CGFloat = 28
    static let statement: CGFloat = 40

    static let micro = caption
    static let control = caption
    static let input = body
    static let stat = title
}

enum YankTile {
    static let size = ControlTarget.touch
    static let radius = Radius.field
    static let mark: CGFloat = 28
    static let smallSize: CGFloat = 36
    static let smallRadius: CGFloat = 11
    static let smallMark: CGFloat = 22
}
