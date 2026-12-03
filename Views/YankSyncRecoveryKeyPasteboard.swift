// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

@MainActor
enum SyncRecoveryKeyPasteboard {
    static let expiry: TimeInterval = 120
    private static var ownedChangeCount: Int?

    static func copy(_ text: String) -> Date? {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string),
              item.setData(Data(), forType: .init(ConcealedPasteboardType.concealed)),
              item.setData(Data(), forType: .init(ConcealedPasteboardType.transient)) else { return nil }
        let pasteboard = NSPasteboard.general
        let changeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard pasteboard.writeObjects([item]) else { return nil }
        ownedChangeCount = changeCount
        let copiedAt = Date.now
        let deadline = ContinuousClock.now.advanced(by: .seconds(expiry))
        Task {
            do {
                try await ContinuousClock().sleep(until: deadline)
            } catch {
                return
            }
            if ownedChangeCount == changeCount { clearIfCurrent() }
        }
        return copiedAt
    }

    static func clearIfCurrent() {
        guard let changeCount = ownedChangeCount else { return }
        ownedChangeCount = nil
        let pasteboard = NSPasteboard.general
        if pasteboard.changeCount == changeCount { pasteboard.clearContents() }
    }
}
