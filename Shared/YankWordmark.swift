// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct YankWordmark: View {
    var body: some View {
        HStack(spacing: Space.lg) {
            YankBrandGlyph()
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text("Yank")
                    .font(.yankHeading(TypeScale.display, prominent: true))
                    .tracking(-TypeScale.display * 0.03)
                    .foregroundStyle(Color.yankSand)
                Text("by Istanoz")
                    .font(.yankBody(TypeScale.caption, weight: .bold))
                    .foregroundStyle(Color.yankHighlight)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Yank by Istanoz")
    }
}

struct YankBrandGlyph: View {
    var body: some View {
        Image("YankMark")
            .resizable()
            .scaledToFit()
            .frame(width: YankTile.size, height: YankTile.size)
            .accessibilityHidden(true)
    }
}
