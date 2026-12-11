// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Secrets a device keeps in its seed vault next to the key chains. Each lives under an id derived from its owner.
enum SyncVaultSlot: String {
    /// The secret of the device's wrap key pair, owned by the device's connection key thumbprint.
    case wrapSecret = "vault-wrap-secret"
    /// A recovery key the person has not yet confirmed saving. It is deleted on confirmation.
    case pendingRecovery = "vault-pending-recovery"
    /// The chain of a rotation that has been sent and not yet seen to succeed.
    case nextChain = "vault-next-chain"
    /// A new recovery key that is being uploaded.
    case nextRecovery = "vault-next-recovery"
}

/// What removing a device leaves behind.
public struct SyncRemoval: Sendable {
    /// Devices that could not receive the new key, because they have no wrap key (an app from before the key chain),
    /// and must pair again.
    public let mustPairAgain: [String]
    /// The account's new recovery key. Show it once and wait for `confirmRecoveryKey`.
    public let recoveryKey: SyncRecoveryPresentation
}

extension SyncAccountCoordinator {
    /// Removes one device and changes the account key, so the removed device can no longer sign in even though it
    /// knew the old key. Every other device keeps working and collects the new key at its next sync. The recovery
    /// key changes too, so a removed device that still holds the old one gets nothing back: the new one waits in
    /// `recoveryKeyToConfirm` and comes back in the result. On an account whose recovery key is still its account
    /// key, a separate recovery key is made first, because the server rotates only an account that has one.
    public func removeDevice(id: String) async throws(SyncAccountError) -> SyncRemoval {
        try begin()
        defer { end() }
        return try await rotateKeys(removing: id)
    }

    /// Makes a new recovery key and puts its recovery data on the server, without changing the account key. On an
    /// account whose recovery key is its account key this is the migration: no device is dropped, and keys that
    /// only know the account key can no longer sign in. Otherwise the old recovery key stops working. Show the
    /// result once and wait for `confirmRecoveryKey`.
    public func makeNewRecoveryKey() async throws(SyncAccountError) -> SyncRecoveryPresentation {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        guard try await serverRotatesKeys(access.client) else { throw .keyRotationUnsupported }
        do {
            do { return try await replaceRecoveryKey() }
            catch SyncHTTPError.epochMismatch { return try await replaceRecoveryKey() }
        } catch { throw .wrap(error) }
    }

    /// Collects any newer key, checks that this device's own entry carries the mac of the newest key, and replaces
    /// the recovery data with the epoch of the chain it seals. The server refuses it with an epoch mismatch when
    /// another device rotated in between.
    private func replaceRecoveryKey() async throws -> SyncRecoveryPresentation {
        var access = try await activeAccess()
        if let refreshed = try await maintainKeys(access) { access = refreshed }
        let registered = try await registerWrapKey(access)
        guard try await ownMacMatches(access.keys, list: registered.list, pair: registered.pair,
                                      client: access.client) else {
            throw SyncAccountError.http(.epochMismatch)
        }
        return try await uploadNewRecoveryKey(access, epoch: registered.list.epoch)
    }

    /// After a stop between the upload of a new recovery key and its storage as the key to confirm: when the server
    /// holds the recovery data of the key in the `nextRecovery` slot, the key becomes the one to confirm, so the person
    /// is not left with a recovery key nobody has seen. Otherwise the upload never happened and the slot is dropped.
    /// Does nothing while an operation runs, because that operation may be the one that wrote the slot.
    func settleNextRecovery(_ access: SyncAccountAccess) async throws {
        guard !performingOperation else { return }
        let slot = try slotID(.nextRecovery, owner: access.account.id)
        guard let recovery = try await vault.load(for: slot) else { return }
        let keys = try sync.recoveryKeys(recovery: recovery)
        if try await access.client.listDevices(access.keys).recoveryData?.handle == Wire.base64URL(keys.handle) {
            try await vault.store(recovery, for: slotID(.pendingRecovery, owner: access.account.id))
            try save { $0.recoveryUnconfirmed = true }
        }
        try await vault.delete(for: slot)
    }

    /// A recovery key the person has not confirmed is kept only while its handle is the server's current one. When
    /// another device has made a newer one, or a replacement never arrived, the key is dead, so it is deleted and the
    /// person is not asked to save it. Does nothing while an operation runs, or while the server cannot be reached.
    func dropStaleUnconfirmedRecovery(_ access: SyncAccountAccess) async throws {
        guard !performingOperation, journal.recoveryUnconfirmed else { return }
        let slot = try slotID(.pendingRecovery, owner: access.account.id)
        guard let recovery = try await vault.load(for: slot) else { return }
        let handle = try Wire.base64URL(sync.recoveryKeys(recovery: recovery).handle)
        let current: String?
        do { current = try await access.client.listDevices(access.keys).recoveryData?.handle }
        catch where Self.isOffline(error) { return }
        guard current != handle else { return }
        try await vault.delete(for: slot)
        try save { $0.recoveryUnconfirmed = false }
    }

    /// Makes a recovery key, seals the current chain to it and uploads it: `POST /v1/recovery` on an account that has
    /// none, a replacement on one that has. The key waits in the vault until the person confirms saving it. `epoch`
    /// is the account epoch of the chain that is sealed, which a replacement tells the server.
    private func uploadNewRecoveryKey(_ access: SyncAccountAccess, epoch: Int) async throws -> SyncRecoveryPresentation {
        let slot = try slotID(.nextRecovery, owner: access.account.id)
        let recovery = try sync.makeSeed()
        try await vault.store(recovery, for: slot)
        let keys = try sync.recoveryKeys(recovery: recovery)
        let replacing = try await access.client.listDevices(access.keys).recovery
        let upload = try SyncRecoveryUpload(
            keys: keys,
            mac: sync.recoveryMac(dataKey: access.keys.dataKey, accountID: access.keys.accountID, handle: keys.handle,
                                  authorityPublicKey: keys.authorityPublicKey, sealKey: keys.sealPublicKey),
            blob: sync.sealRecoveryBlob(chain: access.seed, handle: keys.handle, sealKey: keys.sealPublicKey),
            epoch: replacing ? epoch : nil)
        if replacing {
            try await access.client.replaceRecovery(access.keys, upload)
        } else {
            try await access.client.setRecovery(access.keys, upload)
        }
        try await vault.store(recovery, for: slotID(.pendingRecovery, owner: access.account.id))
        try await vault.delete(for: slot)
        try save { $0.recoveryUnconfirmed = true }
        return try SyncRecoveryPresentation(accountID: access.account.id, text: sync.recoveryKey(seed: recovery))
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

    /// What a wrap holds, compared with the chain this device keeps.
    private enum OpenedWrap {
        /// The wrap adds nothing: it holds only keys this device has, or starts with another original key. A replayed
        /// or forged wrap lands here, and the device acknowledges it and keeps its keys.
        case stale
        /// A chain that continues this device's own, from a sender that this device's newest data key vouches for.
        case chain(Data)
        /// The wrap does not hold this device's newest key. The chain slid past it while this device was offline.
        case lost
    }

    /// Takes the wrap of the newest key chain that another device made for this one, if this device missed no more
    /// than 14 rotations. False when none waits or this device has the chain already. A device whose newest key
    /// the chain has dropped can no longer be vouched for: it is retired and must pair again.
    private func collectWrap(_ access: SyncAccountAccess) async throws -> Bool {
        guard let wrap = try await access.client.fetchWrap(access.keys) else { return false }
        let pair = try await wrapKeyPair(access.client)
        let opened: OpenedWrap
        do {
            opened = try openSentWrap(wrap, access: access, pair: pair)
            if case .chain(let received) = opened { try await checkOwnMac(chain: received, access: access, pair: pair) }
        } catch let error as SyncError {
            try await access.client.acknowledgeWrap(access.keys)
            throw SyncAccountError.crypto(error)
        }
        switch opened {
        case .stale:
            try await access.client.acknowledgeWrap(access.keys)
            return false
        case .chain(let received):
            try await vault.store(received, for: access.account.id)
            try await access.client.acknowledgeWrap(access.keys)
            return true
        case .lost:
            try await access.client.acknowledgeWrap(access.keys)
            do { try await access.state.markRetired(.unknown) }
            catch { throw SyncAccountError.state(error) }
            throw SyncAccountError.needsPairingAgain(.unknown)
        }
    }

    /// Opens a wrap, then finds where this device's newest key stands in the chain it holds. The sender must be a
    /// device of this account: the mac that this device's own newest data key makes over its entry is the one the
    /// sender sent for that position. The device does not store the epoch, so the wrap's epoch is only checked
    /// against the chain length it implies.
    private func openSentWrap(_ wrap: SyncSelfWrap, access: SyncAccountAccess, pair: DeviceWrapKeys) throws(SyncError)
        -> OpenedWrap {
        guard wrap.epoch >= 1, wrap.epoch <= Int(Int32.max),
              wrap.sender.macs.count == Wire.chainLength(epoch: wrap.epoch) - 1,
              let thumbprint = Wire.readBase64URL(wrap.sender.thumbprint, count: Wire.keySize),
              let senderKey = Wire.readBase64URL(wrap.sender.wrapKey, count: Wire.keySize),
              let wrapped = Wire.readBase64URL(wrap.wrapped) else { throw .invalidPayload }
        let received = try sync.openKeyWrap(wrapped, epoch: wrap.epoch, accountID: access.keys.accountID,
                                            recipient: pair, sender: senderKey)
        let position: Int
        switch try sync.keyChainPlace(of: access.seed, in: received) {
        case .foreign, .held: return .stale
        case .lost: return .lost
        case .behind(let place): position = place
        }
        guard let senderMac = Wire.readBase64URL(wrap.sender.macs[position], count: Wire.keySize) else {
            throw .invalidPayload
        }
        let expected = try sync.deviceMac(dataKey: access.keys.dataKey, accountID: access.keys.accountID,
                                          thumbprint: thumbprint, wrapKey: senderKey, name: wrap.sender.name,
                                          kind: wrap.sender.kind)
        guard YankSync.sameBytes(expected, senderMac) else { throw .authenticationFailed }
        return .chain(received)
    }

    /// The rotating device made this device's entry with the new data key. Seeing that mac proves that the key
    /// just opened is the one the account now uses.
    private func checkOwnMac(chain: Data, access: SyncAccountAccess, pair: DeviceWrapKeys) async throws {
        let newKeys = try sync.accountKeys(seed: chain)
        let list = try await access.client.listDevices(access.keys)
        guard try await ownMacMatches(newKeys, list: list, pair: pair, client: access.client) else {
            throw SyncError.authenticationFailed
        }
    }

    /// Whether this device's entry in `list` carries the mac that `keys` make. Only a device that holds the newest
    /// key chain can have set it, so this is how a device knows that it has not missed a rotation.
    func ownMacMatches(_ keys: AccountKeys, list: SyncServerDeviceList, pair: DeviceWrapKeys,
                               client: SyncServerClient) async throws -> Bool {
        guard let own = list.devices.first(where: \.current),
              let mac = own.mac.flatMap({ Wire.readBase64URL($0, count: Wire.keySize) }) else { return false }
        let expected = try await sync.deviceMac(dataKey: keys.dataKey, accountID: keys.accountID,
                                                thumbprint: client.deviceThumbprint(), wrapKey: pair.publicKey,
                                                name: own.name, kind: own.kind)
        return YankSync.sameBytes(expected, mac)
    }

    /// After a rotation that this device sent but did not see finish: adopts the new chain if the server holds this
    /// device's entry made with the new key, and drops it otherwise.
    private func settleRotation(_ access: SyncAccountAccess) async throws -> Bool {
        let chainSlot = try slotID(.nextChain, owner: access.account.id)
        guard let next = try await vault.load(for: chainSlot) else { return false }
        var adopted = false
        if Wire.isKeyChainSize(next.count),
           try YankSync.sameBytes(sync.chainAfterRotation(access.seed, adding: Data(next.suffix(Wire.seedSize))), next) {
            let pair = try await wrapKeyPair(access.client)
            do {
                try await checkOwnMac(chain: next, access: access, pair: pair)
                try await vault.store(next, for: access.account.id)
                adopted = true
            } catch SyncError.authenticationFailed {}
        }
        try await vault.delete(for: chainSlot)
        return adopted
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
        let mac = try sync.recoveryMac(dataKey: access.keys.dataKey, accountID: access.keys.accountID, handle: keys.handle,
                                       authorityPublicKey: keys.authorityPublicKey, sealKey: keys.sealPublicKey)
        let upload = try SyncRecoveryUpload(
            keys: keys, mac: mac, blob: sync.sealRecoveryBlob(chain: access.seed, handle: keys.handle, sealKey: keys.sealPublicKey))
        do { try await access.client.setRecovery(access.keys, upload) }
        catch SyncHTTPError.exists {} catch { throw error }
    }

    private func rotateKeys(removing removedID: String) async throws(SyncAccountError) -> SyncRemoval {
        var access = try await activeAccess()
        try await requireWritable(access)
        guard try await serverRotatesKeys(access.client) else { throw SyncAccountError.keyRotationUnsupported }
        do {
            if let refreshed = try await maintainKeys(access) { access = refreshed }
            let registered = try await registerWrapKey(access)
            var list = registered.list
            guard access.seed.count == Wire.seedSize * Wire.chainLength(epoch: list.epoch),
                  try await ownMacMatches(access.keys, list: list, pair: registered.pair,
                                          client: access.client) else {
                throw SyncAccountError.http(.epochMismatch)
            }
            if list.recoveryData == nil {
                do { _ = try await uploadNewRecoveryKey(access, epoch: list.epoch) }
                catch SyncHTTPError.exists {
                    // Another device stored the first recovery data meanwhile: carry on with the server's.
                    try await vault.delete(for: slotID(.nextRecovery, owner: access.account.id))
                }
                list = try await access.client.listDevices(access.keys)
            }
            guard list.recoveryData != nil else { throw SyncAccountError.recoverySetupNeeded }
            guard let own = list.devices.first(where: \.current), own.id != removedID else {
                throw SyncAccountError.http(.currentDevice)
            }
            guard list.devices.contains(where: { $0.id == removedID }) else { throw SyncAccountError.http(.notFound) }
            let resealed = try await resealRecordsOfDroppedKey(access, settled: [:])
            return try await sendRotation(removing: removedID, access: access, pair: registered.pair, list: list,
                                          own: own, resealed: resealed)
        } catch { throw .wrap(error) }
    }

    private func sendRotation(removing removedID: String, access: SyncAccountAccess, pair: DeviceWrapKeys,
                              list: SyncServerDeviceList, own: SyncServerDevice,
                              resealed: [SyncRecordID: UInt64]) async throws -> SyncRemoval {
        let epoch = list.epoch + 1
        let chain = try sync.chainAfterRotation(access.seed, adding: sync.makeSeed())
        let newKeys = try sync.accountKeys(seed: chain)
        let recoverySeed = try sync.makeSeed()
        let recovery = try newRecovery(seed: recoverySeed, chain: chain, newKeys: newKeys)
        let ownThumbprint = try await access.client.deviceThumbprint()
        var senderMacs: [String] = []
        for key in Wire.chainKeys(chain).dropLast() {
            let mac = try sync.deviceMac(dataKey: sync.dataKey(ofKey: key), accountID: newKeys.accountID,
                                         thumbprint: ownThumbprint, wrapKey: pair.publicKey, name: own.name,
                                         kind: own.kind)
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
        _ = try await resealRecordsOfDroppedKey(access, settled: resealed)
        let request = try SyncRotation(
            from: list.epoch, to: epoch, remove: removedID,
            authority: Wire.base64URL(sync.crypto.x25519PublicKey(privateKey: newKeys.authorityKey)),
            recovery: recovery, sender: sender, wraps: wraps, drop: dropped.map(\.id))
        let account = access.account
        let chainSlot = try slotID(.nextChain, owner: account.id)
        let recoverySlot = try slotID(.nextRecovery, owner: account.id)
        try await vault.store(chain, for: chainSlot)
        try await vault.store(recoverySeed, for: recoverySlot)
        try await access.client.rotate(access.keys, request)
        try await vault.store(chain, for: account.id)
        try await vault.delete(for: chainSlot)
        try await vault.store(recoverySeed, for: slotID(.pendingRecovery, owner: account.id))
        try await vault.delete(for: recoverySlot)
        try save { $0.recoveryUnconfirmed = true }
        return try SyncRemoval(mustPairAgain: dropped.map(\.name),
                               recoveryKey: SyncRecoveryPresentation(accountID: account.id,
                                                                     text: sync.recoveryKey(seed: recoverySeed)))
    }

    /// The recovery data of a new recovery key, for a rotation: the new chain sealed to the key's own seal key, and the
    /// mac of the recovery data under the new data key.
    private func newRecovery(seed: Data, chain: Data, newKeys: AccountKeys) throws(SyncError) -> SyncRecoveryUpload {
        let keys = try sync.recoveryKeys(recovery: seed)
        let mac = try sync.recoveryMac(dataKey: newKeys.dataKey, accountID: newKeys.accountID, handle: keys.handle,
                                       authorityPublicKey: keys.authorityPublicKey, sealKey: keys.sealPublicKey)
        return try SyncRecoveryUpload(keys: keys, mac: mac,
                                      blob: sync.sealRecoveryBlob(chain: chain, handle: keys.handle,
                                                                  sealKey: keys.sealPublicKey))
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
