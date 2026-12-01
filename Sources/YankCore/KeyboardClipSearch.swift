// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Pure keyboard-extension list helper. The extension renders only text clips and works from the
/// history the host already loaded, so the memory-constrained keyboard never holds a second copy
/// of the history's text (the store already holds it once).
enum KeyboardClipSearch {
    /// Live text clips, order preserved, including preview-only ones (listed but not insertable).
    /// Decides whether the keyboard has anything to show, and builds its filtered lists.
    static func listableItems(from items: [ClipboardItem]) -> [ClipboardItem] {
        items.filter { !$0.isDeleted && $0.textContent != nil }
    }
}
