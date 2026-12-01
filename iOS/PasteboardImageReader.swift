// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import ImageIO
import UIKit
import UniformTypeIdentifiers

enum PasteboardImageReader {
    enum Result: Equatable, Sendable {
        case png(Data)
        /// Nothing came back, which is how a denied paste looks. Worth trying again later.
        case unreadable
        case unsupported
    }

    private static let decodableTypes = Set((CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [])
    /// Prefer compact formats so an uncompressed TIFF cannot displace the same image as PNG.
    private static let compactTypes = [UTType.png, .jpeg, .heic].map(\.identifier)

    static func preferredImageType(in types: [String]) -> String? {
        let decodable = types.filter { decodableTypes.contains($0) }
        return decodable.first { compactTypes.contains($0) } ?? decodable.first
    }

    /// Read one representation to prompt for paste permission at most once.
    @MainActor
    static func read(from pasteboard: UIPasteboard, types: [String]) async -> Result {
        guard let imageType = preferredImageType(in: types) else {
            return .unsupported
        }
        guard let data = pasteboard.data(forPasteboardType: imageType) else { return .unreadable }
        return await normalize(data)
    }

    static func normalize(fileAt url: URL) async -> Result {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try ShareImageImportPolicy.validateEncodedSourceFile(at: url)
        } catch {
            return .unsupported
        }
        let png = await Task.detached(priority: .userInitiated) {
            PNGDownsampler.png(fromFileAt: url, maxPixel: ShareImageImportPolicy.maxDownsampledPixel)
        }.value
        return validated(png)
    }

    static func normalize(_ encoded: Data) async -> Result {
        guard ShareImageImportPolicy.acceptsEncodedSourceFile(byteCount: encoded.count) else {
            return .unsupported
        }
        let png = await Task.detached(priority: .userInitiated) {
            PNGDownsampler.png(from: encoded, maxPixel: ShareImageImportPolicy.maxDownsampledPixel)
        }.value
        return validated(png)
    }

    private static func validated(_ png: Data?) -> Result {
        guard let png, !png.isEmpty, ShareImageImportPolicy.acceptsInMemoryPayload(byteCount: png.count) else {
            return .unsupported
        }
        return .png(png)
    }
}
