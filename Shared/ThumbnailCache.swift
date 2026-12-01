// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import CoreGraphics
import ImageIO

/// A clip's blob ID is immutable, and NSCache provides thread safety.
final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()

    private let cache = NSCache<NSString, CGImage>()

    /// Use a byte budget as the primary bound because thumbnails vary in size.
    private static let entryCountLimit = 200

    /// NSCache treats the decoded-bitmap budget as a hint.
    #if os(macOS)
    private static let totalCostLimitBytes = 64 * 1024 * 1024
    #else
    private static let totalCostLimitBytes = 24 * 1024 * 1024
    #endif

    private init() {
        cache.countLimit = Self.entryCountLimit
        cache.totalCostLimit = Self.totalCostLimitBytes
    }

    /// `maxPixel` is the maximum length of either edge.
    func thumbnail(for id: UUID, at url: URL, maxPixel: Int) -> CGImage? {
        let key = Self.key(for: id, maxPixel: maxPixel)
        if let hit = cache.object(forKey: key) { return hit }
        guard let image = Self.downsample(url: url, maxPixel: maxPixel) else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    #if os(macOS)
    func cachedThumbnail(for id: UUID, maxPixel: Int) -> CGImage? {
        cache.object(forKey: Self.key(for: id, maxPixel: maxPixel))
    }
    #endif

    private static func key(for id: UUID, maxPixel: Int) -> NSString {
        "\(id.uuidString)#\(maxPixel)" as NSString
    }

    func loadThumbnail(for id: UUID, at url: URL, maxPixel: Int) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            ThumbnailCache.shared.thumbnail(for: id, at: url, maxPixel: maxPixel)
        }.value
    }

    func clear() { cache.removeAllObjects() }

    /// Decode at the target size to avoid allocating a full-resolution bitmap.
    private static func downsample(url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
