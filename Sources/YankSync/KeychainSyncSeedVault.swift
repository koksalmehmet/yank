// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(Security)
import Foundation
import Security

protocol SyncKeychainStore: Sendable {
    func store(_ data: Data, service: String, account: String) throws(SyncError)
    func load(service: String, account: String) throws(SyncError) -> Data?
    func loadAll(service: String) throws(SyncError) -> [(account: String, data: Data)]
    func delete(service: String, account: String?) throws(SyncError)
}

public actor KeychainSyncSeedVault: SyncSeedVault {
    private let service: String
    private let keychain: any SyncKeychainStore

    public init(bundleIdentifier: String) throws(SyncError) {
        #if DEBUG
        let debugBuild = true
        #else
        let debugBuild = false
        #endif
        try self.init(bundleIdentifier: bundleIdentifier, debugBuild: debugBuild, keychain: SystemSyncKeychain())
    }

    init(bundleIdentifier: String, debugBuild: Bool, keychain: any SyncKeychainStore) throws(SyncError) {
        guard !bundleIdentifier.isEmpty else { throw .invalidPayload }
        service = bundleIdentifier + (debugBuild ? ".debug.ServerSync" : ".ServerSync")
        self.keychain = keychain
    }

    public func store(_ seed: Data, for accountID: Data) throws(SyncError) {
        guard Wire.isKeyChainSize(seed.count) else { throw .invalidLength }
        try keychain.store(seed, service: service, account: account(accountID))
    }

    public func load(for accountID: Data) throws(SyncError) -> Data? {
        let seed = try keychain.load(service: service, account: account(accountID))
        if let seed, !Wire.isKeyChainSize(seed.count) { throw .invalidLength }
        return seed
    }

    public func delete(for accountID: Data) throws(SyncError) {
        try keychain.delete(service: service, account: account(accountID))
    }

    public func deleteAll() throws(SyncError) {
        try keychain.delete(service: service, account: nil)
    }

    private func account(_ id: Data) throws(SyncError) -> String {
        guard id.count == Wire.idSize else { throw .invalidLength }
        return Wire.hex(id)
    }
}

public actor KeychainSyncRequestHeaderStore: SyncRequestHeaderStore {
    private let service: String
    private let keychain = SystemSyncKeychain()

    public init(bundleIdentifier: String) throws(SyncError) {
        guard !bundleIdentifier.isEmpty else { throw .invalidPayload }
        #if DEBUG
        service = bundleIdentifier + ".debug.ServerSync.RequestHeaders"
        #else
        service = bundleIdentifier + ".ServerSync.RequestHeaders"
        #endif
    }

    public func load(for address: SyncServerAddress) throws(SyncError) -> [SyncRequestHeader] {
        guard let data = try keychain.load(service: service, account: address.text) else { return [] }
        let headers: [SyncRequestHeader]
        do { headers = try JSONDecoder().decode([SyncRequestHeader].self, from: data) }
        catch { throw .invalidPayload }
        guard headers.count <= SyncRequestHeader.limit else { throw .invalidPayload }
        return headers
    }

    public func save(_ headers: [SyncRequestHeader], for address: SyncServerAddress) throws(SyncError) {
        guard headers.count <= SyncRequestHeader.limit else { throw .invalidPayload }
        if headers.isEmpty {
            try keychain.delete(service: service, account: address.text)
        } else {
            let data: Data
            do { data = try JSONEncoder().encode(headers) }
            catch { throw .inputOutput }
            try keychain.store(data, service: service, account: address.text)
        }
    }

    public func deleteAll() throws(SyncError) {
        try keychain.delete(service: service, account: nil)
    }
}

struct SystemSyncKeychain: SyncKeychainStore {
    private func query(service: String, account: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    func store(_ data: Data, service: String, account: String) throws(SyncError) {
        let query = query(service: service, account: account)
        let value = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
            }
        }
        guard status == errSecSuccess else { throw .inputOutput }
    }

    func load(service: String, account: String) throws(SyncError) -> Data? {
        var query = query(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw .inputOutput }
        return data
    }

    func loadAll(service: String) throws(SyncError) -> [(account: String, data: Data)] {
        var query = query(service: service, account: nil)
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw .inputOutput }
        var loaded: [(account: String, data: Data)] = []
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data else { continue }
            loaded.append((account, data))
        }
        return loaded
    }

    func delete(service: String, account: String?) throws(SyncError) {
        let status = SecItemDelete(query(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .inputOutput }
    }
}
#endif
