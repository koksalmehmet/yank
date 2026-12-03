// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct AITagChip: View {
    let label: String
    var onPromote: (() -> Void)? = nil
    /// Use selection-aware text contrast when the chip is drawn on a selection fill.
    var onSelection: Bool = false

    private var inkColor: Color { onSelection ? .yankTextTertiarySelected : .yankTextTertiary }

    private var chipFont: Font {
        #if os(iOS)
        .yank(.caption2)
        #else
        .system(size: TypeScale.micro)
        #endif
    }

    var body: some View {
        if let onPromote {
            Button(action: onPromote) { chip }
                .buttonStyle(.plain)
                .frame(minWidth: ControlTarget.platformMinimum, minHeight: ControlTarget.platformMinimum)
                .contentShape(Capsule())
                .help("Add “\(label)” as a tag")
                .accessibilityLabel("Suggested tag \(label)")
                .accessibilityHint("Adds it as a tag")
        } else {
            chip.accessibilityLabel("Suggested tag \(label)")
        }
    }

    private var chip: some View {
        HStack(spacing: Space.xs) {
            Circle()
                .strokeBorder(inkColor, lineWidth: Hairline.width)
                .frame(width: 6, height: 6)
            Text(label).font(chipFont)
        }
        .foregroundColor(inkColor)
        .padding(.horizontal, Space.sm)
        .padding(.vertical, Space.xxs)
        .overlay(
            Capsule().strokeBorder(Color.yankHairline,
                                   style: StrokeStyle(lineWidth: Hairline.width, dash: [3, 2]))
        )
        .contentShape(Capsule())
    }
}
