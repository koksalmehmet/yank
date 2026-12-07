// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct KeyboardStatusView: View {
    enum Mode: Equatable {
        case empty
        case noSaved
        case storageError
        case locked
    }

    let mode: Mode
    var onOpenYank: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        VStack(spacing: mode == .locked ? Space.md : Space.xs) {
            if mode == .locked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }

            Text(title)
                .font(.yank(.subheadline, weight: .semibold))
                .foregroundStyle(mode == .storageError ? Color.yankDanger : .primary)
                .multilineTextAlignment(.center)

            if let subtitle {
                Text(subtitle)
                    .font(.yank(.footnote))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if let onOpenYank, mode == .locked || mode == .noSaved {
                Button(action: onOpenYank) {
                    Text(mode == .noSaved ? "Add to Saved" : "Open Yank")
                        .font(.yank(.footnote, weight: .semibold))
                        .foregroundStyle(AppTheme.amber.onAccent)
                        .padding(.horizontal, Space.xl)
                        .frame(minHeight: ControlTarget.touch)
                        .background(AppTheme.amber.color, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 120)
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.md)
        .opacity(appeared || reduceMotion ? 1 : 0)
        .accessibilityElement(children: onOpenYank == nil ? .combine : .contain)
        .onAppear {
            if reduceMotion {
                appeared = true
            } else {
                withAnimation(IOSMotion.quick(reduceMotion)) { appeared = true }
            }
        }
    }

    private var title: String {
        switch mode {
        case .empty:        "No clips yet"
        case .noSaved:      "Nothing saved yet"
        case .storageError: "Storage unavailable"
        case .locked:       "Open Yank to unlock"
        }
    }

    private var subtitle: String? {
        switch mode {
        case .empty:        "Copy or share text in Yank to paste it here."
        case .noSaved:      "Save a clip in Yank to paste it here."
        case .storageError: "Open Yank to restore shared storage."
        case .locked:       nil
        }
    }
}
