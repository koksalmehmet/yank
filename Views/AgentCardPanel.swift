// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Charts
import SwiftUI

/// An agent's answer, drawn as a table, a list or a chart, with the buttons the agent offered.
struct AgentCardView: View {
    let card: AgentCard
    let copy: (String) -> Void
    let close: () -> Void

    private static let chartHeight: CGFloat = 180
    private static let maxHeight: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            if let title = card.title {
                Text(title)
                    .font(.system(size: TypeScale.body, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            ScrollView { content.frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: Self.maxHeight)
            HStack(spacing: Space.sm) {
                if let footer = card.footer {
                    Text(footer).font(.system(size: TypeScale.control)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: Space.md)
                ForEach(card.actions, id: \.title) { action in
                    Button(action.title) { copy(action.copy) }
                }
                Button("Copy") { copy(card.plainText) }
                Button("Close", action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(Space.xl)
        .frame(width: 560)
        .background(Color.yankSurface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.title ?? "Answer")
    }

    @ViewBuilder
    private var content: some View {
        switch card.body {
        case let .table(columns, rows):
            Grid(alignment: .leading, horizontalSpacing: Space.lg, verticalSpacing: Space.sm) {
                GridRow {
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                        Text(column).font(.system(size: TypeScale.control, weight: .semibold)).foregroundStyle(.secondary)
                    }
                }
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(cell).font(.system(size: TypeScale.body))
                        }
                    }
                }
            }
        case let .list(items):
            VStack(alignment: .leading, spacing: Space.sm) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(item.title).font(.system(size: TypeScale.body))
                        if let detail = item.detail {
                            Text(detail).font(.system(size: TypeScale.control)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        case let .chart(isLine, points):
            Chart(Array(points.enumerated()), id: \.offset) { _, point in
                if isLine {
                    LineMark(x: .value("Label", point.label), y: .value("Value", point.value))
                } else {
                    BarMark(x: .value("Label", point.label), y: .value("Value", point.value))
                }
            }
            .frame(height: Self.chartHeight)
            .accessibilityLabel(card.plainText)
        case let .text(text):
            Text(text).font(.system(size: TypeScale.body)).textSelection(.enabled)
        }
    }
}

/// Shows one card in a panel in the upper middle of the screen the pointer is on. A new card replaces the old.
@MainActor
final class AgentCardPresenter {
    private static let topShare: CGFloat = 0.62
    private var panel: LauncherPanel?
    private let hud = YankActionHUD()

    func show(_ card: AgentCard) {
        close()
        let view = NSHostingView(rootView: AgentCardView(
            card: card,
            copy: { [weak self] text in self?.copy(text) },
            close: { [weak self] in self?.close() }
        ))
        let size = view.fittingSize
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let origin = NSPoint(x: frame.midX - size.width / 2, y: frame.minY + frame.height * Self.topShare - size.height)
        let panel = LauncherPanel(contentRect: NSRect(origin: origin, size: size),
                                  styleMask: [.borderless, .nonactivatingPanel], accessibilityTitle: "Answer")
        panel.installContent(view)
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
    }

    private func copy(_ text: String) {
        guard PasteController.copyTextToClipboard(text) != nil else {
            hud.show(.init(message: "Could not copy"), on: panel?.screen)
            return
        }
        hud.show(.init(message: "Copied"), on: panel?.screen)
    }
}
