// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// One line per clip: kind mark, text, and the age on the right.
struct ClipRowView: View {
    let item: ClipboardItem
    let store: ClipStore
    var isPressed = false
    var isHighlighted = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var kind: ClipKind { item.kind }
    private var lineLimit: Int { dynamicTypeSize.isAccessibilitySize ? 3 : 1 }

    var body: some View {
        HStack(spacing: Space.lg) {
            ClipMark(item: item, store: store, foreground: isHighlighted ? .yankInk : .yankTextTertiary)
            title
                .foregroundStyle(isHighlighted ? Color.yankInk : .yankText)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text([item.deviceName, item.relativeAge].compactMap { $0 }.joined(separator: " · "))
                .font(.yank(.footnote))
                .foregroundStyle(isHighlighted ? Color.yankInk : .yankTextTertiary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, IOSMetric.rowHorizontalPadding)
        .frame(minHeight: IOSMetric.listRowHeight)
        .background(rowFill)
        .contentShape(Rectangle())
        .animation(IOSMotion.quick(reduceMotion), value: isPressed)
        .animation(IOSMotion.quick(reduceMotion), value: isHighlighted)
    }

    private var rowFill: Color {
        if isHighlighted { return .yankHighlight }
        if isPressed { return .yankSubtleFill }
        return .clear
    }

    @ViewBuilder private var title: some View {
        switch kind {
        case .code:
            Text(item.excerpt)
                .font(.system(.subheadline, design: .monospaced))
                .lineLimit(lineLimit)
        case .image:
            Text(item.recognizedText.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") } ?? "Image")
                .font(.yank(.body))
                .lineLimit(lineLimit)
        case let .link(url):
            Text(url.absoluteString)
                .font(.yank(.body))
                .lineLimit(lineLimit)
        default:
            Text(item.excerpt)
                .font(.yank(.body))
                .lineLimit(lineLimit)
        }
    }
}

/// The 22 pt mark in front of a clip: lines for text, code brackets, a globe for links,
/// the colour itself for a colour, the picture for an image.
struct ClipMark: View {
    let item: ClipboardItem
    let store: ClipStore

    var foreground = Color.yankTextTertiary

    private static let swatchSize: CGFloat = 20
    private static let swatchRadius = Radius.sm
    private static let thumbnailRadius = Radius.sm
    private static let glyphSize: CGFloat = 18

    var body: some View {
        Group {
            switch item.kind {
            case let .color(color, _):
                RoundedRectangle(cornerRadius: Self.swatchRadius, style: .continuous)
                    .fill(color)
                    .frame(width: Self.swatchSize, height: Self.swatchSize)
            case .image:
                ClipThumbnailView(item: item, store: store)
                    .frame(width: IOSMetric.listIconSize, height: IOSMetric.listIconSize)
                    .clipShape(RoundedRectangle(cornerRadius: Self.thumbnailRadius, style: .continuous))
            case .link:
                glyph("globe")
            case .code:
                glyph("chevron.left.forwardslash.chevron.right")
            default:
                glyph("text.alignleft")
            }
        }
        .frame(width: IOSMetric.listIconSize, height: IOSMetric.listIconSize)
        .accessibilityHidden(true)
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: Self.glyphSize, weight: .regular))
            .foregroundStyle(foreground)
    }
}
