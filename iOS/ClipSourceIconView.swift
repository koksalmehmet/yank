// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct ClipSourceStyle: Equatable {
    let symbol: String
    let background: Color
    let foreground: Color

    static func resolve(sourceApp: String?) -> ClipSourceStyle? {
        guard let raw = sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("from email") {
            return ClipSourceStyle(symbol: "envelope.badge.fill", background: Color(red: 0.16, green: 0.50, blue: 0.96), foreground: .white)
        }
        if lower.hasPrefix("from ") {
            return ClipSourceStyle(symbol: "tray.and.arrow.down.fill", background: Color(red: 0.85, green: 0.55, blue: 0.08), foreground: .white)
        }
        switch lower {
        case "messages", "imessage":
            return ClipSourceStyle(symbol: "message.fill", background: Color(red: 0.20, green: 0.78, blue: 0.35), foreground: .white)
        case "mail", "apple mail":
            return ClipSourceStyle(symbol: "envelope.fill", background: Color(red: 0.11, green: 0.53, blue: 0.97), foreground: .white)
        case "notes":
            return ClipSourceStyle(symbol: "note.text", background: Color(red: 0.95, green: 0.76, blue: 0.18), foreground: Color(red: 0.14, green: 0.12, blue: 0.08))
        case "contacts":
            return ClipSourceStyle(symbol: "person.crop.rectangle.fill", background: Color(red: 0.62, green: 0.58, blue: 0.52), foreground: .white)
        case "maps", "apple maps":
            return ClipSourceStyle(symbol: "map.fill", background: Color(red: 0.24, green: 0.72, blue: 0.45), foreground: .white)
        case "safari":
            return ClipSourceStyle(symbol: "safari.fill", background: Color(red: 0.09, green: 0.56, blue: 0.98), foreground: .white)
        case "photos":
            return ClipSourceStyle(symbol: "photo.fill", background: Color(red: 0.92, green: 0.35, blue: 0.38), foreground: .white)
        case "calendar":
            return ClipSourceStyle(symbol: "calendar", background: Color(red: 0.92, green: 0.26, blue: 0.21), foreground: .white)
        case "reminders":
            return ClipSourceStyle(symbol: "list.bullet", background: Color(red: 0.16, green: 0.50, blue: 0.96), foreground: .white)
        case "terminal", "iterm", "iterm2", "ghostty", "warp":
            return ClipSourceStyle(symbol: "terminal.fill", background: Color(red: 0.15, green: 0.15, blue: 0.17), foreground: .white)
        case "xcode":
            return ClipSourceStyle(symbol: "hammer.fill", background: Color(red: 0.10, green: 0.46, blue: 0.92), foreground: .white)
        case "slack":
            return ClipSourceStyle(symbol: "number", background: Color(red: 0.29, green: 0.08, blue: 0.29), foreground: .white)
        case "figma":
            return ClipSourceStyle(symbol: "square.on.circle", background: Color(red: 0.15, green: 0.15, blue: 0.18), foreground: .white)
        case "github":
            return ClipSourceStyle(symbol: "chevron.left.forwardslash.chevron.right", background: Color(red: 0.14, green: 0.16, blue: 0.19), foreground: .white)
        case "shortcuts", "action button":
            return ClipSourceStyle(symbol: "square.stack.3d.up.fill", background: Color(red: 0.26, green: 0.34, blue: 0.88), foreground: .white)
        case "share":
            return ClipSourceStyle(symbol: "square.and.arrow.up", background: Color(red: 0.22, green: 0.52, blue: 0.95), foreground: .white)
        default:
            return nil
        }
    }
}

struct ClipSourceIconView: View {
    let sourceApp: String?
    let fallbackGlyph: String
    var size: CGFloat = IOSMetric.rowPreviewSize
    var cornerRadius: CGFloat = IOSMetric.rowPreviewRadius

    var body: some View {
        if let style = ClipSourceStyle.resolve(sourceApp: sourceApp) {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(style.background.gradient)
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: style.symbol)
                        .font(.system(size: size * 0.48, weight: .semibold))
                        .foregroundStyle(style.foreground)
                }
                .accessibilityHidden(true)
        } else {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.yankSubtleFill)
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: fallbackGlyph)
                        .font(.system(size: size * 0.44, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)
        }
    }
}
