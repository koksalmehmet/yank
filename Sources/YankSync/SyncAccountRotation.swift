// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// What a key rotation tells the person.
public struct SyncKeyRotationResult: Sendable {
    /// The new recovery key. Show it once with "Your recovery key changed. Save the new one."
    public let recoveryKey: SyncRecoveryPresentation
    /// Names of devices that could not receive the new key, because they have no wrap key (an app from before
    /// the key chain) or had not collected the previous one. They must pair again.
    public let devicesToPairAgain: [String]
}

/// Secrets a device keeps in its seed vault next to the key chains. Each lives under an id derived from its owner.
enum SyncVaultSlot: String {
    /// The secret of the device's wrap key pair, owned by the device's connection key thumbprint.
    case wrapSecret = "vault-wrap-secret"
    /// A recovery key the person has not yet confirmed saving. It is deleted on confirmation.
    case pendingRecovery = "vault-pending-recovery"
    /// The chain and recovery key of a rotation that has been sent and not yet seen to succeed.
    case nextChain = "vault-next-chain"
    case nextRecovery = "vault-next-recovery"
}

extension SyncAccountCoordinator {
    /// Removes one device and changes the account key, so the removed device can no longer sign in even though it
    /// knew the old key. Every other device keeps working and collects the new key at its next sync.
    public func removeDevice(id: String) async throws(SyncAccountError) -> SyncKeyRotationResult {
        try begin()
        defer { end() }
        return try await rotateKeys(removing: id)
    }

    /// Moves an account whose recovery key is its account key to a separate recovery key, without removing a
    /// device. Devices that cannot receive the new key must pair again.
    public func changeRecoveryKey() async throws(SyncAccountError) -> SyncKeyRotationResult {
        try begin()
        defer { end() }
        return try await rotateKeys(removing: nil)
    }

    /// Makes a new recovery key and replaces the recovery data on the server with it, without changing the account
    /// key. The old recovery key stops working. Show the result once and wait for `confirmRecoveryKey`.
    public func makeNewRecoveryKey() async throws(SyncAccountError) -> SyncRecoveryPresentation {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        guard try await serverRotatesKeys(access.client) else { throw .keyRotationUnsupported }
        do {
            let slot = try slotID(.nextRecovery, owner: access.account.id)
            let recovery = try sync.makeSeed()
            try await vault.store(recovery, for: slot)
            let keys = try sync.recoveryKeys(recovery: recovery)
            let upload = try SyncRecoveryUpload(
                keys: keys, publicKey: sync.crypto.x25519PublicKey(privateKey: keys.authorityKey),
                blob: sync.sealRecoveryBlob(chain: access.seed, keys: keys))
            if try await access.client.listDevices(access.keys).recovery {
                try await access.client.replaceRecovery(access.keys, upload)
            } else {
                try await access.client.setRecovery(access.keys, upload)
            }
            try await vault.store(recovery, for: slotID(.pendingRecovery, owner: access.account.id))
            try await vault.delete(for: slot)
            try save {
                $0.recoveryUnconfirmed = true
                $0.recoveryChanged = true
            }
            return try SyncRecoveryPresentation(accountID: access.account.id, text: sync.recoveryKey(seed: recovery))
        } catch { throw .wrap(error) }
    }

    /// Collects the new account key that another device sent to this one. Returns whether the key changed.
    @discardableResult
    public func collectKeyRotation() async throws(SyncAccountError) -> Bool {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        return try await maintainKeys(access) != nil
    }

    func slotID(_ slot: SyncVaultSlot, owner: Data) throws(SyncAccountError) -> Data {
        do { return try Data(sync.crypto.sha256(Wire.labeled(slot.rawValue, owner)).prefix(Wire.idSize)) }
        catch { throw .crypto(error) }
    }

    /// Settles an unfinished rotation, collects a waiting wrap and makes sure the server holds this device's wrap
    /// key. Returns the access with the current chain when any of that changed it, otherwise nil.
    func maintainKeys(_ access: SyncAccountAccess) async throws(SyncAccountError) -> SyncAccountAccess? {
        guard try await serverRotatesKeys(access.client) else { return nil }
        var current = access
        var changed = false
        do {
            if try await settleRotation(current) {
                current = try await activeAccess()
                changed = true
            }
            if try await collectWrap(current) {
                current = try await activeAccess()
                changed = true
            }
            _ = try await registerWrapKey(current)
        } catch where Self.isOffline(error) {
            return changed ? current : nil
        } catch { throw .wrap(error) }
        return changed ? current : nil
    }

    private static func isOffline(_ error: any Error) -> Bool {
        switch error {
        case SyncHTTPError.network, SyncHTTPError.unreachable, SyncAccountError.http(.network),
             SyncAccountError.http(.unreachable): true
        default: false
        }
    }

    /// Whether the server knows the key chain routes. An older server leaves an account on its account key as
    /// recovery key, and every call here that needs the routes is skipped.
    func serverRotatesKeys(_ client: SyncServerClient) async throws(SyncAccountError) -> Bool {
        if let known = keyRotationServers[client.address.text] { return known }
        do {
            let supported = try await client.info().supports("key-rotation")
            keyRotationServers[client.address.text] = supported
            return supported
        } catch { throw .wrap(error) }
    }

    /// The device's wrap key pair. Its secret lives in the seed vault, so it survives a restart.
    func wrapKeyPair(_ client: SyncServerClient) async throws(SyncAccountError) -> DeviceWrapKeys {
        do {
            let slot = try await slotID(.wrapSecret, owner: client.deviceThumbprint())
            let secret: Data
            if let stored = try await vault.load(for: slot) {
                secret = stored
            } else {
                secret = try sync.makeSeed()
                try await vault.store(secret, for: slot)
            }
            return try sync.deviceWrapKeys(secret: secret)
        } catch { throw .wrap(error) }
    }

    /// Makes sure the server holds this device's wrap key with a mac that this account's data key vouches for.
    func registerWrapKey(_ access: SyncAccountAccess) async throws(SyncAccountError)
        -> (pair: DeviceWrapKeys, list: SyncServerDeviceList) {
        let pair = try await wrapKeyPair(access.client)
        do {
            let list = try await access.client.listDevices(access.keys)
            guard let own = list.devices.first(where: \.current) else { throw SyncAccountError.http(.notFound) }
            if own.wrapKey == Wire.base64URL(pair.publicKey), own.mac != nil { return (pair, list) }
            let mac = try await sync.deviceMac(dataKey: access.keys.dataKey, accountID: access.keys.accountID,
                                               thumbprint: access.client.deviceThumbprint(), wrapKey: pair.publicKey,
                                               name: own.name, kind: own.kind)
            try await access.client.setWrapKey(access.keys, wrapKey: pair.publicKey, mac: mac,
                                               ref: sync.deviceRef(deviceID: deviceID))
            return try await (pair, access.client.listDevices(access.keys))
        } catch { throw .wrap(error) }
    }

    /// Takes the wrap of the newest key chain that another device made for this one, however many rotations this
    /// device missed. False when none waits.
    private func collectWrap(_ access: SyncAccountAccess) async throws -> Bool {
        guard let wrap = try await access.client.fetchWrap(access.keys) else { return false }
        guard wrap.epoch > access.keys.epoch else {
            try await access.client.acknowledgeWrap(access.keys)
            return false
        }
        let pair = try await wrapKeyPair(access.client)
        let chain: Data
        do {
            chain = try openSentWrap(wrap, access: access, pair: pair)
            try await checkOwnMac(chain: chain, access: access, pair: pair)
        } catch let error as SyncError {
            try await access.client.acknowledgeWrap(access.keys)
            throw SyncAccountError.crypto(error)
        }
        try await vault.store(chain, for: access.account.id)
        try await access.client.acknowledgeWrap(access.keys)
        return true
    }

    /// Opens a wrap after checking that the sender is a device of this account, by the mac that this device's own
    /// newest data key makes over its entry, and that the chain it holds is the start of the one received.
    private func openSentWrap(_ wrap: SyncSelfWrap, access: SyncAccountAccess, pair: DeviceWrapKeys) throws(SyncError)
        -> Data {
        guard wrap.sender.macs.count == wrap.epoch, access.keys.epoch < wrap.epoch,
              let thumbprint = Wire.readBase64URL(wrap.sender.thumbprint, count: Wire.keySize),
              let senderKey = Wire.readBase64URL(wrap.sender.wrapKey, count: Wire.keySize),
              let senderMac = Wire.readBase64URL(wrap.sender.macs[access.keys.epoch], count: Wire.keySize),
              let wrapped = Wire.readBase64URL(wrap.wrapped) else { throw .invalidPayload }
        let expected = try sync.deviceMac(dataKey: access.keys.dataKey, accountID: access.keys.accountID,
                                          thumbprint: thumbprint, wrapKey: senderKey, name: wrap.sender.name,
                                          kind: wrap.sender.kind)
        guard YankSync.sameBytes(expected, senderMac) else { throw .authenticationFailed }
        let chain = try sync.openKeyWrap(wrapped, epoch: wrap.epoch, accountID: access.keys.accountID, recipient: pair,
                                         sender: senderKey)
        guard chain.starts(with: access.seed) else { throw .authenticationFailed }
        return chain
    }

    /// The rotating device made this device's entry with the new data key. Seeing that mac proves that the key
    /// just opened is the one the account now uses.
    private func checkOwnMac(chain: Data, access: SyncAccountAccess, pair: DeviceWrapKeys) async throws {
        let newKeys = try sync.accountKeys(seed: chain)
        let list = try await access.client.listDevices(access.keys)
        guard let own = list.devices.first(where: \.current), let mac = own.mac.flatMap({ Wire.readBase64URL($0, count: Wire.keySize) })
        else { throw SyncError.authenticationFailed }
        let expected = try await sync.deviceMac(dataKey: newKeys.dataKey, accountID: newKeys.accountID,
                                                thumbprint: access.client.deviceThumbprint(), wrapKey: pair.publicKey,
                                                name: own.name, kind: own.kind)
        guard YankSync.sameBytes(expected, mac) else { throw SyncError.authenticationFailed }
    }

    /// After a rotation that this device sent but did not see finish: adopts the new chain if the server is at the
    /// next epoch and holds this device's entry made with the new key, and drops it otherwise.
    private func settleRotation(_ access: SyncAccountAccess) async throws -> Bool {
        let chainSlot = try slotID(.nextChain, owner: access.account.id)
        let recoverySlot = try slotID(.nextRecovery, owner: access.account.id)
        guard let next = try await vault.load(for: chainSlot) else { return false }
        let list = try await access.client.listDevices(access.keys)
        var adopted = false
        if next.count == access.seed.count + Wire.seedSize, next.starts(with: access.seed),
           list.epoch == access.keys.epoch + 1, let recovery = try await vault.load(for: recoverySlot) {
            let pair = try await wrapKeyPair(access.client)
            do {
                try await checkOwnMac(chain: next, access: access, pair: pair)
                try await finishRotation(account: access.account, chain: next, recovery: recovery)
                adopted = true
            } catch SyncError.authenticationFailed {}
        }
        if !adopted {
            try await vault.delete(for: chainSlot)
            try await vault.delete(for: recoverySlot)
        }
        return adopted
    }

    private func finishRotation(account: SyncLocalAccount, chain: Data, recovery: Data) async throws {
        try await vault.store(recovery, for: slotID(.pendingRecovery, owner: account.id))
        try await vault.store(chain, for: account.id)
        try await vault.delete(for: slotID(.nextChain, owner: account.id))
        try await vault.delete(for: slotID(.nextRecovery, owner: account.id))
        try save {
            $0.recoveryUnconfirmed = true
            $0.recoveryChanged = true
        }
    }

    /// Gives a new account its own recovery key, which the person must save. Safe to repeat.
    func establishRecovery(_ access: SyncAccountAccess) async throws {
        guard try await serverRotatesKeys(access.client) else { return }
        let slot = try slotID(.pendingRecovery, owner: access.account.id)
        if try await access.client.listDevices(access.keys).recovery { return }
        let recovery: Data
        if let stored = try await vault.load(for: slot) {
            recovery = stored
        } else {
            recovery = try sync.makeSeed()
            try await vault.store(recovery, for: slot)
        }
        let keys = try sync.recoveryKeys(recovery: recovery)
        let blob = try sync.sealRecoveryBlob(chain: access.seed, keys: keys)
        let upload = try SyncRecoveryUpload(keys: keys, publicKey: sync.crypto.x25519PublicKey(privateKey: keys.authorityKey),
                                            blob: blob)
        do { try await access.client.setRecovery(access.keys, upload) }
        catch SyncHTTPError.exists {} catch { throw error }
    }

    private func rotateKeys(removing removedID: String?) async throws(SyncAccountError) -> SyncKeyRotationResult {
        var access = try await activeAccess()
        try await requireWritable(access)
        guard try await serverRotatesKeys(access.client) else { throw SyncAccountError.keyRotationUnsupported }
        do {
            if let refreshed = try await maintainKeys(access) { access = refreshed }
            let registered = try await registerWrapKey(access)
            let list = registered.list
            guard list.epoch == access.keys.epoch else { throw SyncAccountError.http(.epochMismatch) }
            guard access.seed.count < Wire.seedSize * Wire.maxChainLength else { throw SyncAccountError.keyChainFull }
            guard let own = list.devices.first(where: \.current), own.id != removedID else {
                throw SyncAccountError.http(.currentDevice)
            }
            guard removedID.map({ id in list.devices.contains { $0.id == id } }) ?? true else {
                throw SyncAccountError.http(.notFound)
            }
            return try await sendRotation(removing: removedID, access: access, pair: registered.pair, list: list,
                                          own: own)
        } catch { throw .wrap(error) }
    }

    private func sendRotation(removing removedID: String?, access: SyncAccountAccess, pair: DeviceWrapKeys,
                              list: SyncServerDeviceList, own: SyncServerDevice) async throws -> SyncKeyRotationResult {
        let epoch = access.keys.epoch + 1
        let newSeed = try sync.makeSeed()
        let recovery = try sync.makeSeed()
        let chain = access.seed + newSeed
        let newKeys = try sync.accountKeys(seed: chain)
        let recoveryKeys = try sync.recoveryKeys(recovery: recovery)
        let upload = try SyncRecoveryUpload(
            keys: recoveryKeys, publicKey: sync.crypto.x25519PublicKey(privateKey: recoveryKeys.authorityKey),
            blob: sync.sealRecoveryBlob(chain: chain, keys: recoveryKeys))
        let ownThumbprint = try await access.client.deviceThumbprint()
        var senderMacs: [String] = []
        for index in 0..<epoch {
            let earlier = try sync.accountKeys(seed: Data(access.seed.prefix(Wire.seedSize * (index + 1))))
            let mac = try sync.deviceMac(dataKey: earlier.dataKey, accountID: earlier.accountID, thumbprint: ownThumbprint,
                                         wrapKey: pair.publicKey, name: own.name, kind: own.kind)
            senderMacs.append(Wire.base64URL(mac))
        }
        let sender = SyncWrapSender(thumbprint: Wire.base64URL(ownThumbprint), wrapKey: Wire.base64URL(pair.publicKey),
                                    macs: senderMacs, name: own.name, kind: own.kind)
        var wraps: [SyncRotationWrap] = []
        var dropped: [SyncServerDevice] = []
        for device in list.devices where device.id != removedID {
            let verified: (thumbprint: Data, wrapKey: Data)?
            if device.current {
                verified = (ownThumbprint, pair.publicKey)
            } else {
                verified = try verifiedEntry(device, access: access)
            }
            guard let entry = verified else {
                dropped.append(device)
                continue
            }
            let mac = try sync.deviceMac(dataKey: newKeys.dataKey, accountID: newKeys.accountID, thumbprint: entry.thumbprint,
                                         wrapKey: entry.wrapKey, name: device.name, kind: device.kind)
            if device.current {
                wraps.append(SyncRotationWrap(id: device.id, wrapKey: Wire.base64URL(entry.wrapKey), mac: Wire.base64URL(mac),
                                              wrapped: ""))
                continue
            }
            let wrapped = try sync.sealKeyWrap(chain: chain, epoch: epoch, accountID: newKeys.accountID,
                                               recipient: entry.wrapKey, sender: pair)
            wraps.append(SyncRotationWrap(id: device.id, wrapKey: Wire.base64URL(entry.wrapKey), mac: Wire.base64URL(mac),
                                          wrapped: Wire.base64URL(wrapped)))
        }
        let request = try SyncRotation(
            from: access.keys.epoch, to: epoch, remove: removedID ?? "",
            authority: Wire.base64URL(sync.crypto.x25519PublicKey(privateKey: newKeys.authorityKey)),
            recovery: upload, sender: sender, wraps: wraps, drop: dropped.map(\.id))
        let account = access.account
        try await vault.store(chain, for: slotID(.nextChain, owner: account.id))
        try await vault.store(recovery, for: slotID(.nextRecovery, owner: account.id))
        try await access.client.rotate(access.keys, request)
        try await finishRotation(account: account, chain: chain, recovery: recovery)
        return try SyncKeyRotationResult(
            recoveryKey: SyncRecoveryPresentation(accountID: account.id, text: sync.recoveryKey(seed: recovery)),
            devicesToPairAgain: dropped.map(\.name))
    }

    /// The device's thumbprint and wrap key, when its mac is valid under the account's current data key. Nil for a
    /// device that cannot be trusted to receive a new key.
    private func verifiedEntry(_ device: SyncServerDevice, access: SyncAccountAccess) throws(SyncError)
        -> (thumbprint: Data, wrapKey: Data)? {
        guard let thumbprint = device.thumbprint.flatMap({ Wire.readBase64URL($0, count: Wire.keySize) }),
              let wrapKey = device.wrapKey.flatMap({ Wire.readBase64URL($0, count: Wire.keySize) }),
              let mac = device.mac.flatMap({ Wire.readBase64URL($0, count: Wire.keySize) }) else { return nil }
        let expected = try sync.deviceMac(dataKey: access.keys.dataKey, accountID: access.keys.accountID,
                                          thumbprint: thumbprint, wrapKey: wrapKey, name: device.name, kind: device.kind)
        return YankSync.sameBytes(expected, mac) ? (thumbprint, wrapKey) : nil
    }
}

extension SyncAccountCoordinator {
    /// The key chain that the recovery key `recovery` opens on the server, with the key that signs this device in.
    /// Nil when no account has this recovery key, which is the case for an account whose recovery key is its
    /// account key.
    func recoveredChain(_ recovery: Data, client: SyncServerClient) async throws(SyncAccountError)
        -> (chain: Data, authorityKey: Data)? {
        do {
            let keys = try sync.recoveryKeys(recovery: recovery)
            let stored: SyncRecoveryBlob
            do { stored = try await client.fetchRecoveryBlob(handle: keys.handle) }
            catch SyncHTTPError.notFound { return nil }
            guard let blob = Wire.readBase64URL(stored.blob), let account = Wire.readHexID(stored.account) else {
                throw SyncHTTPError.invalidResponse
            }
            let chain = try sync.openRecoveryBlob(blob, keys: keys)
            guard try sync.accountKeys(seed: chain).accountID == account else { throw SyncAccountError.noAccountForRecoveryKey }
            return (chain, keys.authorityKey)
        } catch { throw .wrap(error) }
    }
}
