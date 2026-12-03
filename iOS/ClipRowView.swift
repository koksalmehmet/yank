// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct ClipRowView: View {
    let item: ClipboardItem
    let store: ClipStore
    var isPressed = false
    var isHighlighted = false
    var isSelected = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var kind: ClipKind { item.kind }

    var body: some View {
        HStack(alignment: .center, spacing: IOSMetric.rowContentSpacing) {
            preview
            VStack(alignment: .leading, spacing: Space.xxs) {
                primaryText
                secondaryText
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, IOSMetric.rowHorizontalPadding)
        .padding(.vertical, Space.md)
        .frame(minHeight: IOSMetric.rowMinHeight)
        .background(rowFill)
        .contentShape(Rectangle())
        .animation(IOSMotion.quick(reduceMotion), value: isPressed)
        .animation(IOSMotion.quick(reduceMotion), value: isHighlighted)
        .animation(IOSMotion.state(reduceMotion), value: isSelected)
    }

    private var rowFill: Color {
        if isPressed { return Color.primary.opacity(0.06) }
        if isSelected { return Color.accentColor.opacity(0.12) }
        if isHighlighted { return Color.accentColor.opacity(0.08) }
        return .clear
    }

    @ViewBuilder private var preview: some View {
        switch kind {
        case let .color(color, _):
            RoundedRectangle(cornerRadius: IOSMetric.rowPreviewRadius, style: .continuous)
                .fill(color)
                .frame(width: IOSMetric.rowPreviewSize, height: IOSMetric.rowPreviewSize)
                .overlay(
                    RoundedRectangle(cornerRadius: IOSMetric.rowPreviewRadius, style: .continuous)
                        .strokeBorder(Color.yankSubtleBorder, lineWidth: Hairline.width)
                )
                .accessibilityHidden(true)
        case .image:
            ClipThumbnailView(item: item, store: store)
                .frame(width: IOSMetric.rowPreviewSize, height: IOSMetric.rowPreviewSize)
                .clipShape(RoundedRectangle(cornerRadius: IOSMetric.rowPreviewRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: IOSMetric.rowPreviewRadius, style: .continuous)
                        .strokeBorder(Color.yankSubtleBorder, lineWidth: Hairline.width)
                )
                .accessibilityHidden(true)
        case .link:
            Circle()
                .strokeBorder(Color.yankHairline, lineWidth: 1)
                .frame(width: IOSMetric.rowPreviewSize, height: IOSMetric.rowPreviewSize)
                .overlay {
                    Image(systemName: "globe")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)
        case .code:
            Text("$_")
                .font(.system(size: 17, weight: .regular, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: IOSMetric.rowPreviewSize, height: IOSMetric.rowPreviewSize)
                .accessibilityHidden(true)
        default:
            ClipSourceIconView(sourceApp: item.sourceApp, fallbackGlyph: kind.glyph)
        }
    }

    @ViewBuilder private var primaryText: some View {
        switch kind {
        case let .link(url):
            Text(url.absoluteString)
                .font(.yank(.body))
                .foregroundStyle(.primary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .truncationMode(.tail)
        case .code:
            Text(item.excerpt)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .truncationMode(.tail)
        case .image:
            Text(item.recognizedText.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") } ?? "Image")
                .font(.yank(.body))
                .foregroundStyle(.primary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .truncationMode(.tail)
        default:
            Text(item.excerpt)
                .font(.yank(.body))
                .foregroundStyle(.primary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder private var secondaryText: some View {
        let subtitle = subtitleLabel
        if !subtitle.isEmpty || item.isBookmarked {
            HStack(spacing: Space.xs) {
                if item.isBookmarked {
                    Image(systemName: "bookmark.fill")
                        .font(.yank(.caption2))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.yank(.footnote))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
    }

    private var subtitleLabel: String {
        let source = item.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSource = source != nil && !(source?.isEmpty ?? true)
        if item.isPinned {
            return hasSource ? (source ?? "") : item.relativeAge
        }
        if let source, hasSource {
            return "\(source) · \(item.relativeAge)"
        }
        return item.relativeAge
    }
}
