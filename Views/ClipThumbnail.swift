// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var rendersCopySnapshot = false
}

struct ClipThumbnail: View {
    let item: ClipboardItem
    let store: ClipboardStore
    var contentMode: ContentMode = .fill
    var maxPixel: Int = 240

    @State private var image: NSImage?
    @Environment(\.rendersCopySnapshot) private var rendersCopySnapshot

    private var displayedImage: NSImage? {
        if rendersCopySnapshot,
           let thumbnail = ThumbnailCache.shared.cachedThumbnail(for: item.id, maxPixel: maxPixel) {
            return NSImage(cgImage: thumbnail, size: .zero)
        }
        return image
    }

    var body: some View {
        Group {
            if let image = displayedImage {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: contentMode)
                    .accessibilityLabel("Image clip")
            } else if rendersCopySnapshot {
                Image(systemName: "photo")
                    .font(.system(size: TypeScale.title))
                    .foregroundStyle(.secondary)
            } else {
                RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(Color.yankPlaceholderFill)
                    .accessibilityLabel("Loading image")
            }
        }
        .task(id: item.id) {
            guard image == nil else { return }
            if item.expiration != nil {
                image = store.image(for: item)
            } else if !rendersCopySnapshot, let url = store.blobURL(for: item) {
                image = await Self.load(id: item.id, url: url, maxPixel: maxPixel)
            }
        }
    }

    private static func load(id: UUID, url: URL, maxPixel: Int) async -> NSImage? {
        guard let cg = await ThumbnailCache.shared.loadThumbnail(for: id, at: url, maxPixel: maxPixel) else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }
}
