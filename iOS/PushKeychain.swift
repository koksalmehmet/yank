// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Security

struct PushIdentity: Codable, Equatable {
    let accountID: Data
    let deviceID: Data
    let key: Data
}

/// What the extension records about a pushed message so that it shows only once.
struct PushClaim {
    let id: Data
    /// The clip the message is about, or the notice record, or the message itself for a notice with no record.
    let subject: Data
    let expires: UInt64

    init(_ clip: SyncPushClip) {
        id = clip.id
        subject = clip.clipID
        expires = clip.expires
    }

    init(_ notice: SyncPushNotice) {
        id = notice.id
        subject = notice.notice ?? notice.id
        expires = notice.expires
    }
}

struct PushKeychain {
    static let payloadKey = "yank"
    static let openKey = "yankOpen"
    static let noticeKey = "yankNotice"
    static let fallback = "A clip was sent to this device."
    static let noticeFallback = "Yank has a notice for this device."

    /// The text the relay shows when the extension could not open the message.
    static func isFallbackBody(_ body: String) -> Bool { body == fallback || body == noticeFallback }

    /// Whether a delivered notification carries a message the extension opened.
    static func carriesMessage(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo[openKey] != nil || userInfo[noticeKey] != nil
    }

    #if DEBUG
    private static let identityService = "YankPush.Identity.Debug"
    private static let claimService = "YankPush.Claim.Debug"
    private static let appLockPolicyService = "YankPush.AppLockPolicy.Debug"
    #else
    private static let identityService = "YankPush.Identity"
    private static let claimService = "YankPush.Claim"
    private static let appLockPolicyService = "YankPush.AppLockPolicy"
    #endif
    private static let identityAccount = "current"
    private static let appLockPolicyAccount = "current"
    private static let sharedGroupSuffix = ".com.thepatientzero.yank.push"
    private static let probeService = "YankPush.AccessGroup"
    private let group: String?

    init(group: String? = nil) {
        self.group = group
    }

    static func shared(groupSuffix: String = PushKeychain.sharedGroupSuffix) throws(SyncError) -> Self {
        guard let bundleID = Bundle.main.bundleIdentifier else { throw .inputOutput }
        let defaultGroup = try Self().probeAccessGroup()
        if defaultGroup.hasSuffix(groupSuffix), defaultGroup.count > groupSuffix.count {
            return Self(group: defaultGroup)
        }
        let privateSuffix = "." + bundleID
        guard defaultGroup.hasSuffix(privateSuffix), defaultGroup.count > privateSuffix.count else {
            throw .inputOutput
        }
        let keychain = Self(group: String(defaultGroup.dropLast(privateSuffix.count)) + groupSuffix)
        _ = try keychain.probeAccessGroup()
        return keychain
    }

    private func probeAccessGroup() throws(SyncError) -> String {
        let account = UUID().uuidString
        var item = query(service: Self.probeService, account: account)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = Data()
        item[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        try check(SecItemAdd(item as CFDictionary, &result))
        let assignedGroup = (result as? [String: Any])?[kSecAttrAccessGroup as String] as? String
        let probeKeychain = Self(group: assignedGroup ?? group)
        try probeKeychain.delete(service: Self.probeService, account: account)
        guard let assignedGroup else { throw .inputOutput }
        return assignedGroup
    }

    private struct AppLockPolicyRecord: Codable {
        let enabled: Bool
    }

    func setAppLockEnabled(_ enabled: Bool) throws {
        try store(AppLockPolicyRecord(enabled: enabled), service: Self.appLockPolicyService, account: Self.appLockPolicyAccount)
    }

    func isAppLockEnabled() throws -> Bool? {
        try load(AppLockPolicyRecord.self, service: Self.appLockPolicyService, account: Self.appLockPolicyAccount)?.enabled
    }

    func identity() throws -> PushIdentity? {
        try load(PushIdentity.self, service: Self.identityService, account: Self.identityAccount)
    }

    func setIdentity(_ identity: PushIdentity?) throws {
        if let identity {
            try store(identity, service: Self.identityService, account: Self.identityAccount)
        } else {
            try delete(service: Self.identityService, account: Self.identityAccount)
        }
    }

    func clearIdentityAndClaims() throws {
        try setIdentity(nil)
        try delete(service: Self.claimService, account: nil)
    }

    func removeClaim(_ claim: PushClaim, identity: PushIdentity) throws {
        try delete(service: Self.claimService, account: claimAccount(Wire.base64URL(claim.id), identity: identity))
    }

    private struct Claim: Codable {
        let clipID: Data
        let expires: UInt64
    }

    func claim(_ claim: PushClaim, identity: PushIdentity) throws -> Bool {
        let account = claimAccount(Wire.base64URL(claim.id), identity: identity)
        var item = query(service: Self.claimService, account: account)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrGeneric as String] = Wire.integer(claim.expires)
        item[kSecValueData as String] = try JSONEncoder().encode(Claim(clipID: claim.subject, expires: claim.expires))
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        try check(status)
        return true
    }

    func clipID(for messageID: String, identity: PushIdentity) throws -> Data? {
        guard Wire.readBase64URL(messageID, count: Wire.idSize) != nil,
              let claim = try load(Claim.self, service: Self.claimService,
                                   account: claimAccount(messageID, identity: identity)),
              claim.expires > Self.now else { return nil }
        return claim.clipID
    }

    func pruneClaims() throws {
        var query = query(service: Self.claimService, account: nil)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return }
        try check(status)
        guard let items = result as? [[String: Any]] else { throw SyncError.invalidPayload }
        let now = Self.now
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  let expiry = item[kSecAttrGeneric as String] as? Data,
                  expiry.count == MemoryLayout<UInt64>.size,
                  Wire.readInteger(expiry, as: UInt64.self) <= now else { continue }
            try delete(service: Self.claimService, account: account)
        }
    }

    static var now: UInt64 { UInt64(max(0, Date().timeIntervalSince1970)) }

    func load<Value: Decodable>(_ type: Value.Type, service: String, account: String) throws -> Value? {
        var query = query(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let bytes = result as? Data else { throw SyncError.invalidPayload }
        return try JSONDecoder().decode(type, from: bytes)
    }

    func store<Value: Encodable>(_ value: Value, service: String, account: String) throws {
        let query = query(service: service, account: account)
        let data = try JSONEncoder().encode(value)
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        try check(status)
    }

    func delete(service: String, account: String?) throws(SyncError) {
        let status = SecItemDelete(query(service: service, account: account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func claimAccount(_ messageID: String, identity: PushIdentity) -> String {
        Wire.base64URL(identity.accountID) + "." + Wire.base64URL(identity.deviceID) + "." + messageID
    }

    private func query(service: String, account: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        if let group { query[kSecAttrAccessGroup as String] = group }
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    private func check(_ status: OSStatus) throws(SyncError) {
        guard status == errSecSuccess else { throw SyncError.inputOutput }
    }
}
