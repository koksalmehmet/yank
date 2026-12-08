// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The "Save from the browser" switch is one webhook token that the browser extension saves pages with. The switch
/// owns the token with this exact name; tokens the person made themselves are never touched by it.
enum BrowserSaveSwitch {
    static let tokenName = "Save from the browser"
    static let turnOnFailure = "Could not turn this on. Try again."
    static let turnOffFailure = "Could not turn this off. Try again."

    static func owns(_ token: SyncInboxToken) -> Bool {
        token.kind == .webhook && token.name == tokenName
    }
}

extension ServerSyncController {
    var browserSaveSwitchIsOn: Bool { inboxTokens.contains(where: BrowserSaveSwitch.owns) }

    /// Makes the token and returns its send key, which is shown once.
    func turnOnBrowserSaveSwitch() async -> String? {
        guard let token = await createInboxToken(name: BrowserSaveSwitch.tokenName, kind: .webhook) else {
            if case .active = accountStatus { actionError = BrowserSaveSwitch.turnOnFailure }
            return nil
        }
        guard let sendKey = token.sendKey else {
            _ = await deleteInboxToken(id: token.id, failure: BrowserSaveSwitch.turnOnFailure)
            return nil
        }
        return sendKey
    }

    /// Removes only what the switch made. Returns false when any of it stayed.
    func turnOffBrowserSaveSwitch() async -> Bool {
        var removedAll = true
        for token in inboxTokens.filter(BrowserSaveSwitch.owns) {
            if await !deleteInboxToken(id: token.id, failure: BrowserSaveSwitch.turnOffFailure) { removedAll = false }
        }
        return removedAll
    }
}
