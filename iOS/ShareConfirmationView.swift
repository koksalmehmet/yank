// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct ShareConfirmationView: View {
    enum Outcome: Equatable {
        case saved(excerpt: String)
        case partial(saved: Int, total: Int, reason: String?)
        case failed(reason: String? = nil)

        var glyph: String {
            switch self {
            case .saved: return "checkmark.circle.fill"
            case .partial, .failed: return "exclamationmark.triangle.fill"
            }
        }

        var headline: String {
            switch self {
            case .saved: return "Saved to Yank"
            case let .partial(saved, total, _): return "Saved \(saved) of \(total)"
            case .failed: return "Couldn't save"
            }
        }

        var staysUntilDismissed: Bool {
            switch self {
            case .saved: return false
            case .partial, .failed: return true
            }
        }
    }

    let outcome: Outcome
    var onDone: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var appeared = false
    @AccessibilityFocusState private var doneHasFocus: Bool

    private static let cardCornerRadius: CGFloat = 18

    var body: some View {
        VStack(spacing: Space.lg) {
            Image(systemName: outcome.glyph)
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(glyphStyle)
                .symbolRenderingMode(.hierarchical)
                .symbolEffect(.bounce, value: appeared && !reduceMotion)
                .accessibilityHidden(true)

            if outcome.staysUntilDismissed {
                messageColumn
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(accessibilityLabel)
                doneButton
            } else {
                messageColumn
            }

            YankWordmark(size: 16, dotColor: AppTheme.amber.color)
                .opacity(0.75)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Space.xxl)
        .padding(.horizontal, Space.xxxl)
        .background(cardSurface)
        .shadow(color: .black.opacity(0.14), radius: 22, y: 8)
        .padding(Space.xxl)
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared || reduceMotion ? 1 : 0.94)
        .accessibilityElement(children: outcome.staysUntilDismissed ? .contain : .combine)
        .modifier(SuccessAccessibilityLabel(label: outcome.staysUntilDismissed ? nil : accessibilityLabel))
        .onAppear { withAnimation(IOSMotion.snappy(reduceMotion)) { appeared = true } }
    }

    @ViewBuilder private var cardSurface: some View {
        if reduceTransparency {
            RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous)
                .fill(Color.yankRaised)
                .overlay(
                    RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous)
                        .strokeBorder(Color.yankHairline, lineWidth: Hairline.width)
                )
        } else if #available(iOS 26.0, *) {
            RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous)
                .fill(.clear)
                .glassEffect(.regular, in: .rect(cornerRadius: Self.cardCornerRadius))
        } else {
            RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous)
                        .strokeBorder(Color.yankHairline, lineWidth: Hairline.width)
                )
        }
    }

    private var messageColumn: some View {
        VStack(spacing: Space.xs) {
            Text(outcome.headline)
                .font(.yank(.headline))
                .foregroundStyle(.primary)

            if case let .saved(excerpt) = outcome, !excerpt.isEmpty {
                Text(excerpt)
                    .font(.yank(.subheadline))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }

            if let reason = failureReason {
                Text(reason)
                    .font(.yank(.footnote))
                    .foregroundStyle(Color.yankDanger)
                    .lineLimit(4)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var doneButton: some View {
        Button {
            onDone?()
        } label: {
            Text("Done")
                .font(.yank(.headline))
                .foregroundStyle(AppTheme.amber.onAccent)
                .frame(maxWidth: .infinity, minHeight: ControlTarget.touch)
                .background(AppTheme.amber.color, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityFocused($doneHasFocus)
        .task { doneHasFocus = true }
    }

    private var failureReason: String? {
        switch outcome {
        case let .failed(reason), let .partial(_, _, reason): return reason
        case .saved: return nil
        }
    }

    private var glyphStyle: AnyShapeStyle {
        switch outcome {
        case .failed, .partial: return AnyShapeStyle(Color.yankDanger)
        case .saved: return AnyShapeStyle(AppTheme.amber.foreground)
        }
    }

    private var accessibilityLabel: String {
        switch outcome {
        case let .saved(excerpt) where !excerpt.isEmpty: return "Saved to Yank. \(excerpt)"
        case .saved: return "Saved to Yank"
        case let .partial(saved, total, reason): return Self.partialAnnouncement(saved: saved, total: total, reason: reason)
        case let .failed(reason?): return "Couldn't save to Yank. \(reason)"
        case .failed: return "Couldn't save to Yank"
        }
    }

    static func partialAnnouncement(saved: Int, total: Int, reason: String?) -> String {
        let headline = "Saved \(saved) of \(total)"
        guard let reason else { return headline }
        return "\(headline). \(reason)"
    }
}

private struct SuccessAccessibilityLabel: ViewModifier {
    let label: String?

    func body(content: Content) -> some View {
        if let label {
            content.accessibilityLabel(label)
        } else {
            content
        }
    }
}
