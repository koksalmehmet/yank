// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The "Send to Yank by email" switch is one email token and one webhook token behind a single control.
/// Tokens the person made themselves are never touched by it.
enum EmailSwitch {
    static let emailTokenName = "Email"
    static let webhookTokenName = "Webhook"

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
        guard let email = await createInboxToken(name: EmailSwitch.emailTokenName, kind: .email) else { return nil }
        guard let webhook = await createInboxToken(name: EmailSwitch.webhookTokenName, kind: .webhook) else {
            _ = await deleteInboxToken(id: email.id)
            return nil
        }
        guard let sendKey = webhook.sendKey else {
            _ = await deleteInboxToken(id: email.id)
            _ = await deleteInboxToken(id: webhook.id)
            return nil
        }
        return EmailSwitchKeys(address: address, emailToken: email.token, sendKey: sendKey)
    }

    /// Removes only what the switch made. Returns false when any of them stayed.
    func turnOffEmailSwitch() async -> Bool {
        var removedAll = true
        for token in inboxTokens.filter(EmailSwitch.owns) {
            if await !deleteInboxToken(id: token.id) { removedAll = false }
        }
        return removedAll
    }
}

struct SyncEmailKeysSheet: View {
    let keys: EmailSwitchKeys
    let close: () -> Void

    var body: some View {
        SyncSheet(title: "Send to Yank by email") {
            Text("Shown once. Save these before closing.")
                .foregroundStyle(.secondary)
            SyncCopyRow(label: "Email intake URL (POST message/rfc822)", value: keys.address, primary: false)
            SyncCopyRow(label: "Email bearer token (YANK_EMAIL_TOKEN)", value: keys.emailToken)
            SyncCopyRow(label: "Webhook send key (YANK_SEND_KEY)", value: keys.sendKey)
            HStack {
                Spacer()
                Button("Done", action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

struct SyncTurnOffEmailSheet: View {
    static let title = "Turn off sending by email?"

    let busy: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        SyncSheet(title: Self.title) {
            Text("The email address and the webhook address stop working straight away.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button(busy ? "Turning off…" : "Turn off", action: confirm)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
        }
    }
}
