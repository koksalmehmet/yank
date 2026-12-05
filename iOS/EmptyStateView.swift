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
        .opacity(appeared || reduceMotion || !animatesIn ? 1 : 0)
        .scaleEffect(appeared || reduceMotion || !animatesIn ? 1 : MotionScale.summon)
        .onAppear {
            if animatesIn && !reduceMotion {
                withAnimation(IOSMotion.present(reduceMotion)) { appeared = true }
            } else {
                appeared = true
            }
        }
    }
}
