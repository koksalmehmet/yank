// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Quoting for the few places Yank writes a path into a small script it generates. The text is wrapped in
/// single quotes, inside which a shell reads nothing but the characters themselves.
nonisolated enum ShellQuote {
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
