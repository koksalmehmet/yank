// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The sheet the share extension shows from the bottom: what happened, with Undo and Done.
struct ShareConfirmationView: View {
    enum Outcome: Equatable {
        case saving
        case saved(excerpt: String)
        case partial(saved: Int, total: Int, reason: String?)
        case failed(reason: String? = nil)
        case undoFailed

        var headline: String {
            switch self {
            case .saving: return "Saving…"
            case .saved: return "Saved to Yank"
            case let .partial(saved, total, _): return "Saved \(saved) of \(total)"
            case .failed: return "Couldn't save"
            case .undoFailed: return "Couldn't undo"
            }
        }

        var isProblem: Bool {
            switch self {
            case .saving, .saved: return false
            case .partial, .failed, .undoFailed: return true
            }
        }

        var staysUntilDismissed: Bool { isProblem }

        var reason: String? {
            switch self {
            case .saving, .saved: return nil
            case let .partial(_, _, reason), let .failed(reason): return reason
            case .undoFailed: return "Open Yank and delete the clip from its history."
            }
        }

        var accessibilityText: String {
            switch self {
            case .saving: return headline
            case let .saved(excerpt): return excerpt.isEmpty ? headline : "\(headline). \(excerpt)"
            case .partial, .failed, .undoFailed:
                guard let reason else { return headline }
                return "\(headline). \(reason)"
            }
        }
    }

    let outcome: Outcome
    var onUndo: (() -> Void)?
    var onDone: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    private static let scrimOpacity = 0.2
    private static let iconSize: CGFloat = 28
    private static let iconGlyphSize: CGFloat = 16
    private static let detailSpacing: CGFloat = 10
    private static let buttonSpacing: CGFloat = 8
    private static let hiddenOffset: CGFloat = 300

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(Self.scrimOpacity).ignoresSafeArea()
            sheet
                .offset(y: appeared || reduceMotion ? 0 : Self.hiddenOffset)
        }
        .onAppear {
            if reduceMotion {
                appeared = true
            } else {
                withAnimation(IOSMotion.snappy(reduceMotion)) { appeared = true }
            }
        }
    }

    private var sheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Self.detailSpacing) {
                header
                detail
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(outcome.accessibilityText)

            if showsButtons {
                buttons.padding(.top, Space.xxxl)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.xxxl)
        .background(
            Color(.systemBackground)
                .clipShape(UnevenRoundedRectangle(
                    topLeadingRadius: IOSMetric.sheetRadius,
                    topTrailingRadius: IOSMetric.sheetRadius,
                    style: .continuous
                ))
                .shadow(color: .black.opacity(0.12), radius: 30, y: -8)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var header: some View {
        HStack(spacing: Space.lg) {
            icon
            Text(outcome.headline)
                .font(.yank(.body, weight: .semibold))
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder private var icon: some View {
        if case .saving = outcome {
            ProgressView().frame(width: Self.iconSize, height: Self.iconSize)
        } else {
            Image(systemName: outcome.isProblem ? "exclamationmark" : "checkmark")
                .font(.system(size: Self.iconGlyphSize, weight: .bold))
                .foregroundStyle(Color.yankOnSuccess)
                .frame(width: Self.iconSize, height: Self.iconSize)
                .background(outcome.isProblem ? Color.yankDanger : Color.yankSuccess, in: Circle())
        }
    }

    @ViewBuilder private var detail: some View {
        if case let .saved(excerpt) = outcome, !excerpt.isEmpty {
            Text(excerpt)
                .font(.yank(.subheadline))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        if let reason = outcome.reason {
            Text(reason)
                .font(.yank(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var showsButtons: Bool {
        if case .saving = outcome { return false }
        return true
    }

    private var buttons: some View {
        HStack(spacing: Self.buttonSpacing) {
            if case .saved = outcome, let onUndo {
                Button(action: onUndo) {
                    buttonLabel("Undo")
                        .foregroundStyle(.primary)
                        .background(Color.yankSubtleFill, in: buttonShape)
                }
                .buttonStyle(.plain)
            }
            Button {
                onDone?()
            } label: {
                buttonLabel("Done")
                    .foregroundStyle(Color.yankAmberInk)
                    .background(Color.yankAmber, in: buttonShape)
            }
            .buttonStyle(.plain)
        }
    }

    private var buttonShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous)
    }

    private func buttonLabel(_ title: String) -> some View {
        Text(title)
            .font(.yank(.body, weight: .semibold))
            .frame(maxWidth: .infinity, minHeight: IOSMetric.primaryButtonHeight)
            .contentShape(Rectangle())
    }
}
