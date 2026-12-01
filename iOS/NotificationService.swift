// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import OSLog
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private let log = Logger(subsystem: "com.thepatientzero.yank", category: "Push")

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let content = UNMutableNotificationContent()
        content.title = "Yank"
        content.body = PushKeychain.fallback
        defer { contentHandler(content) }
        guard let encoded = request.content.userInfo[PushKeychain.payloadKey] as? String,
              encoded.utf8.count <= Wire.base64URLLength(byteCount: YankSync.pushPayloadLimit),
              let payload = Wire.readBase64URL(encoded) else { return }
        do {
            let keychain = try PushKeychain.shared()
            guard let identity = try keychain.identity() else { return }
            let sync = YankSync(primitives: AppleSyncPrimitives())
            let message = try sync.openPushClip(payload, now: PushKeychain.now, accountID: identity.accountID,
                                                deviceID: identity.deviceID, pushKey: identity.key)
            guard try keychain.claim(message, identity: identity) else { return }
            guard try keychain.identity() == identity else {
                try keychain.removeClaim(message, identity: identity)
                return
            }
            let appLockEnabled: Bool
            do {
                appLockEnabled = try keychain.isAppLockEnabled() ?? true
            } catch {
                log.notice("Could not read app lock policy for notification; keeping generic text.")
                appLockEnabled = true
            }
            if !appLockEnabled, !message.text.isEmpty {
                content.body = message.text
            }
            content.userInfo = [PushKeychain.openKey: Wire.base64URL(message.id)]
        } catch {
            log.notice("Could not open or claim a sent clip.")
        }
    }
}
