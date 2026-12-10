// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Charts
import SwiftUI

/// An agent's answer as the launcher shows it: the question, the card, and who answered and how long it took.
struct AgentAnswer: Equatable {
    let card: AgentCard
    let question: String
    let agent: String
    /// How long the agent took, measured by Yank.
    let seconds: Int

    var footer: String { "\(agent) on this Mac · \(seconds) s" }

    /// What the copy button is called: a table copies as tab-separated text, any other card as plain text.
    var copyTitle: String {
        if case .table = card.body { "Copy as table" } else { "Copy" }
    }
}

/// An agent's answer drawn in the launcher panel in place of the results: the question where the search field
/// is, the card under it, and the buttons the card offers. Esc goes back.
struct LauncherAgentCardView: View {
    let answer: AgentAnswer
    let maxHeight: CGFloat
    let onCopy: (String) -> Void
    let onAskAgain: () -> Void
    let onReview: (String) -> Void

    private static let chartHeight: CGFloat = 180
    private static let footerHeight: CGFloat = 48

    private var card: AgentCard { answer.card }

    var body: some View {
        VStack(spacing: 0) {
            question
            LauncherRule()
            ScrollView {
                content
                    .padding(.horizontal, Space.lg)
                    .padding(.vertical, Space.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: max(0, maxHeight - LauncherLayout.searchHeight - Self.footerHeight))
            LauncherRule()
            footer
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.title ?? "Answer")
    }

    private var question: some View {
        HStack(spacing: Space.lg) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: LauncherLayout.fieldType))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(answer.question)
                .font(.yankBody(LauncherLayout.fieldType))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.xl)
        .frame(height: LauncherLayout.searchHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Question")
        .accessibilityValue(answer.question)
    }

    private var footer: some View {
        HStack(spacing: Space.md) {
            Text(answer.footer)
                .font(.yankBody(TypeScale.caption))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: Space.md)
            ForEach(Array(card.actions.enumerated()), id: \.offset) { _, action in
                switch action.effect {
                case .copy(let text): Button(action.title) { onCopy(text) }
                case .review(let request): Button("Review \(action.title)") { onReview(request) }
                }
            }
            Button(answer.copyTitle) { onCopy(card.plainText) }
            Button("Ask again", action: onAskAgain)
        }
        .padding(.leading, Space.xl)
        .padding(.trailing, Space.lg)
        .frame(height: Self.footerHeight)
    }

    @ViewBuilder
    private var content: some View {
        switch card.body {
        case let .table(columns, rows):
            Grid(alignment: .leading, horizontalSpacing: Space.xl, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                        Text(column)
                            .font(.yankBody(TypeScale.caption, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, Space.sm)
                    }
                }
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(cell)
                                .font(.yankBody(TypeScale.body))
                                .frame(height: LauncherLayout.rowHeight)
                        }
                    }
                    Divider()
                }
            }
            .padding(.horizontal, Space.md)
        case let .list(items):
            VStack(alignment: .leading, spacing: Space.sm) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(item.title).font(.yankBody(TypeScale.body))
                        if let detail = item.detail {
                            Text(detail).font(.yankBody(TypeScale.control)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, Space.md)
        case let .chart(isLine, points):
            Chart(Array(points.enumerated()), id: \.offset) { _, point in
                if isLine {
                    LineMark(x: .value("Label", point.label), y: .value("Value", point.value))
                } else {
                    BarMark(x: .value("Label", point.label), y: .value("Value", point.value))
                }
            }
            .frame(height: Self.chartHeight)
            .padding(.horizontal, Space.md)
            .accessibilityLabel(card.plainText)
        case let .text(text):
            Text(text)
                .font(.yankBody(TypeScale.body))
                .textSelection(.enabled)
                .padding(.horizontal, Space.md)
        }
    }
}
