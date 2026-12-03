// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

enum ClipKind: Equatable {
    case color(Color, raw: String)
    case link(URL)
    case image
    case code
    case email(String)
    case phone(String)
    case note

    var glyph: String {
        switch self {
        case .color:  return "paintpalette"
        case .link:   return "link"
        case .image:  return "photo"
        case .code:   return "curlybraces"
        case .email:  return "envelope"
        case .phone:  return "phone"
        case .note:   return "text.alignleft"
        }
    }

    var label: String {
        switch self {
        case .color:  return "swatch"
        case .link:   return "link"
        case .image:  return "image"
        case .code:   return "code"
        case .email:  return "email"
        case .phone:  return "phone"
        case .note:   return "note"
        }
    }

    var isCode: Bool {
        if case .code = self { return true }
        return false
    }

    var isLink: Bool {
        if case .link = self { return true }
        return false
    }

    static func classify(text: String) -> ClipKind {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return .note }

        if let (rgba, original) = ContentClassifier.cssColor(raw) {
            return .color(Color(red: rgba.red, green: rgba.green, blue: rgba.blue, opacity: rgba.opacity),
                          raw: original)
        }
        if let url = ContentClassifier.linkURL(raw) { return .link(url) }
        if let email = ContentClassifier.email(raw) { return .email(email) }
        if let phone = ContentClassifier.phone(raw) { return .phone(phone) }
        if ContentClassifier.looksLikeCode(raw) { return .code }
        return .note
    }

    func secondaryDetail(sourceApp: String?) -> String? {
        switch self {
        case let .link(url):  return url.absoluteString
        case let .email(e):   return e
        case let .phone(p):   return p
        default:              return sourceApp
        }
    }
}

extension ClipboardItem {
    /// Memoise the inferred kind because views read it several times per render.
    var kind: ClipKind { ClipPresentationCache.presentation(for: self).kind }

    var excerpt: String { ClipPresentationCache.presentation(for: self).excerpt }

    private static let excerptLimit = 160

    func computeKind() -> ClipKind {
        if type == .image { return .image }
        return .classify(text: textContent ?? "")
    }

    /// Splitting on whitespace both trims the excerpt and collapses runs of whitespace.
    func computeExcerpt() -> String {
        let text = textContent ?? previewText
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.count > Self.excerptLimit
            ? String(collapsed.prefix(Self.excerptLimit)) + "…"
            : collapsed
    }
}
