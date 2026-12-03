// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherDefinition {
    static let previewLimit = 96

    static func preview(_ text: String) -> String? {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > previewLimit else { return collapsed }
        let end = collapsed.index(collapsed.startIndex, offsetBy: previewLimit)
        return collapsed[..<end].trimmingCharacters(in: .whitespaces) + "…"
    }
}
