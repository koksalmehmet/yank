// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct YankWordmark: View {
    #if os(iOS)
    var size: CGFloat = IOSType.wordmark
    #else
    var size: CGFloat = TypeScale.display
    #endif
    var dotColor: Color? = nil
    var pulseTrigger: Int = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dotScale: CGFloat = 1

    var body: some View {
        HStack(spacing: 0) {
            Text("Yank").foregroundStyle(.primary)
            Text(".")
                .foregroundStyle(dotColor.map(AnyShapeStyle.init) ?? AnyShapeStyle(.tint))
                .scaleEffect(dotScale)
        }
        .font(.system(size: size, weight: .semibold, design: .serif))
        .accessibilityElement()
        .accessibilityLabel("Yank")
        .onChange(of: pulseTrigger) { _, _ in
            guard !reduceMotion else { return }
            withAnimation(.spring(response: 0.16, dampingFraction: 0.55)) {
                dotScale = 1.32
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                withAnimation(.spring(response: 0.18, dampingFraction: 0.72)) {
                    dotScale = 1
                }
            }
        }
    }
}

struct YankBrandGlyph: View {
    var size: CGFloat

    var body: some View {
        Image("BrandGlyph")
            .renderingMode(.original)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
