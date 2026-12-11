// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The "Send to Yank by email" switch is one email token and one webhook token behind a single control.
/// Tokens the person made themselves are never touched by it.
enum EmailSwitch {
    static let emailTokenName = "Email"
    static let webhookTokenName = "Send to Yank by email"
    static let turnOnFailure = "Could not turn this on. Try again."
    static let turnOffFailure = "Could not turn this off. Try again."

    static func owns(_ token: SyncInboxToken) -> Bool {
        token.kind == .email || (token.kind == .webhook && token.name == webhookTokenName)
    }
}

/// What the switch shows once, right after it creates its tokens.
struct EmailSwitchKeys: Equatable {
    let address: String
    let emailToken: String
    let sendKey: String
}

extension ServerSyncController {
    var emailSwitchIsOn: Bool { inboxTokens.contains { $0.kind == .email } }

    /// Creates both tokens, or neither: a half-made pair is removed again.
    func turnOnEmailSwitch(address: String) async -> EmailSwitchKeys? {
        if let keys = await makeEmailSwitchTokens(address: address) { return keys }
        if case .active = accountStatus { actionError = EmailSwitch.turnOnFailure }
        return nil
    }

    private func makeEmailSwitchTokens(address: String) async -> EmailSwitchKeys? {
        guard let email = await createInboxToken(name: EmailSwitch.emailTokenName, kind: .email) else { return nil }
        guard let webhook = await createInboxToken(name: EmailSwitch.webhookTokenName, kind: .webhook) else {
            _ = await deleteInboxToken(id: email.id, failure: EmailSwitch.turnOnFailure)
            return nil
        }
        guard let sendKey = webhook.sendKey else {
            _ = await deleteInboxToken(id: email.id, failure: EmailSwitch.turnOnFailure)
            _ = await deleteInboxToken(id: webhook.id, failure: EmailSwitch.turnOnFailure)
            return nil
        }
        return EmailSwitchKeys(address: address, emailToken: email.token, sendKey: sendKey)
    }

    /// Removes only what the switch made. Returns false when any of them stayed.
    func turnOffEmailSwitch() async -> Bool {
        var removedAll = true
        for token in inboxTokens.filter(EmailSwitch.owns) {
            if await !deleteInboxToken(id: token.id, failure: EmailSwitch.turnOffFailure) { removedAll = false }
        }
        return removedAll
    }
}
