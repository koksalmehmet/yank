// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct ClipPeekView: View {
    let item: ClipboardItem
    let store: ClipStore

    @State private var image: UIImage?
    @State private var text = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var kind: ClipKind { item.kind }
    private var displayedText: String { text.isEmpty ? item.textContent ?? "" : text }
    private var metrics: ClipPeekMetrics { .contextMenu }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            preview
        }
        .padding(Space.xxl)
        .frame(width: 300, alignment: .leading)
        .background(Color(.systemBackground))
        .animation(IOSMotion.present(reduceMotion), value: image != nil)
        .task(id: item.id) { await loadPreview() }
    }

    @ViewBuilder private var preview: some View {
        switch kind {
        case let .color(color, raw):
            VStack(alignment: .leading, spacing: Space.md) {
                RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                    .fill(color)
                    .frame(height: metrics.swatchHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.md, style: .continuous)
                            .strokeBorder(Color.yankSubtleBorder, lineWidth: Hairline.width)
                    )
                Text(raw)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.primary)
            }
        case .image:
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: metrics.imageMaxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
                    .accessibilityLabel(item.imageAccessibilityLabel)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: metrics.imagePlaceholderMinHeight)
            }
        case let .link(url):
            VStack(alignment: .leading, spacing: Space.xs) {
                if let host = url.host {
                    Text(host)
                        .font(.yank(.headline))
                        .foregroundStyle(.primary)
                }
                Text(url.absoluteString)
                    .font(.yank(.subheadline))
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .truncationMode(.middle)
            }
        case .code:
            Text(displayedText)
                .font(.system(.subheadline, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(metrics.textLineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
        default:
            Text(displayedText)
                .font(.yank(.body))
                .foregroundStyle(.primary)
                .lineLimit(metrics.textLineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func loadPreview() async {
        image = nil
        text = ""
        if item.type == .image {
            image = await loadImage()
        } else {
            text = await loadText()
        }
    }

    private func loadImage() async -> UIImage? {
        guard let url = store.blobURL(for: item) else { return nil }
        let cgImage = await ThumbnailCache.shared.loadThumbnail(for: item.id, at: url, maxPixel: metrics.imageMaxPixel)
        return cgImage.map(UIImage.init)
    }

    private func loadText() async -> String {
        guard item.textFilename != nil else { return item.textContent ?? "" }
        let textURL = store.blobURL(for: item)
        let result = await Task.detached(priority: .userInitiated) {
            ClipStore.textChunk(for: item, textURL: textURL, charCount: ChunkedTextPaging.firstPageCharCount)
        }.value
        return result?.text ?? item.textContent ?? ""
    }
}
