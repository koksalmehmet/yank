// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import OSLog
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private let log = Logger(subsystem: "com.thepatientzero.yank", category: "Push")

    private enum Opened {
        case clip(SyncPushClip)
        case notice(SyncPushNotice)

        var claim: PushClaim {
            switch self {
            case .clip(let clip): PushClaim(clip)
            case .notice(let notice): PushClaim(notice)
            }
        }
    }

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let content = UNMutableNotificationContent()
        content.title = "Yank"
        content.body = request.content.body == PushKeychain.noticeFallback
            ? PushKeychain.noticeFallback : PushKeychain.fallback
        defer { contentHandler(content) }
        guard let encoded = request.content.userInfo[PushKeychain.payloadKey] as? String,
              encoded.utf8.count <= Wire.base64URLLength(byteCount: YankSync.pushPayloadLimit),
              let payload = Wire.readBase64URL(encoded) else { return }
        do {
            let keychain = try PushKeychain.shared()
            guard let identity = try keychain.identity() else { return }
            let sync = YankSync(primitives: AppleSyncPrimitives())
            let opened = try open(payload, with: sync, identity: identity)
            let claim = opened.claim
            guard try keychain.claim(claim, identity: identity) else { return }
            guard try keychain.identity() == identity else {
                try keychain.removeClaim(claim, identity: identity)
                return
            }
            let appLockEnabled: Bool
            do {
                appLockEnabled = try keychain.isAppLockEnabled() ?? true
            } catch {
                log.notice("Could not read app lock policy for notification; keeping generic text.")
                appLockEnabled = true
            }
            switch opened {
            case .clip(let message):
                if !appLockEnabled, !message.text.isEmpty {
                    content.body = message.text
                }
                content.userInfo = [PushKeychain.openKey: Wire.base64URL(message.id)]
            case .notice(let message):
                if !appLockEnabled {
                    if !message.title.isEmpty { content.title = message.title }
                    if !message.body.isEmpty { content.body = message.body }
                }
                content.userInfo = [PushKeychain.noticeKey: Wire.base64URL(message.id)]
            }
        } catch {
            log.notice("Could not open or claim a pushed message.")
        }
    }

    /// A clip first, then a notice: the relay seals both the same way and the contents tell them apart.
    private func open(_ payload: Data, with sync: YankSync, identity: PushIdentity) throws(SyncError) -> Opened {
        do {
            return .clip(try sync.openPushClip(payload, now: PushKeychain.now, accountID: identity.accountID,
                                               deviceID: identity.deviceID, pushKey: identity.key))
        } catch {
            return .notice(try sync.openPushNotice(payload, now: PushKeychain.now, accountID: identity.accountID,
                                                   deviceID: identity.deviceID, pushKey: identity.key))
        }
    }
}
