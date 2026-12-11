// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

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

struct SyncBrowserSaveKeySheet: View {
    let key: String
    let close: () -> Void

    var body: some View {
        SyncSheet(title: "Save from the browser") {
            Text("Shown once. Paste it into the extension’s options.")
                .foregroundStyle(.secondary)
            SyncCopyRow(label: "Send key for the browser extension", value: key)
            HStack {
                Spacer()
                Button("Done", action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

struct SyncTurnOffBrowserSaveSheet: View {
    static let title = "Turn off saving from the browser?"

    let busy: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        SyncSheet(title: Self.title) {
            Text("The send key in the extension stops working straight away.")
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
