// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct ShareConfirmationView: View {
    enum Outcome: Equatable {
        case saving
        case saved(excerpt: String)
        case partial(saved: Int, total: Int, reason: String?)
        case failed(reason: String? = nil)

        var glyph: String {
            switch self {
            case .saving, .saved: return "checkmark.circle.fill"
            case .partial, .failed: return "exclamationmark.triangle.fill"
            }
        }

        var headline: String {
            switch self {
            case .saving: return "Saving…"
            case .saved: return "Saved. It will appear in Yank's history when Yank next opens."
            case let .partial(saved, total, _): return "Saved \(saved) of \(total)"
            case .failed: return "Couldn't save"
            }
        }

        var staysUntilDismissed: Bool {
            switch self {
            case .saving, .saved: return false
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
        GeometryReader { geometry in
            ScrollView {
                card
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .opacity(appeared || reduceMotion ? 1 : 0)
        .onAppear {
            if reduceMotion {
                appeared = true
            } else {
                withAnimation(IOSMotion.snappy(reduceMotion)) { appeared = true }
            }
        }
    }

    private var card: some View {
        VStack(spacing: Space.lg) {
            if case .saving = outcome {
                ProgressView()
                    .controlSize(.large)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: outcome.glyph)
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(glyphStyle)
                    .symbolRenderingMode(.hierarchical)
                    .symbolEffect(.bounce, value: appeared && !reduceMotion)
                    .accessibilityHidden(true)
            }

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
        .scaleEffect(appeared || reduceMotion ? 1 : 0.94)
        .accessibilityElement(children: outcome.staysUntilDismissed ? .contain : .combine)
        .modifier(SuccessAccessibilityLabel(label: outcome.staysUntilDismissed ? nil : accessibilityLabel))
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
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if case let .saved(excerpt) = outcome, !excerpt.isEmpty {
                Text(excerpt)
                    .font(.yank(.subheadline))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let reason = failureReason {
                Text(reason)
                    .font(.yank(.footnote))
                    .foregroundStyle(Color.yankDanger)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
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
        case .saving, .saved: return nil
        }
    }

    private var glyphStyle: AnyShapeStyle {
        switch outcome {
        case .failed, .partial: return AnyShapeStyle(Color.yankDanger)
        case .saving, .saved: return AnyShapeStyle(AppTheme.amber.foreground)
        }
    }

    private var accessibilityLabel: String {
        switch outcome {
        case .saving: return "Saving…"
        case let .saved(excerpt) where !excerpt.isEmpty:
            return "Saved. It will appear in Yank's history when Yank next opens. \(excerpt)"
        case .saved: return "Saved. It will appear in Yank's history when Yank next opens."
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
