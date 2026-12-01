// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct EmptyStateView<Content: View>: View {
    var glyphOpacity: Double = 0.6
    var animatesIn: Bool = true
    @ViewBuilder var content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        VStack(spacing: Space.md) {
            content()
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Space.xxxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(appeared ? 1 : (animatesIn ? 0 : 1))
        .scaleEffect(appeared ? 1 : (animatesIn && !reduceMotion ? MotionScale.summon : 1))
        .onAppear {
            if animatesIn {
                withAnimation(IOSMotion.present(reduceMotion)) { appeared = true }
            } else {
                appeared = true
            }
        }
    }
}
