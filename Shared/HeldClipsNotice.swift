// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct HeldClipsNotice: View {
    let count: Int

    static func message(count: Int) -> String {
        count == 1
            ? "1 clip is kept but can't be shown by this version of Yank."
            : "\(count) clips are kept but can't be shown by this version of Yank."
    }

    static func clearWarning(count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1
            ? "This also removes 1 clip this version can't show."
            : "This also removes \(count) clips this version can't show."
    }

    private var labelFont: Font {
        #if os(iOS)
        .yank(.footnote)
        #else
        .system(size: TypeScale.caption)
        #endif
    }

    var body: some View {
        HStack(spacing: Space.md) {
            Image(systemName: "archivebox")
                .font(labelFont)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            Text(Self.message(count: count))
                .font(labelFont)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.xxl)
        .padding(.vertical, Space.sm)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.message(count: count))
    }
}
