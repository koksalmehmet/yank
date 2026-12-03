// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

enum AppLockMotion {
    static let unlockBlurRadius: CGFloat = 10
    static let unlockDuration: Double = 0.28
    static let unlockInitialOpacity: Double = 0.72
}

struct AppLockPromptView: View {
    let title: String
    let isAuthenticating: Bool
    let errorMessage: String?
    let onUnlock: () -> Void

    var body: some View {
        VStack(spacing: Space.lg) {
            Image(systemName: "lock.fill")
                .font(.system(size: TypeScale.display, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(title)
                .font(.system(size: TypeScale.input, weight: .semibold))

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: TypeScale.control))
                    .foregroundStyle(Color.yankDanger)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button(action: onUnlock) {
                Text(isAuthenticating ? "Unlocking…" : "Unlock")
                    .font(.system(size: TypeScale.body, weight: .semibold))
                    .foregroundStyle(isAuthenticating ? Color.secondary : AppTheme.active.onAccent)
                    .padding(.horizontal, Space.xl)
                    .frame(minHeight: ControlTarget.compact + Space.xs)
                    .background(
                        isAuthenticating ? Color.yankSubtleFill : AppTheme.active.color,
                        in: RoundedRectangle(cornerRadius: Radius.sm)
                    )
            }
            .buttonStyle(.plain)
            .disabled(isAuthenticating)
        }
        .padding(Space.xxxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct AppLockRevealModifier: ViewModifier {
    let unlockSequence: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var blurRadius: CGFloat = 0
    @State private var contentOpacity: Double = 1

    func body(content: Content) -> some View {
        content
            .blur(radius: reduceMotion ? 0 : blurRadius)
            .opacity(contentOpacity)
            .onChange(of: unlockSequence) { _, _ in
                if reduceMotion {
                    blurRadius = 0
                    contentOpacity = AppLockMotion.unlockInitialOpacity
                    withAnimation(.easeOut(duration: MotionDuration.instant)) {
                        contentOpacity = 1
                    }
                } else {
                    blurRadius = AppLockMotion.unlockBlurRadius
                    contentOpacity = AppLockMotion.unlockInitialOpacity
                    withAnimation(.easeOut(duration: AppLockMotion.unlockDuration)) {
                        blurRadius = 0
                        contentOpacity = 1
                    }
                }
            }
    }
}

extension View {
    func appLockReveal(sequence: Int) -> some View {
        modifier(AppLockRevealModifier(unlockSequence: sequence))
    }
}
